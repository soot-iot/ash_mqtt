defmodule AshMqtt do
  @moduledoc """
  MQTT for Ash resources.

    * `AshMqtt.Resource` — the `mqtt do … end` section: topic patterns
      with QoS, retain, payload format and ACL policy, Ash actions
      exposed at MQTT topics, and commands sent to devices.
    * `AshMqtt.Shadow` — the `mqtt_shadow do … end` section, which
      declares a device shadow and its four topics (`desired`,
      `reported`, `delta`, `get`). `AshMqtt.Runtime.ShadowListener` is
      the backend side of the protocol, over an `AshMqtt.Shadow.Store`
      the application provides.
    * `AshMqtt.BrokerConfig` — turns the declarations into grants, which
      `AshMqtt.BrokerConfig.Mosquitto` renders as an `acl_file` and
      `AshMqtt.BrokerConfig.EMQX` as an `acl.conf`
      (`AshMqtt.BrokerConfig.EMQX.Api` loads it over EMQX's REST API).
    * `AshMqtt.Runtime.Listener` — serves the declared actions: a
      message on an action topic becomes a call of the Ash action.
    * `AshMqtt.Runtime` — publish, subscribe, call actions and send
      commands by declaration, on top of `AshMqtt.Runtime.Client`, the
      MQTT 5 client.
    * `AshMqtt.Payload` — the codecs behind `payload_format`.

  Topic patterns use `:variable` placeholders. `:tenant_id` stands for
  the connected client's username and `:device_id` for its client id;
  see `AshMqtt.Topic`.
  """

  @typedoc "An MQTT topic pattern with `:variable` placeholders, e.g. `tenants/:tenant_id/devices/:device_id/up`."
  @type pattern :: String.t()
end
