defmodule AshMqtt.Runtime.ClientTest do
  use ExUnit.Case, async: true

  alias AshMqtt.Runtime.{Client, Message}
  alias AshMqtt.Runtime.Transport.Test, as: TestTransport

  defp start_client!(opts \\ []) do
    {:ok, client} =
      Client.start_link(
        Keyword.merge(
          [transport: TestTransport, transport_opts: [], reply_prefix: "_replies/test"],
          opts
        )
      )

    transport = :sys.get_state(client).transport
    {client, transport}
  end

  describe "publish/4" do
    test "fire-and-forget enqueues a message on the transport" do
      {client, transport} = start_client!()

      assert :ok = Client.publish(client, "topic/up", "hello", qos: 1, retain: true)

      [msg] = TestTransport.published(transport)
      assert msg.topic == "topic/up"
      assert msg.payload == "hello"
      assert msg.qos == 1
      assert msg.retain == true
    end
  end

  describe "invoke/3 happy path" do
    test "subscribes to the response topic and returns the matching reply" do
      {client, transport} = start_client!()

      caller = self()

      task =
        Task.async(fn ->
          Client.invoke(client, "topic/cmd/read_config",
            payload: "req",
            timeout: 1_000
          )
        end)

      # Wait for the publish to land on the transport.
      published =
        Enum.reduce_while(1..50, [], fn _, _ ->
          case TestTransport.published(transport) do
            [] -> Process.sleep(5) && {:cont, []}
            list -> {:halt, list}
          end
        end)

      [request] = published
      assert request.response_topic =~ ~r/^_replies\/test\/[0-9a-f]+$/
      refute is_nil(request.correlation_data)
      assert MapSet.member?(TestTransport.subscriptions(transport), request.response_topic)

      # Simulate the device replying.
      reply_msg = %Message{
        topic: request.response_topic,
        payload: "ok",
        correlation_data: request.correlation_data
      }

      TestTransport.deliver(transport, reply_msg)

      assert {:ok, %Message{payload: "ok"} = reply} = Task.await(task, 2_000)
      assert reply.correlation_data == request.correlation_data

      # Caller no longer subscribed to the response topic.
      assert request.response_topic in TestTransport.unsubscribed(transport)
      _ = caller
    end
  end

  describe "invoke/3 response topic" do
    test "defaults to <request topic>/reply/<correlation hex>" do
      {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])
      transport = :sys.get_state(client).transport

      assert {:error, :timeout} = Client.invoke(client, "topic/cmd/read_config", timeout: 20)

      [request] = TestTransport.published(transport)
      hex = Base.encode16(request.correlation_data, case: :lower)
      assert request.response_topic == "topic/cmd/read_config/reply/" <> hex
    end
  end

  describe "invoke/3 timeout" do
    test "returns {:error, :timeout} when no reply arrives" do
      {client, _transport} = start_client!()

      assert {:error, :timeout} =
               Client.invoke(client, "topic/cmd/read_config", payload: "req", timeout: 50)
    end

    test "drops late replies silently after timeout" do
      {client, transport} = start_client!()

      assert {:error, :timeout} =
               Client.invoke(client, "topic/cmd/read_config", payload: "req", timeout: 30)

      # Late reply should not crash the client.
      [request] = TestTransport.published(transport)

      late = %Message{
        topic: request.response_topic,
        payload: "late",
        correlation_data: request.correlation_data
      }

      TestTransport.deliver(transport, late)

      # Client still alive after the late delivery.
      assert Process.alive?(client)
    end
  end

  describe "dispatch/3 → reply round trip" do
    test "incoming message routes to handler; {:reply, body} publishes back to response_topic" do
      {client, transport} = start_client!()

      :ok =
        Client.dispatch(client, "topic/+/cmd/+", fn msg ->
          assert msg.payload == "ping"
          {:reply, "pong"}
        end)

      assert MapSet.member?(TestTransport.subscriptions(transport), "topic/+/cmd/+")

      incoming = %Message{
        topic: "topic/d1/cmd/echo",
        payload: "ping",
        response_topic: "_replies/upstream/abc",
        correlation_data: <<0xFE, 0xED, 0xFA, 0xCE>>,
        qos: 1
      }

      TestTransport.deliver(transport, incoming)

      # Allow async handler publish to settle.
      Process.sleep(20)

      published = TestTransport.published(transport)
      reply = Enum.find(published, &(&1.topic == "_replies/upstream/abc"))

      refute is_nil(reply)
      assert reply.payload == "pong"
      assert reply.correlation_data == incoming.correlation_data
    end

    test "handler returning :ok publishes nothing" do
      {client, transport} = start_client!()

      :ok = Client.dispatch(client, "topic/up", fn _ -> :ok end)

      TestTransport.deliver(transport, %Message{topic: "topic/up", payload: "x"})
      Process.sleep(20)

      assert TestTransport.published(transport) == []
    end

    test "handler returning {:reply, body} on a request without a response_topic logs and skips" do
      {client, transport} = start_client!()

      :ok = Client.dispatch(client, "topic/up", fn _ -> {:reply, "lonely"} end)

      TestTransport.deliver(transport, %Message{topic: "topic/up", payload: "x"})
      Process.sleep(20)

      assert TestTransport.published(transport) == []
    end

    test "an exception in a handler is caught and the client stays alive" do
      {client, transport} = start_client!()

      :ok = Client.dispatch(client, "topic/up", fn _ -> raise "boom" end)

      TestTransport.deliver(transport, %Message{topic: "topic/up", payload: "x"})
      Process.sleep(20)

      assert Process.alive?(client)
    end
  end

  describe "dispatch/4 with share:" do
    test "subscribes to $share/<group>/<filter> and routes by the plain filter" do
      {client, transport} = start_client!()
      test = self()

      assert :ok =
               Client.dispatch(client, "jobs/+/run", &send(test, {:job, &1.topic}),
                 share: "workers"
               )

      assert MapSet.to_list(TestTransport.subscriptions(transport)) == [
               "$share/workers/jobs/+/run"
             ]

      TestTransport.deliver(transport, Message.new("jobs/7/run", ""))
      assert_receive {:job, "jobs/7/run"}
    end

    test "rejects group names that would change the filter" do
      {client, transport} = start_client!()

      for group <- ["", "a/b", "+", "#"] do
        assert {:error, {:invalid_share_group, ^group}} =
                 Client.dispatch(client, "jobs/+/run", fn _ -> :ok end, share: group)
      end

      assert MapSet.size(TestTransport.subscriptions(transport)) == 0
    end
  end

  describe "reconnecting" do
    defp start_reconnecting!(transport_opts \\ [], opts \\ []) do
      {:ok, client} =
        Client.start_link(
          Keyword.merge(
            [
              transport: TestTransport,
              transport_opts: [notify: self()] ++ transport_opts,
              reconnect: [initial: 10, max: 40]
            ],
            opts
          )
        )

      assert_receive {:test_transport_connected, transport}
      {client, transport}
    end

    defp await(fun, attempts \\ 200) do
      cond do
        fun.() -> :ok
        attempts == 0 -> flunk("condition not met in time")
        true -> Process.sleep(5) && await(fun, attempts - 1)
      end
    end

    test "connects again and restores every dispatch subscription with its qos and group" do
      {client, first} = start_reconnecting!()
      test = self()

      :ok = Client.dispatch(client, "a/+", &send(test, {:a, &1.payload}), qos: 0)
      :ok = Client.dispatch(client, "b/#", &send(test, {:b, &1.payload}), share: "g")
      assert Client.connected?(client)

      TestTransport.drop(first, :tcp_closed)
      assert_receive {:test_transport_connected, second}, 1_000
      await(fn -> Client.connected?(client) end)

      refute second.agent == first.agent
      assert TestTransport.subscriptions(second) == MapSet.new(["a/+", "$share/g/b/#"])

      TestTransport.deliver(second, Message.new("a/1", "one"))
      TestTransport.deliver(second, Message.new("b/2/3", "two"))
      assert_receive {:a, "one"}
      assert_receive {:b, "two"}

      assert :ok = Client.publish(client, "out", "x")
      assert [%Message{topic: "out"}] = TestTransport.published(second)
    end

    test "keeps trying with a growing delay until the broker is back" do
      {:ok, attempts} = Agent.start_link(fn -> [] end)

      connect = fn ->
        now = System.monotonic_time(:millisecond)
        seen = Agent.get_and_update(attempts, &{length(&1), [now | &1]})
        # first connect succeeds, then the broker is away for four attempts
        if seen in 1..4, do: {:error, :econnrefused}, else: :ok
      end

      {client, first} = start_reconnecting!(connect: connect)
      TestTransport.drop(first)

      refute Client.connected?(client)
      assert_receive {:test_transport_connected, _second}, 2_000
      await(fn -> Client.connected?(client) end)

      [_initial | retries] = attempts |> Agent.get(& &1) |> Enum.reverse()
      assert length(retries) == 5

      gaps = retries |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
      # initial: 10, max: 40 -> waits of about 20, 40, 40, 40 ms after the first retry
      assert Enum.all?(gaps, &(&1 >= 18))
      assert Enum.at(gaps, 1) >= 38
      assert Enum.all?(gaps, &(&1 < 1_000))
    end

    test "while disconnected calls fail fast and pending invokes are released" do
      gate = :atomics.new(1, [])
      connect = fn -> if :atomics.get(gate, 1) == 0, do: :ok, else: {:error, :econnrefused} end

      {client, first} = start_reconnecting!(connect: connect)

      pending = Task.async(fn -> Client.invoke(client, "req", timeout: 5_000) end)
      await(fn -> TestTransport.published(first) != [] end)

      :atomics.put(gate, 1, 1)
      TestTransport.drop(first)

      assert Task.await(pending) == {:error, :disconnected}
      assert Client.publish(client, "t", "x") == {:error, :disconnected}
      assert Client.invoke(client, "t") == {:error, :disconnected}
      assert Client.dispatch(client, "t", fn _ -> :ok end) == {:error, :disconnected}
      refute Client.connected?(client)

      :atomics.put(gate, 1, 0)
      assert_receive {:test_transport_connected, second}, 1_000
      await(fn -> Client.connected?(client) end)

      # the reply subscription of the released invoke is not restored
      assert TestTransport.subscriptions(second) == MapSet.new()
      assert Client.publish(client, "t", "x") == :ok
    end

    test "stops when the broker refuses a subscription after reconnecting" do
      Process.flag(:trap_exit, true)
      gate = :atomics.new(1, [])

      subscribe = fn _filter ->
        if :atomics.get(gate, 1) == 0, do: :ok, else: {:error, {:subscribe_refused, 0x87}}
      end

      {client, first} = start_reconnecting!(subscribe: subscribe)
      :ok = Client.dispatch(client, "a/+", fn _ -> :ok end)

      :atomics.put(gate, 1, 1)
      TestTransport.drop(first)

      assert_receive {:EXIT, ^client, {:resubscribe_refused, "a/+", {:subscribe_refused, 0x87}}},
                     1_000
    end

    test "a subscription that fails for another reason is retried with a new connection" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      subscribe = fn _filter ->
        # dispatch, then one failed restore, then fine
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1, do: {:error, :closed}, else: :ok
      end

      {client, first} = start_reconnecting!(subscribe: subscribe)
      :ok = Client.dispatch(client, "a/+", fn _ -> :ok end)

      TestTransport.drop(first)
      assert_receive {:test_transport_connected, _second}, 1_000
      assert_receive {:test_transport_connected, third}, 1_000
      await(fn -> Client.connected?(client) end)
      assert TestTransport.subscriptions(third) == MapSet.new(["a/+"])
    end

    test "reconnect: false stops the client instead" do
      Process.flag(:trap_exit, true)
      {client, first} = start_reconnecting!([], reconnect: false)

      TestTransport.drop(first, :tcp_closed)
      assert_receive {:EXIT, ^client, {:shutdown, {:disconnected, :tcp_closed}}}, 1_000
    end

    test "rejects malformed reconnect options" do
      Process.flag(:trap_exit, true)

      assert {:error, {:invalid_reconnect, _}} =
               Client.start_link(
                 transport: TestTransport,
                 transport_opts: [],
                 reconnect: [initial: 100, max: 10]
               )
    end
  end

  describe "topic_matches?/2" do
    test "exact match" do
      assert Client.topic_matches?("a/b/c", "a/b/c")
      refute Client.topic_matches?("a/b/c", "a/b/d")
    end

    test "single-level wildcard" do
      assert Client.topic_matches?("a/+/c", "a/b/c")
      assert Client.topic_matches?("tenants/+/devices/+/cmd", "tenants/acme/devices/d1/cmd")
      refute Client.topic_matches?("a/+/c", "a/b/c/d")
    end

    test "multi-level wildcard" do
      assert Client.topic_matches?("a/#", "a/b/c/d")
      assert Client.topic_matches?("#", "anything/at/all")
    end
  end
end
