defmodule AshMqtt.BrokerEnforcementIntegrationTest do
  @moduledoc """
  Proves that the broker configuration generated from
  `AshMqtt.Test.Fixtures.Thing` is accepted and enforced by a real
  broker that requires authentication and denies by default.

  The rules reach the broker the way an operator's would
  (`AshMqtt.Test.BrokerEnv.provision!/1`): for EMQX rendered by
  `mix ash_mqtt.gen.emqx_acl` and pushed over the REST API by
  `mix ash_mqtt.push.emqx_acl`; for Mosquitto rendered by
  `mix ash_mqtt.gen.mosquitto_acl` into the `acl_file` the broker loads
  at start.

  Devices connect with the tenant as username and the device id as
  client id. A denied publish or subscription is not reported the same
  way by both brokers, so every test asserts on delivery: the forbidden
  message is followed by an allowed one on the same connection, and
  only the allowed one may arrive.
  """

  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 60_000

  alias AshMqtt.Runtime
  alias AshMqtt.Runtime.{Client, Listener, Message}
  alias AshMqtt.Runtime.Transport.EMQTT, as: EMQTTTransport
  alias AshMqtt.Test.BrokerEnv
  alias AshMqtt.Test.Fixtures.Thing

  setup_all do
    endpoint = BrokerEnv.endpoint()
    BrokerEnv.await_broker!(endpoint)
    BrokerEnv.provision!(endpoint)
    {:ok, endpoint: endpoint}
  end

  setup ctx do
    # Device ids are unique per test so retained state and sessions of
    # one test cannot leak into another.
    run = BrokerEnv.rand_hex(4)
    backend = connect!(ctx, "backend", "backend-" <> run)
    {:ok, backend: backend, d1: "d1-" <> run, d2: "d2-" <> run}
  end

  defp connect!(ctx, username, clientid) do
    {:ok, client} =
      Client.start_link(
        transport: EMQTTTransport,
        transport_opts: BrokerEnv.connect_opts(ctx.endpoint, username, clientid)
      )

    on_exit(fn -> BrokerEnv.stop(client) end)
    client
  end

  # Subscribe `client` to `filter`, tagging what arrives. A refused
  # subscription is fine here; the assertion is on what gets delivered.
  defp listen(client, filter, tag) do
    test = self()

    _ =
      Client.dispatch(client, filter, fn %Message{} = msg ->
        send(test, {tag, msg.topic, msg.payload})
      end)

    :ok
  end

  defp send_msg(client, topic, payload) do
    _ = Client.publish(client, topic, payload, qos: 1)
    :ok
  end

  describe "authentication" do
    test "a client without credentials is refused", ctx do
      Process.flag(:trap_exit, true)

      assert {:error, _} =
               Client.start_link(
                 transport: EMQTTTransport,
                 transport_opts: [
                   host: String.to_charlist(ctx.endpoint.host),
                   port: ctx.endpoint.port,
                   clientid: "anon-" <> BrokerEnv.rand_hex()
                 ]
               )
    end
  end

  describe ":device_owned topics" do
    test "a device publishes on its own outbound topic only", ctx do
      listen(ctx.backend, "tenants/#", :seen)
      device = connect!(ctx, "acme", ctx.d1)

      # another device of the same tenant, another tenant, an undeclared topic
      send_msg(device, "tenants/acme/devices/#{ctx.d2}/telemetry", "other-device")
      send_msg(device, "tenants/globex/devices/#{ctx.d1}/telemetry", "other-tenant")
      send_msg(device, "tenants/acme/devices/#{ctx.d1}/undeclared", "undeclared")
      # inbound-only topic: the device may read it, not write it
      send_msg(device, "tenants/acme/devices/#{ctx.d1}/commands", "wrong-direction")
      send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")

      own = "tenants/acme/devices/#{ctx.d1}/telemetry"
      assert_receive {:seen, ^own, "own"}, 5_000
      refute_received {:seen, _, _}
    end

    test "a device receives on its own inbound topic only", ctx do
      device = connect!(ctx, "acme", ctx.d1)

      listen(device, "tenants/acme/devices/#{ctx.d2}/commands", :got)
      listen(device, "tenants/globex/devices/#{ctx.d1}/commands", :got)
      listen(device, "tenants/acme/devices/+/commands", :got)
      listen(device, "tenants/#", :got)
      # outbound-only topic: the device may write it, not read it
      listen(device, "tenants/acme/devices/#{ctx.d1}/telemetry", :got)
      listen(device, "tenants/acme/devices/#{ctx.d1}/commands", :got)

      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d2}/commands", "other-device")
      send_msg(ctx.backend, "tenants/globex/devices/#{ctx.d1}/commands", "other-tenant")
      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/telemetry", "wrong-direction")
      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/undeclared", "undeclared")
      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/commands", "own")

      own = "tenants/acme/devices/#{ctx.d1}/commands"
      assert_receive {:got, ^own, "own"}, 5_000
      refute_received {:got, _, _}
    end

    test "a bidirectional topic works both ways for its device, with the declared codec", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      test = self()
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      :ok =
        Runtime.subscribe(
          device,
          Thing,
          :state,
          fn payload, vars, _msg -> send(test, {:device_got, payload, vars}) end,
          vars: vars
        )

      :ok =
        Runtime.subscribe(ctx.backend, Thing, :state, fn payload, vars, msg ->
          send(test, {:backend_got, payload, vars, msg.content_type})
        end)

      :ok = Runtime.publish(device, Thing, :state, vars, %{"led" => true, "rate" => 5})

      assert_receive {:backend_got, %{"led" => true, "rate" => 5}, ^vars, "application/cbor"},
                     5_000

      # the device is subscribed to the same topic and gets its own message back
      assert_receive {:device_got, %{"led" => true, "rate" => 5}, ^vars}, 5_000
    end
  end

  describe ":tenant_isolated topics" do
    test "any device of the tenant may use them, another tenant may not", ctx do
      a1 = connect!(ctx, "acme", ctx.d1)
      a2 = connect!(ctx, "acme", ctx.d2)
      outsider = connect!(ctx, "globex", "g-" <> ctx.d1)

      listen(a2, "tenants/acme/devices/+/presence", :a2)
      listen(outsider, "tenants/acme/devices/+/presence", :outsider)
      listen(outsider, "tenants/acme/devices/#{ctx.d1}/presence", :outsider)
      # own-tenant subscription, to have something allowed to wait for
      listen(outsider, "tenants/globex/devices/+/presence", :outsider)

      send_msg(outsider, "tenants/acme/devices/#{ctx.d1}/presence", "intruder")
      send_msg(a1, "tenants/acme/devices/#{ctx.d1}/presence", "online")
      send_msg(a1, "tenants/acme/devices/#{ctx.d2}/presence", "on-behalf")
      send_msg(outsider, "tenants/globex/devices/x/presence", "globex-own")

      t1 = "tenants/acme/devices/#{ctx.d1}/presence"
      t2 = "tenants/acme/devices/#{ctx.d2}/presence"
      assert_receive {:a2, ^t1, "online"}, 5_000
      assert_receive {:a2, ^t2, "on-behalf"}, 5_000
      assert_receive {:outsider, "tenants/globex/devices/x/presence", "globex-own"}, 5_000
      refute_received {:a2, _, "intruder"}
      refute_received {:outsider, _, _}
    end
  end

  describe ":public_subscribe topics" do
    test "everyone may subscribe, only the owning tenant publishes", ctx do
      owner = connect!(ctx, "acme", ctx.d1)
      outsider = connect!(ctx, "globex", "g-" <> ctx.d1)

      listen(outsider, "tenants/acme/announcements", :outsider)

      send_msg(outsider, "tenants/acme/announcements", "forged-" <> ctx.d1)
      send_msg(owner, "tenants/acme/announcements", "real-" <> ctx.d1)

      real = "real-" <> ctx.d1
      forged = "forged-" <> ctx.d1
      assert_receive {:outsider, "tenants/acme/announcements", ^real}, 5_000
      refute_received {:outsider, _, ^forged}
    end
  end

  describe ":public_publish topics" do
    test "everyone may publish, only the owning tenant subscribes", ctx do
      owner = connect!(ctx, "acme", ctx.d1)
      outsider = connect!(ctx, "globex", "g-" <> ctx.d1)

      listen(owner, "tenants/acme/feedback", :owner)
      listen(outsider, "tenants/acme/feedback", :outsider)
      listen(outsider, "tenants/globex/feedback", :outsider)

      payload = "note-" <> ctx.d1
      send_msg(outsider, "tenants/acme/feedback", payload)
      send_msg(owner, "tenants/globex/feedback", "sentinel-" <> ctx.d1)

      sentinel = "sentinel-" <> ctx.d1
      assert_receive {:owner, "tenants/acme/feedback", ^payload}, 5_000
      assert_receive {:outsider, "tenants/globex/feedback", ^sentinel}, 5_000
      refute_received {:outsider, "tenants/acme/feedback", _}
    end
  end

  describe "identity values that look like wildcards" do
    test "a username of + is not a tenant wildcard", ctx do
      evil = connect!(ctx, "+", ctx.d1)
      listen(ctx.backend, "tenants/#", :seen)

      listen(evil, "tenants/acme/devices/#{ctx.d1}/commands", :evil)
      listen(evil, "tenants/acme/devices/#{ctx.d1}/presence", :evil)
      send_msg(evil, "tenants/acme/devices/#{ctx.d1}/telemetry", "forged")

      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/commands", "secret")
      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/presence", "sentinel")

      presence = "tenants/acme/devices/#{ctx.d1}/presence"
      assert_receive {:seen, ^presence, "sentinel"}, 5_000
      refute_received {:seen, _, "forged"}
      refute_received {:evil, _, _}
    end

    test "a client id of + is not a device wildcard", ctx do
      evil = connect!(ctx, "acme", "+")
      listen(ctx.backend, "tenants/#", :seen)

      listen(evil, "tenants/acme/devices/#{ctx.d1}/commands", :evil)
      send_msg(evil, "tenants/acme/devices/#{ctx.d1}/telemetry", "forged")

      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/commands", "secret")
      send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/presence", "sentinel")

      presence = "tenants/acme/devices/#{ctx.d1}/presence"
      assert_receive {:seen, ^presence, "sentinel"}, 5_000
      refute_received {:seen, _, "forged"}
      refute_received {:evil, _, _}
    end
  end

  describe "actions served by AshMqtt.Runtime.Listener" do
    setup ctx do
      {:ok, listener} = Listener.start_link(resources: [Thing], client: ctx.backend)
      on_exit(fn -> BrokerEnv.stop(listener) end)
      :ok
    end

    test "a device invokes a create action; topic identity overrides the payload", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      assert {:ok, record} =
               Runtime.call(device, Thing, :register, vars, %{
                 "label" => "kitchen",
                 "tenant_id" => "globex"
               })

      d1 = ctx.d1

      assert %{"tenant_id" => "acme", "device_id" => ^d1, "label" => "kitchen", "id" => id} =
               record

      refute Map.has_key?(record, "secret")

      assert {:ok, stored} = Ash.get(Thing, id, authorize?: false)
      assert stored.tenant_id == "acme"
      assert stored.device_id == ctx.d1
    end

    test "a generic action round-trips CBOR and sees the verified actor", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}
      d1 = ctx.d1

      assert {:ok,
              %{
                "tenant_id" => "acme",
                "device_id" => ^d1,
                "value" => 42,
                "actor_tenant" => "acme",
                "actor_device" => ^d1
              }} = Runtime.call(device, Thing, :echo, vars, %{"value" => 42})
    end

    test "invalid input comes back as an error reply", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      assert {:error, {:action_failed, %{"class" => "invalid", "errors" => [_ | _]}}} =
               Runtime.call(device, Thing, :echo, vars, %{"value" => "not a number"})
    end

    test "update and read actions run under the tenant's policies", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      {:ok, %{"id" => id}} = Runtime.call(device, Thing, :register, vars, %{"label" => "old"})

      assert {:ok, %{"id" => ^id, "label" => "new"}} =
               Runtime.call(device, Thing, :rename, vars, %{"id" => id, "label" => "new"})

      assert {:ok, listed} = Runtime.call(device, Thing, :list_mine, %{tenant_id: "acme"})
      assert Enum.any?(listed, &(&1["id"] == id))
      assert Enum.all?(listed, &(&1["tenant_id"] == "acme"))

      # Another tenant reaches its own topics, where the policy hides acme's record.
      outsider = connect!(ctx, "globex", "g-" <> ctx.d1)
      outsider_vars = %{tenant_id: "globex", device_id: "g-" <> ctx.d1}

      assert {:ok, others} = Runtime.call(outsider, Thing, :list_mine, %{tenant_id: "globex"})
      refute Enum.any?(others, &(&1["id"] == id))

      assert {:error, {:action_failed, %{"class" => class}}} =
               Runtime.call(outsider, Thing, :rename, outsider_vars, %{"id" => id, "label" => "x"})

      assert class in ["invalid", "forbidden"]
      assert {:ok, %{label: "new"}} = Ash.get(Thing, id, authorize?: false)
    end

    test "a fire-and-forget destroy action is executed", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      {:ok, %{"id" => id}} = Runtime.call(device, Thing, :register, vars, %{})
      assert :ok = Runtime.call(device, Thing, :retire, vars, %{"id" => id})

      assert eventually(fn -> match?({:error, _}, Ash.get(Thing, id, authorize?: false)) end)
    end

    test "the broker keeps a device from invoking actions as another device or tenant", ctx do
      device = connect!(ctx, "acme", ctx.d1)

      for vars <- [
            %{tenant_id: "acme", device_id: ctx.d2},
            %{tenant_id: "globex", device_id: ctx.d1}
          ] do
        assert {:error, reason} =
                 Runtime.call(device, Thing, :register, vars, %{"label" => "forged"},
                   timeout: 1_500
                 )

        assert reason == :timeout or match?({:subscribe_refused, _}, reason) or
                 match?({:publish_refused, _}, reason)
      end

      assert {:ok, things} = Ash.read(Thing, authorize?: false)
      refute Enum.any?(things, &(&1.label == "forged"))
    end
  end

  describe "several listeners" do
    # One backend node: its own connection and listener. The `:actor`
    # hook reports which node ran the action.
    defp start_node!(ctx, name, opts) do
      test = self()
      client = connect!(ctx, "backend", "#{name}-#{ctx.d1}")

      {:ok, listener} =
        Listener.start_link(
          [
            resources: [Thing],
            client: client,
            actor: fn actor, _message ->
              send(test, {:ran_on, name})
              actor
            end
          ] ++ opts
        )

      on_exit(fn -> BrokerEnv.stop(listener) end)
      listener
    end

    defp register_many(ctx, count) do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      for n <- 1..count do
        label = "#{ctx.d1}-#{n}"

        assert {:ok, %{"label" => ^label}} =
                 Runtime.call(device, Thing, :register, vars, %{"label" => label})

        label
      end
    end

    defp runs(acc \\ %{}) do
      receive do
        {:ran_on, name} -> runs(Map.update(acc, name, 1, &(&1 + 1)))
      after
        500 -> acc
      end
    end

    defp records_per_label(labels) do
      {:ok, things} = Ash.read(Thing, authorize?: false)
      counts = Enum.frequencies_by(things, & &1.label)
      Map.new(labels, &{&1, Map.get(counts, &1, 0)})
    end

    test "listeners in one share group run each request once between them", ctx do
      group = "backend-" <> BrokerEnv.rand_hex(16)
      start_node!(ctx, :node_a, share_group: group)
      start_node!(ctx, :node_b, share_group: group)

      labels = register_many(ctx, 20)

      ran = runs()
      assert Map.get(ran, :node_a, 0) + Map.get(ran, :node_b, 0) == 20
      # the broker spreads the requests, it does not pick one favourite
      assert Map.get(ran, :node_a, 0) > 0
      assert Map.get(ran, :node_b, 0) > 0
      assert labels |> records_per_label() |> Map.values() |> Enum.uniq() == [1]
    end

    test "by default listeners do not share: each runs every request", ctx do
      start_node!(ctx, :node_a, [])
      start_node!(ctx, :node_b, [])

      labels = register_many(ctx, 5)

      assert runs() == %{node_a: 5, node_b: 5}
      assert labels |> records_per_label() |> Map.values() |> Enum.uniq() == [2]
    end

    test "listeners in different groups each get every request", ctx do
      start_node!(ctx, :node_a, share_group: "group-a")
      start_node!(ctx, :node_b, share_group: "group-b")

      register_many(ctx, 5)
      assert runs() == %{node_a: 5, node_b: 5}
    end

    # Mosquitto's acl_file does not check subscriptions, only
    # deliveries: a device can join any share group whose name it
    # knows, gets nothing, and the requests the broker assigns to it
    # are lost. A listener therefore shares nothing unless told to, and
    # then there is no group for a device to join.
    defp join_groups!(thief, ctx, groups) do
      test = self()

      for group <- groups,
          filter <- [
            "tenants/+/devices/+/actions/register",
            "tenants/acme/devices/#{ctx.d1}/actions/register",
            "#"
          ] do
        _ =
          Client.dispatch(thief, filter, fn msg -> send(test, {:stolen, msg.topic}) end,
            share: group
          )
      end
    end

    test "with the default options a device cannot take a listener's requests", ctx do
      start_node!(ctx, :node_a, [])
      thief = connect!(ctx, "acme", ctx.d2)
      join_groups!(thief, ctx, ["ash_mqtt", "backend", "listeners", "default"])

      labels = register_many(ctx, 12)

      assert runs() == %{node_a: 12}
      assert labels |> records_per_label() |> Map.values() |> Enum.uniq() == [1]
      refute_received {:stolen, _}
    end

    test "a share group devices cannot guess is not disturbed", ctx do
      group = "backend-" <> BrokerEnv.rand_hex(16)
      start_node!(ctx, :node_a, share_group: group)
      start_node!(ctx, :node_b, share_group: group)
      thief = connect!(ctx, "acme", ctx.d2)
      join_groups!(thief, ctx, ["ash_mqtt", "backend"])

      labels = register_many(ctx, 10)
      assert labels |> records_per_label() |> Map.values() |> Enum.uniq() == [1]
      refute_received {:stolen, _}
    end

    # The reason for the default. EMQX authorizes a shared subscription
    # like a plain one, when the client subscribes, so even a known
    # group is safe there. On Mosquitto the device gets nothing either,
    # but requests can be lost, which is why a group name has to be a
    # secret on that broker.
    test "a device that joins a group it knows is delivered nothing", ctx do
      start_node!(ctx, :node_a, share_group: "known-group")
      device = connect!(ctx, "acme", ctx.d1)
      thief = connect!(ctx, "acme", ctx.d2)
      join_groups!(thief, ctx, ["known-group"])

      vars = %{tenant_id: "acme", device_id: ctx.d1}

      results =
        for n <- 1..6 do
          Runtime.call(device, Thing, :register, vars, %{"label" => "s#{n}"}, timeout: 1_000)
        end

      served = Enum.count(results, &match?({:ok, _}, &1))
      assert Map.get(runs(), :node_a, 0) == served
      refute_received {:stolen, _}

      if ctx.endpoint.broker == :emqx, do: assert(served == 6)
    end

    test "a listener serves again after its connection was dropped", ctx do
      Process.flag(:trap_exit, true)
      clientid = "node-" <> ctx.d1

      {:ok, listener} =
        Listener.start_link(
          resources: [Thing],
          transport: EMQTTTransport,
          transport_opts: BrokerEnv.connect_opts(ctx.endpoint, "backend", clientid),
          reconnect: [initial: 100, max: 1_000]
        )

      on_exit(fn -> BrokerEnv.stop(listener) end)
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}

      assert {:ok, _} = Runtime.call(device, Thing, :register, vars, %{"label" => "before"})

      BrokerEnv.take_over!(ctx.endpoint, "backend", clientid)
      assert eventually(fn -> not Client.connected?(Listener.client(listener)) end)
      assert eventually(fn -> Client.connected?(Listener.client(listener)) end)

      assert {:ok, %{"label" => "after"}} =
               Runtime.call(device, Thing, :register, vars, %{"label" => "after"})
    end
  end

  describe "commands handled by a device" do
    # A simulated device: subscribes to one of its command topics and
    # answers the way a device-side dispatcher does, on the request's
    # response topic with its correlation data.
    defp handle_command(device, topic, tag, reply) do
      test = self()

      Client.dispatch(device, topic, fn %Message{} = msg ->
        send(test, {tag, msg})
        reply.(msg)
      end)
    end

    test "the backend sends a command, the device answers", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      vars = %{tenant_id: "acme", device_id: ctx.d1}
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/read_config"

      :ok =
        handle_command(device, topic, :device, fn msg ->
          %{"section" => section} = Jason.decode!(msg.payload)

          {:reply, Jason.encode!(%{"section" => section, "dhcp" => true}),
           content_type: "application/json"}
        end)

      assert {:ok, %{"section" => "net", "dhcp" => true}} =
               Runtime.send_command(ctx.backend, Thing, :read_config, vars, %{"section" => "net"})

      assert_receive {:device, %Message{topic: ^topic} = request}
      assert request.content_type == "application/json"
      assert String.starts_with?(request.response_topic, topic <> "/reply/")
      assert is_binary(request.correlation_data)
    end

    test "a command without reply is delivered with an empty payload", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/reboot"
      :ok = handle_command(device, topic, :device, fn _msg -> :ok end)

      assert :ok =
               Runtime.send_command(ctx.backend, Thing, :reboot, %{
                 tenant_id: "acme",
                 device_id: ctx.d1
               })

      assert_receive {:device, %Message{topic: ^topic, payload: "", response_topic: nil}}, 5_000
    end

    test "payload and reply formats and qos 2 survive the round trip", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/blob"

      :ok =
        Client.dispatch(
          device,
          topic,
          fn msg ->
            {:ok, body} = AshMqtt.Payload.encode(:cbor, %{"size" => byte_size(msg.payload)})
            {:reply, body, qos: 2}
          end,
          qos: 2
        )

      assert {:ok, %{"size" => 4}} =
               Runtime.send_command(
                 ctx.backend,
                 Thing,
                 :blob,
                 %{tenant_id: "acme", device_id: ctx.d1},
                 <<0, 255, 1, 2>>
               )
    end

    test "a device that is not there is a timeout", ctx do
      assert {:error, :timeout} =
               Runtime.send_command(
                 ctx.backend,
                 Thing,
                 :read_config,
                 %{tenant_id: "acme", device_id: ctx.d1},
                 nil,
                 timeout: 500
               )
    end

    test "only the addressed device receives a command", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      sibling = connect!(ctx, "acme", ctx.d2)
      outsider = connect!(ctx, "globex", ctx.d1 <> "-g")
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/read_config"

      for eavesdropper <- [sibling, outsider] do
        listen(eavesdropper, topic, :leak)
        listen(eavesdropper, "tenants/acme/devices/+/cmd/read_config", :leak)
        listen(eavesdropper, "tenants/acme/devices/#{ctx.d1}/cmd/#", :leak)
        listen(eavesdropper, "tenants/#", :leak)
      end

      :ok = handle_command(device, topic, :device, fn _msg -> {:reply, ~s({"ok":true})} end)

      assert {:ok, %{"ok" => true}} =
               Runtime.send_command(ctx.backend, Thing, :read_config, %{
                 tenant_id: "acme",
                 device_id: ctx.d1
               })

      assert_receive {:device, %Message{topic: ^topic}}
      refute_received {:leak, _, _}
    end

    test "another device cannot answer for it, and nobody but the backend reads replies", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      sibling = connect!(ctx, "acme", ctx.d2)
      outsider = connect!(ctx, "globex", ctx.d1 <> "-g")
      replies = "tenants/acme/devices/#{ctx.d1}/cmd/read_config/reply"

      listen(ctx.backend, replies <> "/+", :backend)

      # devices may publish replies, not read them, not even their own
      for client <- [device, sibling, outsider] do
        listen(client, replies <> "/+", :leak)
        listen(client, replies <> "/abc", :leak)
      end

      send_msg(sibling, replies <> "/abc", "spoofed-by-sibling")
      send_msg(outsider, replies <> "/abc", "spoofed-by-outsider")
      send_msg(device, replies <> "/abc", "genuine")

      topic = replies <> "/abc"
      assert_receive {:backend, ^topic, "genuine"}, 5_000
      refute_received {:backend, _, _}
      refute_received {:leak, _, _}
    end

    test "a spoofed reply does not complete a pending command", ctx do
      sibling = connect!(ctx, "acme", ctx.d2)
      vars = %{tenant_id: "acme", device_id: ctx.d1}
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/read_config"

      # The sibling cannot see the request, so give it the response
      # topic and correlation data through a backend observer: even
      # knowing both, its reply does not get through.
      observer = connect!(ctx, "backend", "observer-" <> ctx.d1)
      test = self()

      :ok =
        Client.dispatch(observer, topic, fn %Message{} = msg ->
          result =
            Client.publish(sibling, msg.response_topic, ~s({"spoofed":true}),
              qos: 1,
              correlation_data: msg.correlation_data
            )

          send(test, {:spoof_attempted, result})
        end)

      assert {:error, :timeout} =
               Runtime.send_command(ctx.backend, Thing, :read_config, vars, nil, timeout: 2_000)

      assert_received {:spoof_attempted, _}
    end

    test "a device cannot issue commands, to itself or to others", ctx do
      device = connect!(ctx, "acme", ctx.d1)
      sibling = connect!(ctx, "acme", ctx.d2)

      own = "tenants/acme/devices/#{ctx.d1}/cmd/reboot"
      other = "tenants/acme/devices/#{ctx.d2}/cmd/reboot"
      listen(device, own, :device)
      listen(sibling, other, :sibling)

      send_msg(device, own, "self-issued")
      send_msg(device, other, "issued-to-sibling")
      send_msg(ctx.backend, other, "from-backend")
      send_msg(ctx.backend, own, "from-backend")

      assert_receive {:device, ^own, "from-backend"}, 5_000
      assert_receive {:sibling, ^other, "from-backend"}, 5_000
      refute_received {:device, _, _}
      refute_received {:sibling, _, _}
    end

    test "acl: :tenant_isolated opens a command to the whole tenant, not beyond", ctx do
      sibling = connect!(ctx, "acme", ctx.d2)
      outsider = connect!(ctx, "globex", ctx.d1 <> "-g")
      topic = "tenants/acme/devices/#{ctx.d1}/cmd/locate"

      listen(outsider, topic, :leak)

      :ok =
        handle_command(sibling, topic, :sibling, fn _msg -> {:reply, ~s({"by":"sibling"})} end)

      assert {:ok, %{"by" => "sibling"}} =
               Runtime.send_command(ctx.backend, Thing, :locate, %{
                 tenant_id: "acme",
                 device_id: ctx.d1
               })

      refute_received {:leak, _, _}
    end
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(100) && eventually(fun, attempts - 1)
    end
  end
end
