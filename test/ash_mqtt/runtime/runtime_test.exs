defmodule AshMqtt.RuntimeTest do
  use ExUnit.Case, async: true

  alias AshMqtt.Runtime
  alias AshMqtt.Runtime.{Client, Message}
  alias AshMqtt.Runtime.Transport.Test, as: TestTransport
  alias AshMqtt.Test.Fixtures.{Device, DeviceShadow, Thing}

  @vars %{tenant_id: "acme", device_id: "d1"}

  setup do
    {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])
    {:ok, client: client, transport: :sys.get_state(client).transport}
  end

  describe "publish/6" do
    test "uses the declared qos, retain and payload format", ctx do
      assert :ok = Runtime.publish(ctx.client, Device, :state, @vars, %{"led" => true})

      [msg] = TestTransport.published(ctx.transport)
      assert msg.topic == "tenants/acme/devices/d1/state"
      assert msg.qos == 1
      assert msg.retain == true
      assert msg.content_type == "application/cbor"
      assert AshMqtt.Payload.decode(:cbor, msg.payload) == {:ok, %{"led" => true}}
    end

    test "falls back to section defaults; options override", ctx do
      assert :ok = Runtime.publish(ctx.client, Device, :events_out, @vars, %{"n" => 1})
      assert :ok = Runtime.publish(ctx.client, Device, :events_out, @vars, %{"n" => 2}, qos: 2)

      [first, second] = TestTransport.published(ctx.transport)
      assert {first.qos, first.retain, first.content_type} == {0, false, "application/json"}
      assert first.payload == ~s({"n":1})
      assert second.qos == 2
    end

    test "works for shadow topics", ctx do
      assert :ok =
               Runtime.publish(ctx.client, DeviceShadow, :device_shadow_reported, @vars, %{
                 "led" => true
               })

      [msg] = TestTransport.published(ctx.transport)
      assert msg.topic == "tenants/acme/devices/d1/shadow/reported"
      assert msg.retain == true
    end

    test "reports unknown topics, missing variables and unencodable payloads", ctx do
      assert {:error, {:unknown_topic, Device, :nope}} =
               Runtime.publish(ctx.client, Device, :nope, @vars, %{})

      assert {:error, {:missing_variable, :device_id}} =
               Runtime.publish(ctx.client, Device, :state, %{tenant_id: "acme"}, %{})

      assert {:error, {:invalid_payload, _}} =
               Runtime.publish(ctx.client, Device, :events_out, @vars, {:not, :json})

      assert TestTransport.published(ctx.transport) == []
    end
  end

  describe "subscribe/5" do
    test "subscribes to the wildcard filter and hands over decoded payloads", ctx do
      test = self()

      assert :ok =
               Runtime.subscribe(ctx.client, Device, :events_out, fn payload, vars, msg ->
                 send(test, {:got, payload, vars, msg.topic})
               end)

      assert "tenants/+/devices/+/up" in TestTransport.subscriptions(ctx.transport)

      TestTransport.deliver(
        ctx.transport,
        Message.new("tenants/acme/devices/d1/up", ~s({"n":1}))
      )

      assert_receive {:got, %{"n" => 1}, @vars, "tenants/acme/devices/d1/up"}
    end

    test "vars: pins placeholders in the filter", ctx do
      assert :ok =
               Runtime.subscribe(ctx.client, Device, :events_out, fn _, _, _ -> :ok end,
                 vars: %{tenant_id: "acme"}
               )

      assert "tenants/acme/devices/+/up" in TestTransport.subscriptions(ctx.transport)

      assert {:error, {:invalid_variable, :tenant_id}} =
               Runtime.subscribe(ctx.client, Device, :events_out, fn _, _, _ -> :ok end,
                 vars: %{tenant_id: "#"}
               )
    end

    test "drops payloads that do not decode", ctx do
      test = self()

      :ok =
        Runtime.subscribe(ctx.client, Device, :events_out, fn payload, _, _ ->
          send(test, {:got, payload})
        end)

      TestTransport.deliver(ctx.transport, Message.new("tenants/acme/devices/d1/up", "{nope"))
      TestTransport.deliver(ctx.transport, Message.new("tenants/acme/devices/d1/up", "{}"))

      assert_receive {:got, %{}}
      refute_received {:got, _}
      assert Process.alive?(ctx.client)
    end
  end

  describe "call/6" do
    test "a reply: true action is an invoke with the declared format, qos and timeout", ctx do
      task =
        Task.async(fn -> Runtime.call(ctx.client, Thing, :echo, @vars, %{"value" => 1}) end)

      request = await_published(ctx.transport)
      assert request.topic == "tenants/acme/devices/d1/actions/echo"
      assert request.qos == 1
      assert request.content_type == "application/cbor"
      assert AshMqtt.Payload.decode(:cbor, request.payload) == {:ok, %{"value" => 1}}
      assert String.starts_with?(request.response_topic, request.topic <> "/reply/")

      {:ok, reply} = AshMqtt.Payload.encode(:cbor, %{"ok" => true, "result" => %{"value" => 1}})

      TestTransport.deliver(
        ctx.transport,
        Message.new(request.response_topic, reply, correlation_data: request.correlation_data)
      )

      assert Task.await(task) == {:ok, %{"value" => 1}}
    end

    test "an error reply becomes {:error, {:action_failed, error}}", ctx do
      task = Task.async(fn -> Runtime.call(ctx.client, Thing, :register, @vars, %{}) end)
      request = await_published(ctx.transport)

      reply =
        Jason.encode!(%{"ok" => false, "error" => %{"class" => "forbidden", "errors" => []}})

      TestTransport.deliver(
        ctx.transport,
        Message.new(request.response_topic, reply, correlation_data: request.correlation_data)
      )

      assert Task.await(task) ==
               {:error, {:action_failed, %{"class" => "forbidden", "errors" => []}}}
    end

    test "timeout: overrides the declared timeout", ctx do
      assert {:error, :timeout} =
               Runtime.call(ctx.client, Thing, :register, @vars, %{}, timeout: 50)
    end

    test "an action without reply is a plain publish", ctx do
      assert :ok = Runtime.call(ctx.client, Thing, :retire, @vars, %{"id" => "x"})

      [msg] = TestTransport.published(ctx.transport)
      assert msg.topic == "tenants/acme/devices/d1/actions/retire"
      assert msg.response_topic == nil
      assert msg.payload == ~s({"id":"x"})
    end

    test "reports unknown actions", ctx do
      assert {:error, {:unknown_action, Thing, :nope}} =
               Runtime.call(ctx.client, Thing, :nope, @vars)
    end
  end

  defp await_published(transport, attempts \\ 50) do
    case TestTransport.published(transport) do
      [msg | _] ->
        msg

      [] when attempts > 0 ->
        Process.sleep(10)
        await_published(transport, attempts - 1)
    end
  end
end
