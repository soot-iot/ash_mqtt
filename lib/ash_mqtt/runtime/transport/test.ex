defmodule AshMqtt.Runtime.Transport.Test do
  @moduledoc """
  In-memory transport for tests. Records every publish/subscribe call
  on an Agent so the test can assert on it, and exposes `deliver/2` to
  simulate an incoming message from the broker.

  Owner-aware: `connect/2` records the test process's pid; `deliver/2`
  sends the inbound message to that pid as
  `{:ash_mqtt_msg, %Message{}}` — the same envelope the production
  transport uses, so the runtime client can't tell the difference.

  ## Connect options (the client's `:transport_opts`)

    * `:notify` — a pid that is sent `{:test_transport_connected,
      transport}` on every connect, which is how a test gets hold of
      the transport after a reconnect.
    * `:connect` — a zero-arity function called on every connect;
      return `:ok` or `{:error, reason}` to make the attempt fail.
    * `:subscribe` — a one-arity function called with the filter on
      every subscribe; return `:ok` or `{:error, reason}`.

  `drop/2` simulates the loss of the connection.
  """

  @behaviour AshMqtt.Runtime.Transport

  alias AshMqtt.Runtime.Message

  defstruct [:agent, :owner, :subscribe]

  @type t :: %__MODULE__{agent: pid(), owner: pid(), subscribe: (String.t() -> term()) | nil}

  @impl true
  def connect(opts, owner) when is_pid(owner) do
    with :ok <- hook(opts[:connect], []) do
      {:ok, agent} =
        Agent.start_link(fn ->
          %{published: [], subscribed: MapSet.new(), unsubscribed: []}
        end)

      transport = %__MODULE__{agent: agent, owner: owner, subscribe: opts[:subscribe]}
      if pid = opts[:notify], do: send(pid, {:test_transport_connected, transport})
      {:ok, transport}
    end
  end

  defp hook(nil, _args), do: :ok
  defp hook(fun, args), do: apply(fun, args)

  @impl true
  def publish(%__MODULE__{agent: agent}, %Message{} = message) do
    Agent.update(agent, fn state ->
      %{state | published: state.published ++ [message]}
    end)

    :ok
  end

  @impl true
  def subscribe(%__MODULE__{agent: agent} = transport, filter, _qos) do
    with :ok <- hook(transport.subscribe, [filter]) do
      Agent.update(agent, fn state ->
        %{state | subscribed: MapSet.put(state.subscribed, filter)}
      end)
    end
  end

  @impl true
  def unsubscribe(%__MODULE__{agent: agent}, filter) do
    Agent.update(agent, fn state ->
      %{
        state
        | subscribed: MapSet.delete(state.subscribed, filter),
          unsubscribed: state.unsubscribed ++ [filter]
      }
    end)

    :ok
  end

  @impl true
  def disconnect(%__MODULE__{agent: agent}) do
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  # ─── test helpers ─────────────────────────────────────────────────────

  @doc "Inject an incoming message; the runtime client receives it via the owner."
  @spec deliver(t(), Message.t()) :: :ok
  def deliver(%__MODULE__{owner: owner}, %Message{} = msg) do
    send(owner, {:ash_mqtt_msg, msg})
    :ok
  end

  @doc "Simulate the broker connection going away."
  @spec drop(t(), term()) :: :ok
  def drop(%__MODULE__{owner: owner}, reason \\ :closed) do
    send(owner, {:ash_mqtt_disconnect, reason})
    :ok
  end

  @doc "Every message published through this transport, in order."
  @spec published(t()) :: [Message.t()]
  def published(%__MODULE__{agent: agent}) do
    Agent.get(agent, & &1.published)
  end

  @doc "Topic filters this transport is currently subscribed to."
  @spec subscriptions(t()) :: MapSet.t(String.t())
  def subscriptions(%__MODULE__{agent: agent}) do
    Agent.get(agent, & &1.subscribed)
  end

  @doc "Topic filters this transport has unsubscribed from since connect."
  @spec unsubscribed(t()) :: [String.t()]
  def unsubscribed(%__MODULE__{agent: agent}) do
    Agent.get(agent, & &1.unsubscribed)
  end
end
