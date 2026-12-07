defmodule AshMqtt.Resource.Info do
  @moduledoc """
  Introspection helpers for the `mqtt do … end` section.

      AshMqtt.Resource.Info.topics(MyApp.Device)
      AshMqtt.Resource.Info.actions(MyApp.Device)
      AshMqtt.Resource.Info.commands(MyApp.Device)
      AshMqtt.Resource.Info.mqtt_qos!(MyApp.Device)

  `Spark.InfoGenerator` exposes section options as
  `mqtt_qos/1`, `mqtt_retain/1`, `mqtt_payload_format/1`, `mqtt_acl/1`
  (with `!` variants that raise on unset). The single `mqtt/1` getter
  returns every entity in the section; `topics/1`, `actions/1` and
  `commands/1` filter it by struct type.
  """

  use Spark.InfoGenerator,
    extension: AshMqtt.Resource,
    sections: [:mqtt]

  alias AshMqtt.Resource.{Action, Command, Topic}

  @doc "All `topic` entities declared on the resource."
  @spec topics(module()) :: [Topic.t()]
  def topics(resource) do
    resource |> mqtt() |> Enum.filter(&match?(%Topic{}, &1))
  end

  @doc "All `action` entities declared on the resource."
  @spec actions(module()) :: [Action.t()]
  def actions(resource) do
    resource |> mqtt() |> Enum.filter(&match?(%Action{}, &1))
  end

  @doc "All `command` entities declared on the resource."
  @spec commands(module()) :: [Command.t()]
  def commands(resource) do
    resource |> mqtt() |> Enum.filter(&match?(%Command{}, &1))
  end

  @doc "Resolve a declaration's effective QoS, falling back to the section default."
  @spec effective_qos(module(), Topic.t() | Action.t() | Command.t()) :: 0 | 1 | 2
  def effective_qos(_resource, %{qos: qos}) when qos in [0, 1, 2], do: qos
  def effective_qos(resource, _), do: mqtt_qos!(resource)

  @doc "Resolve a topic's effective retain flag."
  @spec effective_retain(module(), Topic.t()) :: boolean()
  def effective_retain(_resource, %Topic{retain: retain}) when is_boolean(retain), do: retain
  def effective_retain(resource, _), do: mqtt_retain!(resource)

  @doc "Resolve a declaration's effective payload format."
  @spec effective_payload_format(module(), Topic.t() | Action.t() | Command.t()) :: atom()
  def effective_payload_format(_resource, %{payload_format: fmt}) when not is_nil(fmt), do: fmt
  def effective_payload_format(resource, _), do: mqtt_payload_format!(resource)

  @doc """
  Resolve a command's reply format: its `reply_format`, else its payload
  format, else `:opaque` when the command itself has no payload.
  """
  @spec effective_reply_format(module(), Command.t()) :: atom()
  def effective_reply_format(_resource, %Command{reply_format: fmt}) when not is_nil(fmt), do: fmt

  def effective_reply_format(resource, %Command{} = command) do
    case effective_payload_format(resource, command) do
      :empty -> :opaque
      format -> format
    end
  end

  @doc """
  Resolve a declaration's effective ACL policy. Topics and actions fall
  back to the section default; a command is `:device_owned` unless it
  says otherwise.
  """
  @spec effective_acl(module(), Topic.t() | Action.t() | Command.t()) :: Topic.acl()
  def effective_acl(_resource, %Command{acl: acl}), do: acl || :device_owned
  def effective_acl(_resource, %{acl: acl}) when not is_nil(acl), do: acl
  def effective_acl(resource, _), do: mqtt_acl!(resource)

  @doc "Look up a topic by its `as:` short name. Returns nil when missing."
  @spec topic_by_name(module(), atom()) :: Topic.t() | nil
  def topic_by_name(resource, name) when is_atom(name) do
    resource |> topics() |> Enum.find(&(&1.as == name))
  end

  @doc "Look up an action declaration by name. Returns nil when missing."
  @spec action(module(), atom()) :: Action.t() | nil
  def action(resource, name) when is_atom(name) do
    resource |> actions() |> Enum.find(&(&1.name == name))
  end

  @doc "Look up a command declaration by name. Returns nil when missing."
  @spec command(module(), atom()) :: Command.t() | nil
  def command(resource, name) when is_atom(name) do
    resource |> commands() |> Enum.find(&(&1.name == name))
  end
end
