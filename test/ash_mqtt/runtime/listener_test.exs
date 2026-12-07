defmodule AshMqtt.Runtime.ListenerTest do
  use ExUnit.Case, async: false

  alias AshMqtt.Actor
  alias AshMqtt.Resource.Info
  alias AshMqtt.Runtime.{Client, Listener, Message}
  alias AshMqtt.Runtime.Transport.Test, as: TestTransport
  alias AshMqtt.Test.Fixtures.{Device, Thing}

  @base "tenants/acme/devices/d1/actions"

  defp request(action, payload, opts \\ []) do
    topic = Keyword.get(opts, :topic, "#{@base}/#{action}")

    body =
      case payload do
        binary when is_binary(binary) -> binary
        map -> Jason.encode!(map)
      end

    Message.new(topic, body,
      response_topic: Keyword.get(opts, :response_topic, topic <> "/reply/abc"),
      correlation_data: "corr-1"
    )
  end

  defp handle(action, message, opts \\ []) do
    Listener.handle_message(Thing, Info.action(Thing, action), message, opts)
  end

  defp decode_reply({:reply, body, opts}, format \\ :json) do
    assert opts[:correlation_data] == "corr-1"
    assert opts[:content_type] == AshMqtt.Payload.content_type(format)
    {:ok, decoded} = AshMqtt.Payload.decode(format, body)
    decoded
  end

  describe "subscriptions/1" do
    test "one wildcard filter per declared action" do
      filters = Listener.subscriptions([Thing, Device]) |> Enum.map(&elem(&1, 0))

      assert "tenants/+/devices/+/actions/register" in filters
      assert "tenants/+/actions/list" in filters
      assert "tenants/+/devices/+/cmd/reboot" in filters
      assert length(filters) == 7
    end
  end

  describe "handle_message/4 create" do
    test "runs the action with topic variables as trusted input" do
      reply =
        handle(:register, request(:register, %{"label" => "kitchen", "device_id" => "spoofed"}))

      assert %{"ok" => true, "result" => result} = decode_reply(reply)
      assert %{"tenant_id" => "acme", "device_id" => "d1", "label" => "kitchen"} = result
      # only public attributes are rendered
      assert Map.keys(result) |> Enum.sort() == ["device_id", "id", "label", "tenant_id"]
    end

    test "an empty payload is an empty input" do
      assert %{"ok" => true} = decode_reply(handle(:register, request(:register, "")))
    end

    test "unknown input and undecodable payloads are error replies" do
      assert %{"ok" => false, "error" => %{"class" => "invalid", "errors" => [_ | _]}} =
               decode_reply(handle(:register, request(:register, %{"nope" => 1})))

      assert %{"ok" => false, "error" => %{"class" => "bad_request"}} =
               decode_reply(handle(:register, request(:register, "{nope")))

      assert %{"ok" => false, "error" => %{"class" => "bad_request"}} =
               decode_reply(handle(:register, request(:register, "[1,2]")))
    end
  end

  describe "handle_message/4 actor and tenant" do
    test "the default actor carries what the policy vouches for" do
      test = self()

      actor = fn %Actor{} = actor, %Message{} = message ->
        send(test, {:actor, actor, message.topic})
        actor
      end

      handle(:register, request(:register, %{}), actor: actor)

      assert_received {:actor,
                       %Actor{
                         tenant_id: "acme",
                         device_id: "d1",
                         resource: Thing,
                         action: :register,
                         variables: %{tenant_id: "acme", device_id: "d1"}
                       }, "tenants/acme/devices/d1/actions/register"}

      # :tenant_isolated action: the device segment is absent, nothing to vouch for
      handle(:list_mine, request(:list_mine, %{}, topic: "tenants/acme/actions/list"),
        actor: actor
      )

      assert_received {:actor, %Actor{tenant_id: "acme", device_id: nil}, _}
    end

    test "under :tenant_isolated a device placeholder is not part of the actor" do
      action = Info.action(Device, :read_config)
      test = self()

      message =
        Message.new("tenants/acme/devices/d9/cmd/read_config", "",
          response_topic: "tenants/acme/devices/d9/cmd/read_config/reply/x",
          correlation_data: "c"
        )

      assert {:reply, body, _} =
               Listener.handle_message(Device, action, message,
                 actor: fn actor, _ ->
                   send(test, {:actor, actor})
                   actor
                 end
               )

      assert_received {:actor,
                       %Actor{tenant_id: "acme", device_id: nil, variables: %{device_id: "d9"}}}

      # the variable is still action input
      assert Jason.decode!(body) == %{
               "ok" => true,
               "result" => %{"device" => "d9", "sample_rate" => 30}
             }
    end

    test "a custom actor that the policy rejects yields a forbidden reply without details" do
      {:reply, _, _} = created = handle(:register, request(:register, %{"label" => "mine"}))
      %{"result" => %{"id" => id}} = decode_reply(created)

      reply =
        handle(:rename, request(:rename, %{"id" => id, "label" => "stolen"}),
          actor: fn _, _ -> %{tenant_id: "globex"} end
        )

      assert %{"ok" => false, "error" => %{"class" => class, "errors" => errors}} =
               decode_reply(reply)

      # the read policy filters the record out before the update is tried
      assert class in ["forbidden", "invalid"]
      refute inspect(errors) =~ "mine"
      assert {:ok, %{label: "mine"}} = Ash.get(Thing, id, authorize?: false)
    end
  end

  describe "handle_message/4 other action types" do
    setup do
      %{"result" => %{"id" => id}} =
        decode_reply(handle(:register, request(:register, %{"label" => "old"})))

      {:ok, id: id}
    end

    test "update looks the record up by primary key from the payload", %{id: id} do
      reply = handle(:rename, request(:rename, %{"id" => id, "label" => "new"}))
      assert %{"ok" => true, "result" => %{"id" => ^id, "label" => "new"}} = decode_reply(reply)

      assert %{
               "ok" => false,
               "error" => %{"class" => "bad_request", "errors" => [%{"message" => m}]}
             } =
               decode_reply(handle(:rename, request(:rename, %{"label" => "x"})))

      assert m =~ "primary key"
    end

    test "read returns a list of records", %{id: id} do
      reply = handle(:list_mine, request(:list_mine, %{}, topic: "tenants/acme/actions/list"))
      assert %{"ok" => true, "result" => list} = decode_reply(reply)
      assert Enum.any?(list, &(&1["id"] == id))
    end

    test "generic action replies in the action's payload format" do
      {:ok, body} = AshMqtt.Payload.encode(:cbor, %{"value" => 7})

      assert %{"ok" => true, "result" => %{"value" => 7, "actor_device" => "d1"}} =
               decode_reply(handle(:echo, request(:echo, body)), :cbor)
    end

    test "destroy without reply: true runs and does not answer", %{id: id} do
      assert :noreply = handle(:retire, request(:retire, %{"id" => id}))
      assert {:error, _} = Ash.get(Thing, id, authorize?: false)
    end
  end

  describe "handle_message/4 response topic" do
    test "no response topic, no reply" do
      message = %{request(:register, %{}) | response_topic: nil}
      assert :noreply = handle(:register, message)
    end

    test "a response topic outside <topic>/reply/<id> is not answered" do
      for bad <- [
            "tenants/globex/devices/d1/commands",
            "#{@base}/register/reply/a/b",
            "#{@base}/register/reply/",
            "#{@base}/register/reply/+",
            "#{@base}/echo/reply/abc"
          ] do
        assert :noreply = handle(:register, request(:register, %{}, response_topic: bad))
      end
    end
  end

  describe "a running listener" do
    test "subscribes with the declared qos and publishes replies through the client" do
      {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])
      transport = :sys.get_state(client).transport

      {:ok, listener} = Listener.start_link(resources: [Thing], client: client)
      assert Listener.client(listener) == client

      # No shared subscription unless asked for: a broker that does not
      # check who joins a group (Mosquitto) would let a device take the
      # listener's requests.
      subscriptions = TestTransport.subscriptions(transport)
      assert "tenants/+/devices/+/actions/register" in subscriptions
      refute Enum.any?(subscriptions, &String.starts_with?(&1, "$share/"))

      TestTransport.deliver(transport, request(:register, %{"label" => "via-listener"}))

      reply = await_published(transport)
      assert reply.topic == "#{@base}/register/reply/abc"
      assert reply.correlation_data == "corr-1"
      assert reply.qos == 1

      assert %{"ok" => true, "result" => %{"label" => "via-listener"}} =
               Jason.decode!(reply.payload)
    end

    test "starts its own client from transport options" do
      {:ok, listener} =
        Listener.start_link(resources: [Device], transport: TestTransport, transport_opts: [])

      transport = :sys.get_state(Listener.client(listener)).transport

      assert "tenants/+/devices/+/cmd/reboot" in TestTransport.subscriptions(transport)
    end

    test "share_group: names the group, false subscribes without sharing" do
      for {option, expected} <- [
            {"backend-eu", "$share/backend-eu/tenants/+/devices/+/cmd/reboot"},
            {false, "tenants/+/devices/+/cmd/reboot"}
          ] do
        {:ok, listener} =
          Listener.start_link(
            resources: [Device],
            transport: TestTransport,
            transport_opts: [],
            share_group: option
          )

        transport = :sys.get_state(Listener.client(listener)).transport
        assert expected in TestTransport.subscriptions(transport)
      end
    end

    test "an invalid share group fails the start" do
      Process.flag(:trap_exit, true)

      assert {:error, {:subscribe_failed, _filter, {:invalid_share_group, "a/b"}}} =
               Listener.start_link(
                 resources: [Device],
                 transport: TestTransport,
                 transport_opts: [],
                 share_group: "a/b"
               )
    end

    test "keeps serving after the client reconnected" do
      {:ok, listener} =
        Listener.start_link(
          resources: [Thing],
          transport: TestTransport,
          transport_opts: [notify: self()],
          reconnect: [initial: 10, max: 20]
        )

      assert_receive {:test_transport_connected, first}
      TestTransport.drop(first)
      # well inside the client's default first retry of 500 ms
      assert_receive {:test_transport_connected, second}, 250

      assert eventually(fn -> Client.connected?(Listener.client(listener)) end)

      assert "tenants/+/devices/+/actions/register" in TestTransport.subscriptions(second)

      TestTransport.deliver(second, request(:register, %{"label" => "after-reconnect"}))
      reply = await_published(second)
      assert %{"ok" => true} = Jason.decode!(reply.payload)
    end

    test "stops when a client it was given dies" do
      Process.flag(:trap_exit, true)
      {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])
      {:ok, listener} = Listener.start_link(resources: [Thing], client: client)
      ref = Process.monitor(listener)

      Process.exit(client, :kill)

      assert_receive {:DOWN, ^ref, :process, ^listener, {:shutdown, {:client_down, :killed}}}
    end
  end

  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end

  defp await_published(transport, attempts \\ 100) do
    case TestTransport.published(transport) do
      [msg | _] ->
        msg

      [] when attempts > 0 ->
        Process.sleep(10)
        await_published(transport, attempts - 1)
    end
  end
end
