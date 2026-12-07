defmodule AshMqtt.Resource.Transformers.ValidateDeclarations do
  @moduledoc """
  Compile-time checks for the `mqtt do … end` section.

    * every `action` names an Ash action that exists on the resource;
    * an action's payload format is one the runtime can turn into
      action input (`:json` or `:cbor`);
    * an action's ACL policy is `:tenant_isolated` or `:device_owned`;
    * `:tenant_isolated` patterns contain `:tenant_id` and
      `:device_owned` patterns contain `:device_id`.

  It changes nothing; it is a transformer rather than a verifier so
  that a violation is a compile error instead of a warning.
  """

  use Spark.Dsl.Transformer

  alias AshMqtt.Resource.{Action, Topic}
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  @action_formats [:json, :cbor]
  @action_acls [:tenant_isolated, :device_owned]

  @impl true
  def after?(_), do: true

  @impl true
  def transform(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)
    section_acl = Transformer.get_option(dsl_state, [:mqtt], :acl, :tenant_isolated)
    section_format = Transformer.get_option(dsl_state, [:mqtt], :payload_format, :json)

    dsl_state
    |> Transformer.get_entities([:mqtt])
    |> Enum.reduce_while({:ok, dsl_state}, fn entity, acc ->
      case check(entity, dsl_state, section_acl, section_format) do
        :ok -> {:cont, acc}
        {:error, path, message} -> {:halt, {:error, error(module, path, message)}}
      end
    end)
  end

  defp check(%Topic{} = topic, _dsl_state, section_acl, _section_format) do
    case AshMqtt.Acl.validate(topic.acl || section_acl, topic.pattern) do
      :ok -> :ok
      {:error, message} -> {:error, [:mqtt, :topic, topic.pattern], message}
    end
  end

  defp check(%Action{} = action, dsl_state, section_acl, section_format) do
    path = [:mqtt, :action, action.name]
    acl = action.acl || section_acl
    format = action.payload_format || section_format

    cond do
      is_nil(Ash.Resource.Info.action(dsl_state, action.name)) ->
        known =
          dsl_state |> Ash.Resource.Info.actions() |> Enum.map_join(", ", &inspect(&1.name))

        {:error, path,
         "mqtt action #{inspect(action.name)} does not match an Ash action on this resource. " <>
           "Declared actions: #{known}"}

      format not in @action_formats ->
        {:error, path,
         "mqtt action #{inspect(action.name)} has payload_format #{inspect(format)}; " <>
           "action payloads become action input and must be one of #{inspect(@action_formats)}. " <>
           "Set `payload_format:` on the action."}

      acl not in @action_acls ->
        {:error, path,
         "mqtt action #{inspect(action.name)} has acl #{inspect(acl)}; " <>
           "actions support #{inspect(@action_acls)}. Set `acl:` on the action."}

      true ->
        case AshMqtt.Acl.validate(acl, action.topic) do
          :ok -> :ok
          {:error, message} -> {:error, path, message}
        end
    end
  end

  defp error(module, path, message) do
    DslError.exception(module: module, path: path, message: message)
  end
end
