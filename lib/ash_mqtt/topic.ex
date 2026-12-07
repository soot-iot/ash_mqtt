defmodule AshMqtt.Topic do
  @moduledoc """
  Helpers for working with topic patterns expressed in the
  `:placeholder` style this library uses.

      iex> AshMqtt.Topic.variables("tenants/:tenant_id/devices/:device_id/up")
      [:tenant_id, :device_id]

      iex> AshMqtt.Topic.render("tenants/:tenant_id/devices/:device_id/up", :mosquitto)
      "tenants/%u/devices/%c/up"

      iex> AshMqtt.Topic.render("tenants/:tenant_id/devices/:device_id/up", :emqx, [:tenant_id])
      "tenants/${username}/devices/+/up"

      iex> AshMqtt.Topic.match_filter("tenants/:tenant_id/devices/:device_id/up")
      "tenants/+/devices/+/up"

      iex> AshMqtt.Topic.expand("tenants/:tenant_id/devices/:device_id/up", tenant_id: "acme", device_id: "d1")
      {:ok, "tenants/acme/devices/d1/up"}

      iex> AshMqtt.Topic.extract("tenants/:tenant_id/devices/:device_id/up", "tenants/acme/devices/d1/up")
      {:ok, %{tenant_id: "acme", device_id: "d1"}}

  ## Identity placeholders

  Two placeholder names are tied to the identity the broker
  authenticated for the connected client:

    * `:tenant_id` — the client's **username**
    * `:device_id` — the client's **client id**

  Every other placeholder is a free single-level wildcard (`+`). Which
  of the two identity placeholders a generated broker rule actually
  binds depends on the ACL policy; see `AshMqtt.BrokerConfig`.
  """

  @identity_variables [:tenant_id, :device_id]

  @doc "The placeholder names that can be bound to the client's identity."
  @spec identity_variables() :: [:tenant_id | :device_id, ...]
  def identity_variables, do: @identity_variables

  @doc "List the placeholder atoms in a pattern, in left-to-right order."
  @spec variables(AshMqtt.pattern()) :: [atom()]
  # Patterns come from DSL declarations in the operator's source, not
  # from runtime input, so the set of atoms is bounded.
  # sobelow_skip ["DOS.StringToAtom"]
  def variables(pattern) when is_binary(pattern) do
    pattern
    |> String.split("/")
    |> Enum.flat_map(fn
      ":" <> rest -> [String.to_atom(rest)]
      _ -> []
    end)
  end

  @doc """
  Render a pattern in the conventions of the named broker.

  `bind` lists the identity placeholders to substitute with the broker's
  identity variable; it defaults to both. Every placeholder that is not
  bound becomes the single-level wildcard `+`.

  | placeholder  | Mosquitto | EMQX          |
  |--------------|-----------|---------------|
  | `:tenant_id` | `%u`      | `${username}` |
  | `:device_id` | `%c`      | `${clientid}` |
  """
  @spec render(AshMqtt.pattern(), :mosquitto | :emqx, [atom()]) :: String.t()
  def render(pattern, broker, bind \\ @identity_variables)
      when broker in [:mosquitto, :emqx] and is_list(bind) do
    bound = Enum.map(bind, &Atom.to_string/1)

    substitute(pattern, fn name ->
      if name in bound, do: identity_var(broker, name), else: "+"
    end)
  end

  @doc "Render a pattern as a subscription filter: every placeholder becomes `+`."
  @spec match_filter(AshMqtt.pattern()) :: String.t()
  def match_filter(pattern), do: substitute(pattern, fn _ -> "+" end)

  @doc """
  Fill a pattern's placeholders from `vars` (a map or keyword list keyed
  by placeholder name) to get a concrete topic.

  Returns `{:error, {:missing_variable, name}}` when a placeholder has no
  value and `{:error, {:invalid_variable, name}}` when a value is empty
  or contains `/`, `+` or `#`, which would change the shape of the
  topic.
  """
  @spec expand(AshMqtt.pattern(), map() | keyword()) ::
          {:ok, String.t()} | {:error, {:missing_variable | :invalid_variable, atom()}}
  def expand(pattern, vars) do
    vars = Map.new(vars, fn {k, v} -> {to_string(k), v} end)

    pattern
    |> String.split("/")
    |> Enum.reduce_while([], fn
      ":" <> name, acc -> expand_segment(name, vars, acc)
      segment, acc -> {:cont, [segment | acc]}
    end)
    |> case do
      {:error, _} = err -> err
      segments -> {:ok, segments |> Enum.reverse() |> Enum.join("/")}
    end
  end

  # sobelow_skip ["DOS.StringToAtom"]
  defp expand_segment(name, vars, acc) do
    case Map.fetch(vars, name) do
      {:ok, value} when not is_nil(value) ->
        value = to_string(value)

        if valid_segment?(value),
          do: {:cont, [value | acc]},
          else: {:halt, {:error, {:invalid_variable, String.to_atom(name)}}}

      _ ->
        {:halt, {:error, {:missing_variable, String.to_atom(name)}}}
    end
  end

  defp valid_segment?(value) do
    value != "" and not String.contains?(value, ["/", "+", "#"])
  end

  @doc """
  Match a concrete topic against a pattern and return the placeholder
  values, or `:error` when the topic does not have the pattern's shape.
  """
  @spec extract(AshMqtt.pattern(), String.t()) :: {:ok, %{atom() => String.t()}} | :error
  def extract(pattern, topic) when is_binary(pattern) and is_binary(topic) do
    do_extract(String.split(pattern, "/"), String.split(topic, "/"), %{})
  end

  defp do_extract([], [], acc), do: {:ok, acc}

  # sobelow_skip ["DOS.StringToAtom"]
  defp do_extract([":" <> name | p_rest], [value | t_rest], acc) when value != "" do
    do_extract(p_rest, t_rest, Map.put(acc, String.to_atom(name), value))
  end

  defp do_extract(["+" | p_rest], [_ | t_rest], acc), do: do_extract(p_rest, t_rest, acc)
  defp do_extract([same | p_rest], [same | t_rest], acc), do: do_extract(p_rest, t_rest, acc)
  defp do_extract(_, _, _), do: :error

  @doc "Whether a concrete topic matches an MQTT topic filter (`+` and `#` wildcards)."
  @spec matches?(String.t(), String.t()) :: boolean()
  def matches?(filter, topic) do
    do_match(String.split(filter, "/"), String.split(topic, "/"))
  end

  defp do_match([], []), do: true
  defp do_match(["#"], _rest), do: true
  defp do_match(["+" | f_rest], [_ | t_rest]), do: do_match(f_rest, t_rest)
  defp do_match([same | f_rest], [same | t_rest]), do: do_match(f_rest, t_rest)
  defp do_match(_, _), do: false

  defp substitute(pattern, mapper) do
    pattern
    |> String.split("/")
    |> Enum.map_join("/", fn
      ":" <> name -> mapper.(name)
      segment -> segment
    end)
  end

  defp identity_var(:mosquitto, "tenant_id"), do: "%u"
  defp identity_var(:mosquitto, "device_id"), do: "%c"
  defp identity_var(:emqx, "tenant_id"), do: "${username}"
  defp identity_var(:emqx, "device_id"), do: "${clientid}"
  defp identity_var(_, _), do: "+"
end
