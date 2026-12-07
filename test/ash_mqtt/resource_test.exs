defmodule AshMqtt.ResourceTest do
  use ExUnit.Case, async: true

  alias AshMqtt.Resource.Info
  alias AshMqtt.Test.Fixtures.Device

  describe "section defaults" do
    test "qos, retain, payload_format, acl come back via the InfoGenerator" do
      assert Info.mqtt_qos!(Device) == 1
      assert Info.mqtt_retain!(Device) == false
      assert Info.mqtt_payload_format!(Device) == :json
      assert Info.mqtt_acl!(Device) == :tenant_isolated
    end
  end

  describe "topics/1 + actions/1" do
    test "topics returns one struct per declaration in source order" do
      topics = Info.topics(Device)
      assert Enum.map(topics, & &1.as) == [:cmd_in, :events_out, :state]

      assert Enum.find(topics, &(&1.as == :cmd_in)).direction == :inbound
      assert Enum.find(topics, &(&1.as == :events_out)).direction == :outbound
      assert Enum.find(topics, &(&1.as == :state)).retain == true
    end

    test "actions returns the declared action structs with reply/timeout" do
      actions = Info.actions(Device)
      assert length(actions) == 2

      reboot = Enum.find(actions, &(&1.name == :reboot))
      assert reboot.reply == false
      assert reboot.timeout == 5_000

      read_config = Enum.find(actions, &(&1.name == :read_config))
      assert read_config.reply == true
      assert read_config.timeout == 3_000
    end
  end

  describe "effective_*/2" do
    test "topic-level qos override beats the section default" do
      events_out = Info.topic_by_name(Device, :events_out)
      assert events_out.qos == 0
      assert Info.effective_qos(Device, events_out) == 0
    end

    test "missing topic-level value falls back to the section default" do
      cmd_in = Info.topic_by_name(Device, :cmd_in)
      assert is_nil(cmd_in.qos)
      assert Info.effective_qos(Device, cmd_in) == 1
    end

    test "topic-level payload_format override is respected" do
      state = Info.topic_by_name(Device, :state)
      assert Info.effective_payload_format(Device, state) == :cbor
    end

    test "topic-level retain override is respected" do
      state = Info.topic_by_name(Device, :state)
      assert Info.effective_retain(Device, state) == true
    end

    test "topic-level acl falls back when not set" do
      cmd_in = Info.topic_by_name(Device, :cmd_in)
      assert is_nil(cmd_in.acl)
      assert Info.effective_acl(Device, cmd_in) == :tenant_isolated
    end
  end

  describe "look-up helpers" do
    test "topic_by_name/2 returns nil when nothing matches" do
      assert is_nil(Info.topic_by_name(Device, :nope))
    end

    test "action/2 returns nil when nothing matches" do
      assert is_nil(Info.action(Device, :nope))
    end
  end

  describe "DSL parse-time validation" do
    test "rejects an unknown payload_format atom" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule BadResource do
          use Ash.Resource,
            domain: AshMqtt.Test.Fixtures.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshMqtt.Resource]

          attributes do
            uuid_primary_key :id
          end

          mqtt do
            payload_format :nonexistent
            topic "tenants/:tenant_id/b", as: :a
          end
        end
      end
    end

    test "rejects an unknown qos value" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule BadQos do
          use Ash.Resource,
            domain: AshMqtt.Test.Fixtures.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshMqtt.Resource]

          attributes do
            uuid_primary_key :id
          end

          mqtt do
            qos 7
            topic "tenants/:tenant_id/b", as: :a
          end
        end
      end
    end
  end

  describe "effective_acl/2 for actions" do
    alias AshMqtt.Test.Fixtures.Thing

    test "falls back to the section acl and honours the per-action override" do
      assert Info.effective_acl(Thing, Info.action(Thing, :register)) == :device_owned
      assert Info.effective_acl(Thing, Info.action(Thing, :list_mine)) == :tenant_isolated
    end
  end

  describe "compile-time validation of declarations" do
    defp compile_resource(name, mqtt_body, actions \\ "defaults [:read]") do
      Code.compile_string("""
      defmodule AshMqtt.ResourceTest.#{name} do
        use Ash.Resource,
          domain: AshMqtt.Test.Fixtures.Domain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshMqtt.Resource]

        attributes do
          uuid_primary_key :id
        end

        actions do
          #{actions}
        end

        mqtt do
          #{mqtt_body}
        end
      end
      """)
    end

    test "an action must name an Ash action of the resource" do
      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_resource(
            "UnknownAction",
            ~s(action :reboot, topic: "tenants/:tenant_id/reboot")
          )
        end

      assert Exception.message(error) =~ "does not match an Ash action"
      assert Exception.message(error) =~ ":read"
    end

    test "an existing Ash action is accepted" do
      assert [_ | _] =
               compile_resource("KnownAction", ~s(action :read, topic: "tenants/:tenant_id/read"))
    end

    test ":tenant_isolated needs a :tenant_id placeholder" do
      error =
        assert_raise Spark.Error.DslError, fn ->
          compile_resource("NoTenant", ~s(topic "blob/:device_id", as: :blob))
        end

      assert Exception.message(error) =~ "`:tenant_id` placeholder"
    end

    test ":device_owned needs a :device_id placeholder" do
      assert_raise Spark.Error.DslError, ~r/`:device_id` placeholder/, fn ->
        compile_resource("NoDevice", ~s(topic "tenants/:tenant_id/x", as: :x, acl: :device_owned))
      end

      assert [_ | _] =
               compile_resource(
                 "SingleTenant",
                 ~s(topic "devices/:device_id/x", acl: :device_owned)
               )
    end

    test "public policies need no placeholder" do
      assert [_ | _] =
               compile_resource("Public", ~s(topic "news", as: :news, acl: :public_subscribe))
    end

    test "an action's payload format must be :json or :cbor" do
      assert_raise Spark.Error.DslError, ~r/payload_format :opaque/, fn ->
        compile_resource("OpaqueAction", """
        payload_format :opaque
        action :read, topic: "tenants/:tenant_id/read"
        """)
      end

      assert [_ | _] =
               compile_resource("OpaqueSectionJsonAction", """
               payload_format :opaque
               action :read, topic: "tenants/:tenant_id/read", payload_format: :json
               """)
    end

    test "an action's acl must be :tenant_isolated or :device_owned" do
      assert_raise Spark.Error.DslError, ~r/acl :public_publish/, fn ->
        compile_resource("PublicAction", """
        acl :public_publish
        action :read, topic: "tenants/:tenant_id/read"
        """)
      end
    end

    test "an action's topic must carry the placeholder its acl isolates on" do
      assert_raise Spark.Error.DslError, ~r/`:device_id` placeholder/, fn ->
        compile_resource(
          "ActionNoDevice",
          ~s(action :read, topic: "tenants/:tenant_id/read", acl: :device_owned)
        )
      end
    end

    test "a command needs no Ash action and is :device_owned by default" do
      assert_raise Spark.Error.DslError, ~r/`:device_id` placeholder/, fn ->
        compile_resource(
          "CommandNoDevice",
          ~s(command :reboot, topic: "tenants/:tenant_id/reboot")
        )
      end

      compile_resource(
        "CommandOk",
        ~s(command :reboot, topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot")
      )

      module = AshMqtt.ResourceTest.CommandOk

      command = Info.command(module, :reboot)
      assert command.reply == false
      assert command.timeout == 5_000
      assert Info.effective_acl(module, command) == :device_owned
      assert Info.effective_payload_format(module, command) == :json
      assert Info.command(module, :nope) == nil
    end

    test "a :tenant_isolated command needs :tenant_id; public policies are not accepted" do
      assert_raise Spark.Error.DslError, ~r/`:tenant_id` placeholder/, fn ->
        compile_resource(
          "CommandNoTenant",
          ~s(command :reboot, topic: "devices/:device_id/reboot", acl: :tenant_isolated)
        )
      end

      assert_raise Spark.Error.DslError, fn ->
        compile_resource(
          "CommandPublic",
          ~s(command :reboot, topic: "devices/:device_id/reboot", acl: :public_subscribe)
        )
      end
    end

    test "reply_format needs reply: true and cannot be :empty" do
      assert_raise Spark.Error.DslError, ~r/reply_format but not `reply: true`/, fn ->
        compile_resource(
          "CommandReplyFormat",
          ~s(command :x, topic: "devices/:device_id/x", reply_format: :json)
        )
      end

      assert_raise Spark.Error.DslError, ~r/reply_format :empty/, fn ->
        compile_resource(
          "CommandEmptyReply",
          ~s(command :x, topic: "devices/:device_id/x", reply: true, reply_format: :empty)
        )
      end
    end

    test "the reply format of an :empty command is :opaque unless set" do
      module = AshMqtt.ResourceTest.CommandEmpty

      compile_resource("CommandEmpty", """
      command :a, topic: "devices/:device_id/a", reply: true, payload_format: :empty
      command :b, topic: "devices/:device_id/b", reply: true, payload_format: :empty, reply_format: :json
      """)

      assert Info.effective_reply_format(module, Info.command(module, :a)) == :opaque
      assert Info.effective_reply_format(module, Info.command(module, :b)) == :json
    end

    test "names and topics of actions and commands must be unique" do
      assert_raise Spark.Error.DslError, ~r/command :x is declared more than once/, fn ->
        compile_resource("CommandTwice", """
        command :x, topic: "devices/:device_id/x"
        command :x, topic: "devices/:device_id/y"
        """)
      end

      assert_raise Spark.Error.DslError, ~r/used by more than one action or command/, fn ->
        compile_resource("CommandSameTopic", """
        action :read, topic: "tenants/:tenant_id/devices/:device_id/x"
        command :x, topic: "tenants/:tenant_id/devices/:device_id/x"
        """)
      end
    end

    test ":protobuf is not a payload format" do
      assert_raise Spark.Error.DslError, fn ->
        compile_resource("Protobuf", ~s(topic "tenants/:tenant_id/x", payload_format: :protobuf))
      end
    end
  end
end
