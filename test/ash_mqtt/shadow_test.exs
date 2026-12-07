defmodule AshMqtt.ShadowTest do
  use ExUnit.Case, async: true

  doctest AshMqtt.Shadow

  alias AshMqtt.Shadow.Info
  alias AshMqtt.Test.Fixtures.{Device, DeviceShadow}

  describe "declared?/1" do
    test "true for resources that opt in" do
      assert Info.declared?(DeviceShadow)
    end

    test "false for resources that don't" do
      refute Info.declared?(Device)
    end
  end

  describe "topics/1" do
    setup do
      {:ok, topics: Info.topics(DeviceShadow)}
    end

    test "expands to exactly four conventional topics", %{topics: topics} do
      assert length(topics) == 4

      patterns = Enum.map(topics, & &1.pattern) |> Enum.sort()

      assert patterns == [
               "tenants/:tenant_id/devices/:device_id/shadow/delta",
               "tenants/:tenant_id/devices/:device_id/shadow/desired",
               "tenants/:tenant_id/devices/:device_id/shadow/get",
               "tenants/:tenant_id/devices/:device_id/shadow/reported"
             ]
    end

    test "the backend publishes desired and delta, the device reported and get", %{
      topics: topics
    } do
      by_pattern = Map.new(topics, &{&1.pattern, &1.direction})

      assert by_pattern["tenants/:tenant_id/devices/:device_id/shadow/desired"] == :inbound
      assert by_pattern["tenants/:tenant_id/devices/:device_id/shadow/delta"] == :inbound
      assert by_pattern["tenants/:tenant_id/devices/:device_id/shadow/get"] == :outbound
      assert by_pattern["tenants/:tenant_id/devices/:device_id/shadow/reported"] == :outbound
    end

    test "every topic carries the section-level qos/payload_format/acl", %{topics: topics} do
      assert Enum.all?(topics, &(&1.qos == 1))
      assert Enum.all?(topics, &(&1.payload_format == :json))
      assert Enum.all?(topics, &(&1.acl == :tenant_isolated))
    end

    test "desired and reported take the section's retain; delta and get are never retained", %{
      topics: topics
    } do
      assert Map.new(topics, &{&1.as, &1.retain}) == %{
               device_shadow_desired: true,
               device_shadow_reported: true,
               device_shadow_delta: false,
               device_shadow_get: false
             }
    end

    test "as: prefix is honoured in the topic short names", %{topics: topics} do
      names = Enum.map(topics, & &1.as) |> Enum.sort()

      assert names == [
               :device_shadow_delta,
               :device_shadow_desired,
               :device_shadow_get,
               :device_shadow_reported
             ]
    end
  end

  describe "delta/2" do
    alias AshMqtt.Shadow

    test "is the desired keys that are missing or different in reported" do
      assert Shadow.delta(%{"a" => 1, "b" => 2, "c" => 3}, %{"a" => 1, "b" => 20}) ==
               %{"b" => 2, "c" => 3}
    end

    test "ignores keys only the device reports, and key type" do
      assert Shadow.delta(%{a: 1}, %{"a" => 1, "uptime" => 5}) == %{}
      assert Shadow.delta(%{"a" => 1}, %{a: 2}) == %{"a" => 1}
    end

    test "a desired nil differs from an absent key; nested maps are compared whole" do
      assert Shadow.delta(%{"a" => nil}, %{}) == %{"a" => nil}
      assert Shadow.delta(%{"a" => nil}, %{"a" => nil}) == %{}

      assert Shadow.delta(%{"net" => %{"dhcp" => true, "mtu" => 1500}}, %{
               "net" => %{"dhcp" => true, "mtu" => 1400}
             }) == %{"net" => %{"dhcp" => true, "mtu" => 1500}}
    end
  end

  describe "DSL parse-time validation" do
    test "rejects missing base" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule MissingBase do
          use Ash.Resource,
            domain: AshMqtt.Test.Fixtures.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshMqtt.Shadow]

          attributes do
            uuid_primary_key :id
          end

          mqtt_shadow do
            qos 1
          end
        end
      end
    end

    test "the default acl is :device_owned and needs a :device_id placeholder" do
      assert_raise Spark.Error.DslError, ~r/`:device_id` placeholder/, fn ->
        defmodule NoDeviceBase do
          use Ash.Resource,
            domain: AshMqtt.Test.Fixtures.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshMqtt.Shadow]

          attributes do
            uuid_primary_key :id
          end

          mqtt_shadow do
            base "tenants/:tenant_id/shadow"
          end
        end
      end
    end

    test "rejects a :tenant_isolated base without :tenant_id" do
      assert_raise Spark.Error.DslError, ~r/`:tenant_id` placeholder/, fn ->
        defmodule NoTenantBase do
          use Ash.Resource,
            domain: AshMqtt.Test.Fixtures.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshMqtt.Shadow]

          attributes do
            uuid_primary_key :id
          end

          mqtt_shadow do
            base "devices/:device_id/shadow"
            acl :tenant_isolated
          end
        end
      end
    end

    test "without an acl a device reaches only its own shadow" do
      defmodule DefaultAclShadow do
        use Ash.Resource,
          domain: AshMqtt.Test.Fixtures.Domain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshMqtt.Shadow]

        attributes do
          uuid_primary_key :id
        end

        mqtt_shadow do
          base "tenants/:tenant_id/devices/:device_id/shadow"
        end
      end

      assert Info.mqtt_shadow_acl!(DefaultAclShadow) == :device_owned
      assert Enum.all?(Info.topics(DefaultAclShadow), &(&1.acl == :device_owned))

      mosquitto = AshMqtt.BrokerConfig.Mosquitto.render([DefaultAclShadow])

      assert mosquitto =~ """
             pattern read tenants/%u/devices/%c/shadow/desired
             pattern write tenants/%u/devices/%c/shadow/reported
             pattern read tenants/%u/devices/%c/shadow/delta
             pattern write tenants/%u/devices/%c/shadow/get
             """

      refute mosquitto =~ "devices/+/shadow"

      emqx = AshMqtt.BrokerConfig.EMQX.render([DefaultAclShadow])
      assert emqx =~ "tenants/${username}/devices/${clientid}/shadow/reported"
      refute emqx =~ "devices/+/shadow"
    end

    test "accepts a single-tenant base under :device_owned" do
      defmodule SingleTenantShadow do
        use Ash.Resource,
          domain: AshMqtt.Test.Fixtures.Domain,
          data_layer: Ash.DataLayer.Ets,
          extensions: [AshMqtt.Shadow]

        attributes do
          uuid_primary_key :id
        end

        mqtt_shadow do
          base "devices/:device_id/shadow"
        end
      end

      out = AshMqtt.BrokerConfig.Mosquitto.render([SingleTenantShadow])
      assert out =~ "pattern write devices/%c/shadow/reported\n"
    end
  end
end
