defmodule AshMqtt.MixTasksTest do
  use ExUnit.Case, async: false

  @tmp Path.join(System.tmp_dir!(), "ash_mqtt_mix_tasks_test")

  setup do
    File.rm_rf!(@tmp)
    File.mkdir_p!(@tmp)
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      File.rm_rf!(@tmp)
    end)

    :ok
  end

  describe "mix ash_mqtt.gen.mosquitto_acl" do
    test "writes an ACL file from --resource arguments" do
      out = Path.join(@tmp, "mosquitto.acl")

      Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run([
        "--out",
        out,
        "--resource",
        "AshMqtt.Test.Fixtures.Device",
        "--resource",
        "AshMqtt.Test.Fixtures.DeviceShadow"
      ])

      body = File.read!(out)
      assert body =~ "pattern read tenants/%u/devices/+/cmd"
      assert body =~ "pattern read tenants/%u/devices/+/shadow/desired"
    end

    test "defaults --out to <broker_config_dir>/mosquitto.acl" do
      Application.put_env(:ash_mqtt, :broker_config_dir, @tmp)
      on_exit(fn -> Application.delete_env(:ash_mqtt, :broker_config_dir) end)

      Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run(["--resource", "AshMqtt.Test.Fixtures.Device"])

      assert File.read!(Path.join(@tmp, "mosquitto.acl")) =~ "pattern read"
    end

    test "errors out without --resource" do
      out = Path.join(@tmp, "x.acl")

      assert_raise Mix.Error, fn ->
        Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run(["--out", out])
      end
    end
  end

  describe "mix ash_mqtt.gen.mosquitto_acl --backend-user" do
    test "adds a user block" do
      out = Path.join(@tmp, "mosquitto.acl")

      Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run([
        "--out",
        out,
        "--resource",
        "AshMqtt.Test.Fixtures.Device",
        "--backend-user",
        "backend"
      ])

      assert File.read!(out) =~ "user backend\ntopic readwrite #\n"
    end
  end

  describe "mix ash_mqtt.gen.emqx_acl" do
    test "writes an acl.conf" do
      out = Path.join(@tmp, "emqx_acl.conf")

      Mix.Tasks.AshMqtt.Gen.EmqxAcl.run([
        "--out",
        out,
        "--resource",
        "AshMqtt.Test.Fixtures.Device",
        "--backend-user",
        "backend"
      ])

      body = File.read!(out)
      assert body =~ ~s({allow, {username, "backend"}, all, ["#"]}.)
      assert body =~ ~s({allow, all, subscribe, ["tenants/${username}/devices/+/cmd"]}.)
      assert String.ends_with?(body, "{deny, all}.\n")
    end

    test "--no-deny-unmatched leaves out the terminal rule" do
      out = Path.join(@tmp, "emqx_acl.conf")

      Mix.Tasks.AshMqtt.Gen.EmqxAcl.run([
        "--out",
        out,
        "--resource",
        "AshMqtt.Test.Fixtures.Device",
        "--no-deny-unmatched"
      ])

      refute File.read!(out) =~ "{deny, all}."
    end

    test "defaults --out to <broker_config_dir>/emqx_acl.conf" do
      Application.put_env(:ash_mqtt, :broker_config_dir, @tmp)
      on_exit(fn -> Application.delete_env(:ash_mqtt, :broker_config_dir) end)

      Mix.Tasks.AshMqtt.Gen.EmqxAcl.run(["--resource", "AshMqtt.Test.Fixtures.Device"])

      assert File.read!(Path.join(@tmp, "emqx_acl.conf")) =~ "{allow, all,"
    end

    test "errors out without --resource" do
      assert_raise Mix.Error, fn -> Mix.Tasks.AshMqtt.Gen.EmqxAcl.run([]) end
    end
  end

  describe "mix ash_mqtt.push.emqx_acl" do
    test "--dry-run prints the request and contacts nothing" do
      path = Path.join(@tmp, "emqx_acl.conf")
      File.write!(path, "{deny, all}.\n")

      Mix.Tasks.AshMqtt.Push.EmqxAcl.run([
        "--in",
        path,
        "--url",
        "http://emqx:18083",
        "--dry-run"
      ])

      assert_received {:mix_shell, :info, [message]}
      assert message =~ "DRY RUN"
      assert message =~ "PUT /api/v5/authorization/sources/file"
      assert message =~ "http://emqx:18083"
    end

    test "raises when the rule file is missing" do
      assert_raise Mix.Error, ~r/cannot read/, fn ->
        Mix.Tasks.AshMqtt.Push.EmqxAcl.run(["--in", Path.join(@tmp, "nope.conf"), "--dry-run"])
      end
    end

    test "raises when credentials are missing" do
      path = Path.join(@tmp, "emqx_acl.conf")
      File.write!(path, "{deny, all}.\n")

      if is_nil(System.get_env("EMQX_API_KEY")) do
        assert_raise Mix.Error, ~r/--api-key/, fn ->
          Mix.Tasks.AshMqtt.Push.EmqxAcl.run(["--in", path])
        end
      end
    end

    test "raises with the transport error when the broker is unreachable" do
      path = Path.join(@tmp, "emqx_acl.conf")
      File.write!(path, "{deny, all}.\n")

      assert_raise Mix.Error, ~r/could not reach EMQX/, fn ->
        Mix.Tasks.AshMqtt.Push.EmqxAcl.run([
          "--in",
          path,
          "--url",
          "http://127.0.0.1:1",
          "--api-key",
          "k",
          "--api-secret",
          "s"
        ])
      end
    end
  end

  describe "--identity certificate" do
    test "mix ash_mqtt.gen.emqx_acl binds the certificate's common name" do
      out = Path.join(@tmp, "emqx_acl.conf")

      Mix.Tasks.AshMqtt.Gen.EmqxAcl.run([
        "--out",
        out,
        "--identity",
        "certificate",
        "--resource",
        "AshMqtt.Test.Fixtures.Thing"
      ])

      assert File.read!(out) =~ "devices/${cert_common_name}/telemetry"

      assert_raise Mix.Error, ~r/--identity/, fn ->
        Mix.Tasks.AshMqtt.Gen.EmqxAcl.run([
          "--out",
          out,
          "--identity",
          "tls",
          "--resource",
          "AshMqtt.Test.Fixtures.Thing"
        ])
      end
    end

    test "mix ash_mqtt.gen.mosquitto_acl fails on tenant-wide declarations, writing nothing" do
      out = Path.join(@tmp, "mosquitto.acl")

      args = [
        "--out",
        out,
        "--identity",
        "certificate",
        "--resource",
        "AshMqtt.Test.Fixtures.Thing"
      ]

      assert_raise Mix.Error, ~r/cannot enforce these grants/, fn ->
        Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run(args)
      end

      refute File.exists?(out)

      Mix.Tasks.AshMqtt.Gen.MosquittoAcl.run(["--omit-unenforceable" | args])
      body = File.read!(out)
      assert body =~ "pattern write tenants/+/devices/%u/telemetry"
      assert body =~ "# not enforceable without a tenant identity, left out"
    end
  end

  describe "mix ash_mqtt.gen.emqx_auth" do
    test "writes the authentication chain and the listener" do
      out = Path.join(@tmp, "emqx_auth.hocon")

      Mix.Tasks.AshMqtt.Gen.EmqxAuth.run([
        "--out",
        out,
        "--auth-url",
        "https://backend.example.com/mqtt/auth",
        "--secret",
        "s3cret",
        "--cacertfile",
        "/certs/ca.pem",
        "--listener",
        "devices"
      ])

      body = File.read!(out)
      assert body =~ ~s(url = "https://backend.example.com/mqtt/auth")
      assert body =~ ~s(authorization = "Bearer s3cret")
      assert body =~ ~s(cert_common_name = "${cert_common_name}")
      assert body =~ "listeners.ssl.devices {"
      assert body =~ ~s(cacertfile = "/certs/ca.pem")
      assert body =~ "fail_if_no_peer_cert = true"
    end

    test "--auth-cacertfile is the CA of the https auth URL, apart from the listener's" do
      out = Path.join(@tmp, "emqx_auth.hocon")
      args = ["--out", out, "--auth-url", "https://backend.example.com/broker/auth"]
      args = args ++ ["--secret", "s3cret", "--cacertfile", "/certs/device-ca.pem"]

      Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(args)
      body = File.read!(out)
      # Verification is on for https without any flag.
      assert body =~ ~s(ssl {\n      enable = true\n      verify = "verify_peer"\n    })
      refute body =~ "backend-ca.pem"

      Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(args ++ ["--auth-cacertfile", "/certs/backend-ca.pem"])
      body = File.read!(out)

      assert body =~
               ~s(ssl {\n      enable = true\n      cacertfile = "/certs/backend-ca.pem"\n      verify = "verify_peer"\n)

      assert body =~ ~s(ssl_options {\n    cacertfile = "/certs/device-ca.pem")

      Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(args ++ ["--no-auth-verify"])

      assert File.read!(out) =~
               ~s(ssl {\n      enable = true\n      verify = "verify_none"\n    })

      assert_raise Mix.Error, ~r/https/, fn ->
        Mix.Tasks.AshMqtt.Gen.EmqxAuth.run([
          "--out",
          out,
          "--auth-url",
          "http://backend/broker/auth",
          "--secret",
          "s",
          "--auth-cacertfile",
          "/certs/backend-ca.pem"
        ])
      end
    end

    test "--no-listener leaves the listener out; URL and secret are required" do
      out = Path.join(@tmp, "emqx_auth.hocon")

      Mix.Tasks.AshMqtt.Gen.EmqxAuth.run([
        "--out",
        out,
        "--auth-url",
        "http://backend/mqtt/auth",
        "--secret",
        "s",
        "--no-listener"
      ])

      refute File.read!(out) =~ "listeners."

      if is_nil(System.get_env("EMQX_AUTH_URL")) do
        assert_raise Mix.Error, ~r/--auth-url/, fn ->
          Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(["--out", out, "--secret", "s"])
        end
      end

      if is_nil(System.get_env("EMQX_AUTH_SECRET")) do
        assert_raise Mix.Error, ~r/--secret/, fn ->
          Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(["--out", out, "--auth-url", "http://b/x"])
        end
      end

      assert_raise Mix.Error, ~r/:url/, fn ->
        Mix.Tasks.AshMqtt.Gen.EmqxAuth.run(["--out", out, "--auth-url", "nope", "--secret", "s"])
      end
    end
  end

  describe "mix ash_mqtt.push.emqx_auth" do
    test "--dry-run prints the requests without the secret and contacts nothing" do
      Mix.Tasks.AshMqtt.Push.EmqxAuth.run([
        "--auth-url",
        "http://backend/mqtt/auth",
        "--secret",
        "s3cret-value",
        "--url",
        "http://emqx:18083",
        "--dry-run"
      ])

      assert_received {:mix_shell, :info, [message]}
      assert message =~ "DRY RUN, would send to http://emqx:18083"
      assert message =~ "PUT /api/v5/authentication/password_based%3Ahttp\n"
      assert message =~ "POST /api/v5/authentication on 404"
      assert message =~ "PUT /api/v5/authentication/password_based%3Ahttp/position/front"
      assert message =~ ~s("cert_common_name":"${cert_common_name}")
      refute message =~ "s3cret-value"
    end

    test "--auth-cacertfile and --no-auth-verify reach the authenticator" do
      args = ["--auth-url", "https://backend/broker/auth", "--secret", "s", "--dry-run"]

      Mix.Tasks.AshMqtt.Push.EmqxAuth.run(args)
      assert_received {:mix_shell, :info, [message]}
      assert message =~ ~s("verify":"verify_peer")
      refute message =~ "cacertfile"

      Mix.Tasks.AshMqtt.Push.EmqxAuth.run(args ++ ["--auth-cacertfile", "/certs/backend-ca.pem"])
      assert_received {:mix_shell, :info, [message]}
      assert message =~ ~s("cacertfile":"/certs/backend-ca.pem")
      assert message =~ ~s("verify":"verify_peer")

      Mix.Tasks.AshMqtt.Push.EmqxAuth.run(args ++ ["--no-auth-verify"])
      assert_received {:mix_shell, :info, [message]}
      assert message =~ ~s("verify":"verify_none")

      assert_raise Mix.Error, ~r/https/, fn ->
        Mix.Tasks.AshMqtt.Push.EmqxAuth.run([
          "--auth-url",
          "http://backend/broker/auth",
          "--secret",
          "s",
          "--no-auth-verify",
          "--dry-run"
        ])
      end
    end

    test "raises when API credentials are missing or the broker is unreachable" do
      args = ["--auth-url", "http://backend/mqtt/auth", "--secret", "s"]

      if is_nil(System.get_env("EMQX_API_KEY")) do
        assert_raise Mix.Error, ~r/--api-key/, fn ->
          Mix.Tasks.AshMqtt.Push.EmqxAuth.run(args)
        end
      end

      assert_raise Mix.Error, ~r/could not reach EMQX/, fn ->
        Mix.Tasks.AshMqtt.Push.EmqxAuth.run(
          args ++ ["--url", "http://127.0.0.1:1", "--api-key", "k", "--api-secret", "s"]
        )
      end
    end
  end
end
