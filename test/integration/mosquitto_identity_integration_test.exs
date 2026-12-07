if AshMqtt.Test.BrokerEnv.broker_name() == :mosquitto do
  defmodule AshMqtt.MosquittoIdentityIntegrationTest do
    @moduledoc """
    Proves on a real Mosquitto what the `identity: :certificate` rules
    enforce, and pins what they do not.

    The `mosquitto-mtls` broker has a listener with
    `require_certificate true` and `use_identity_as_username true`, and
    the ACL file `mix ash_mqtt.gen.mosquitto_acl --identity certificate
    --omit-unenforceable` renders. Devices have certificates with the
    subject `/O=<tenant_id>/CN=<device_id>`; the backend connects to
    the other listener with a password.
    """

    use ExUnit.Case, async: false

    @moduletag :integration
    @moduletag timeout: 60_000

    alias AshMqtt.Runtime.Client
    alias AshMqtt.Runtime.Message
    alias AshMqtt.Runtime.Transport.EMQTT, as: EMQTTTransport
    alias AshMqtt.Test.{BrokerEnv, Pki}

    setup_all do
      endpoint = BrokerEnv.mtls_endpoint()
      BrokerEnv.await_broker!(endpoint)
      BrokerEnv.provision!(endpoint)

      certs = Path.join(System.tmp_dir!(), "ash_mqtt_certs_" <> BrokerEnv.rand_hex())
      on_exit(fn -> File.rm_rf!(certs) end)

      {:ok, endpoint: endpoint, certs: certs}
    end

    setup ctx do
      Process.flag(:trap_exit, true)
      run = BrokerEnv.rand_hex(4)
      d1 = "d1-" <> run
      d2 = "d2-" <> run

      {:ok, backend} =
        Client.start_link(
          transport: EMQTTTransport,
          transport_opts:
            BrokerEnv.connect_opts(ctx.endpoint, BrokerEnv.backend(), "backend-" <> run)
        )

      on_exit(fn -> BrokerEnv.stop(backend) end)
      {:ok, backend: backend, d1: d1, d2: d2, cert1: Pki.issue_device!(ctx.certs, "acme", d1)}
    end

    defp connect(ctx, cert, claims) do
      result =
        Client.start_link(
          transport: EMQTTTransport,
          transport_opts: BrokerEnv.tls_connect_opts(ctx.endpoint, cert, claims)
        )

      with {:ok, client} <- result do
        on_exit(fn -> BrokerEnv.stop(client) end)
        result
      end
    end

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

    describe "a device with its own certificate" do
      test "uses its own topics, whatever username it sends", ctx do
        listen(ctx.backend, "tenants/#", :seen)
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        listen(device, "tenants/acme/devices/#{ctx.d1}/commands", :got)

        send_msg(device, "tenants/acme/devices/#{ctx.d2}/telemetry", "other-device")
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/undeclared", "undeclared")
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")

        own = "tenants/acme/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^own, "own"}, 5_000
        refute_received {:seen, _, _}

        send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d2}/commands", "other-device")
        send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/commands", "own")

        own = "tenants/acme/devices/#{ctx.d1}/commands"
        assert_receive {:got, ^own, "own"}, 5_000
        refute_received {:got, _, _}
      end
    end

    describe "a device claiming another device's identity" do
      test "gets nothing of that device: client id and username do not count", ctx do
        listen(ctx.backend, "tenants/#", :seen)

        # Mosquitto lets it connect (it cannot tie the client id to the
        # certificate) and replaces the username with the certificate's
        # common name.
        assert {:ok, device} =
                 connect(ctx, ctx.cert1, username: ctx.d2, password: "x", clientid: ctx.d2)

        listen(device, "tenants/acme/devices/#{ctx.d2}/commands", :got)
        listen(device, "tenants/acme/devices/+/commands", :got)
        listen(device, "tenants/acme/devices/#{ctx.d1}/commands", :got)

        send_msg(device, "tenants/acme/devices/#{ctx.d2}/telemetry", "claimed-device")
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")

        own = "tenants/acme/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^own, "own"}, 5_000
        refute_received {:seen, _, _}

        send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d2}/commands", "claimed-device")
        send_msg(ctx.backend, "tenants/acme/devices/#{ctx.d1}/commands", "own")

        own = "tenants/acme/devices/#{ctx.d1}/commands"
        assert_receive {:got, ^own, "own"}, 5_000
        refute_received {:got, _, _}
      end

      test "the backend's username does not make it the backend", ctx do
        listen(ctx.backend, "tenants/#", :seen)

        claims = [
          username: BrokerEnv.backend(),
          password: BrokerEnv.password(BrokerEnv.backend()),
          clientid: ctx.d1
        ]

        assert {:ok, device} = connect(ctx, ctx.cert1, claims)

        send_msg(device, "tenants/acme/devices/#{ctx.d2}/telemetry", "as-backend")
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")

        own = "tenants/acme/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^own, "own"}, 5_000
        refute_received {:seen, _, _}
      end
    end

    describe "the listener for devices" do
      test "refuses a client without a certificate", ctx do
        assert {:error, _} = connect(ctx, nil, username: ctx.d1, clientid: ctx.d1)
      end

      test "refuses a certificate the device CA did not issue", ctx do
        rogue = Pki.self_signed_device!(ctx.certs, "acme", ctx.d1)
        assert {:error, _} = connect(ctx, rogue, username: "acme", clientid: ctx.d1)
      end
    end

    describe "the backend's listener" do
      test "refuses a device id as username: there is no password for it", ctx do
        opts = [
          host: String.to_charlist(ctx.endpoint.host),
          port: ctx.endpoint.port,
          username: ctx.d1,
          password: "guess",
          clientid: ctx.d1
        ]

        assert {:error, _} = Client.start_link(transport: EMQTTTransport, transport_opts: opts)
      end
    end

    describe "what these rules do not enforce (documented)" do
      test "the tenant: a device can use its own device id under another tenant's name", ctx do
        listen(ctx.backend, "tenants/#", :seen)
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)

        send_msg(device, "tenants/globex/devices/#{ctx.d1}/telemetry", "other-tenant-name")

        topic = "tenants/globex/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^topic, "other-tenant-name"}, 5_000
      end

      test "tenant-wide topics: they are left out, so devices are denied them", ctx do
        listen(ctx.backend, "tenants/#", :seen)
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)

        # :tenant_isolated in the fixture; granted with password identity.
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/presence", "presence")
        send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")

        own = "tenants/acme/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^own, "own"}, 5_000
        refute_received {:seen, _, _}
      end
    end
  end
end
