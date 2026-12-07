defmodule AshMqtt.Shadow.Info do
  @moduledoc """
  Introspection helpers for the `mqtt_shadow do … end` section.

      AshMqtt.Shadow.Info.declared?(MyApp.Device.Shadow)
      AshMqtt.Shadow.Info.topics(MyApp.Device.Shadow)

  `topics/1` returns four `AshMqtt.Resource.Topic` structs (with
  pattern, qos, retain, payload_format, acl, and the direction of each
  suffix: the device subscribes to `desired` and `delta` and publishes
  `reported` and `get`) — the same struct shape produced by the
  `mqtt do …` DSL, so the same broker-config renderers can consume both
  surfaces uniformly.
  """

  use Spark.InfoGenerator,
    extension: AshMqtt.Shadow,
    sections: [:mqtt_shadow]

  alias AshMqtt.Resource.Topic

  # {suffix, direction from the device's side, retained?}. `delta` is
  # only valid at the moment it is computed and `get` is a request, so
  # neither is ever retained.
  @suffixes [
    {"desired", :inbound, true},
    {"reported", :outbound, true},
    {"delta", :inbound, false},
    {"get", :outbound, false}
  ]

  @doc "Whether the resource declared an `mqtt_shadow` section at all."
  @spec declared?(module()) :: boolean()
  def declared?(resource) do
    case mqtt_shadow_base(resource) do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc """
  Expand the shadow declaration into four `AshMqtt.Resource.Topic`
  structs, one per suffix.
  """
  @spec topics(module()) :: [Topic.t()]
  def topics(resource) do
    if declared?(resource) do
      base = mqtt_shadow_base!(resource)
      qos = mqtt_shadow_qos!(resource)
      retain = mqtt_shadow_retain!(resource)
      fmt = mqtt_shadow_payload_format!(resource)
      acl = mqtt_shadow_acl!(resource)

      as =
        case mqtt_shadow_as(resource) do
          {:ok, value} -> value
          :error -> nil
        end

      for {suffix, direction, retained?} <- @suffixes do
        %Topic{
          pattern: base <> "/" <> suffix,
          as: shadow_as(as, suffix),
          direction: direction,
          qos: qos,
          retain: retained? and retain,
          payload_format: fmt,
          acl: acl
        }
      end
    else
      []
    end
  end

  # `as` is a DSL-declared atom and `suffix` one of the four fixed
  # shadow suffixes, so the set of atoms is bounded.
  # sobelow_skip ["DOS.StringToAtom"]
  defp shadow_as(as, suffix) do
    String.to_atom(Atom.to_string(as || :shadow) <> "_" <> suffix)
  end
end
