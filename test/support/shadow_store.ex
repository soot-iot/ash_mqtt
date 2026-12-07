defmodule AshMqtt.Test.ShadowStore do
  @moduledoc """
  An `AshMqtt.Shadow.Store` over a named ETS table, for the tests of
  `AshMqtt.Runtime.ShadowListener`. Shadows are keyed by resource and
  topic variables; a device without a row has empty documents.
  """

  @behaviour AshMqtt.Shadow.Store

  @table __MODULE__

  @doc "Create the table (owned by the calling process) if it is not there."
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    :ok
  end

  @doc "Set the desired document of a device."
  @spec put_desired(module(), map(), map()) :: :ok
  def put_desired(resource, vars, desired) do
    state = current(resource, vars)
    true = :ets.insert(@table, {{resource, vars}, %{state | desired: desired}})
    :ok
  end

  @impl true
  def fetch(resource, vars), do: {:ok, current(resource, vars)}

  @impl true
  def put_reported(_resource, %{device_id: "unknown" <> _}, _reported),
    do: {:error, :unknown_device}

  def put_reported(resource, vars, reported) do
    state = %{current(resource, vars) | reported: reported}
    true = :ets.insert(@table, {{resource, vars}, state})
    {:ok, state}
  end

  defp current(resource, vars) do
    case :ets.lookup(@table, {resource, vars}) do
      [{_key, state}] -> state
      [] -> %{desired: %{}, reported: %{}}
    end
  end
end
