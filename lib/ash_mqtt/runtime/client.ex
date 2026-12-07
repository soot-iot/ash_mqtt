defmodule AshMqtt.Runtime.Client do
  @moduledoc """
  GenServer that owns an MQTT transport, tracks pending request/reply
  correlations, and routes incoming messages to dispatcher handlers.

  ## Use

      {:ok, client} =
        AshMqtt.Runtime.Client.start_link(
          transport: AshMqtt.Runtime.Transport.EMQTT,
          transport_opts: [host: ~c"broker.example.com", ...]
        )

      # Fire-and-forget publish
      :ok = AshMqtt.Runtime.Client.publish(client, "tenants/acme/devices/d1/cmd", payload)

      # Request/response over MQTT 5 correlation
      {:ok, reply} =
        AshMqtt.Runtime.Client.invoke(client, "tenants/acme/devices/d1/cmd/read_config",
          payload: <<>>,
          timeout: 5_000)

      # Server-side dispatcher
      :ok =
        AshMqtt.Runtime.Client.dispatch(client, "tenants/+/devices/+/cmd/reboot",
          fn msg -> handle_reboot(msg) end)

  The client works on plain topics and binaries. `AshMqtt.Runtime`
  layers the DSL declarations on top of it (topic expansion, payload
  encoding, declared QoS/retain/timeout), and
  `AshMqtt.Runtime.Listener` serves declared actions through it.

  ## Reply correlation

  `invoke/3` allocates a fresh correlation id (16 random bytes), generates
  a unique response topic, subscribes to that response topic before
  publishing, and waits for either the matching reply or the timeout.

  The response topic defaults to `<request topic>/reply/<correlation_hex>`.
  That is the subtopic the broker-config renderers open up for an
  `action ..., reply: true` declaration, so replies pass the generated
  ACLs. Pass `:reply_prefix` to `start_link/1` to use
  `<reply_prefix>/<correlation_hex>` instead; the broker ACL for that
  prefix is then yours to provide.

  Replies arriving for a known correlation id are routed back to the
  caller. Replies arriving after timeout are silently dropped.

  ## Dispatcher handlers

  Handlers are functions of one argument (the incoming
  `AshMqtt.Runtime.Message`). The handler may return:

    * `:ok` / `nil` — no reply.
    * `{:reply, body}` — publish `body` to the request's
      `response_topic` with the same correlation_data.
    * `{:reply, body, opts}` — same, with `:qos` / `:content_type`
      forwarded to the publish.

  If the request had no `response_topic`, replies are dropped with a
  log warning.

  ## Shared subscriptions

  `dispatch/4` with `share: "group"` subscribes to
  `$share/group/<filter>` (an MQTT 5 shared subscription): the broker
  hands each matching message to one of the clients subscribed under
  that group instead of to all of them. Messages still arrive on their
  ordinary topic and are routed to the handler by `<filter>`.

  ## Reconnecting

  When the connection drops the client connects again, with a delay
  that starts at 500 ms and doubles up to 30 s (plus up to 25 %
  jitter), until it succeeds. It then subscribes again to everything
  that was set up with `dispatch/4`, so handlers, and with them
  `AshMqtt.Runtime.subscribe/5` and `AshMqtt.Runtime.Listener`, keep
  working across a broker restart without being restarted themselves.

  While the connection is down:

    * `publish/4`, `invoke/3` and `dispatch/4` return
      `{:error, :disconnected}`; nothing is queued.
    * `invoke/3` calls that were waiting for a reply return
      `{:error, :disconnected}`.
    * `connected?/1` is `false`.

  Every connection is a new MQTT session unless the transport options
  say otherwise, so messages published while the client was away are
  not delivered afterwards (retained messages are).

  If the broker refuses one of the subscriptions after a reconnect
  (the ACL changed, say) the client stops with
  `{:resubscribe_refused, filter, reason}` rather than run without it.

  `reconnect: false` turns this off: the client then stops with
  `{:shutdown, {:disconnected, reason}}` when the connection drops, and
  it is up to its supervisor to start a new one.
  """

  use GenServer
  require Logger

  alias AshMqtt.Runtime.Message

  defmodule State do
    @moduledoc false
    defstruct [
      :transport_mod,
      :transport_opts,
      :transport,
      :reply_prefix,
      :reconnect,
      status: :connected,
      attempt: 0,
      pending: %{},
      handlers: %{}
    ]
  end

  @type t :: GenServer.server()

  @default_reconnect [initial: 500, max: 30_000]

  # ─── client API ───────────────────────────────────────────────────────

  @doc """
  Start a client.

  Required:
    * `:transport` — module implementing `AshMqtt.Runtime.Transport`.
    * `:transport_opts` — keyword forwarded to the transport's
      `connect/2`.

  Optional:
    * `:reply_prefix` — base used to derive per-request reply topics
      (`<reply_prefix>/<correlation_hex>`). Default: none, replies go to
      `<request topic>/reply/<correlation_hex>`.
    * `:reconnect` — `false`, or a keyword with `:initial` and `:max`
      delay in milliseconds (default `#{inspect(@default_reconnect)}`).
      See "Reconnecting" in the module documentation.
    * `:name` — GenServer name registration.

  The first connection is made here: `start_link/1` fails when the
  broker cannot be reached or refuses the client.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name)

    if name,
      do: GenServer.start_link(__MODULE__, opts, name: name),
      else: GenServer.start_link(__MODULE__, opts)
  end

  @doc "Publish a message; fire and forget."
  @spec publish(t(), String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def publish(server, topic, payload, opts \\ []) do
    GenServer.call(server, {:publish, Message.new(topic, payload, opts)})
  end

  @doc """
  Publish a message and wait for a reply correlated by MQTT 5
  correlation-data.

  Options:
    * `:payload` — request payload (default `<<>>`).
    * `:timeout` — milliseconds to wait (default 5_000).
    * `:qos` / `:content_type` — forwarded to the publish.

  Returns `{:ok, %Message{}}` (the reply), `{:error, :timeout}`, or
  `{:error, :disconnected}` when the connection is down or drops while
  waiting.
  """
  @spec invoke(t(), String.t(), keyword()) :: {:ok, Message.t()} | {:error, term()}
  def invoke(server, topic, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    GenServer.call(server, {:invoke, topic, opts}, timeout + 500)
  end

  @doc """
  Subscribe to a topic filter and route incoming messages to `handler`.

  Options:
    * `:qos` — subscription QoS (default 1).
    * `:share` — a group name; subscribes to `$share/<group>/<filter>`
      so that only one client of the group gets each message.

  Returns `{:error, {:subscribe_refused, reason_code}}` when the broker
  refuses the subscription (for example for lack of permission). The
  subscription is restored after a reconnect.
  """
  @spec dispatch(t(), String.t(), (Message.t() -> any()), keyword()) :: :ok | {:error, term()}
  def dispatch(server, topic_filter, handler, opts \\ []) when is_function(handler, 1) do
    qos = Keyword.get(opts, :qos, 1)

    case Keyword.get(opts, :share) do
      nil ->
        GenServer.call(server, {:dispatch, topic_filter, handler, qos, topic_filter})

      group when is_binary(group) ->
        if valid_group?(group),
          do:
            GenServer.call(
              server,
              {:dispatch, topic_filter, handler, qos, shared_filter(group, topic_filter)}
            ),
          else: {:error, {:invalid_share_group, group}}
    end
  end

  @doc "The filter of a shared subscription: `$share/<group>/<filter>`."
  @spec shared_filter(String.t(), String.t()) :: String.t()
  def shared_filter(group, topic_filter), do: "$share/" <> group <> "/" <> topic_filter

  defp valid_group?(group), do: group != "" and not String.contains?(group, ["/", "+", "#"])

  @doc "Whether the client currently has a connection to the broker."
  @spec connected?(t()) :: boolean()
  def connected?(server), do: GenServer.call(server, :connected?)

  @doc "Stop the client and disconnect the transport."
  @spec stop(t()) :: :ok
  def stop(server), do: GenServer.stop(server)

  # ─── GenServer ────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    # Transports link their connection process to this one; its exit is
    # how a dropped connection shows up.
    Process.flag(:trap_exit, true)

    transport_mod = Keyword.fetch!(opts, :transport)
    transport_opts = Keyword.get(opts, :transport_opts, [])

    with {:ok, reconnect} <- reconnect_opts(Keyword.get(opts, :reconnect, [])),
         {:ok, transport} <- transport_mod.connect(transport_opts, self()) do
      {:ok,
       %State{
         transport_mod: transport_mod,
         transport_opts: transport_opts,
         transport: transport,
         reply_prefix: Keyword.get(opts, :reply_prefix),
         reconnect: reconnect
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp reconnect_opts(false), do: {:ok, false}

  defp reconnect_opts(opts) when is_list(opts) do
    merged = Keyword.merge(@default_reconnect, opts)
    initial = merged[:initial]
    max = merged[:max]

    if is_integer(initial) and initial >= 0 and is_integer(max) and max >= initial,
      do: {:ok, %{initial: initial, max: max}},
      else: {:error, {:invalid_reconnect, opts}}
  end

  defp reconnect_opts(other), do: {:error, {:invalid_reconnect, other}}

  @impl true
  def handle_call(:connected?, _from, state) do
    {:reply, state.status == :connected, state}
  end

  def handle_call(_request, _from, %State{status: :disconnected} = state) do
    {:reply, {:error, :disconnected}, state}
  end

  def handle_call({:publish, %Message{} = msg}, _from, state) do
    {:reply, state.transport_mod.publish(state.transport, msg), state}
  end

  def handle_call({:invoke, topic, opts}, from, state) do
    correlation = :crypto.strong_rand_bytes(16)
    correlation_hex = Base.encode16(correlation, case: :lower)
    response_topic = (state.reply_prefix || topic <> "/reply") <> "/" <> correlation_hex

    timeout = Keyword.get(opts, :timeout, 5_000)
    timer = Process.send_after(self(), {:invoke_timeout, correlation_hex}, timeout)

    pending =
      Map.put(state.pending, correlation_hex, %{from: from, timer: timer, topic: response_topic})

    state = %{state | pending: pending}

    with :ok <- state.transport_mod.subscribe(state.transport, response_topic, 1),
         msg <-
           Message.new(
             topic,
             Keyword.get(opts, :payload, <<>>),
             qos: Keyword.get(opts, :qos, 1),
             content_type: Keyword.get(opts, :content_type),
             response_topic: response_topic,
             correlation_data: correlation
           ),
         :ok <- state.transport_mod.publish(state.transport, msg) do
      {:noreply, state}
    else
      {:error, reason} ->
        Process.cancel_timer(timer)
        {:reply, {:error, reason}, %{state | pending: Map.delete(state.pending, correlation_hex)}}
    end
  end

  def handle_call({:dispatch, topic_filter, handler, qos, subscription}, _from, state) do
    case state.transport_mod.subscribe(state.transport, subscription, qos) do
      :ok ->
        entry = %{handler: handler, qos: qos, subscription: subscription}
        {:reply, :ok, %{state | handlers: Map.put(state.handlers, topic_filter, entry)}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_info({:ash_mqtt_msg, %Message{} = msg}, state) do
    state =
      if match_pending?(msg, state) do
        route_reply(msg, state)
      else
        route_to_handler(msg, state)
      end

    {:noreply, state}
  end

  def handle_info({:invoke_timeout, correlation_hex}, state) do
    case Map.pop(state.pending, correlation_hex) do
      {%{from: from, topic: topic}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        _ = state.transport_mod.unsubscribe(state.transport, topic)
        {:noreply, %{state | pending: pending}}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({:ash_mqtt_disconnect, reason}, %State{status: :connected} = state) do
    connection_lost(reason, state)
  end

  # The transport's connection process (see `AshMqtt.Runtime.Transport`).
  def handle_info(
        {:EXIT, pid, reason},
        %State{status: :connected, transport: %{pid: pid}} = state
      ) do
    connection_lost(reason, state)
  end

  def handle_info(:reconnect, %State{status: :disconnected} = state) do
    reconnect(state)
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state)
    :ok
  end

  # ─── connection loss and recovery ─────────────────────────────────────

  defp connection_lost(reason, state) do
    close(state)

    Enum.each(state.pending, fn {_id, %{from: from, timer: timer}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, :disconnected})
    end)

    state = %{state | transport: nil, status: :disconnected, pending: %{}, attempt: 0}

    case state.reconnect do
      false ->
        Logger.warning("ash_mqtt connection lost: #{inspect(reason)}")
        {:stop, {:shutdown, {:disconnected, reason}}, state}

      _ ->
        Logger.warning("ash_mqtt connection lost: #{inspect(reason)}; reconnecting")
        {:noreply, schedule_reconnect(state)}
    end
  end

  defp close(%State{transport: nil}), do: :ok

  defp close(%State{} = state) do
    state.transport_mod.disconnect(state.transport)
  catch
    _kind, _reason -> :ok
  end

  defp schedule_reconnect(%State{reconnect: %{initial: initial, max: max}} = state) do
    base = min(max, initial * Integer.pow(2, min(state.attempt, 20)))
    delay = base + :rand.uniform(div(base, 4) + 1) - 1
    Process.send_after(self(), :reconnect, delay)
    %{state | attempt: state.attempt + 1}
  end

  defp reconnect(state) do
    case state.transport_mod.connect(state.transport_opts, self()) do
      {:ok, transport} ->
        resubscribe(%{state | transport: transport})

      {:error, reason} ->
        Logger.warning("ash_mqtt reconnect attempt #{state.attempt} failed: #{inspect(reason)}")
        {:noreply, schedule_reconnect(state)}
    end
  end

  defp resubscribe(state) do
    state.handlers
    |> Enum.reduce_while(:ok, fn {_filter, %{subscription: subscription, qos: qos}}, :ok ->
      case state.transport_mod.subscribe(state.transport, subscription, qos) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, subscription, reason}}
      end
    end)
    |> case do
      :ok ->
        Logger.info("ash_mqtt reconnected; restored #{map_size(state.handlers)} subscription(s)")

        {:noreply, %{state | status: :connected, attempt: 0}}

      {:error, subscription, {:subscribe_refused, _code} = reason} ->
        Logger.error(
          "ash_mqtt reconnected, but the broker refuses the subscription to " <>
            "#{subscription}: #{inspect(reason)}"
        )

        {:stop, {:resubscribe_refused, subscription, reason}, state}

      {:error, subscription, reason} ->
        Logger.warning(
          "ash_mqtt reconnected, but subscribing to #{subscription} failed: #{inspect(reason)}"
        )

        close(state)
        {:noreply, schedule_reconnect(%{state | transport: nil})}
    end
  end

  # ─── routing ──────────────────────────────────────────────────────────

  defp match_pending?(%Message{correlation_data: nil}, _state), do: false

  defp match_pending?(%Message{correlation_data: c}, state),
    do: Map.has_key?(state.pending, Base.encode16(c, case: :lower))

  defp route_reply(%Message{correlation_data: c} = msg, state) do
    key = Base.encode16(c, case: :lower)

    case Map.pop(state.pending, key) do
      {%{from: from, timer: timer, topic: topic}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, {:ok, msg})
        _ = state.transport_mod.unsubscribe(state.transport, topic)
        %{state | pending: pending}

      {nil, _} ->
        state
    end
  end

  defp route_to_handler(%Message{topic: topic} = msg, state) do
    case Enum.find(state.handlers, fn {filter, _} -> topic_matches?(filter, topic) end) do
      {_filter, %{handler: handler}} ->
        case safe_call(handler, msg) do
          {:reply, body} -> publish_reply(msg, body, [], state)
          {:reply, body, opts} -> publish_reply(msg, body, opts, state)
          _ -> :ok
        end

        state

      nil ->
        Logger.debug("ash_mqtt unrouted message on #{topic}")
        state
    end
  end

  defp publish_reply(%Message{response_topic: nil} = _req, _body, _opts, _state) do
    Logger.warning("ash_mqtt handler returned :reply but request had no response_topic")
    :ok
  end

  # A message that was already in the mailbox when the connection went.
  defp publish_reply(_req, _body, _opts, %State{status: :disconnected}) do
    Logger.warning("ash_mqtt dropped a handler's reply: disconnected")
    :ok
  end

  defp publish_reply(%Message{response_topic: topic, correlation_data: c}, body, opts, state) do
    msg =
      Message.new(topic, body,
        qos: Keyword.get(opts, :qos, 1),
        content_type: Keyword.get(opts, :content_type),
        correlation_data: c
      )

    state.transport_mod.publish(state.transport, msg)
  end

  defp safe_call(handler, msg) do
    handler.(msg)
  rescue
    error ->
      Logger.error("ash_mqtt handler raised: #{inspect(error)}")
      :error
  end

  @doc false
  defdelegate topic_matches?(filter, topic), to: AshMqtt.Topic, as: :matches?
end
