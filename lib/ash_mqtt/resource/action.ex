defmodule AshMqtt.Resource.Action do
  @moduledoc """
  Compile-time record for an Ash action exposed at an MQTT topic.

  A message published on the topic is turned into a call of the Ash
  action by `AshMqtt.Runtime.Listener`. `reply: true` makes it
  request/response over MQTT 5 response topics and correlation data;
  `timeout` (milliseconds) bounds how long `AshMqtt.Runtime.call/6`
  waits for that reply.
  """

  defstruct [
    :name,
    :topic,
    :reply,
    :timeout,
    :payload_format,
    :qos,
    :acl,
    __spark_metadata__: nil
  ]

  @type t :: %__MODULE__{
          name: atom(),
          topic: String.t(),
          reply: boolean() | nil,
          timeout: pos_integer() | nil,
          payload_format: :json | :cbor | nil,
          qos: 0 | 1 | 2 | nil,
          acl: :tenant_isolated | :device_owned | nil
        }
end
