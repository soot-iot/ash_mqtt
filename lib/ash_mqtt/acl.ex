defmodule AshMqtt.Acl do
  @moduledoc false
  # Shared compile-time check: a policy that promises isolation has to
  # have the placeholder it isolates on, otherwise the generated rule
  # would be open to every client.

  @spec validate(atom(), String.t()) :: :ok | {:error, String.t()}
  def validate(:tenant_isolated, pattern),
    do: require_variable(pattern, :tenant_id, :tenant_isolated)

  def validate(:device_owned, pattern), do: require_variable(pattern, :device_id, :device_owned)
  def validate(_public, _pattern), do: :ok

  defp require_variable(pattern, variable, policy) do
    if variable in AshMqtt.Topic.variables(pattern) do
      :ok
    else
      {:error,
       "acl #{inspect(policy)} needs a `:#{variable}` placeholder in the topic pattern, " <>
         "but #{inspect(pattern)} has none. Without it the broker rule would apply to every client."}
    end
  end
end
