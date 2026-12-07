defmodule AshMqtt.Runtime.Transport.EMQTT do
  @moduledoc """
  Production transport over the `:emqtt` Erlang client.

  `:emqtt` is an optional dependency of `ash_mqtt`: add
  `{:emqtt, "~> 1.16"}` to your application's deps to use this
  transport. Without it this module still exists, so that it can be
  named in configuration, but every function raises an error that says
  which dependency is missing.

  ## Connection options

      AshMqtt.Runtime.Transport.EMQTT.connect([
        host: ~c"broker.example.com",
        port: 8883,
        proto_ver: :v5,
        ssl: true,
        ssl_opts: [
          certfile: "priv/pki/client_chain.pem",
          keyfile: "priv/pki/client_key.pem",
          cacertfile: "priv/pki/trust_bundle.pem",
          verify: :verify_peer
        ]
      ], self())

  Every option is forwarded to `:emqtt.start_link/1`, except
  `:reconnect`, which is forced to `0`: `AshMqtt.Runtime.Client` does
  the reconnecting (it also has to subscribe again, which `:emqtt`
  would not). The runtime adds `msg_handler` for inbound delivery to
  the owning process.

  `:connect_timeout` (seconds) defaults to #{4} here instead of
  `:emqtt`'s 60: the client is not responsive while a connect attempt
  is under way.

  The `:emqtt` process is linked to the owner and exits when the
  connection ends; that exit is the disconnect notification.
  """

  @behaviour AshMqtt.Runtime.Transport

  defstruct [:pid]

  @type t :: %__MODULE__{pid: pid()}

  # `:emqtt` is optional. Whether it is there is decided when this
  # module is compiled: without it the calls into `:emqtt` below would
  # be compiled into "undefined function" warnings for every
  # application that does not use the transport.
  if Code.ensure_loaded?(:emqtt) do
    alias AshMqtt.Runtime.Message

    # Seconds. The client connects from inside its own process, so a
    # connect attempt must end before callers of the client give up on
    # it (5 s); `:emqtt` alone would wait 60 s.
    @connect_timeout 4

    @impl true
    def connect(opts, owner) when is_pid(owner) do
      handler = %{publish: fn props -> send(owner, {:ash_mqtt_msg, from_emqtt(props)}) end}

      opts =
        opts
        |> Keyword.put_new(:proto_ver, :v5)
        |> Keyword.put_new(:connect_timeout, @connect_timeout)
        |> Keyword.put(:reconnect, 0)
        |> Keyword.put(:msg_handler, handler)

      with {:ok, pid} <- :emqtt.start_link(opts) do
        try do
          case :emqtt.connect(pid) do
            {:ok, _properties} -> {:ok, %__MODULE__{pid: pid}}
            {:error, _} = err -> err
          end
        catch
          :exit, reason -> {:error, reason}
        end
      end
    end

    @impl true
    def publish(%__MODULE__{pid: pid}, %Message{} = msg) do
      props = build_props(msg)
      qos = msg.qos || 0
      retain = msg.retain || false

      :emqtt.publish(pid, msg.topic, props, msg.payload, [{:qos, qos}, {:retain, retain}])
      |> normalise()
    end

    @impl true
    def subscribe(%__MODULE__{pid: pid}, filter, qos) do
      case :emqtt.subscribe(pid, %{}, [{filter, [{:qos, qos}]}]) do
        {:ok, _props, reasons} ->
          # A SUBACK reason code of 0x80 or above is a refusal (0x87 is
          # "not authorized").
          case Enum.find(reasons, &(&1 >= 0x80)) do
            nil -> :ok
            code -> {:error, {:subscribe_refused, code}}
          end

        {:error, _} = err ->
          err
      end
    end

    @impl true
    def unsubscribe(%__MODULE__{pid: pid}, filter) do
      case :emqtt.unsubscribe(pid, %{}, [filter]) do
        {:ok, _props, _reasons} -> :ok
        {:error, _} = err -> err
      end
    end

    @impl true
    def disconnect(%__MODULE__{pid: pid}) do
      Process.unlink(pid)

      try do
        _ = :emqtt.disconnect(pid)
        :ok
      catch
        # already gone
        :exit, _ -> :ok
      end
    end

    # ─── helpers ──────────────────────────────────────────────────────────

    defp build_props(%Message{} = msg) do
      %{}
      |> maybe_put(:"Content-Type", msg.content_type)
      |> maybe_put(:"Response-Topic", msg.response_topic)
      |> maybe_put(:"Correlation-Data", msg.correlation_data)
      |> maybe_put(:"User-Property", flatten_user_props(msg.user_properties))
    end

    defp maybe_put(map, _, nil), do: map
    defp maybe_put(map, key, value), do: Map.put(map, key, value)

    defp flatten_user_props(nil), do: nil
    defp flatten_user_props(map) when is_map(map), do: Enum.to_list(map)

    defp from_emqtt(%{topic: topic, payload: payload} = msg) do
      properties = Map.get(msg, :properties, %{})

      %Message{
        topic: to_string(topic),
        payload: payload,
        qos: Map.get(msg, :qos),
        retain: Map.get(msg, :retain),
        content_type: nil_or_string(Map.get(properties, :"Content-Type")),
        response_topic: nil_or_string(Map.get(properties, :"Response-Topic")),
        correlation_data: Map.get(properties, :"Correlation-Data"),
        user_properties: Map.new(Map.get(properties, :"User-Property", []))
      }
    end

    defp normalise(:ok), do: :ok

    # QoS 1/2 acknowledgements carry a reason code; 0x80 and above mean
    # the broker did not accept the message (0x87 is "not authorized").
    defp normalise({:ok, %{reason_code: code}}) when is_integer(code) and code >= 0x80,
      do: {:error, {:publish_refused, code}}

    defp normalise({:ok, _}), do: :ok
    defp normalise({:error, _} = err), do: err

    defp nil_or_string(nil), do: nil
    defp nil_or_string(bin) when is_binary(bin), do: bin
    defp nil_or_string(other), do: to_string(other)
  else
    @missing "AshMqtt.Runtime.Transport.EMQTT needs the optional dependency :emqtt, " <>
               "which was not available when ash_mqtt was compiled. Add " <>
               "{:emqtt, \"~> 1.16\"} to the deps in your mix.exs and run " <>
               "`mix deps.get` (ash_mqtt is recompiled with it)."

    @impl true
    def connect(_opts, _owner), do: raise(@missing)

    @impl true
    def publish(_state, _message), do: raise(@missing)

    @impl true
    def subscribe(_state, _filter, _qos), do: raise(@missing)

    @impl true
    def unsubscribe(_state, _filter), do: raise(@missing)

    @impl true
    def disconnect(_state), do: raise(@missing)
  end
end
