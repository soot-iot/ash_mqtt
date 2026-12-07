defmodule AshMqtt.Shadow.Transformers.ValidateBase do
  @moduledoc """
  Compile-time check that the shadow `base` pattern has the placeholder
  its ACL policy isolates on (`:tenant_id` for `:tenant_isolated`,
  `:device_id` for `:device_owned`).
  """

  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def after?(_), do: true

  @impl true
  def transform(dsl_state) do
    base = Transformer.get_option(dsl_state, [:mqtt_shadow], :base)
    acl = Transformer.get_option(dsl_state, [:mqtt_shadow], :acl, :tenant_isolated)

    with true <- is_binary(base),
         {:error, message} <- AshMqtt.Acl.validate(acl, base) do
      {:error,
       Spark.Error.DslError.exception(
         module: Transformer.get_persisted(dsl_state, :module),
         path: [:mqtt_shadow, :base],
         message: message
       )}
    else
      _ -> {:ok, dsl_state}
    end
  end
end
