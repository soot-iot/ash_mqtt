defmodule AshMqtt.BrokerConfigTest do
  use ExUnit.Case, async: true

  alias AshMqtt.BrokerConfig
  alias AshMqtt.Test.Fixtures.{Device, DeviceShadow}

  describe "extension detection" do
    test "uses_resource_extension? is true for AshMqtt.Resource users" do
      assert BrokerConfig.uses_resource_extension?(Device)
      refute BrokerConfig.uses_resource_extension?(DeviceShadow)
    end

    test "uses_shadow_extension? is true for AshMqtt.Shadow users" do
      assert BrokerConfig.uses_shadow_extension?(DeviceShadow)
      refute BrokerConfig.uses_shadow_extension?(Device)
    end
  end

  describe "topics/1" do
    test "merges base + shadow topics for resources that use both surfaces" do
      assert length(BrokerConfig.topics(Device)) == 3
      assert length(BrokerConfig.topics(DeviceShadow)) == 4
    end

    test "returns [] for a resource that uses neither" do
      defmodule Plain do
        use Ash.Resource,
          domain: AshMqtt.Test.Fixtures.Domain,
          data_layer: Ash.DataLayer.Ets

        attributes do
          uuid_primary_key :id
        end

        actions do
          defaults [:read, :destroy, :create]
        end
      end

      assert BrokerConfig.topics(Plain) == []
      refute BrokerConfig.uses_resource_extension?(Plain)
      refute BrokerConfig.uses_shadow_extension?(Plain)
    end
  end

  describe "actions/1" do
    test "returns the resource's mqtt actions" do
      assert length(BrokerConfig.actions(Device)) == 2
    end

    test "returns [] for a shadow-only resource" do
      assert BrokerConfig.actions(DeviceShadow) == []
    end
  end

  describe "commands" do
    alias AshMqtt.Test.Fixtures.Thing

    test "commands/1 returns the declared commands, [] without the extension" do
      assert Enum.map(BrokerConfig.commands(Device), & &1.name) == [:restart, :get_config]
      assert BrokerConfig.commands(DeviceShadow) == []
    end

    test "command_descriptors/1 resolves every default" do
      assert BrokerConfig.command_descriptors(Device) == [
               %{
                 name: :restart,
                 topic: "tenants/:tenant_id/devices/:device_id/commands/restart",
                 reply: false,
                 reply_topic: nil,
                 timeout: 5_000,
                 payload_format: :empty,
                 reply_format: nil,
                 qos: 1,
                 acl: :device_owned
               },
               %{
                 name: :get_config,
                 topic: "tenants/:tenant_id/devices/:device_id/commands/get_config",
                 reply: true,
                 reply_topic: "tenants/:tenant_id/devices/:device_id/commands/get_config/reply/+",
                 timeout: 2_000,
                 payload_format: :json,
                 reply_format: :json,
                 qos: 1,
                 acl: :device_owned
               }
             ]

      assert BrokerConfig.command_descriptors(DeviceShadow) == []
    end

    test "per-command overrides show up in the descriptor" do
      by_name = Map.new(BrokerConfig.command_descriptors(Thing), &{&1.name, &1})

      assert %{payload_format: :opaque, reply_format: :cbor, qos: 2} = by_name.blob
      assert %{acl: :tenant_isolated} = by_name.locate
      assert %{acl: :device_owned, payload_format: :empty, reply: false} = by_name.reboot
    end

    test "grants: the device subscribes to the command and publishes the reply" do
      grants =
        Device
        |> BrokerConfig.grants()
        |> Enum.filter(&match?({kind, _} when kind in [:command, :command_reply], &1.source))

      assert Enum.map(grants, &{&1.source, &1.access, &1.pattern, &1.bind, &1.policy}) == [
               {{:command, :restart}, :subscribe,
                "tenants/:tenant_id/devices/:device_id/commands/restart",
                [:tenant_id, :device_id], :device_owned},
               {{:command, :get_config}, :subscribe,
                "tenants/:tenant_id/devices/:device_id/commands/get_config",
                [:tenant_id, :device_id], :device_owned},
               {{:command_reply, :get_config}, :publish,
                "tenants/:tenant_id/devices/:device_id/commands/get_config/reply/+",
                [:tenant_id, :device_id], :device_owned}
             ]
    end
  end

  describe "topics_for_all/1" do
    test "flattens topics across multiple resources" do
      all = BrokerConfig.topics_for_all([Device, DeviceShadow])
      assert length(all) == 7
    end
  end
end
