defmodule AshMqtt.Actor do
  @moduledoc """
  The default actor `AshMqtt.Runtime.Listener` passes to Ash actions
  invoked over MQTT.

  An MQTT message does not carry its publisher's identity; what the
  backend knows is the topic, and the generated broker ACLs decide who
  could publish there. The actor therefore only holds the placeholder
  values the action's ACL policy vouches for:

    * `:tenant_id` — set when the action topic has a `:tenant_id`
      placeholder (always the case under `:tenant_isolated`).
    * `:device_id` — set only under `:device_owned`. Under
      `:tenant_isolated` any client of the tenant may publish on any of
      the tenant's device topics, so the device segment says nothing
      about the publisher and is left `nil`.
    * `:variables` — every placeholder value of the topic, verified or
      not.
    * `:resource` / `:action` — what was invoked.

  Write policies against it (`actor(:tenant_id)`), or give the listener
  an `:actor` function to map it to your application's own actor.
  """

  defstruct [:tenant_id, :device_id, :resource, :action, variables: %{}]

  @type t :: %__MODULE__{
          tenant_id: String.t() | nil,
          device_id: String.t() | nil,
          resource: module(),
          action: atom(),
          variables: %{atom() => String.t()}
        }
end
