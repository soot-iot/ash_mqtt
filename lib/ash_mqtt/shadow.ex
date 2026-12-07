defmodule AshMqtt.Shadow do
  @moduledoc """
  Ash resource extension that adds an `mqtt_shadow do … end` section.

  Declares a device shadow: the state the backend wants a device to
  have (`desired`), the state the device says it has (`reported`), and
  the four topics under a base pattern the two are exchanged on.

  | topic             | published by | device may | content                                        |
  |-------------------|--------------|------------|------------------------------------------------|
  | `<base>/desired`  | backend      | subscribe  | the complete desired state                     |
  | `<base>/delta`    | backend      | subscribe  | desired attributes whose reported value differs |
  | `<base>/reported` | device       | publish    | the device's complete reported state           |
  | `<base>/get`      | device       | publish    | a request to be sent the desired state          |

  The extension provides the declaration, the topics (and through
  `AshMqtt.BrokerConfig` their broker rules) and `delta/2`.
  `AshMqtt.Runtime.ShadowListener` is the backend process that speaks
  the protocol. Neither stores anything: shadow state belongs to the
  application, which hands it to the listener through an
  `AshMqtt.Shadow.Store` (in the Soot framework the state is the
  `SootCore.DeviceShadow` resource).

  ## Surface

      defmodule MyApp.Device.Shadow do
        use Ash.Resource, extensions: [AshMqtt.Shadow]

        mqtt_shadow do
          base "tenants/:tenant_id/devices/:device_id/shadow"
          as :device_shadow
          qos 1
          retain true
          payload_format :json
          acl :tenant_isolated

          desired_attributes [:led, :sample_rate, :firmware_version]
          reported_attributes [:led, :sample_rate, :firmware_version, :uptime_s]
        end
      end

  Use `AshMqtt.Shadow.Info.topics/1` to get the four expanded topics for
  use with `AshMqtt.BrokerConfig` (the renderers know to walk both
  `AshMqtt.Resource` and `AshMqtt.Shadow` declarations).

  ## ACL

  The section's `acl` applies to all four topics. Under the default,
  `:tenant_isolated`, every client of a tenant can read the desired
  state and write the reported state of every device of that tenant.
  Use `acl :device_owned` when devices must only reach their own
  shadow.
  """

  @doc """
  The part of `desired` the device has not reported: every key of
  `desired` whose value is missing from, or different in, `reported`.

  Keys are compared as strings and the result has string keys. Only
  top-level keys are compared; a nested map that differs anywhere is in
  the delta whole. Keys that are only in `reported` are not part of it.

      iex> AshMqtt.Shadow.delta(%{led: "on", rate: 5}, %{"led" => "off", "rate" => 5, "uptime" => 9})
      %{"led" => "on"}

      iex> AshMqtt.Shadow.delta(%{"led" => "on"}, %{"led" => "on"})
      %{}
  """
  @spec delta(map(), map()) :: %{String.t() => term()}
  def delta(desired, reported) when is_map(desired) and is_map(reported) do
    reported = Map.new(reported, fn {key, value} -> {to_string(key), value} end)

    for {key, value} <- desired,
        key = to_string(key),
        Map.fetch(reported, key) != {:ok, value},
        into: %{} do
      {key, value}
    end
  end

  @declaration %Spark.Dsl.Section{
    name: :mqtt_shadow,
    describe: "Device-shadow topic conventions for this resource.",
    schema: [
      base: [
        type: :string,
        required: true,
        doc:
          "Base pattern; the four shadow topics (desired/reported/delta/get) are derived from it."
      ],
      as: [
        type: :atom,
        doc: "Short name to refer to the shadow set in code or other declarations."
      ],
      qos: [type: {:one_of, [0, 1, 2]}, default: 1],
      retain: [
        type: :boolean,
        default: true,
        doc:
          "Whether `desired` and `reported` are published retained. `delta` and `get` never are."
      ],
      payload_format: [
        type: {:one_of, [:json, :cbor]},
        default: :json
      ],
      acl: [
        type: {:one_of, [:tenant_isolated, :device_owned, :public_subscribe, :public_publish]},
        default: :tenant_isolated
      ],
      desired_attributes: [
        type: {:list, :atom},
        default: [],
        doc:
          "Attributes the backend may set. When not empty, `AshMqtt.Runtime.ShadowListener` sends only these on `desired` and `delta`. Empty means any."
      ],
      reported_attributes: [
        type: {:list, :atom},
        default: [],
        doc:
          "Attributes the device may report. When not empty, `AshMqtt.Runtime.ShadowListener` drops other keys of a reported document. Empty means any."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@declaration],
    transformers: [AshMqtt.Shadow.Transformers.ValidateBase]
end
