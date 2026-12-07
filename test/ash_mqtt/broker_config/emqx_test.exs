defmodule AshMqtt.BrokerConfig.EMQXTest do
  use ExUnit.Case, async: true

  alias AshMqtt.BrokerConfig.EMQX
  alias AshMqtt.BrokerConfig.EMQX.{Api, Auth}
  alias AshMqtt.Test.Fixtures.{Device, DeviceShadow, Thing}

  describe "rules/2" do
    test "identity guards, one allow rule per grant for all clients, then a deny-all" do
      rules = EMQX.rules([Device])

      # 2 guards, 3 topics + 2 action requests + 1 reply subtopic,
      # 2 commands + 1 command reply subtopic, the terminal deny.
      assert length(rules) == 12
      {guards, rest} = Enum.split(rules, 2)
      {grants, [terminal]} = Enum.split(rest, 9)

      assert [
               %{permission: :deny, who: {:username_re, "[+#/]"}, action: :all, topics: ["#"]},
               %{permission: :deny, who: {:clientid_re, "[+#/]"}, action: :all, topics: ["#"]}
             ] = guards

      assert Enum.all?(grants, &(&1.permission == :allow and &1.who == :all))

      assert terminal == %{
               permission: :deny,
               who: :all,
               action: :all,
               topics: ["#"],
               resource: nil
             }
    end

    test ":tenant_isolated binds the username and leaves the device open" do
      by_topic = Map.new(EMQX.rules([Device]), &{hd(&1.topics), &1.action})

      assert by_topic["tenants/${username}/devices/+/cmd"] == :subscribe
      assert by_topic["tenants/${username}/devices/+/up"] == :publish

      refute by_topic
             |> Map.keys()
             |> Enum.reject(&(&1 =~ "/commands/"))
             |> Enum.any?(&(&1 =~ "${clientid}"))
    end

    test "commands: subscribe on the command topic, publish on the reply subtopic" do
      by_topic = Map.new(EMQX.rules([Device]), &{hd(&1.topics), &1.action})

      restart = "tenants/${username}/devices/${clientid}/commands/restart"
      get_config = "tenants/${username}/devices/${clientid}/commands/get_config"

      # :device_owned although the section says :tenant_isolated
      assert by_topic[restart] == :subscribe
      assert by_topic[get_config] == :subscribe
      assert by_topic[get_config <> "/reply/+"] == :publish
      refute Map.has_key?(by_topic, restart <> "/reply/+")

      # opt-in to tenant-wide
      thing = Map.new(EMQX.rules([Thing]), &{hd(&1.topics), &1.action})
      assert thing["tenants/${username}/devices/+/cmd/locate"] == :subscribe
      assert thing["tenants/${username}/devices/+/cmd/locate/reply/+"] == :publish
    end

    test ":device_owned binds username and client id" do
      by_topic = Map.new(EMQX.rules([Thing]), &{hd(&1.topics), &1.action})

      assert by_topic["tenants/${username}/devices/${clientid}/telemetry"] == :publish
      assert by_topic["tenants/${username}/devices/${clientid}/commands"] == :subscribe
      assert by_topic["tenants/${username}/devices/${clientid}/state"] == :all
      # per-topic override back to :tenant_isolated
      assert by_topic["tenants/${username}/devices/+/presence"] == :all
    end

    test "public policies open one side to everyone and keep the other for the owner" do
      rules = EMQX.rules([Thing])
      pairs = Enum.map(rules, &{&1.action, hd(&1.topics)})

      assert {:subscribe, "tenants/+/announcements"} in pairs
      assert {:publish, "tenants/${username}/announcements"} in pairs
      assert {:publish, "tenants/+/feedback"} in pairs
      assert {:subscribe, "tenants/${username}/feedback"} in pairs
    end

    test "actions: devices publish the request and subscribe to the reply subtopic" do
      pairs = Enum.map(EMQX.rules([Thing]), &{&1.action, hd(&1.topics)})

      assert {:publish, "tenants/${username}/devices/${clientid}/actions/register"} in pairs

      assert {:subscribe, "tenants/${username}/devices/${clientid}/actions/register/reply/+"} in pairs

      # per-action acl: :tenant_isolated
      assert {:publish, "tenants/${username}/actions/list"} in pairs
      # no reply: true, no reply rule
      refute Enum.any?(pairs, fn {_, topic} -> topic =~ "actions/retire/reply" end)
    end

    test ":backend_users follow the guards; deny_unmatched: false drops the terminal rule" do
      rules = EMQX.rules([Device], backend_users: ["backend"], deny_unmatched: false)

      assert Enum.at(rules, 2) == %{
               permission: :allow,
               who: {:username, "backend"},
               action: :all,
               topics: ["#"],
               resource: nil
             }

      refute Enum.any?(rules, &(&1.permission == :deny and &1.who == :all))
    end

    test "shadow topics are included" do
      topics = EMQX.rules([DeviceShadow]) |> Enum.flat_map(& &1.topics)

      assert "tenants/${username}/devices/+/shadow/desired" in topics
      assert "tenants/${username}/devices/+/shadow/reported" in topics
      assert "tenants/${username}/devices/+/shadow/delta" in topics
      assert "tenants/${username}/devices/+/shadow/get" in topics
    end
  end

  describe "render/2" do
    test "is an acl.conf of Erlang terms that ends in deny-all" do
      out = EMQX.render([Device], backend_users: ["backend"])

      assert out =~ "%% Generated by AshMqtt.BrokerConfig.EMQX."
      assert out =~ ~s({allow, {username, "backend"}, all, ["#"]}.\n)
      assert out =~ ~s({allow, all, subscribe, ["tenants/${username}/devices/+/cmd"]}.\n)
      assert out =~ ~s({allow, all, publish, ["tenants/${username}/devices/+/up"]}.\n)
      assert String.ends_with?(out, "{deny, all}.\n")
    end

    test "every rule line parses as an Erlang term" do
      out = EMQX.render([Thing, Device, DeviceShadow], backend_users: [~s(we"ird\\name)])

      {:ok, tokens, _} = out |> String.to_charlist() |> :erl_scan.string()

      terms =
        tokens
        |> Enum.chunk_while(
          [],
          fn
            {:dot, _} = dot, acc -> {:cont, Enum.reverse([dot | acc]), []}
            token, acc -> {:cont, [token | acc]}
          end,
          fn acc -> {:cont, acc} end
        )
        |> Enum.reject(&(&1 == []))
        |> Enum.map(fn form ->
          {:ok, term} = :erl_parse.parse_term(form)
          term
        end)

      assert [
               {:deny, {:username, {:re, ~c"[+#/]"}}, :all, [~c"#"]},
               {:deny, {:clientid, {:re, ~c"[+#/]"}}, :all, [~c"#"]},
               {:allow, {:username, ~c"we\"ird\\name"}, :all, [~c"#"]} | _
             ] = terms

      assert List.last(terms) == {:deny, :all}
      assert length(terms) == length(EMQX.rules([Thing, Device, DeviceShadow])) + 1
      assert out =~ ~s({deny, {username, {re, "[+#/]"}}, all, ["#"]}.\n)
    end

    test "is byte-stable regardless of resource order" do
      assert EMQX.render([Device, DeviceShadow]) == EMQX.render([DeviceShadow, Device])
    end
  end

  describe "Api" do
    @acl "{deny, all}.\n"

    test "describes the update and create requests" do
      body = %{type: "file", enable: true, rules: @acl}

      assert Api.update_request(@acl) ==
               %{method: :put, path: "/api/v5/authorization/sources/file", body: body}

      assert Api.create_request(@acl) ==
               %{method: :post, path: "/api/v5/authorization/sources", body: body}
    end

    test "push/2 updates the file source" do
      test = self()

      request_fun = fn request, opts ->
        send(test, {:request, request, opts[:url]})
        {:ok, 204, ""}
      end

      assert {:ok, :updated} = Api.push(@acl, url: "http://emqx", request_fun: request_fun)
      assert_received {:request, %{method: :put, body: %{rules: @acl}}, "http://emqx"}
      refute_received {:request, _, _}
    end

    test "push/2 creates the source when the broker has none" do
      request_fun = fn
        %{method: :put}, _ -> {:ok, 404, ~s({"code":"NOT_FOUND"})}
        %{method: :post, path: "/api/v5/authorization/sources"}, _ -> {:ok, 204, ""}
      end

      assert {:ok, :created} = Api.push(@acl, request_fun: request_fun)
    end

    test "push/2 reports rejections and transport failures" do
      assert {:error, {:http_error, 400, "bad"}} =
               Api.push(@acl, request_fun: fn _, _ -> {:ok, 400, "bad"} end)

      assert {:error, {:http_error, 401, _}} =
               Api.push(@acl,
                 request_fun: fn
                   %{method: :put}, _ -> {:ok, 404, ""}
                   %{method: :post}, _ -> {:ok, 401, "no"}
                 end
               )

      assert {:error, {:transport_error, :econnrefused}} =
               Api.push(@acl, request_fun: fn _, _ -> {:error, :econnrefused} end)
    end

    test "describes the authenticator requests" do
      authn = Auth.authenticator(url: "http://backend/mqtt/auth", secret: "s")

      assert Api.authenticator_requests(authn) == %{
               update: %{
                 method: :put,
                 path: "/api/v5/authentication/password_based%3Ahttp",
                 body: authn
               },
               create: %{method: :post, path: "/api/v5/authentication", body: authn},
               move_to_front: %{
                 method: :put,
                 path: "/api/v5/authentication/password_based%3Ahttp/position/front",
                 body: nil
               }
             }
    end

    test "push_authenticator/2 updates the authenticator and moves it to the front" do
      test = self()
      authn = Auth.authenticator(url: "http://backend/mqtt/auth", secret: "s")

      request_fun = fn request, _opts ->
        send(test, {:request, request.method, request.path})
        {:ok, 204, ""}
      end

      assert {:ok, :updated} = Api.push_authenticator(authn, request_fun: request_fun)
      assert_received {:request, :put, "/api/v5/authentication/password_based%3Ahttp"}

      assert_received {:request, :put,
                       "/api/v5/authentication/password_based%3Ahttp/position/front"}

      refute_received {:request, _, _}
    end

    test "push_authenticator/2 creates the authenticator when the chain has none" do
      test = self()
      authn = Auth.authenticator(url: "http://backend/mqtt/auth", secret: "s")

      request_fun = fn
        %{method: :put, path: "/api/v5/authentication/password_based%3Ahttp"}, _ ->
          {:ok, 404, ""}

        %{method: :post, path: "/api/v5/authentication", body: ^authn}, _ ->
          {:ok, 200, "{}"}

        %{method: :put, path: path}, _ ->
          send(test, {:moved, path})
          {:ok, 204, ""}
      end

      assert {:ok, :created} = Api.push_authenticator(authn, request_fun: request_fun)
      assert_received {:moved, "/api/v5/authentication/password_based%3Ahttp/position/front"}
    end

    test "push_authenticator/2 reports rejections, also of the move" do
      authn = Auth.authenticator(url: "http://backend/mqtt/auth")

      assert {:error, {:http_error, 400, "bad"}} =
               Api.push_authenticator(authn, request_fun: fn _, _ -> {:ok, 400, "bad"} end)

      assert {:error, {:http_error, 500, "boom"}} =
               Api.push_authenticator(authn,
                 request_fun: fn
                   %{path: "/api/v5/authentication/password_based%3Ahttp"}, _ -> {:ok, 204, ""}
                   _, _ -> {:ok, 500, "boom"}
                 end
               )

      assert {:error, {:transport_error, :econnrefused}} =
               Api.push_authenticator(authn, request_fun: fn _, _ -> {:error, :econnrefused} end)
    end
  end

  describe "identity: :certificate" do
    test "binds :device_id to the certificate's common name, the tenant to the username" do
      out = EMQX.render([Thing], identity: :certificate)

      assert out =~
               ~s({allow, all, publish, ["tenants/${username}/devices/${cert_common_name}/telemetry"]}.)

      # :tenant_isolated rules have no device to bind
      assert out =~ ~s({allow, all, all, ["tenants/${username}/devices/+/presence"]}.)
      refute out =~ ~s(${clientid})
      # the guards on username and client id stay
      assert out =~ ~s({deny, {clientid, {re, "[+#/]"}}, all, ["#"]}.)
    end

    test "is not the default, and other values are refused" do
      refute EMQX.render([Thing]) =~ "cert_common_name"
      assert EMQX.render([Thing]) == EMQX.render([Thing], identity: :credentials)

      assert_raise ArgumentError, ~r/:identity/, fn ->
        EMQX.render([Thing], identity: :tls)
      end
    end
  end

  describe "Auth" do
    test "authenticator/1 is an HTTP authenticator with the documented request" do
      assert Auth.authenticator(url: "http://backend:4000/mqtt/auth", secret: "s3cret") == %{
               mechanism: "password_based",
               backend: "http",
               enable: true,
               method: "post",
               url: "http://backend:4000/mqtt/auth",
               headers: %{
                 "content-type" => "application/json",
                 "authorization" => "Bearer s3cret"
               },
               body: %{
                 clientid: "${clientid}",
                 username: "${username}",
                 cert_common_name: "${cert_common_name}",
                 cert_subject: "${cert_subject}",
                 peerhost: "${peerhost}"
               },
               request_timeout: "5s"
             }

      assert Auth.authenticator_id() == "password_based:http"
    end

    test "authenticator/1 options: headers, timeout, TLS to the backend" do
      authn =
        Auth.authenticator(
          url: "https://backend/mqtt/auth",
          headers: %{"X-Broker-Secret" => "abc"},
          request_timeout: "2s",
          ssl: %{cacertfile: "/etc/emqx/certs/backend-ca.pem"}
        )

      assert authn.headers == %{
               "content-type" => "application/json",
               "x-broker-secret" => "abc"
             }

      assert authn.request_timeout == "2s"

      assert authn.ssl == %{
               enable: true,
               verify: "verify_peer",
               cacertfile: "/etc/emqx/certs/backend-ca.pem"
             }

      refute Map.has_key?(Auth.authenticator(url: "http://backend/x"), :ssl)
    end

    test "authenticator/1 verifies an https backend, with the CA file when one is given" do
      assert Auth.authenticator(url: "https://backend/x").ssl ==
               %{enable: true, verify: "verify_peer"}

      assert Auth.authenticator(url: "https://backend/x", cacertfile: "/certs/backend-ca.pem").ssl ==
               %{enable: true, verify: "verify_peer", cacertfile: "/certs/backend-ca.pem"}

      assert Auth.authenticator(url: "HTTPS://backend/x").ssl.verify == "verify_peer"

      assert Auth.authenticator(url: "https://backend/x", verify: false).ssl ==
               %{enable: true, verify: "verify_none"}

      # :ssl is merged last.
      assert Auth.authenticator(
               url: "https://backend/x",
               cacertfile: "/a.pem",
               ssl: %{cacertfile: "/b.pem", server_name_indication: "backend.internal"}
             ).ssl == %{
               enable: true,
               verify: "verify_peer",
               cacertfile: "/b.pem",
               server_name_indication: "backend.internal"
             }
    end

    test "authenticator/1 refuses TLS options for a plain http URL and malformed ones" do
      assert_raise ArgumentError, ~r/https/, fn ->
        Auth.authenticator(url: "http://backend/x", cacertfile: "/certs/backend-ca.pem")
      end

      assert_raise ArgumentError, ~r/https/, fn ->
        Auth.authenticator(url: "http://backend/x", verify: false)
      end

      assert_raise ArgumentError, ~r/:cacertfile/, fn ->
        Auth.authenticator(url: "https://backend/x", cacertfile: "")
      end

      assert_raise ArgumentError, ~r/:verify/, fn ->
        Auth.authenticator(url: "https://backend/x", verify: :verify_none)
      end

      assert_raise ArgumentError, ~r/:ssl/, fn ->
        Auth.authenticator(url: "https://backend/x", ssl: [cacertfile: "/x"])
      end
    end

    test "render/1 keeps the backend's CA and the device CA apart" do
      out =
        Auth.render(
          url: "https://backend/x",
          cacertfile: "/certs/backend-ca.pem",
          listener: [cacertfile: "/certs/device-ca.pem"]
        )

      assert out =~ """
                 ssl {
                   enable = true
                   cacertfile = "/certs/backend-ca.pem"
                   verify = "verify_peer"
                 }
             """

      assert out =~ """
               ssl_options {
                 cacertfile = "/certs/device-ca.pem"
             """
    end

    test "authenticator/1 refuses a missing or odd URL and secrets with line breaks" do
      assert_raise ArgumentError, ~r/:url/, fn -> Auth.authenticator([]) end
      assert_raise ArgumentError, ~r/:url/, fn -> Auth.authenticator(url: "backend/auth") end
      assert_raise ArgumentError, ~r/:url/, fn -> Auth.authenticator(url: "ftp://backend/") end

      assert_raise ArgumentError, ~r/:secret/, fn ->
        Auth.authenticator(url: "http://b/x", secret: "a\r\nx-evil: 1")
      end

      assert_raise ArgumentError, ~r/:secret/, fn ->
        Auth.authenticator(url: "http://b/x", secret: "")
      end
    end

    test "render/1 gives the chain in order and a listener that requires a certificate" do
      out =
        Auth.render(
          url: "http://backend:4000/mqtt/auth",
          secret: "s3cret",
          listener: [cacertfile: "/certs/device-ca.pem"]
        )

      assert out == """
             ## Generated by AshMqtt.BrokerConfig.EMQX.Auth.
             ## Devices authenticate with a TLS client certificate; the backend
             ## checks that client id and username belong to that certificate.

             ## Authentication chain. Order matters: the HTTP authenticator
             ## decides for every client that presents a certificate and answers
             ## "ignore" for the others, which then go to the built-in database
             ## (backend users).
             authentication = [
               {
                 mechanism = "password_based"
                 backend = "http"
                 enable = true
                 method = "post"
                 url = "http://backend:4000/mqtt/auth"
                 headers {
                   authorization = "Bearer s3cret"
                   "content-type" = "application/json"
                 }
                 body {
                   clientid = "${clientid}"
                   username = "${username}"
                   cert_common_name = "${cert_common_name}"
                   cert_subject = "${cert_subject}"
                   peerhost = "${peerhost}"
                 }
                 request_timeout = "5s"
               },
               {
                 mechanism = "password_based"
                 backend = "built_in_database"
                 user_id_type = "username"
               }
             ]

             ## The listener devices connect to. A client that presents no
             ## certificate, or one the CA in cacertfile did not issue, does not get
             ## past the TLS handshake. Do not offer devices a listener without
             ## these two settings.
             listeners.ssl.default {
               bind = "0.0.0.0:8883"
               ssl_options {
                 cacertfile = "/certs/device-ca.pem"
                 certfile = "/etc/emqx/certs/server.pem"
                 keyfile = "/etc/emqx/certs/server.key"
                 verify = "verify_peer"
                 fail_if_no_peer_cert = true
               }
             }
             """
    end

    test "render/1 can leave out the listener and the built-in database" do
      out = Auth.render(url: "http://b/x", listener: false, built_in_database: false)
      refute out =~ "listeners."
      refute out =~ "built_in_database"

      named = Auth.render(url: "http://b/x", listener: [name: "devices", bind: "0.0.0.0:8884"])
      assert named =~ "listeners.ssl.devices {\n  bind = \"0.0.0.0:8884\""

      assert_raise ArgumentError, ~r/listener :name/, fn ->
        Auth.render(url: "http://b/x", listener: [name: "a b"])
      end
    end

    test "render/1 escapes strings" do
      out = Auth.render(url: "http://b/x", secret: ~s(a"b\\c), listener: false)
      assert out =~ ~S(authorization = "Bearer a\"b\\c")
    end
  end
end
