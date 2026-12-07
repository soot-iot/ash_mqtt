defmodule AshMqtt do
  @moduledoc """
  MQTT topic declarations for Ash resources.

  Two DSL extensions, used together or independently:

    * **Resource extension** (`AshMqtt.Resource`) — declare topic patterns,
      QoS, retain, payload format, and ACL policy on an Ash resource. The
      declarations compile to broker-specific config (Mosquitto ACL files,
      an EMQX JSON bundle) via `AshMqtt.BrokerConfig`.
    * **Shadow extension** (`AshMqtt.Shadow`) — a thin DSL that expands a
      base topic into the four conventional shadow topics
      (`desired`, `reported`, `delta`, `get`) following the AWS / Azure
      convention so existing tooling and devices interop.

  Topic patterns use `:variable` placeholders. The renderers translate
  these to broker-native template syntax (`%u` / `%c` in Mosquitto,
  `${username}` / `${clientid}` in EMQX) per `AshMqtt.Topic`.

  `AshMqtt.Runtime.Client` is a separate MQTT 5 client with
  request/reply correlation. It works on plain topics and binaries and
  does not read the DSL declarations.
  """

  @typedoc "An MQTT topic pattern with `:variable` placeholders, e.g. `tenants/:tenant_id/devices/:device_id/up`."
  @type pattern :: String.t()
end
