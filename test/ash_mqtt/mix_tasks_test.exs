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
end
