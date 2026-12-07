defmodule AshMqtt.Test.Fixtures.ThingShadow do
  @moduledoc """
  Per-device shadow used by the integration suite: `:device_owned`, so
  a device reaches only its own shadow, with declared attribute lists.
  """

  use Ash.Resource,
    domain: AshMqtt.Test.Fixtures.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshMqtt.Shadow]

  attributes do
    uuid_primary_key :id
  end

  actions do
    defaults [:read]
  end

  mqtt_shadow do
    base "tenants/:tenant_id/devices/:device_id/shadow"
    as :thing_shadow
    qos 1
    retain true
    payload_format :json
    acl :device_owned

    desired_attributes [:led, :sample_rate, :label]
    reported_attributes [:led, :sample_rate, :label, :uptime_s]
  end
end
