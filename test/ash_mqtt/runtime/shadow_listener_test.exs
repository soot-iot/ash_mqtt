defmodule AshMqtt.Runtime.ShadowListenerTest do
  use ExUnit.Case, async: false

  alias AshMqtt.Runtime.{Client, Message, ShadowListener}
  alias AshMqtt.Runtime.Transport.Test, as: TestTransport
  alias AshMqtt.Test.Fixtures.{Device, ThingShadow}
  alias AshMqtt.Test.ShadowStore

  @base "tenants/acme/devices/d1/shadow"

  setup do
    ShadowStore.init()
    # every test gets its own device, the table is shared
    device = "d-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    {:ok,
     vars: %{tenant_id: "acme", device_id: device}, base: "tenants/acme/devices/#{device}/shadow"}
  end

  defp reported(ctx, document) do
    body = if is_binary(document), do: document, else: Jason.encode!(document)

    ShadowListener.handle_message(
      ThingShadow,
      :reported,
      Message.new(ctx.base <> "/reported", body),
      ShadowStore
    )
  end

  describe "handle_message/4, reported" do
    test "stores the document and answers with the delta against desired", ctx do
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", sample_rate: 10})

      assert reported(ctx, %{"led" => "off", "sample_rate" => 10, "uptime_s" => 4}) ==
               [{ctx.base <> "/delta", %{"led" => "on"}, false}]

      assert ShadowStore.fetch(ThingShadow, ctx.vars) ==
               {:ok,
                %{
                  desired: %{led: "on", sample_rate: 10},
                  reported: %{"led" => "off", "sample_rate" => 10, "uptime_s" => 4}
                }}
    end

    test "publishes nothing when the device is where it should be", ctx do
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on"})
      assert reported(ctx, %{"led" => "on", "uptime_s" => 4}) == []
    end

    test "compares what the device would see on the wire, not Elixir terms", ctx do
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: :on, label: nil})
      assert reported(ctx, %{"led" => "on", "label" => nil}) == []
    end

    test "drops reported keys that are not declared", ctx do
      assert reported(ctx, %{"led" => "on", "debug" => "x"}) == []
      assert {:ok, %{reported: %{"led" => "on"}}} = ShadowStore.fetch(ThingShadow, ctx.vars)
    end

    test "desired keys that are not declared are not sent", ctx do
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{"led" => "on", "secret" => 1})
      assert reported(ctx, %{}) == [{ctx.base <> "/delta", %{"led" => "on"}, false}]
    end

    test "without declared attribute lists everything passes" do
      defmodule Open do
        use Ash.Resource,
          domain: AshMqtt.Test.Fixtures.Domain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshMqtt.Shadow]

        attributes do
          uuid_primary_key :id
        end

        mqtt_shadow do
          base "devices/:device_id/shadow"
          acl :device_owned
          retain false
        end
      end

      ShadowStore.put_desired(Open, %{device_id: "o1"}, %{"anything" => 1})

      assert ShadowListener.handle_message(
               Open,
               :reported,
               Message.new("devices/o1/shadow/reported", ~s({"whatever":true})),
               ShadowStore
             ) == [{"devices/o1/shadow/delta", %{"anything" => 1}, false}]

      assert {:ok, %{reported: %{"whatever" => true}}} =
               ShadowStore.fetch(Open, %{device_id: "o1"})

      # `get` follows the declared retain
      assert ShadowListener.handle_message(
               Open,
               :get,
               Message.new("devices/o1/shadow/get", ""),
               ShadowStore
             ) == [{"devices/o1/shadow/desired", %{"anything" => 1}, false}]
    end

    test "ignores payloads that are not a map in the declared format", ctx do
      assert reported(ctx, "not json") == []
      assert reported(ctx, "[1,2]") == []
      assert {:ok, %{reported: %{}}} = ShadowStore.fetch(ThingShadow, ctx.vars)
    end

    test "ignores a message the store turns down" do
      message = Message.new("tenants/acme/devices/unknown-1/shadow/reported", ~s({"led":"on"}))
      assert ShadowListener.handle_message(ThingShadow, :reported, message, ShadowStore) == []
    end
  end

  describe "handle_message/4, get" do
    test "answers with the stored desired document, retained as declared", ctx do
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", secret: 1})
      message = Message.new(ctx.base <> "/get", "")

      assert ShadowListener.handle_message(ThingShadow, :get, message, ShadowStore) ==
               [{ctx.base <> "/desired", %{"led" => "on"}, true}]
    end
  end

  describe "publish_desired/5" do
    setup do
      {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])
      {:ok, client: client, transport: :sys.get_state(client).transport}
    end

    test "publishes on <base>/desired with the declared qos, retain and format", ctx do
      vars = %{tenant_id: "acme", device_id: "d1"}
      assert :ok = ShadowListener.publish_desired(ctx.client, ThingShadow, vars, %{led: "on"})

      [msg] = TestTransport.published(ctx.transport)
      assert msg.topic == @base <> "/desired"
      assert msg.payload == ~s({"led":"on"})
      assert {msg.qos, msg.retain, msg.content_type} == {1, true, "application/json"}
    end

    test "refuses undeclared attributes, unknown devices and non-shadow resources", ctx do
      vars = %{tenant_id: "acme", device_id: "d1"}

      assert {:error, {:undeclared_desired_attributes, ["uptime_s", "x"]}} =
               ShadowListener.publish_desired(ctx.client, ThingShadow, vars, %{
                 led: "on",
                 x: 1,
                 uptime_s: 2
               })

      assert {:error, {:missing_variable, :device_id}} =
               ShadowListener.publish_desired(ctx.client, ThingShadow, %{tenant_id: "acme"}, %{})

      assert {:error, {:no_shadow, Device}} =
               ShadowListener.publish_desired(ctx.client, Device, vars, %{})

      assert TestTransport.published(ctx.transport) == []
    end
  end

  describe "a running shadow listener" do
    test "subscribes to reported and get, unshared, and publishes the delta", ctx do
      {:ok, listener} =
        ShadowListener.start_link(
          resources: [ThingShadow],
          store: ShadowStore,
          transport: TestTransport,
          transport_opts: []
        )

      transport = :sys.get_state(ShadowListener.client(listener)).transport

      # Not shared: every listener gets a device's reports in the order
      # the device sent them.
      assert TestTransport.subscriptions(transport) ==
               MapSet.new([
                 "tenants/+/devices/+/shadow/reported",
                 "tenants/+/devices/+/shadow/get"
               ])

      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on"})
      TestTransport.deliver(transport, Message.new(ctx.base <> "/reported", ~s({"led":"off"})))

      delta = await_published(transport)
      assert delta.topic == ctx.base <> "/delta"
      assert delta.payload == ~s({"led":"on"})
      assert {delta.qos, delta.retain} == {1, false}
    end

    test "stores a device's reports in the order they arrive", ctx do
      {:ok, listener} =
        ShadowListener.start_link(
          resources: [ThingShadow],
          store: ShadowStore,
          transport: TestTransport,
          transport_opts: []
        )

      transport = :sys.get_state(ShadowListener.client(listener)).transport

      for n <- 1..200 do
        TestTransport.deliver(
          transport,
          Message.new(ctx.base <> "/reported", ~s({"uptime_s":#{n}}))
        )
      end

      # both processes have worked through their mailboxes
      _ = :sys.get_state(ShadowListener.client(listener))
      _ = :sys.get_state(listener)
      assert {:ok, %{reported: %{"uptime_s" => 200}}} = ShadowStore.fetch(ThingShadow, ctx.vars)
    end

    test "share_group: names a group; a given client is used and watched" do
      Process.flag(:trap_exit, true)
      {:ok, client} = Client.start_link(transport: TestTransport, transport_opts: [])

      {:ok, listener} =
        ShadowListener.start_link(
          resources: [ThingShadow],
          store: ShadowStore,
          client: client,
          share_group: "shadows"
        )

      transport = :sys.get_state(client).transport

      assert "$share/shadows/tenants/+/devices/+/shadow/reported" in TestTransport.subscriptions(
               transport
             )

      ref = Process.monitor(listener)
      Process.exit(client, :kill)
      assert_receive {:DOWN, ^ref, :process, ^listener, {:shutdown, {:client_down, :killed}}}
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
