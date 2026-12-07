defmodule AshMqtt.Runtime.Transport do
  @moduledoc """
  Behavior every MQTT transport implements.

  The runtime client (`AshMqtt.Runtime.Client`) calls these in the
  abstract; concrete implementations are:

    * `AshMqtt.Runtime.Transport.EMQTT` — production, talks to a real
      broker via the `:emqtt` Erlang client.
    * `AshMqtt.Runtime.Transport.Test` — in-memory; records calls and
      lets tests inject incoming messages.

  ## Responsibilities

  Connect to the broker, publish/subscribe under MQTT 5 semantics, and
  forward incoming messages to the owning process as
  `{:ash_mqtt_msg, %AshMqtt.Runtime.Message{}}`.

  Connect & subscribe semantics are synchronous (`:ok | {:error, _}`); a
  subscription the broker refuses is
  `{:error, {:subscribe_refused, reason_code}}`. A QoS-0 publish returns
  `:ok` on enqueue; a QoS-1/2 publish the broker acknowledges with a
  failure reason code is `{:error, {:publish_refused, reason_code}}`.
  Whether a broker reports an unauthorized publish at all is up to the
  broker (Mosquitto and EMQX's default `deny_action = ignore` may drop
  it silently).

  ## Losing the connection

  A transport does not reconnect; the client does, by calling
  `c:connect/2` again (see `AshMqtt.Runtime.Client`). The transport has
  to tell the owner that the connection is gone, in one of two ways:

    * send it `{:ash_mqtt_disconnect, reason}`, or
    * keep the connection in a process linked to the owner and put that
      process in the transport state under the key `:pid` (a map or
      struct); the owner traps exits and takes the exit of that process
      as the loss of the connection.

  `c:disconnect/1` is also called for a connection that is already
  gone and must not raise for it.
  """

  alias AshMqtt.Runtime.Message

  @typedoc "Opaque transport state; the implementation defines its shape."
  @type state :: any()

  @callback connect(opts :: keyword(), owner :: pid()) :: {:ok, state()} | {:error, term()}

  @callback publish(state(), Message.t()) :: :ok | {:error, term()}

  @callback subscribe(state(), topic_filter :: String.t(), qos :: 0 | 1 | 2) ::
              :ok | {:error, term()}

  @callback unsubscribe(state(), topic_filter :: String.t()) :: :ok | {:error, term()}

  @callback disconnect(state()) :: :ok
end
