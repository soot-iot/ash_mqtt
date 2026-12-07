defmodule AshMqtt.Runtime.ShadowListener do
  @moduledoc """
  The backend side of the `mqtt_shadow` declarations of a list of
  resources: records what devices report, tells them where they differ
  from the desired state, and answers their requests for it.

      children = [
        {AshMqtt.Runtime.ShadowListener,
         resources: [MyApp.DeviceShadow],
         store: MyApp.ShadowStore,
         transport: AshMqtt.Runtime.Transport.EMQTT,
         transport_opts: [host: ~c"broker.example.com", username: "backend", ...]}
      ]

  State lives in the `:store`, a module implementing
  `AshMqtt.Shadow.Store`.

  ## Protocol

  With `<base>` the declared base pattern filled in for one device, and
  every payload a map in the declared `payload_format`:

  | topic             | from    | meaning                                                   |
  |-------------------|---------|-----------------------------------------------------------|
  | `<base>/reported` | device  | the device's complete reported state                      |
  | `<base>/desired`  | backend | the complete desired state                                |
  | `<base>/delta`    | backend | the desired attributes whose reported value differs       |
  | `<base>/get`      | device  | "send me the desired state"; the payload is ignored       |

    * On `<base>/reported` the listener stores the document
      (`c:AshMqtt.Shadow.Store.put_reported/3`), computes
      `AshMqtt.Shadow.delta/2` against the desired document and, when
      it is not empty, publishes it on `<base>/delta`. A device that
      turns down a desired value therefore hears about it again each
      time it reports.
    * On `<base>/get` it publishes the stored desired document on
      `<base>/desired`.
    * `publish_desired/5` publishes a desired document on
      `<base>/desired`. Call it when the application changes the
      desired state.

  `desired` and `reported` are published with the declared `qos` and
  `retain`; with `retain true` (the default) a device gets the desired
  state as soon as it subscribes. `delta` and `get` are never retained.

  This is what `SootDeviceProtocol.Shadow.Sync` implements on the
  device: it subscribes to `desired` and `delta`, applies what changed
  and publishes `reported` whenever its reported state changes and on
  every (re)connect.

  ## Declared attributes

  When the section lists `reported_attributes`, other keys in a
  reported document are dropped before it is stored. When it lists
  `desired_attributes`, only those keys are sent on `desired` and
  `delta`, and `publish_desired/5` refuses a document with other keys.
  An empty list (the default) means no restriction.

  ## Options

    * `:resources` — resources with an `mqtt_shadow` section (required).
    * `:store` — the `AshMqtt.Shadow.Store` module (required).
    * `:client` — an already running `AshMqtt.Runtime.Client` to use.
      Without it the listener starts its own from `:transport`,
      `:transport_opts` and `:reconnect`.
    * `:share_group` — an MQTT 5 shared-subscription group to
      subscribe under. Default `false`; see "Ordering" before setting
      it.
    * `:name` — GenServer name registration.

  ## Ordering

  A device sends its whole reported state each time and the documents
  carry no version, so the order in which they arrive is the only
  order there is. MQTT keeps the messages of one publisher on one
  topic in order towards each subscriber, and a listener handles its
  messages one at a time in the order it receives them. A listener
  with an ordinary subscription (the default) therefore stores a
  device's reports in the order the device sent them.

  Several such listeners (one per backend node) each receive and store
  every report, each in order. They may interleave, so the store can
  briefly go back to an older report, but the last write of every
  listener is the device's latest report and that is what the store
  ends up with. The device gets one `delta` per listener; applying a
  delta twice changes nothing. `put_reported/3` must be safe to call
  concurrently for one device.

  With a `:share_group` the broker hands each report to one listener of
  the group, and two reports of one device can go to two listeners
  that store them in either order: the older one can win. Only set it
  when the broker dispatches by publisher (EMQX with
  `shared_subscription_strategy = hash_clientid`), and mind what
  `AshMqtt.Runtime.Listener` says about share groups on Mosquitto.
  """

  use GenServer
  require Logger

  alias AshMqtt.{BrokerConfig, Payload, Shadow, Topic}
  alias AshMqtt.Runtime.{Client, Message}
  alias AshMqtt.Shadow.Info

  @doc "Start a shadow listener. See the module documentation for the options."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.fetch(opts, :name) do
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts)
    end
  end

  @doc "The `AshMqtt.Runtime.Client` the listener works through."
  @spec client(GenServer.server()) :: Client.t()
  def client(listener), do: GenServer.call(listener, :client)

  @doc """
  Publish `desired` as the desired state of one device's shadow, on
  `<base>/desired` with the declared qos, retain and payload format.

  `vars` fills the placeholders of the base pattern. Returns
  `{:error, {:undeclared_desired_attributes, keys}}` when the section
  lists `desired_attributes` and the document has other keys.

  This only publishes; storing the desired state is the caller's
  business. `opts` may override `:qos` and `:retain`.
  """
  @spec publish_desired(Client.t(), module(), map() | keyword(), map(), keyword()) ::
          :ok | {:error, term()}
  def publish_desired(client, resource, vars, desired, opts \\ []) when is_map(desired) do
    desired = stringify(desired)

    with {:ok, base} <- fetch_base(resource),
         :ok <- check_desired(resource, desired),
         {:ok, topic} <- Topic.expand(base <> "/desired", vars) do
      publish(client, resource, topic, desired, retain?(resource, opts), opts)
    end
  end

  @doc """
  The topic filters a shadow listener subscribes to for a list of
  resources: `{filter, resource, :reported | :get}`.
  """
  @spec subscriptions([module()]) :: [{String.t(), module(), :reported | :get}]
  def subscriptions(resources) do
    for resource <- resources,
        BrokerConfig.uses_shadow_extension?(resource),
        kind <- [:reported, :get] do
      {Topic.match_filter(pattern(resource, kind)), resource, kind}
    end
  end

  # ─── GenServer ────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    resources = Keyword.fetch!(opts, :resources)
    store = Keyword.fetch!(opts, :store)

    share =
      case Keyword.get(opts, :share_group, false) do
        group when is_binary(group) -> group
        _ -> nil
      end

    with {:ok, client} <- fetch_client(opts),
         :ok <- subscribe_all(client, resources, share) do
      monitor = Process.monitor(GenServer.whereis(client) || self())
      {:ok, %{client: client, store: store, monitor: monitor}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp fetch_client(opts) do
    case Keyword.fetch(opts, :client) do
      {:ok, client} -> {:ok, client}
      :error -> Client.start_link(Keyword.take(opts, [:transport, :transport_opts, :reconnect]))
    end
  end

  defp subscribe_all(client, resources, share) do
    me = self()

    resources
    |> subscriptions()
    |> Enum.reduce_while(:ok, fn {filter, resource, kind}, :ok ->
      # Runs in the client process: hand over and return.
      handler = fn %Message{} = message ->
        send(me, {:shadow, resource, kind, message})
        :ok
      end

      case Client.dispatch(client, filter, handler,
             qos: Info.mqtt_shadow_qos!(resource),
             share: share
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:subscribe_failed, filter, reason}}}
      end
    end)
  end

  @impl true
  def handle_call(:client, _from, state), do: {:reply, state.client, state}

  @impl true
  def handle_info({:shadow, resource, kind, %Message{} = message}, state) do
    resource
    |> handle_message(kind, message, state.store)
    |> Enum.each(fn {topic, document, retain?} ->
      with {:error, reason} <- publish(state.client, resource, topic, document, retain?, []) do
        Logger.warning("ash_mqtt could not publish shadow #{topic}: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = state) do
    {:stop, {:shutdown, {:client_down, reason}}, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ─── per-message work ─────────────────────────────────────────────────

  @doc """
  Handle one message from a device and return what to publish in
  response: a list of `{topic, document, retain?}`.

  This is the listener's per-message work without the MQTT connection.
  `kind` says which shadow topic the message arrived on.
  """
  @spec handle_message(module(), :reported | :get, Message.t(), module()) ::
          [{String.t(), map(), boolean()}]
  def handle_message(resource, kind, %Message{} = message, store) do
    with {:ok, vars} <- extract(resource, kind, message),
         {:ok, publications} <- respond(kind, resource, vars, message, store) do
      publications
    else
      {:error, reason} ->
        Logger.warning(
          "ash_mqtt shadow #{kind} on #{message.topic} was not handled: #{inspect(reason)}"
        )

        []
    end
  rescue
    error ->
      Logger.error(
        "ash_mqtt shadow #{kind} on #{message.topic} failed: " <> Exception.message(error)
      )

      []
  end

  defp extract(resource, kind, message) do
    case Topic.extract(pattern(resource, kind), message.topic) do
      {:ok, vars} -> {:ok, vars}
      :error -> {:error, :topic_mismatch}
    end
  end

  defp respond(:reported, resource, vars, message, store) do
    format = Info.mqtt_shadow_payload_format!(resource)

    with {:ok, reported} <- decode_document(format, message.payload),
         reported = restrict(reported, Info.mqtt_shadow_reported_attributes!(resource)),
         {:ok, %{desired: desired}} <- store.put_reported(resource, vars, reported),
         {:ok, desired} <- normalize(format, sendable_desired(resource, desired)) do
      case Shadow.delta(desired, reported) do
        delta when delta == %{} -> {:ok, []}
        delta -> {:ok, [{topic(resource, :delta, vars), delta, false}]}
      end
    end
  end

  defp respond(:get, resource, vars, _message, store) do
    with {:ok, %{desired: desired}} <- store.fetch(resource, vars) do
      {:ok,
       [
         {topic(resource, :desired, vars), sendable_desired(resource, desired),
          retain?(resource, [])}
       ]}
    end
  end

  defp decode_document(format, body) do
    case Payload.decode(format, body) do
      {:ok, %{} = map} -> {:ok, stringify(map)}
      {:ok, _other} -> {:error, :not_a_map}
      {:error, _} = error -> error
    end
  end

  # Desired state comes from the application and may hold atoms and
  # other terms the device's document cannot; compare what the device
  # would see on the wire.
  defp normalize(format, desired) do
    with {:ok, body} <- Payload.encode(format, desired),
         {:ok, %{} = decoded} <- Payload.decode(format, body) do
      {:ok, stringify(decoded)}
    end
  end

  defp sendable_desired(resource, desired) do
    desired |> stringify() |> restrict(Info.mqtt_shadow_desired_attributes!(resource))
  end

  defp restrict(document, []), do: document
  defp restrict(document, attributes), do: Map.take(document, Enum.map(attributes, &to_string/1))

  defp check_desired(resource, desired) do
    case Info.mqtt_shadow_desired_attributes!(resource) do
      [] ->
        :ok

      attributes ->
        case Map.keys(desired) -- Enum.map(attributes, &to_string/1) do
          [] -> :ok
          extra -> {:error, {:undeclared_desired_attributes, Enum.sort(extra)}}
        end
    end
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  # ─── topics and publishing ────────────────────────────────────────────

  defp fetch_base(resource) do
    if BrokerConfig.uses_shadow_extension?(resource),
      do: {:ok, Info.mqtt_shadow_base!(resource)},
      else: {:error, {:no_shadow, resource}}
  end

  defp pattern(resource, kind),
    do: Info.mqtt_shadow_base!(resource) <> "/" <> Atom.to_string(kind)

  # The placeholder values were taken from a topic of the same shape.
  defp topic(resource, kind, vars) do
    {:ok, topic} = Topic.expand(pattern(resource, kind), vars)
    topic
  end

  defp retain?(resource, opts) do
    Keyword.get_lazy(opts, :retain, fn -> Info.mqtt_shadow_retain!(resource) end)
  end

  defp publish(client, resource, topic, document, retain?, opts) do
    format = Info.mqtt_shadow_payload_format!(resource)

    with {:ok, body} <- Payload.encode(format, document) do
      Client.publish(client, topic, body,
        qos: Keyword.get_lazy(opts, :qos, fn -> Info.mqtt_shadow_qos!(resource) end),
        retain: retain?,
        content_type: Payload.content_type(format)
      )
    end
  end
end
