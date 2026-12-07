defmodule AshMqtt.Runtime.Listener do
  @moduledoc """
  Serves the `action` declarations of a list of resources: subscribes to
  every action topic, turns each incoming message into a call of the
  named Ash action, and publishes the result for `reply: true` actions.

      children = [
        {AshMqtt.Runtime.Listener,
         resources: [MyApp.Device],
         transport: AshMqtt.Runtime.Transport.EMQTT,
         transport_opts: [host: ~c"broker.example.com", username: "backend", ...]}
      ]

  The listener's broker user needs access to the action topics of all
  tenants and to the reply topics (see the `:backend_users` option of
  the broker-config renderers).

  ## Options

    * `:resources` — resources whose actions to serve (required).
    * `:client` — an already running `AshMqtt.Runtime.Client` to use.
      Without it the listener starts its own from `:transport`,
      `:transport_opts` and `:reconnect` (see
      `AshMqtt.Runtime.Client.start_link/1`).
    * `:actor` — `(AshMqtt.Actor.t(), AshMqtt.Runtime.Message.t() -> term())`,
      maps the default actor to the actor passed to Ash.
    * `:tenant` — `(AshMqtt.Actor.t(), AshMqtt.Runtime.Message.t() -> term())`,
      the Ash tenant. By default the `:tenant_id` placeholder for a
      resource with multitenancy, `nil` otherwise.
    * `:share_group` — name of an MQTT 5 shared-subscription group to
      subscribe under, so that several listeners split the requests
      between them. Default `false`: ordinary subscriptions. See
      "Several listeners" below before setting it.
    * `:name` — GenServer name registration.

  ## How a message becomes an action call

    1. The topic is matched against the declared pattern; its
       placeholder values are the *topic variables*.
    2. The payload is decoded with the action's `payload_format`. It
       must be a map (an empty payload counts as an empty map).
    3. Every topic variable that the action accepts as an argument or
       attribute is put into the input, overriding a payload key of
       the same name: the broker ACL vouches for the topic, nothing
       vouches for the payload.
    4. The Ash action runs with `authorize?: true`, the actor (see
       `AshMqtt.Actor`) and the tenant.

       | action type | call                                                        |
       |-------------|-------------------------------------------------------------|
       | `:create`   | `Ash.create/2`                                              |
       | `:read`     | `Ash.read/2`                                                |
       | `:update`   | `Ash.get/3` by primary key, then `Ash.update/2`             |
       | `:destroy`  | `Ash.get/3` by primary key, then `Ash.destroy/2`            |
       | `:action`   | `Ash.run_action/2`                                          |

       For `:update` and `:destroy` the primary key is taken from the
       topic variables or, failing that, the payload, and removed from
       the input.

  ## Replies

  For a `reply: true` action whose request carries an MQTT 5 response
  topic, the outcome is published there with the request's correlation
  data, encoded in the action's payload format:

      {"ok": true,  "result": ...}
      {"ok": false, "error": {"class": "invalid", "errors": [{"message": "...", "field": "..."}]}}

  Records are rendered as a map of their public attributes. `class` is
  the Ash error class (`invalid`, `forbidden`, `framework`, `unknown`)
  or `bad_request` when the message could not be turned into input;
  details are only included for `invalid` and `bad_request`.

  The response topic must be `<request topic>/reply/<one segment>`,
  which is what the generated broker ACLs open up. Requests naming any
  other response topic are executed but not answered, so a client
  cannot make the backend publish to a topic of its choosing.

  Each message is handled in its own task; there is no ordering
  guarantee between messages.

  ## Several listeners

  By default a listener subscribes to the plain action topic filters.
  Every listener on a broker then gets every request, so with a
  listener on each of several backend nodes an action runs once per
  node.

  To run each request once, give all of them the same `:share_group`.
  They then subscribe with MQTT 5 shared subscriptions,
  `$share/<share_group>/<action topic filter>`, and the broker picks
  one member of the group for each request. Listeners with different
  groups each get every request.

  The broker has to support shared subscriptions (EMQX and Mosquitto 2
  do) and has to allow the listener's user the `$share/...`
  subscription; the `:backend_users` rules of both ACL renderers do.

  Sharing is off by default because a share group is only as safe as
  the broker's check on who may join it:

    * **EMQX** authorizes a shared subscription against the generated
      rules when the client subscribes and refuses a device. Any group
      name will do.
    * **Mosquitto** (up to 2.1 with an `acl_file`) does not check
      subscriptions at all, only deliveries. Any authenticated client
      can join a group whose name it knows; it receives nothing, but
      the requests the broker assigns to it are not given to another
      member, so they go unanswered. On Mosquitto the group name is
      therefore a secret: use a long random string from the backend's
      configuration (the same on every node), never a name a device
      could guess, or leave sharing off and run one listener.

  ## Connection loss

  The client reconnects and subscribes again by itself (see
  `AshMqtt.Runtime.Client`), so a listener survives a broker restart;
  requests published while it was away are not served. If the client
  process dies the listener stops with it, so that a supervisor
  restarts the pair.
  """

  use GenServer
  require Logger

  alias AshMqtt.{Actor, BrokerConfig, Payload, Topic}
  alias AshMqtt.Resource.{Action, Info}
  alias AshMqtt.Runtime.{Client, Message}

  @type reply :: :noreply | {:reply, binary(), keyword()}

  @doc "Start a listener. See the module documentation for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.fetch(opts, :name) do
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts)
    end
  end

  @doc "The `AshMqtt.Runtime.Client` the listener serves through."
  @spec client(GenServer.server()) :: Client.t()
  def client(listener), do: GenServer.call(listener, :client)

  @doc """
  The topic filters a listener subscribes to for a list of resources,
  with the resource and action each one serves.
  """
  @spec subscriptions([module()]) :: [{String.t(), module(), Action.t()}]
  def subscriptions(resources) do
    for resource <- resources, action <- BrokerConfig.actions(resource) do
      {Topic.match_filter(action.topic), resource, action}
    end
  end

  @impl true
  def init(opts) do
    resources = Keyword.fetch!(opts, :resources)
    handle_opts = Keyword.take(opts, [:actor, :tenant])

    share =
      case Keyword.get(opts, :share_group, false) do
        false -> nil
        nil -> nil
        group when is_binary(group) -> group
      end

    with {:ok, client} <- fetch_client(opts),
         {:ok, tasks} <- Task.Supervisor.start_link(),
         :ok <- subscribe_all(client, tasks, resources, share, handle_opts) do
      # A client the listener started is linked to it. One it was given
      # is not: without its subscriptions the listener serves nothing.
      monitor = Process.monitor(GenServer.whereis(client) || self())
      {:ok, %{client: client, tasks: tasks, monitor: monitor}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:client, _from, state), do: {:reply, state.client, state}

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state) do
    {:stop, {:shutdown, {:client_down, reason}}, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp fetch_client(opts) do
    case Keyword.fetch(opts, :client) do
      {:ok, client} ->
        {:ok, client}

      :error ->
        Client.start_link(Keyword.take(opts, [:transport, :transport_opts, :reconnect]))
    end
  end

  defp subscribe_all(client, tasks, resources, share, handle_opts) do
    resources
    |> subscriptions()
    |> Enum.reduce_while(:ok, fn {filter, resource, action}, :ok ->
      handler = handler(client, tasks, resource, action, handle_opts)

      dispatch_opts = [qos: Info.effective_qos(resource, action), share: share]

      case Client.dispatch(client, filter, handler, dispatch_opts) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:subscribe_failed, filter, reason}}}
      end
    end)
  end

  # Runs in the client process; the action itself runs in a task so a
  # slow action does not hold up the connection.
  defp handler(client, tasks, resource, action, handle_opts) do
    fn %Message{} = message ->
      Task.Supervisor.start_child(tasks, fn ->
        serve(client, resource, action, message, handle_opts)
      end)

      :ok
    end
  end

  defp serve(client, resource, action, message, handle_opts) do
    case handle_message(resource, action, message, handle_opts) do
      {:reply, body, opts} ->
        with {:error, reason} <- Client.publish(client, message.response_topic, body, opts) do
          Logger.warning(
            "ash_mqtt could not publish the reply to #{message.response_topic}: #{inspect(reason)}"
          )
        end

      :noreply ->
        :ok
    end
  end

  @doc """
  Run the Ash action for one incoming message and build the reply.

  This is the whole of the listener's per-message work without the MQTT
  connection; `opts` takes `:actor` and `:tenant`. Returns `:noreply`,
  or `{:reply, body, publish_opts}` to be published on the message's
  response topic.
  """
  @spec handle_message(module(), Action.t(), Message.t(), keyword()) :: reply()
  def handle_message(resource, %Action{} = action, %Message{} = message, opts \\ []) do
    format = Info.effective_payload_format(resource, action)

    outcome =
      try do
        with {:ok, vars} <- extract(action, message),
             {:ok, payload} <- decode(format, message.payload) do
          run(resource, action, vars, payload, message, opts)
        end
      rescue
        error -> {:error, error}
      end

    if match?({:error, _}, outcome) do
      log_failure(resource, action, message, outcome)
    end

    reply(resource, action, format, message, outcome)
  end

  defp extract(action, message) do
    case Topic.extract(action.topic, message.topic) do
      {:ok, vars} -> {:ok, vars}
      :error -> {:error, {:bad_request, "topic does not match #{action.topic}"}}
    end
  end

  defp decode(_format, empty) when empty in ["", nil], do: {:ok, %{}}

  defp decode(format, body) do
    case Payload.decode(format, body) do
      {:ok, %{} = map} ->
        {:ok, Map.new(map, fn {k, v} -> {to_string(k), v} end)}

      {:ok, _other} ->
        {:error, {:bad_request, "payload must be a map"}}

      {:error, {:invalid_payload, detail}} ->
        {:error, {:bad_request, "invalid payload: #{detail}"}}

      {:error, other} ->
        {:error, {:bad_request, inspect(other)}}
    end
  end

  # ─── invoking Ash ─────────────────────────────────────────────────────

  defp run(resource, action, vars, payload, message, opts) do
    ash_action = Ash.Resource.Info.action(resource, action.name)
    policy = Info.effective_acl(resource, action)
    bound = BrokerConfig.bind_for(policy, action.topic)

    default_actor = %Actor{
      tenant_id: if(:tenant_id in bound, do: vars[:tenant_id]),
      device_id: if(:device_id in bound, do: vars[:device_id]),
      resource: resource,
      action: action.name,
      variables: vars
    }

    actor =
      case Keyword.fetch(opts, :actor) do
        {:ok, fun} when is_function(fun, 2) -> fun.(default_actor, message)
        :error -> default_actor
      end

    tenant =
      case Keyword.fetch(opts, :tenant) do
        {:ok, fun} when is_function(fun, 2) -> fun.(default_actor, message)
        :error -> default_tenant(resource, vars)
      end

    ash_opts = [actor: actor, tenant: tenant, authorize?: true]
    input = merge_variables(resource, ash_action, payload, vars)

    invoke(ash_action.type, resource, ash_action, input, vars, ash_opts)
  end

  defp default_tenant(resource, vars) do
    if Ash.Resource.Info.multitenancy_strategy(resource), do: vars[:tenant_id]
  end

  defp merge_variables(resource, ash_action, payload, vars) do
    accepted = Ash.Resource.Info.action_inputs(resource, ash_action.name)

    Enum.reduce(vars, payload, fn {name, value}, acc ->
      if MapSet.member?(accepted, name), do: Map.put(acc, Atom.to_string(name), value), else: acc
    end)
  end

  defp invoke(:create, resource, ash_action, input, _vars, ash_opts) do
    resource
    |> Ash.Changeset.for_create(ash_action.name, input, ash_opts)
    |> Ash.create()
  end

  defp invoke(:read, resource, ash_action, input, _vars, ash_opts) do
    resource
    |> Ash.Query.for_read(ash_action.name, input, ash_opts)
    |> Ash.read()
  end

  defp invoke(:action, resource, ash_action, input, _vars, ash_opts) do
    resource
    |> Ash.ActionInput.for_action(ash_action.name, input, ash_opts)
    |> Ash.run_action()
    |> case do
      :ok -> {:ok, nil}
      other -> other
    end
  end

  defp invoke(type, resource, ash_action, input, vars, ash_opts)
       when type in [:update, :destroy] do
    with {:ok, key, input} <- take_primary_key(resource, input, vars),
         {:ok, record} <- Ash.get(resource, key, ash_opts) do
      case type do
        :update ->
          record
          |> Ash.Changeset.for_update(ash_action.name, input, ash_opts)
          |> Ash.update()

        :destroy ->
          record
          |> Ash.Changeset.for_destroy(ash_action.name, input, ash_opts)
          |> Ash.destroy(return_destroyed?: true)
      end
    end
  end

  defp take_primary_key(resource, input, vars) do
    resource
    |> Ash.Resource.Info.primary_key()
    |> Enum.reduce_while({:ok, %{}, input}, fn field, {:ok, key, input} ->
      name = Atom.to_string(field)

      case Map.get(vars, field) || Map.get(input, name) do
        nil ->
          {:halt, {:error, {:bad_request, "missing primary key #{name}"}}}

        value ->
          {:cont, {:ok, Map.put(key, field, value), Map.delete(input, name)}}
      end
    end)
  end

  # ─── replies ──────────────────────────────────────────────────────────

  defp reply(_resource, %Action{reply: reply?}, _format, _message, _outcome) when reply? != true,
    do: :noreply

  defp reply(_resource, _action, _format, %Message{response_topic: nil}, _outcome), do: :noreply

  defp reply(resource, action, format, %Message{} = message, outcome) do
    if valid_response_topic?(message) do
      body =
        case outcome do
          {:ok, result} -> %{"ok" => true, "result" => render(result)}
          {:error, error} -> %{"ok" => false, "error" => render_error(error)}
        end

      {:ok, encoded} = Payload.encode(format, body)

      {:reply, encoded,
       [
         qos: Info.effective_qos(resource, action),
         content_type: Payload.content_type(format),
         correlation_data: message.correlation_data
       ]}
    else
      Logger.warning(
        "ash_mqtt not replying to #{message.topic}: response topic " <>
          "#{inspect(message.response_topic)} is not <request topic>/reply/<id>"
      )

      :noreply
    end
  end

  defp valid_response_topic?(%Message{topic: topic, response_topic: response_topic}) do
    prefix = topic <> "/reply/"

    if String.starts_with?(response_topic, prefix) do
      id = String.replace_prefix(response_topic, prefix, "")
      id != "" and not String.contains?(id, ["/", "+", "#"])
    else
      false
    end
  end

  defp render(%Ash.NotLoaded{}), do: nil
  defp render(%Ash.ForbiddenField{}), do: nil

  defp render(%struct{} = value) do
    cond do
      Ash.Resource.Info.resource?(struct) ->
        struct
        |> Ash.Resource.Info.public_attributes()
        |> Map.new(fn attribute ->
          {Atom.to_string(attribute.name), render(Map.get(value, attribute.name))}
        end)

      String.Chars.impl_for(value) ->
        to_string(value)

      true ->
        value |> Map.from_struct() |> render()
    end
  end

  defp render(map) when is_map(map), do: Map.new(map, fn {k, v} -> {render_key(k), render(v)} end)
  defp render(list) when is_list(list), do: Enum.map(list, &render/1)
  defp render(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> render()
  defp render(value) when is_boolean(value) or is_nil(value), do: value
  defp render(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp render(value) when is_number(value) or is_binary(value), do: value
  defp render(other), do: inspect(other)

  defp render_key(key) when is_binary(key), do: key
  defp render_key(key) when is_atom(key), do: Atom.to_string(key)
  defp render_key(key), do: inspect(key)

  defp render_error({:bad_request, message}) do
    %{"class" => "bad_request", "errors" => [%{"message" => message}]}
  end

  defp render_error(error) do
    case Ash.Error.to_error_class(error) do
      %Ash.Error.Invalid{errors: errors} ->
        %{"class" => "invalid", "errors" => Enum.map(errors, &render_invalid/1)}

      %{class: class} when class in [:forbidden, :framework, :unknown] ->
        %{"class" => Atom.to_string(class), "errors" => []}

      _ ->
        %{"class" => "unknown", "errors" => []}
    end
  end

  defp render_invalid(error) do
    base = %{"message" => Exception.message(error)}

    case error do
      %{field: field} when not is_nil(field) -> Map.put(base, "field", to_string(field))
      _ -> base
    end
  end

  defp log_failure(resource, action, message, {:error, error}) do
    detail =
      case error do
        {:bad_request, reason} -> reason
        %{__exception__: true} = exception -> Exception.message(exception)
        other -> inspect(other)
      end

    Logger.warning(
      "ash_mqtt action #{inspect(resource)}.#{action.name} failed for #{message.topic}: #{detail}"
    )
  end
end
