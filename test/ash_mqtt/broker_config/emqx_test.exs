defmodule AshMqtt.BrokerConfig.EMQXTest do
  use ExUnit.Case, async: true

  alias AshMqtt.BrokerConfig.EMQX
  alias AshMqtt.BrokerConfig.EMQX.Api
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
  end
end
