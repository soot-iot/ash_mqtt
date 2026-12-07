defmodule AshMqtt.Test.Fixtures.ThingShadow do
  @moduledoc """
  Per-device shadow used by the integration suite, with declared
  attribute lists. It names no `acl`, so the suite enforces the
  section's default (`:device_owned`: a device reaches only its own
  shadow).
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

    desired_attributes [:led, :sample_rate, :label]
    reported_attributes [:led, :sample_rate, :label, :uptime_s]
  end
end
