defmodule AshMqtt.Shadow.Store do
  @moduledoc """
  Where `AshMqtt.Runtime.ShadowListener` keeps shadow state.

  `ash_mqtt` speaks the shadow protocol; it does not own a table. The
  application implements this behaviour over whatever holds its shadow
  state (for the Soot framework that is `SootCore.DeviceShadow`).

  Both callbacks get the resource that declares the `mqtt_shadow`
  section and the placeholder values of the topic the message arrived
  on, e.g. `%{tenant_id: "acme", device_id: "d1"}`. Those values are
  what the broker ACL vouches for: under `acl :device_owned` the
  `:device_id` is the publishing client, under `:tenant_isolated` only
  the `:tenant_id` is.

  The returned state is a map with the two documents, `:desired` and
  `:reported`, each a map keyed by attribute name (strings or atoms).
  A device the store has never heard of can be answered with
  `{:error, reason}` to drop the message, or with empty documents.
  """

  @type vars :: %{atom() => String.t()}
  @type state :: %{desired: map(), reported: map()}

  @doc "The stored documents of one device's shadow."
  @callback fetch(resource :: module(), vars()) :: {:ok, state()} | {:error, term()}

  @doc """
  Replace the reported document of one device's shadow with `reported`
  (string keys, as decoded from the device's message) and return the
  state afterwards.
  """
  @callback put_reported(resource :: module(), vars(), reported :: map()) ::
              {:ok, state()} | {:error, term()}
end
