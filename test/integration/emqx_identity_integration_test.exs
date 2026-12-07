if AshMqtt.Test.BrokerEnv.broker_name() == :emqx do
  defmodule AshMqtt.EmqxIdentityIntegrationTest do
    @moduledoc """
    Proves on a real EMQX that a device cannot claim an identity its
    TLS client certificate does not carry.

    The broker's `ssl:default` listener requires a client certificate
    from the test CA (`AshMqtt.Test.Pki`, the settings
    `AshMqtt.BrokerConfig.EMQX.Auth` renders). The suite installs the
    HTTP authenticator with `mix ash_mqtt.push.emqx_auth`, pointing at
    `AshMqtt.Test.AuthStub`, which plays the backend's endpoint. The
    stub serves HTTPS with a certificate from the test CA, and the
    broker verifies it against that CA (`--auth-cacertfile`): the
    request with the shared secret never travels in the clear.
    Devices have certificates with the subject
    `/O=<tenant_id>/CN=<device_id>` and connect with username = tenant
    and client id = device id.
    """

    use ExUnit.Case, async: false

    @moduletag :integration
    @moduletag timeout: 60_000

    alias AshMqtt.BrokerConfig.EMQX.Auth
    alias AshMqtt.Runtime.Client
    alias AshMqtt.Runtime.Message
    alias AshMqtt.Runtime.Transport.EMQTT, as: EMQTTTransport
    alias AshMqtt.Test.{AuthStub, BrokerEnv, Pki}

    @secret "stub-secret-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    setup_all do
      endpoint = BrokerEnv.mtls_endpoint()
      BrokerEnv.await_broker!(endpoint)
      BrokerEnv.provision!(endpoint)

      certs = Path.join(System.tmp_dir!(), "ash_mqtt_certs_" <> BrokerEnv.rand_hex())

      # The endpoint's certificate names the host the broker calls.
      tls = Pki.issue_server!(certs, [BrokerEnv.auth_stub_host(), "localhost", "127.0.0.1"])
      {:ok, stub} = GenServer.start(AuthStub, secret: @secret, tls: tls)
      BrokerEnv.push_emqx_authenticator!(endpoint, AuthStub.port(stub), @secret)

      on_exit(fn ->
        # The other suites use the same broker with passwords only.
        BrokerEnv.remove_emqx_authenticator!(endpoint)
        BrokerEnv.provision!(endpoint)
        GenServer.stop(stub)
        File.rm_rf!(certs)
      end)

      {:ok, endpoint: endpoint, stub: stub, certs: certs}
    end

    setup ctx do
      Process.flag(:trap_exit, true)
      run = BrokerEnv.rand_hex(4)
      d1 = "d1-" <> run
      d2 = "d2-" <> run

      # Both devices exist in the backend, both belong to acme.
      AuthStub.register(ctx.stub, "acme", d1)
      AuthStub.register(ctx.stub, "acme", d2)
      AuthStub.set_mode(ctx.stub, :contract)

      backend = backend!(ctx, "backend-" <> run)
      {:ok, backend: backend, d1: d1, d2: d2, cert1: Pki.issue_device!(ctx.certs, "acme", d1)}
    end

    defp backend!(ctx, clientid) do
      {:ok, client} =
        Client.start_link(
          transport: EMQTTTransport,
          transport_opts: BrokerEnv.connect_opts(ctx.endpoint, BrokerEnv.backend(), clientid)
        )

      on_exit(fn -> BrokerEnv.stop(client) end)
      client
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

    defp request_for(ctx, clientid) do
      ctx.stub |> AuthStub.requests() |> Enum.filter(&(&1.body["clientid"] == clientid))
    end

    describe "a device with its own identity" do
      test "is accepted and confined to its own topics", ctx do
        listen(ctx.backend, "tenants/#", :seen)
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)

        listen(device, "tenants/acme/devices/#{ctx.d2}/commands", :got)
        listen(device, "tenants/acme/devices/#{ctx.d1}/commands", :got)

        send_msg(device, "tenants/acme/devices/#{ctx.d2}/telemetry", "other-device")
        send_msg(device, "tenants/globex/devices/#{ctx.d1}/telemetry", "other-tenant")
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

      test "the broker sends the documented request to the endpoint", ctx do
        assert {:ok, _device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)

        assert [request] = request_for(ctx, ctx.d1)
        assert request.path == "/mqtt/auth"
        assert request.headers["authorization"] == "Bearer " <> @secret
        assert request.headers["content-type"] == "application/json"
        assert request.answer == {200, %{result: "allow", is_superuser: false}}

        assert Map.keys(request.body) |> Enum.sort() ==
                 Auth.request_body() |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

        assert %{
                 "clientid" => d1,
                 "username" => "acme",
                 "cert_common_name" => d1,
                 "cert_subject" => subject,
                 "peerhost" => peerhost
               } = request.body

        assert d1 == ctx.d1
        assert subject == "CN=#{ctx.d1},O=acme"
        assert {:ok, _} = :inet.parse_address(String.to_charlist(peerhost))
      end
    end

    describe "a device claiming an identity that is not its certificate's" do
      test "another device's client id is refused at connect", ctx do
        assert {:error, reason} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d2)
        assert not_authorized?(reason)

        assert [%{answer: {200, %{result: "deny"}}, body: %{"cert_common_name" => cn}}] =
                 request_for(ctx, ctx.d2)

        assert cn == ctx.d1
      end

      test "another tenant as username is refused at connect", ctx do
        assert {:error, reason} = connect(ctx, ctx.cert1, username: "globex", clientid: ctx.d1)
        assert not_authorized?(reason)
        assert [%{answer: {200, %{result: "deny"}}}] = request_for(ctx, ctx.d1)
      end

      test "the backend user's name and password are refused with a device certificate", ctx do
        claims = [
          username: BrokerEnv.backend(),
          password: BrokerEnv.password(BrokerEnv.backend()),
          clientid: ctx.d1
        ]

        assert {:error, reason} = connect(ctx, ctx.cert1, claims)
        assert not_authorized?(reason)
      end

      test "a device the backend does not know is refused", ctx do
        stranger = "stranger-" <> BrokerEnv.rand_hex(4)
        cert = Pki.issue_device!(ctx.certs, "acme", stranger)
        assert {:error, reason} = connect(ctx, cert, username: "acme", clientid: stranger)
        assert not_authorized?(reason)
      end
    end

    describe "the listener for devices" do
      test "refuses a client without a certificate", ctx do
        assert {:error, reason} = connect(ctx, nil, username: "acme", clientid: ctx.d1)
        refute not_authorized?(reason)
        # The TLS handshake fails; the endpoint is never asked.
        assert request_for(ctx, ctx.d1) == []
      end

      test "refuses a certificate the device CA did not issue", ctx do
        rogue = Pki.self_signed_device!(ctx.certs, "acme", ctx.d1)
        assert {:error, reason} = connect(ctx, rogue, username: "acme", clientid: ctx.d1)
        refute not_authorized?(reason)
        assert request_for(ctx, ctx.d1) == []
      end
    end

    describe "backend users" do
      test "authenticate through the built-in database after the endpoint ignores them", ctx do
        clientid = "backend-check-" <> BrokerEnv.rand_hex(4)
        _backend = backend!(ctx, clientid)

        assert [request] = request_for(ctx, clientid)
        assert request.answer == {200, %{result: "ignore"}}

        assert %{"cert_common_name" => "", "cert_subject" => "", "username" => "backend"} =
                 request.body

        assert BrokerEnv.emqx_authenticators(ctx.endpoint) ==
                 [Auth.authenticator_id(), "password_based:built_in_database"]
      end

      test "a wrong password is still refused", ctx do
        opts =
          ctx.endpoint
          |> BrokerEnv.connect_opts(BrokerEnv.backend(), "backend-bad-" <> BrokerEnv.rand_hex(4))
          |> Keyword.put(:password, "not-the-password")

        assert {:error, reason} =
                 Client.start_link(transport: EMQTTTransport, transport_opts: opts)

        assert not_authorized?(reason)
      end
    end

    describe "when the endpoint fails" do
      test "devices are refused, they do not fall through to anything that lets them in", ctx do
        AuthStub.set_mode(ctx.stub, {:status, 500})
        assert {:error, reason} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert not_authorized?(reason)
      end

      test "a request without the shared secret is not answered with a decision", ctx do
        # What the broker would get with a wrong secret: a 401, which it
        # treats like any failure.
        {:ok, _} = Application.ensure_all_started(:inets)
        url = ~c"https://127.0.0.1:#{AuthStub.port(ctx.stub)}/mqtt/auth"
        body = Jason.encode!(%{clientid: ctx.d1, username: "acme", cert_common_name: ctx.d1})

        ssl = [
          verify: :verify_peer,
          cacertfile: String.to_charlist(Pki.cacertfile())
        ]

        assert {:ok, {{_, 401, _}, _, _}} =
                 :httpc.request(:post, {url, [], ~c"application/json", body}, [ssl: ssl], [])
      end
    end

    describe "the https connection from the broker to the endpoint" do
      # Each test points the broker at another endpoint that lets every
      # client in, so a refused device proves the broker did not accept
      # the endpoint.
      defp other_endpoint!(ctx, tls, push_args) do
        {:ok, other} = GenServer.start(AuthStub, secret: @secret, tls: tls)
        AuthStub.set_mode(other, :allow_all)
        BrokerEnv.push_emqx_authenticator!(ctx.endpoint, AuthStub.port(other), @secret, push_args)

        on_exit(fn ->
          BrokerEnv.push_emqx_authenticator!(ctx.endpoint, AuthStub.port(ctx.stub), @secret)
          GenServer.stop(other)
        end)

        other
      end

      defp hosts, do: [BrokerEnv.auth_stub_host(), "localhost", "127.0.0.1"]

      test "the pushed authenticator has the CA file and verify_peer", ctx do
        assert %{
                 "url" => "https://" <> _,
                 "ssl" => %{
                   "enable" => true,
                   "verify" => "verify_peer",
                   "cacertfile" => cacertfile
                 }
               } = BrokerEnv.emqx_authenticator(ctx.endpoint)

        assert cacertfile == BrokerEnv.broker_cacertfile()
        # The suite's own endpoint was reached over that connection.
        assert {:ok, _} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert [%{answer: {200, %{result: "allow"}}}] = request_for(ctx, ctx.d1)
      end

      test "an endpoint whose certificate the CA did not issue is not asked", ctx do
        rogue = other_endpoint!(ctx, Pki.self_signed_server!(ctx.certs, hosts()), cacert_args())

        assert {:error, reason} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert not_authorized?(reason)
        # The handshake failed: the request, and the secret in it, was never sent.
        assert AuthStub.requests(rogue) == []
      end

      test "an endpoint with a certificate for another host is not asked", ctx do
        tls = Pki.issue_server!(ctx.certs, ["another-host.example.com"])
        other = other_endpoint!(ctx, tls, cacert_args())

        assert {:error, reason} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert not_authorized?(reason)
        assert AuthStub.requests(other) == []
      end

      test "--no-auth-verify makes the broker accept any certificate", ctx do
        rogue =
          other_endpoint!(ctx, Pki.self_signed_server!(ctx.certs, hosts()), ["--no-auth-verify"])

        assert %{"ssl" => %{"verify" => "verify_none"}} =
                 BrokerEnv.emqx_authenticator(ctx.endpoint)

        assert {:ok, _} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert [%{answer: {200, %{result: "allow"}}}] = AuthStub.requests(rogue)
      end

      defp cacert_args, do: ["--auth-cacertfile", BrokerEnv.broker_cacertfile()]
    end

    describe "identity: :certificate rules" do
      setup ctx do
        BrokerEnv.provision!(ctx.endpoint, identity: :certificate)
        on_exit(fn -> BrokerEnv.provision!(ctx.endpoint) end)
        :ok
      end

      test "keep a device on its certificate's topics when the authenticator lets everyone in",
           ctx do
        # A misconfigured backend: every client is allowed.
        AuthStub.set_mode(ctx.stub, :allow_all)
        listen(ctx.backend, "tenants/#", :seen)

        # The device gets in with another device's client id ...
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d2)

        # ... and still only reaches the topics of the device its certificate names.
        listen(device, "tenants/acme/devices/#{ctx.d2}/commands", :got)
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

      test "work unchanged for a device with its own identity", ctx do
        listen(ctx.backend, "tenants/#", :seen)
        assert {:ok, device} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)

        send_msg(device, "tenants/acme/devices/#{ctx.d1}/telemetry", "own")
        own = "tenants/acme/devices/#{ctx.d1}/telemetry"
        assert_receive {:seen, ^own, "own"}, 5_000
      end

      test "give a client without a certificate nothing", ctx do
        # A password user on the plain listener: no certificate, so no
        # rule with the certificate's common name matches.
        listen(ctx.backend, "tenants/#", :seen)

        {:ok, plain} =
          Client.start_link(
            transport: EMQTTTransport,
            transport_opts: BrokerEnv.connect_opts(ctx.endpoint, "acme", ctx.d1)
          )

        on_exit(fn -> BrokerEnv.stop(plain) end)

        send_msg(plain, "tenants/acme/devices/#{ctx.d1}/telemetry", "no-certificate")
        send_msg(plain, "tenants/acme/devices//telemetry", "empty-common-name")
        send_msg(ctx.backend, "tenants/acme/marker", "marker")

        assert_receive {:seen, "tenants/acme/marker", "marker"}, 5_000
        refute_received {:seen, _, _}
      end
    end

    describe "the rendered configuration" do
      # Needs MQTT_EMQX_CONF_LOAD_CMD (see AshMqtt.Test.BrokerEnv.emqx_conf_load!/1);
      # passes without doing anything when it is not set.
      test "is accepted by `emqx ctl conf load`; a push then puts the authenticator in front",
           ctx do
        port = AuthStub.port(ctx.stub)

        hocon =
          Auth.render(
            url: BrokerEnv.auth_stub_url(port),
            secret: @secret,
            cacertfile: BrokerEnv.broker_cacertfile(),
            listener: [
              cacertfile: "/pki/ca.pem",
              certfile: "/pki/server.pem",
              keyfile: "/pki/server.key"
            ]
          )

        BrokerEnv.remove_emqx_authenticator!(ctx.endpoint)
        loaded = BrokerEnv.emqx_conf_load!(hocon)

        if loaded == :ok do
          # A load into a running broker merges: the authenticator that
          # was already there stays first. (Read from emqx.conf at boot,
          # the chain is in the order the snippet has it.)
          assert BrokerEnv.emqx_authenticators(ctx.endpoint) ==
                   ["password_based:built_in_database", Auth.authenticator_id()]
        end

        BrokerEnv.push_emqx_authenticator!(ctx.endpoint, port, @secret)

        assert BrokerEnv.emqx_authenticators(ctx.endpoint) ==
                 [Auth.authenticator_id(), "password_based:built_in_database"]

        assert {:ok, _} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d1)
        assert {:error, reason} = connect(ctx, ctx.cert1, username: "acme", clientid: ctx.d2)
        assert not_authorized?(reason)
        assert {:error, _} = connect(ctx, nil, username: "acme", clientid: ctx.d1)
      end
    end

    # A CONNACK refusal, as opposed to a connection that never got that far.
    defp not_authorized?({reason, _props})
         when reason in [:not_authorized, :bad_username_or_password],
         do: true

    defp not_authorized?(_), do: false
  end
end
