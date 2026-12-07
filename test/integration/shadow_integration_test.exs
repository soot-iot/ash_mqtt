defmodule AshMqtt.ShadowIntegrationTest do
  @moduledoc """
  `AshMqtt.Runtime.ShadowListener` against a real broker and a
  simulated device, with the broker enforcing the rules generated from
  `AshMqtt.Test.Fixtures.ThingShadow` (the default `acl`, `:device_owned`).

  The simulated device does what `SootDeviceProtocol.Shadow.Sync` does:
  it subscribes to `<base>/desired` and `<base>/delta`, runs a handler
  for every key of an incoming document, merges what the handler
  accepts into its reported state, and publishes the whole reported
  state on `<base>/reported` when that changed.
  """

  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 60_000

  alias AshMqtt.Runtime.{Client, Message, ShadowListener}
  alias AshMqtt.Runtime.Transport.EMQTT, as: EMQTTTransport
  alias AshMqtt.Test.BrokerEnv
  alias AshMqtt.Test.Fixtures.ThingShadow
  alias AshMqtt.Test.ShadowStore

  setup_all do
    endpoint = BrokerEnv.endpoint()
    BrokerEnv.await_broker!(endpoint)
    BrokerEnv.provision!(endpoint)
    ShadowStore.init()
    {:ok, endpoint: endpoint}
  end

  setup ctx do
    run = BrokerEnv.rand_hex(4)
    d1 = "d1-" <> run
    backend = connect!(ctx, "backend", "backend-" <> run)
    base = "tenants/acme/devices/#{d1}/shadow"

    # The desired state is retained; take it off the broker again so it
    # does not show up in other tests' wildcard subscriptions.
    on_exit(fn -> BrokerEnv.clear_retained!(ctx.endpoint, [base <> "/desired"]) end)

    {:ok,
     backend: backend,
     d1: d1,
     d2: "d2-" <> run,
     vars: %{tenant_id: "acme", device_id: d1},
     base: base}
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

  defmodule TracingStore do
    @moduledoc false
    # ShadowStore, telling the test which listener wrote what.
    @behaviour AshMqtt.Shadow.Store

    @impl true
    defdelegate fetch(resource, vars), to: ShadowStore

    @impl true
    def put_reported(resource, vars, reported) do
      send(:persistent_term.get(__MODULE__), {:put_reported, self(), reported})
      ShadowStore.put_reported(resource, vars, reported)
    end
  end

  defp start_listener!(ctx, opts \\ []) do
    client = connect!(ctx, "backend", "shadow-" <> BrokerEnv.rand_hex(4))

    {:ok, listener} =
      ShadowListener.start_link(
        Keyword.merge([resources: [ThingShadow], store: ShadowStore, client: client], opts)
      )

    on_exit(fn -> BrokerEnv.stop(listener) end)
    listener
  end

  # ─── simulated device ─────────────────────────────────────────────────

  # Connects as the device, subscribes like Shadow.Sync and reconciles.
  # `reject` lists keys whose handler returns an error. Every incoming
  # document is also reported to the test as {:device, source, map}.
  defp start_device!(ctx, opts \\ []) do
    test = self()
    client = connect!(ctx, "acme", ctx.d1)
    reject = Keyword.get(opts, :reject, [])
    {:ok, state} = Agent.start_link(fn -> Keyword.get(opts, :reported, %{}) end)

    for source <- [:desired, :delta] do
      :ok =
        Client.dispatch(client, "#{ctx.base}/#{source}", fn %Message{} = msg ->
          incoming = Jason.decode!(msg.payload)
          send(test, {:device, source, incoming})
          reconcile(client, ctx, state, Map.drop(incoming, reject))
        end)
    end

    if Agent.get(state, & &1) != %{}, do: device_report(client, ctx, state)
    %{client: client, state: state}
  end

  defp reconcile(client, ctx, state, accepted) do
    changed? =
      Agent.get_and_update(state, fn reported ->
        merged = Map.merge(reported, accepted)
        {merged != reported, merged}
      end)

    # The handler runs in the client process; publish from outside it.
    if changed?, do: spawn(fn -> device_report(client, ctx, state) end)
    :ok
  end

  # Like the device's `report/3`: set a key and publish.
  defp device_set(device, ctx, key, value) do
    Agent.update(device.state, &Map.put(&1, key, value))
    device_report(device.client, ctx, device.state)
  end

  defp device_report(client, ctx, state) do
    body = Jason.encode!(Agent.get(state, & &1))
    :ok = Client.publish(client, ctx.base <> "/reported", body, qos: 1)
  end

  defp stored(ctx) do
    {:ok, state} = ShadowStore.fetch(ThingShadow, ctx.vars)
    state
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(100) && eventually(fun, attempts - 1)
    end
  end

  # ─── the protocol ─────────────────────────────────────────────────────

  describe "desired to reported" do
    test "a desired state reaches the device and comes back as reported", ctx do
      start_listener!(ctx)
      device = start_device!(ctx)

      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", sample_rate: 30})

      assert :ok =
               ShadowListener.publish_desired(ctx.backend, ThingShadow, ctx.vars, %{
                 led: "on",
                 sample_rate: 30
               })

      assert_receive {:device, :desired, %{"led" => "on", "sample_rate" => 30}}, 5_000
      assert eventually(fn -> stored(ctx).reported == %{"led" => "on", "sample_rate" => 30} end)

      # reported matches desired: no delta
      refute_receive {:device, :delta, _}, 500
      assert Agent.get(device.state, & &1) == %{"led" => "on", "sample_rate" => 30}
    end

    test "a device that connects later gets the retained desired state", ctx do
      start_listener!(ctx)
      :ok = ShadowListener.publish_desired(ctx.backend, ThingShadow, ctx.vars, %{label: "attic"})
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{label: "attic"})

      start_device!(ctx)

      assert_receive {:device, :desired, %{"label" => "attic"}}, 5_000
      assert eventually(fn -> stored(ctx).reported == %{"label" => "attic"} end)
    end
  end

  describe "delta" do
    test "a report that differs from desired is answered with exactly the difference", ctx do
      start_listener!(ctx)
      # desired state the device has not been sent
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", sample_rate: 30, label: "x"})

      device =
        start_device!(ctx, reported: %{"led" => "off", "sample_rate" => 30, "uptime_s" => 1})

      assert_receive {:device, :delta, delta}, 5_000
      assert delta == %{"led" => "on", "label" => "x"}

      # the device applied it and reported again; now they agree
      converged = %{"led" => "on", "sample_rate" => 30, "label" => "x", "uptime_s" => 1}
      assert eventually(fn -> stored(ctx).reported == converged end)
      assert Agent.get(device.state, & &1) == converged
      refute_receive {:device, :delta, _}, 500
    end

    test "a value the device turns down comes again with its next report, and only then", ctx do
      start_listener!(ctx)
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", sample_rate: 5})

      device = start_device!(ctx, reject: ["sample_rate"], reported: %{"uptime_s" => 1})

      # first report: both keys differ; the device takes led and reports
      # again, which brings the delta down to the rejected key
      assert_receive {:device, :delta, %{"led" => "on", "sample_rate" => 5}}, 5_000
      assert_receive {:device, :delta, %{"sample_rate" => 5} = second}, 5_000
      assert map_size(second) == 1

      # the device did not change, so it does not report, so nothing loops
      refute_receive {:device, :delta, _}, 1_000
      assert stored(ctx).reported == %{"led" => "on", "uptime_s" => 1}

      device_set(device, ctx, "uptime_s", 2)
      assert_receive {:device, :delta, %{"sample_rate" => 5}}, 5_000
      refute_receive {:device, :delta, _}, 1_000
    end

    test "keys the device may not report are not stored", ctx do
      start_listener!(ctx)
      device = start_device!(ctx)

      device_set(device, ctx, "debug", "x")
      device_set(device, ctx, "uptime_s", 7)

      assert eventually(fn -> stored(ctx).reported == %{"uptime_s" => 7} end)
    end
  end

  describe "get" do
    test "the device asks for the desired state and is sent it", ctx do
      start_listener!(ctx)
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on", internal: "not declared"})
      device = start_device!(ctx)

      :ok = Client.publish(device.client, ctx.base <> "/get", "", qos: 1)

      assert_receive {:device, :desired, %{"led" => "on"} = desired}, 5_000
      refute Map.has_key?(desired, "internal")
    end
  end

  describe "several shadow listeners" do
    # By default every listener gets every report, in the order the
    # device sent them, so the store ends on the device's last report.
    test "by default each of them handles every report, in the device's order", ctx do
      :persistent_term.put(TracingStore, self())
      on_exit(fn -> :persistent_term.erase(TracingStore) end)

      listeners = for _ <- 1..3, do: start_listener!(ctx, store: TracingStore)
      device = connect!(ctx, "acme", ctx.d1)
      last = 60

      for n <- 1..last do
        :ok = Client.publish(device, ctx.base <> "/reported", ~s({"uptime_s":#{n}}), qos: 1)
      end

      writes =
        for _ <- 1..(last * 3) do
          assert_receive {:put_reported, listener, %{"uptime_s" => n}}, 5_000
          {listener, n}
        end

      for listener <- listeners do
        assert for({^listener, n} <- writes, do: n) == Enum.to_list(1..last)
      end

      refute_receive {:put_reported, _, _}, 500
      assert stored(ctx).reported == %{"uptime_s" => last}
    end

    test "by default each of them answers", ctx do
      start_listener!(ctx)
      start_listener!(ctx)
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on"})

      start_device!(ctx, reject: ["led"], reported: %{"uptime_s" => 1})

      assert_receive {:device, :delta, %{"led" => "on"}}, 5_000
      assert_receive {:device, :delta, %{"led" => "on"}}, 5_000
    end

    test "in one share group a report is handled once", ctx do
      group = "shadow-" <> BrokerEnv.rand_hex(16)
      start_listener!(ctx, share_group: group)
      start_listener!(ctx, share_group: group)
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on"})

      start_device!(ctx, reject: ["led"], reported: %{"uptime_s" => 1})

      assert_receive {:device, :delta, %{"led" => "on"}}, 5_000
      refute_receive {:device, :delta, _}, 1_000
    end
  end

  # ─── enforcement ──────────────────────────────────────────────────────

  describe "the generated rules" do
    test "another device can neither read this shadow nor write to it", ctx do
      start_listener!(ctx)
      test = self()
      ShadowStore.put_desired(ThingShadow, ctx.vars, %{led: "on"})

      for {username, clientid} <- [{"acme", ctx.d2}, {"globex", ctx.d1 <> "-g"}] do
        other = connect!(ctx, username, clientid)

        for filter <- [
              ctx.base <> "/desired",
              ctx.base <> "/delta",
              ctx.base <> "/#",
              "tenants/#"
            ] do
          _ = Client.dispatch(other, filter, fn msg -> send(test, {:leak, msg.topic}) end)
        end

        _ = Client.publish(other, ctx.base <> "/reported", ~s({"led":"forged"}), qos: 1)
        _ = Client.publish(other, ctx.base <> "/get", "", qos: 1)

        _ =
          Client.publish(other, ctx.base <> "/desired", ~s({"led":"forged"}),
            qos: 1,
            retain: true
          )
      end

      # the real device: sees the backend's desired state, not a forged one
      :ok = ShadowListener.publish_desired(ctx.backend, ThingShadow, ctx.vars, %{led: "on"})
      start_device!(ctx)
      assert_receive {:device, :desired, %{"led" => "on"}}, 5_000
      refute_received {:device, :desired, %{"led" => "forged"}}

      assert eventually(fn -> stored(ctx).reported == %{"led" => "on"} end)
      refute_received {:leak, _}
    end

    test "a device cannot write its own desired state or delta", ctx do
      start_listener!(ctx)
      device = start_device!(ctx)

      _ = Client.publish(device.client, ctx.base <> "/desired", ~s({"led":"self"}), qos: 1)
      _ = Client.publish(device.client, ctx.base <> "/delta", ~s({"led":"self"}), qos: 1)
      :ok = ShadowListener.publish_desired(ctx.backend, ThingShadow, ctx.vars, %{led: "real"})

      assert_receive {:device, :desired, %{"led" => "real"}}, 5_000
      refute_received {:device, _, %{"led" => "self"}}
    end
  end
end
