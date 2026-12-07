defmodule AshMqtt.Runtime.IntegrationTest do
  @moduledoc """
  Optional ExUnit suite that exercises the runtime client and the
  `:emqtt`-backed transport against a live MQTT 5 broker.

  Excluded by default. Run with:

      mix test --only integration

  Selects which broker via the `MQTT_BROKER` environment variable
  (`emqx` or `mosquitto`); ports default to `1883`/`1884` to match
  `docker/docker-compose.yml`. Enforcement of the generated broker
  configuration is covered by `AshMqtt.BrokerEnforcementIntegrationTest`.
  """

  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 30_000

  alias AshMqtt.Runtime.Client
  alias AshMqtt.Runtime.Message
  alias AshMqtt.Runtime.Transport.EMQTT, as: EMQTTTransport
  alias AshMqtt.Test.BrokerEnv

  setup_all do
    %{host: host, port: port, broker: broker} = endpoint = BrokerEnv.endpoint()
    BrokerEnv.await_broker!(endpoint)
    BrokerEnv.provision!(endpoint)
    {:ok, host: host, port: port, broker: broker, endpoint: endpoint}
  end

  setup ctx do
    prefix = "ash_mqtt_int/#{ctx.broker}/#{BrokerEnv.rand_hex()}"
    {:ok, prefix: prefix}
  end

  defp start_client!(ctx, extra \\ []) do
    # The brokers require authentication; this suite is about the
    # client, so it connects as the backend user, which may use any topic.
    # `:reconnect` is an option of the client, everything else in
    # `extra` goes to the transport.
    {client_opts, extra} = Keyword.split(extra, [:reconnect])

    transport_opts =
      ctx.endpoint
      |> BrokerEnv.connect_opts(BrokerEnv.backend(), "ash_mqtt_test_" <> BrokerEnv.rand_hex())
      |> Keyword.merge(extra)

    {:ok, client} =
      Client.start_link(
        [transport: EMQTTTransport, transport_opts: transport_opts] ++ client_opts
      )

    ExUnit.Callbacks.on_exit(fn ->
      BrokerEnv.stop(client)
    end)

    client
  end

  describe "transport lifecycle" do
    test "connect / disconnect against the broker", ctx do
      client = start_client!(ctx)
      assert Process.alive?(client)
      :ok = GenServer.stop(client, :normal, 1_000)
      refute Process.alive?(client)
    end

    test "connect failure surfaces as {:error, _}", ctx do
      Process.flag(:trap_exit, true)

      result =
        Client.start_link(
          transport: EMQTTTransport,
          transport_opts: [
            host: String.to_charlist(ctx.host),
            port: ctx.port + 30_000,
            connect_timeout: 1,
            clientid: "ash_mqtt_test_unreachable_" <> BrokerEnv.rand_hex()
          ]
        )

      case result do
        {:error, _} ->
          :ok

        {:ok, pid} ->
          flunk("expected connect failure, got live client #{inspect(pid)}")
      end
    end
  end

  describe "publish / subscribe" do
    test "qos1 publish round-trips through the broker to a subscriber", ctx do
      sub = start_client!(ctx)
      pub = start_client!(ctx)

      topic = ctx.prefix <> "/up"
      test_pid = self()

      :ok =
        Client.dispatch(sub, topic, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      :ok = Client.publish(pub, topic, "hello", qos: 1)

      assert_receive {:got, %Message{topic: ^topic, payload: "hello", qos: 1}}, 5_000
    end

    test "qos0 publish reaches the subscriber", ctx do
      sub = start_client!(ctx)
      pub = start_client!(ctx)

      topic = ctx.prefix <> "/events"
      test_pid = self()

      :ok =
        Client.dispatch(sub, topic, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      :ok = Client.publish(pub, topic, "evt", qos: 0)

      assert_receive {:got, %Message{topic: ^topic, payload: "evt"}}, 5_000
    end

    test "single-level + wildcard delivers all matching topics", ctx do
      sub = start_client!(ctx)
      pub = start_client!(ctx)

      filter = ctx.prefix <> "/devices/+/up"
      test_pid = self()

      :ok =
        Client.dispatch(sub, filter, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      :ok = Client.publish(pub, ctx.prefix <> "/devices/d1/up", "1", qos: 1)
      :ok = Client.publish(pub, ctx.prefix <> "/devices/d2/up", "2", qos: 1)

      assert_receive {:got, %Message{payload: "1"}}, 5_000
      assert_receive {:got, %Message{payload: "2"}}, 5_000
    end

    test "multi-level # wildcard delivers all matching topics", ctx do
      sub = start_client!(ctx)
      pub = start_client!(ctx)

      filter = ctx.prefix <> "/#"
      test_pid = self()

      :ok =
        Client.dispatch(sub, filter, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      :ok = Client.publish(pub, ctx.prefix <> "/a/b/c", "deep", qos: 1)
      :ok = Client.publish(pub, ctx.prefix <> "/x", "shallow", qos: 1)

      assert_receive {:got, %Message{topic: t1}}, 5_000
      assert_receive {:got, %Message{topic: t2}}, 5_000
      assert MapSet.new([t1, t2]) == MapSet.new([ctx.prefix <> "/a/b/c", ctx.prefix <> "/x"])
    end

    test "retain delivers the last message to a late subscriber", ctx do
      pub = start_client!(ctx)
      topic = ctx.prefix <> "/state"

      :ok = Client.publish(pub, topic, "retained", qos: 1, retain: true)
      Process.sleep(50)

      sub = start_client!(ctx)
      test_pid = self()

      :ok =
        Client.dispatch(sub, topic, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      assert_receive {:got, %Message{topic: ^topic, payload: "retained", retain: true}}, 5_000

      :ok = Client.publish(pub, topic, "", qos: 1, retain: true)
    end
  end

  describe "MQTT 5 properties" do
    test "Content-Type, Response-Topic, Correlation-Data and User-Property survive the round trip",
         ctx do
      sub = start_client!(ctx)
      pub = start_client!(ctx)

      topic = ctx.prefix <> "/req"
      test_pid = self()

      :ok =
        Client.dispatch(sub, topic, fn msg ->
          send(test_pid, {:got, msg})
          :ok
        end)

      :ok =
        Client.publish(pub, topic, "{\"k\":1}",
          qos: 1,
          content_type: "application/json",
          response_topic: topic <> "/reply/abc",
          correlation_data: <<1, 2, 3>>,
          user_properties: %{"trace" => "t-1"}
        )

      assert_receive {:got, %Message{topic: ^topic} = msg}, 5_000
      assert msg.content_type == "application/json"
      assert msg.response_topic == topic <> "/reply/abc"
      assert msg.correlation_data == <<1, 2, 3>>
      assert msg.user_properties == %{"trace" => "t-1"}
    end
  end

  describe "invoke / dispatch request-reply" do
    test "invoke against a dispatcher in another client gets the reply", ctx do
      server = start_client!(ctx)
      caller = start_client!(ctx)

      req_topic = ctx.prefix <> "/cmd/echo"

      :ok =
        Client.dispatch(server, req_topic, fn %Message{payload: p} ->
          {:reply, "echo:" <> p}
        end)

      assert {:ok, %Message{payload: "echo:ping"} = reply} =
               Client.invoke(caller, req_topic, payload: "ping", timeout: 5_000)

      refute is_nil(reply.correlation_data)
    end

    test "invoke times out when no dispatcher answers", ctx do
      caller = start_client!(ctx)
      lonely_topic = ctx.prefix <> "/cmd/no_one_listens"

      assert {:error, :timeout} =
               Client.invoke(caller, lonely_topic, payload: "x", timeout: 200)
    end

    test "two concurrent invokes both get their correlated replies", ctx do
      server = start_client!(ctx)
      caller = start_client!(ctx)

      req_topic = ctx.prefix <> "/cmd/multi"

      :ok =
        Client.dispatch(server, req_topic, fn %Message{payload: p} ->
          {:reply, "ack:" <> p}
        end)

      task_a =
        Task.async(fn -> Client.invoke(caller, req_topic, payload: "A", timeout: 5_000) end)

      task_b =
        Task.async(fn -> Client.invoke(caller, req_topic, payload: "B", timeout: 5_000) end)

      assert {:ok, %Message{payload: a}} = Task.await(task_a, 6_000)
      assert {:ok, %Message{payload: b}} = Task.await(task_b, 6_000)

      assert MapSet.new([a, b]) == MapSet.new(["ack:A", "ack:B"])
    end

    test "handler returning :ok publishes nothing back", ctx do
      server = start_client!(ctx)
      caller = start_client!(ctx)

      req_topic = ctx.prefix <> "/cmd/silent"

      :ok = Client.dispatch(server, req_topic, fn _msg -> :ok end)

      assert {:error, :timeout} =
               Client.invoke(caller, req_topic, payload: "ping", timeout: 300)
    end

    test "dispatcher exception leaves the client alive", ctx do
      server = start_client!(ctx)
      caller = start_client!(ctx)

      req_topic = ctx.prefix <> "/cmd/raise"

      :ok = Client.dispatch(server, req_topic, fn _ -> raise "boom" end)

      assert {:error, :timeout} =
               Client.invoke(caller, req_topic, payload: "ping", timeout: 300)

      assert Process.alive?(server)
      assert Process.alive?(caller)
    end
  end

  describe "connection loss" do
    defp await(fun, attempts \\ 300) do
      cond do
        fun.() -> :ok
        attempts == 0 -> flunk("condition not met in time")
        true -> Process.sleep(100) && await(fun, attempts - 1)
      end
    end

    test "reconnects after the broker dropped the connection and subscribes again", ctx do
      Process.flag(:trap_exit, true)
      clientid = "ash_mqtt_reconnect_" <> BrokerEnv.rand_hex()
      client = start_client!(ctx, clientid: clientid, reconnect: [initial: 100, max: 1_000])
      publisher = start_client!(ctx)
      test = self()
      topic = "#{ctx.prefix}/reconnect"

      :ok = Client.dispatch(client, topic, &send(test, {:got, &1.payload}))

      :ok =
        Client.dispatch(client, "#{ctx.prefix}/shared/+", &send(test, {:shared, &1.payload}),
          share: "g"
        )

      :ok = Client.publish(publisher, topic, "before", qos: 1)
      assert_receive {:got, "before"}, 5_000

      BrokerEnv.take_over!(ctx.endpoint, BrokerEnv.backend(), clientid)
      await(fn -> not Client.connected?(client) end)
      await(fn -> Client.connected?(client) end)

      :ok = Client.publish(publisher, topic, "after", qos: 1)
      :ok = Client.publish(publisher, "#{ctx.prefix}/shared/x", "shared-after", qos: 1)
      assert_receive {:got, "after"}, 5_000
      assert_receive {:shared, "shared-after"}, 5_000

      # and the client is fully usable again
      :ok = Client.dispatch(publisher, "#{ctx.prefix}/echo", fn msg -> {:reply, msg.payload} end)

      assert {:ok, %Message{payload: "ping"}} =
               Client.invoke(client, "#{ctx.prefix}/echo", payload: "ping")
    end

    test "a pending invoke is released when the connection drops", ctx do
      Process.flag(:trap_exit, true)
      clientid = "ash_mqtt_reconnect_" <> BrokerEnv.rand_hex()
      client = start_client!(ctx, clientid: clientid, reconnect: [initial: 100, max: 1_000])

      pending =
        Task.async(fn -> Client.invoke(client, "#{ctx.prefix}/nobody", timeout: 20_000) end)

      Process.sleep(300)
      BrokerEnv.take_over!(ctx.endpoint, BrokerEnv.backend(), clientid)

      assert Task.await(pending, 10_000) == {:error, :disconnected}
    end

    test "reconnect: false stops the client when the connection drops", ctx do
      Process.flag(:trap_exit, true)
      clientid = "ash_mqtt_reconnect_" <> BrokerEnv.rand_hex()
      client = start_client!(ctx, clientid: clientid, reconnect: false)

      BrokerEnv.take_over!(ctx.endpoint, BrokerEnv.backend(), clientid)
      assert_receive {:EXIT, ^client, {:shutdown, {:disconnected, _reason}}}, 5_000
    end

    # Needs MQTT_BROKER_RESTART_CMD (see AshMqtt.Test.BrokerEnv.restart_broker!/0);
    # passes without doing anything when it is not set.
    @tag timeout: 180_000
    test "survives a broker restart: backs off while it is down, then serves again", ctx do
      client = start_client!(ctx, reconnect: [initial: 200, max: 2_000])
      test = self()
      topic = "#{ctx.prefix}/restart"
      :ok = Client.dispatch(client, topic, &send(test, {:got, &1.payload}))

      case BrokerEnv.restart_broker!() do
        :skip ->
          :ok

        :ok ->
          BrokerEnv.await_broker!(ctx.endpoint, 60_000)

          # A connection made after the restart publishes until the
          # message arrives through the restored subscription.
          publisher = start_client!(ctx)

          await(fn ->
            _ = Client.publish(publisher, topic, "after-restart", qos: 1)

            receive do
              {:got, "after-restart"} -> true
            after
              400 -> false
            end
          end)

          assert Client.connected?(client)
      end
    end
  end
end
