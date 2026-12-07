defmodule AshMqtt.Resource.Command do
  @moduledoc """
  Compile-time record for a `command`: a request the backend sends to a
  device, which the device handles and optionally answers.

  The backend publishes on `topic` (`AshMqtt.Runtime.send_command/6`);
  the device subscribes to it. With `reply: true` the request carries an
  MQTT 5 response topic `<topic>/reply/<id>` and correlation data, and
  the device publishes its answer there.

  `AshMqtt.BrokerConfig.command_descriptors/1` gives the same data with
  every default resolved, as plain maps.
  """

  defstruct [
    :name,
    :topic,
    :reply,
    :timeout,
    :payload_format,
    :reply_format,
    :qos,
    :acl,
    __spark_metadata__: nil
  ]

  @type format :: :json | :cbor | :arrow_ipc | :opaque | :empty

  @type t :: %__MODULE__{
          name: atom(),
          topic: String.t(),
          reply: boolean() | nil,
          timeout: pos_integer() | nil,
          payload_format: format() | nil,
          reply_format: format() | nil,
          qos: 0 | 1 | 2 | nil,
          acl: :device_owned | :tenant_isolated | nil
        }
end
