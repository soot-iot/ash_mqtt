defmodule AshMqtt.TopicTest do
  use ExUnit.Case, async: true
  doctest AshMqtt.Topic

  describe "variables/1" do
    test "extracts placeholders in left-to-right order" do
      assert AshMqtt.Topic.variables("a/:x/b/:y/c") == [:x, :y]
    end

    test "returns [] when there are no placeholders" do
      assert AshMqtt.Topic.variables("a/b/c") == []
    end
  end

  describe "render/2" do
    test ":mosquitto substitutes %u/%c for tenant_id/device_id and + for the rest" do
      assert AshMqtt.Topic.render(
               "tenants/:tenant_id/devices/:device_id/streams/:stream/up",
               :mosquitto
             ) == "tenants/%u/devices/%c/streams/+/up"
    end

    test ":emqx substitutes ${username}/${clientid} for tenant_id/device_id" do
      assert AshMqtt.Topic.render(
               "tenants/:tenant_id/devices/:device_id/up",
               :emqx
             ) == "tenants/${username}/devices/${clientid}/up"
    end
  end

  describe "render/3" do
    test "only the named identity placeholders are bound" do
      pattern = "tenants/:tenant_id/devices/:device_id/up"

      assert AshMqtt.Topic.render(pattern, :mosquitto, [:tenant_id]) == "tenants/%u/devices/+/up"

      assert AshMqtt.Topic.render(pattern, :emqx, [:device_id]) ==
               "tenants/+/devices/${clientid}/up"

      assert AshMqtt.Topic.render(pattern, :emqx, []) == "tenants/+/devices/+/up"
    end

    test "identity: :certificate takes the device id from the certificate" do
      pattern = "tenants/:tenant_id/devices/:device_id/up"

      assert AshMqtt.Topic.render(pattern, :emqx, [:tenant_id, :device_id], :certificate) ==
               "tenants/${username}/devices/${cert_common_name}/up"

      assert AshMqtt.Topic.render(pattern, :mosquitto, [:device_id], :certificate) ==
               "tenants/+/devices/%u/up"

      assert_raise ArgumentError, ~r/cannot bind :tenant_id/, fn ->
        AshMqtt.Topic.render(pattern, :mosquitto, [:tenant_id, :device_id], :certificate)
      end
    end

    test "a non-identity placeholder is never bound" do
      assert AshMqtt.Topic.render("a/:stream", :emqx, [:stream]) == "a/+"
    end
  end

  describe "match_filter/1" do
    test "every variable becomes a single-level wildcard" do
      assert AshMqtt.Topic.match_filter("tenants/:tenant_id/+/up") == "tenants/+/+/up"
    end
  end

  describe "expand/2" do
    test "accepts maps and keyword lists, with atom or string keys" do
      assert AshMqtt.Topic.expand("a/:x/:y", %{"x" => 1, y: "two"}) == {:ok, "a/1/two"}
      assert AshMqtt.Topic.expand("a/:x", x: "v") == {:ok, "a/v"}
    end

    test "reports a missing variable" do
      assert AshMqtt.Topic.expand("a/:x/:y", x: "1") == {:error, {:missing_variable, :y}}
    end

    test "refuses values that would change the topic's shape" do
      for bad <- ["", "a/b", "+", "#", "x#"] do
        assert AshMqtt.Topic.expand("a/:x", x: bad) == {:error, {:invalid_variable, :x}}
      end
    end
  end

  describe "extract/2" do
    test "returns the placeholder values" do
      assert AshMqtt.Topic.extract("a/:x/b/:y", "a/1/b/2") == {:ok, %{x: "1", y: "2"}}
    end

    test "rejects topics of another shape" do
      assert AshMqtt.Topic.extract("a/:x/b", "a/1/c") == :error
      assert AshMqtt.Topic.extract("a/:x", "a/1/2") == :error
      assert AshMqtt.Topic.extract("a/:x/b", "a//b") == :error
    end
  end

  describe "matches?/2" do
    test "implements + and # wildcards" do
      assert AshMqtt.Topic.matches?("a/+/c", "a/b/c")
      refute AshMqtt.Topic.matches?("a/+/c", "a/b/c/d")
      assert AshMqtt.Topic.matches?("a/#", "a/b/c")
      assert AshMqtt.Topic.matches?("a/#", "a")
      refute AshMqtt.Topic.matches?("a/#", "b")
    end
  end
end
