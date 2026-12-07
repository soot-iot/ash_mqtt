defmodule AshMqtt.Runtime do
  @moduledoc """
  Use the `mqtt do … end` declarations of a resource at runtime, on top
  of an `AshMqtt.Runtime.Client`.

      # A declared topic: expands the pattern, encodes per the declared
      # payload_format, publishes with the declared qos and retain.
      :ok =
        AshMqtt.Runtime.publish(client, MyApp.Device, :events_out,
          %{tenant_id: "acme", device_id: "d1"}, %{"temp" => 21.5})

      # Receive a declared topic, decoded.
      :ok =
        AshMqtt.Runtime.subscribe(client, MyApp.Device, :events_out,
          fn payload, vars, _message -> store(vars.device_id, payload) end)

      # Invoke a declared action that `AshMqtt.Runtime.Listener` serves
      # somewhere else. Waits for the reply when the action is `reply: true`.
      {:ok, config} =
        AshMqtt.Runtime.call(client, MyApp.Device, :read_config,
          %{tenant_id: "acme", device_id: "d1"})

      # Send a declared command to a device and wait for its answer.
      {:ok, config} =
        AshMqtt.Runtime.send_command(backend_client, MyApp.Device, :read_config,
          %{tenant_id: "acme", device_id: "d1"})

  Topics are looked up by their `as:` name, actions and commands by
  their name. The client has to be allowed to use the topic by the
  broker.
  """

  require Logger

  alias AshMqtt.{Payload, Topic}
  alias AshMqtt.Resource.Info
  alias AshMqtt.Runtime.{Client, Message}

  @type vars :: map() | keyword()

  @doc """
  Publish `payload` on the declared topic `name` of `resource`.

  The declared (or section-default) `qos`, `retain` and `payload_format`
  apply; `opts` may override `:qos` and `:retain`.
  """
  @spec publish(Client.t(), module(), atom(), vars(), term(), keyword()) :: :ok | {:error, term()}
  def publish(client, resource, name, vars, payload, opts \\ []) do
    with {:ok, topic} <- fetch_topic(resource, name),
         {:ok, concrete} <- Topic.expand(topic.pattern, vars),
         format = Info.effective_payload_format(resource, topic),
         {:ok, body} <- Payload.encode(format, payload) do
      Client.publish(client, concrete, body,
        qos: Keyword.get_lazy(opts, :qos, fn -> Info.effective_qos(resource, topic) end),
        retain: Keyword.get_lazy(opts, :retain, fn -> Info.effective_retain(resource, topic) end),
        content_type: Payload.content_type(format)
      )
    end
  end

  @doc """
  Subscribe to the declared topic `name` of `resource` and call
  `handler.(decoded_payload, vars, message)` for every message.

  By default the subscription covers every value of every placeholder.
  Pass `vars:` to pin some of them (`vars: %{tenant_id: "acme"}`
  subscribes to `tenants/acme/devices/+/up`). Messages whose payload
  does not decode are logged and dropped.
  """
  @spec subscribe(
          Client.t(),
          module(),
          atom(),
          (term(), %{atom() => String.t()}, Message.t() -> any()),
          keyword()
        ) :: :ok | {:error, term()}
  def subscribe(client, resource, name, handler, opts \\ []) when is_function(handler, 3) do
    with {:ok, topic} <- fetch_topic(resource, name),
         {:ok, filter} <- filter(topic.pattern, Keyword.get(opts, :vars, %{})) do
      format = Info.effective_payload_format(resource, topic)

      Client.dispatch(
        client,
        filter,
        fn %Message{} = message -> deliver(topic.pattern, format, message, handler) end,
        qos: Info.effective_qos(resource, topic)
      )
    end
  end

  defp deliver(pattern, format, message, handler) do
    with {:ok, vars} <- Topic.extract(pattern, message.topic),
         {:ok, payload} <- Payload.decode(format, message.payload) do
      handler.(payload, vars, message)
      :ok
    else
      other ->
        Logger.warning(
          "ash_mqtt dropped a message on #{message.topic} that does not fit the " <>
            "declaration: #{inspect(other)}"
        )

        :ok
    end
  end

  @doc """
  Invoke the declared action `name` of `resource` over MQTT.

  `vars` fills the topic placeholders, `input` (a map) is the action
  input. For a `reply: true` action this waits up to the declared
  `timeout` (override with `timeout:`) and returns `{:ok, result}` or
  `{:error, {:action_failed, error}}` with the error map the listener
  replied with. For other actions it returns `:ok` once the request is
  published.
  """
  @spec call(Client.t(), module(), atom(), vars(), map(), keyword()) ::
          :ok | {:ok, term()} | {:error, term()}
  def call(client, resource, name, vars, input \\ %{}, opts \\ []) when is_map(input) do
    with {:ok, action} <- fetch_action(resource, name),
         {:ok, topic} <- Topic.expand(action.topic, vars),
         format = Info.effective_payload_format(resource, action),
         {:ok, body} <- Payload.encode(format, input) do
      publish_opts = [
        qos: Info.effective_qos(resource, action),
        content_type: Payload.content_type(format)
      ]

      if action.reply do
        timeout = Keyword.get(opts, :timeout, action.timeout)
        request(client, topic, format, [payload: body, timeout: timeout] ++ publish_opts)
      else
        Client.publish(client, topic, body, publish_opts)
      end
    end
  end

  @doc """
  Send the declared command `name` of `resource` to a device.

  `vars` fills the topic placeholders and so names the device
  (`%{tenant_id: "acme", device_id: "d1"}`); `payload` is encoded with
  the command's `payload_format` (leave it `nil` for `:empty`).

  For a command without `reply: true` this returns `:ok` once the
  command is published; with QoS 1 or 2 that means the broker took it,
  not that a device was listening.

  For a `reply: true` command the request carries the response topic
  `<command topic>/reply/<id>` and correlation data. The call waits up
  to the declared `timeout` (override with `timeout:`) and returns:

    * `{:ok, reply}` — the device's reply, decoded with the command's
      `reply_format`. What a reply means, including how a device
      reports a failure, is up to the device.
    * `{:error, :timeout}` — no reply in time: the device is offline,
      does not handle the command, or was too slow.
    * `{:error, {:invalid_reply, detail, message}}` — a reply arrived
      but is not in the reply format; `message` is the raw
      `AshMqtt.Runtime.Message`.

  The client has to be a backend client: under the generated ACLs only
  `:backend_users` may publish commands and read replies.
  """
  @spec send_command(Client.t(), module(), atom(), vars(), term(), keyword()) ::
          :ok | {:ok, term()} | {:error, term()}
  def send_command(client, resource, name, vars, payload \\ nil, opts \\ []) do
    with {:ok, command} <- fetch_command(resource, name),
         {:ok, topic} <- Topic.expand(command.topic, vars),
         format = Info.effective_payload_format(resource, command),
         {:ok, body} <- Payload.encode(format, payload) do
      publish_opts = [
        qos: Info.effective_qos(resource, command),
        content_type: Payload.content_type(format)
      ]

      if command.reply do
        timeout = Keyword.get(opts, :timeout, command.timeout)
        reply_format = Info.effective_reply_format(resource, command)
        invoke_opts = [payload: body, timeout: timeout] ++ publish_opts
        command_request(client, topic, reply_format, invoke_opts)
      else
        Client.publish(client, topic, body, publish_opts)
      end
    end
  end

  defp command_request(client, topic, reply_format, invoke_opts) do
    with {:ok, %Message{} = reply} <- Client.invoke(client, topic, invoke_opts) do
      decode_reply(reply_format, reply)
    end
  end

  defp decode_reply(format, %Message{} = reply) do
    case Payload.decode(format, reply.payload) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, {:invalid_payload, detail}} -> {:error, {:invalid_reply, detail, reply}}
      {:error, other} -> {:error, other}
    end
  end

  defp request(client, topic, format, invoke_opts) do
    with {:ok, %Message{payload: reply}} <- Client.invoke(client, topic, invoke_opts),
         {:ok, decoded} <- Payload.decode(format, reply) do
      unwrap_reply(decoded)
    end
  end

  defp unwrap_reply(%{"ok" => true} = reply), do: {:ok, Map.get(reply, "result")}
  defp unwrap_reply(%{"ok" => false} = reply), do: {:error, {:action_failed, reply["error"]}}
  defp unwrap_reply(other), do: {:error, {:unexpected_reply, other}}

  # sobelow_skip ["DOS.StringToAtom"]
  defp filter(pattern, vars) do
    pinned = Map.new(vars, fn {k, v} -> {to_string(k), v} end)

    pattern
    |> String.split("/")
    |> Enum.reduce_while([], fn
      ":" <> name, acc ->
        case Map.fetch(pinned, name) do
          {:ok, value} -> pin(String.to_atom(name), value, acc)
          :error -> {:cont, ["+" | acc]}
        end

      segment, acc ->
        {:cont, [segment | acc]}
    end)
    |> case do
      {:error, _} = err -> err
      segments -> {:ok, segments |> Enum.reverse() |> Enum.join("/")}
    end
  end

  defp pin(key, value, acc) do
    value = to_string(value)

    if value == "" or String.contains?(value, ["/", "+", "#"]),
      do: {:halt, {:error, {:invalid_variable, key}}},
      else: {:cont, [value | acc]}
  end

  defp fetch_topic(resource, name) do
    case Enum.find(AshMqtt.BrokerConfig.topics(resource), &(&1.as == name)) do
      nil -> {:error, {:unknown_topic, resource, name}}
      topic -> {:ok, topic}
    end
  end

  defp fetch_action(resource, name) do
    case Enum.find(AshMqtt.BrokerConfig.actions(resource), &(&1.name == name)) do
      nil -> {:error, {:unknown_action, resource, name}}
      action -> {:ok, action}
    end
  end

  defp fetch_command(resource, name) do
    case Enum.find(AshMqtt.BrokerConfig.commands(resource), &(&1.name == name)) do
      nil -> {:error, {:unknown_command, resource, name}}
      command -> {:ok, command}
    end
  end
end
