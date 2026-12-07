defmodule AshMqtt.BrokerConfig do
  @moduledoc """
  Unified surface for collecting topics, actions and commands across the
  `AshMqtt.Resource` and `AshMqtt.Shadow` extensions, and for turning
  them into the broker-neutral list of grants that
  `AshMqtt.BrokerConfig.Mosquitto` and `AshMqtt.BrokerConfig.EMQX`
  render.

  ## Who the grants are for

  The generated rules are for **devices**: clients whose identity the
  broker has authenticated, with the tenant as the MQTT username and the
  device id as the MQTT client id (`AshMqtt.Topic` maps `:tenant_id` and
  `:device_id` onto them). It is the broker's authentication setup that
  has to guarantee those two values; the rules only compare against
  them, and a client chooses both itself unless the broker checks
  them. For devices that authenticate with a TLS client certificate see
  `AshMqtt.BrokerConfig.EMQX.Auth` and the `identity: :certificate`
  option of both renderers. The backend that serves the declared actions needs access to
  every tenant's topics and is granted it separately, with the
  renderers' `:backend_users` option or the broker's own superuser
  mechanism.

  ## Direction

  `direction` is written from the device's point of view:

    * `:inbound` — backend to device; the device may subscribe.
    * `:outbound` — device to backend; the device may publish.
    * `:bidirectional` — both.

  ## ACL policies

    * `:tenant_isolated` — binds `:tenant_id` only. A client may use the
      topic for every device of its own tenant (`:device_id` renders as
      `+`). The pattern must contain `:tenant_id`.
    * `:device_owned` — binds `:device_id`, and `:tenant_id` when the
      pattern has one. A client may only use its own device's topic. The
      pattern must contain `:device_id`.
    * `:public_subscribe` — every client may subscribe (all placeholders
      render as `+`). Publishing is limited to the owner (both identity
      placeholders bound) and only granted when the direction lets
      devices publish.
    * `:public_publish` — every client may publish. Subscribing is
      limited to the owner and only granted when the direction lets
      devices subscribe.

  ## Actions

  An `action` is served by the backend (`AshMqtt.Runtime.Listener`).
  Devices get publish on the action topic and, for `reply: true`,
  subscribe on `<topic>/reply/+`, both bound per the action's policy
  (`:tenant_isolated` or `:device_owned`).

  ## Commands

  A `command` is handled by the device. Devices get subscribe on the
  command topic and, for `reply: true`, publish on `<topic>/reply/+`,
  both bound per the command's policy: `:device_owned` unless the
  command says `acl: :tenant_isolated`. The backend, which publishes
  the commands and subscribes to the replies, is covered by
  `:backend_users`.

  `command_descriptors/1` is the stable description of a resource's
  commands for consumers outside this library (contract bundles,
  device code generators).
  """

  alias AshMqtt.Resource.{Action, Command, Info, Topic}

  defmodule Grant do
    @moduledoc """
    One broker-neutral permission derived from a declaration.

      * `:access` — `:publish`, `:subscribe` or `:all`, from the
        device's side.
      * `:pattern` — the declared `:placeholder` pattern.
      * `:bind` — the identity placeholders the rule binds to the
        connected client; all other placeholders are `+`.
      * `:policy` — the ACL policy the grant came from.
      * `:resource` / `:source` — where it was declared
        (`{:topic, as}`, `{:action, name}`, `{:reply, name}`,
        `{:command, name}` or `{:command_reply, name}`).
    """

    @enforce_keys [:access, :pattern, :bind, :policy, :resource, :source]
    defstruct [:access, :pattern, :bind, :policy, :resource, :source]

    @type t :: %__MODULE__{
            access: :publish | :subscribe | :all,
            pattern: String.t(),
            bind: [:tenant_id | :device_id],
            policy: AshMqtt.Resource.Topic.acl(),
            resource: module(),
            source: {:topic | :action | :reply | :command | :command_reply, atom() | nil}
          }
  end

  @doc "Every topic declared on a resource via either DSL."
  @spec topics(module()) :: [Topic.t()]
  def topics(resource) do
    base_topics(resource) ++ shadow_topics(resource)
  end

  @doc "Every action declared on a resource via the resource DSL."
  @spec actions(module()) :: [Action.t()]
  def actions(resource) do
    if uses_resource_extension?(resource) do
      AshMqtt.Resource.Info.actions(resource)
    else
      []
    end
  end

  @doc "Every command declared on a resource via the resource DSL."
  @spec commands(module()) :: [Command.t()]
  def commands(resource) do
    if uses_resource_extension?(resource) do
      AshMqtt.Resource.Info.commands(resource)
    else
      []
    end
  end

  @typedoc """
  A command with every default resolved. See `command_descriptors/1`.
  """
  @type command_descriptor :: %{
          name: atom(),
          topic: AshMqtt.pattern(),
          reply: boolean(),
          reply_topic: AshMqtt.pattern() | nil,
          timeout: pos_integer(),
          payload_format: Command.format(),
          reply_format: Command.format() | nil,
          qos: 0 | 1 | 2,
          acl: :device_owned | :tenant_isolated
        }

  @doc """
  The commands a resource declares, as plain maps with every default
  resolved, in declaration order. A resource without the `mqtt` section
  or without commands gives `[]`.

  Each map has exactly these keys:

    * `:name` — the command's name (atom).
    * `:topic` — the pattern the backend publishes the command on and
      the device subscribes to, with `:placeholder` segments, e.g.
      `"tenants/:tenant_id/devices/:device_id/cmd/reboot"`.
    * `:reply` — whether the device answers.
    * `:reply_topic` — for `reply: true`, the pattern
      `"<topic>/reply/+"`: the backend picks one id per request, names
      `<topic>/reply/<id>` as the MQTT 5 response topic and the device
      publishes its reply there with the request's correlation data.
      `nil` otherwise.
    * `:timeout` — milliseconds the backend waits for the reply.
    * `:payload_format` — `:json`, `:cbor`, `:arrow_ipc`, `:opaque` or
      `:empty` (no payload).
    * `:reply_format` — format of the reply body for `reply: true`,
      `nil` otherwise.
    * `:qos` — QoS of the command publish, the device's subscription
      and the reply.
    * `:acl` — `:device_owned` or `:tenant_isolated`.

  Keys are only ever added to this map, never renamed or removed.
  """
  @spec command_descriptors(module()) :: [command_descriptor()]
  def command_descriptors(resource) do
    for %Command{} = command <- commands(resource) do
      reply? = command.reply == true

      %{
        name: command.name,
        topic: command.topic,
        reply: reply?,
        reply_topic: if(reply?, do: reply_pattern(command.topic)),
        timeout: command.timeout,
        payload_format: Info.effective_payload_format(resource, command),
        reply_format: if(reply?, do: Info.effective_reply_format(resource, command)),
        qos: Info.effective_qos(resource, command),
        acl: Info.effective_acl(resource, command)
      }
    end
  end

  @doc """
  The pattern replies to an action or command on `topic` are published
  under: `<topic>/reply/+`.
  """
  @spec reply_pattern(AshMqtt.pattern()) :: String.t()
  def reply_pattern(topic), do: topic <> "/reply/+"

  @doc "Every topic across a list of resources, flattened."
  @spec topics_for_all([module()]) :: [Topic.t()]
  def topics_for_all(resources) when is_list(resources) do
    Enum.flat_map(resources, &topics/1)
  end

  @doc """
  The grants a resource's declarations amount to, in declaration order
  (topics, shadow topics, actions, then commands).
  """
  @spec grants(module()) :: [Grant.t()]
  def grants(resource) do
    topic_grants =
      resource
      |> topics()
      |> Enum.flat_map(fn %Topic{} = topic ->
        policy = topic.acl || section_acl(resource)

        topic_grants(policy, topic.direction || :bidirectional, %{
          pattern: topic.pattern,
          policy: policy,
          resource: resource,
          source: {:topic, topic.as}
        })
      end)

    action_grants =
      resource
      |> actions()
      |> Enum.flat_map(fn %Action{} = action ->
        policy = Info.effective_acl(resource, action)
        bind = bind_for(policy, action.topic)

        base = %{policy: policy, resource: resource, bind: bind}

        request =
          struct!(
            Grant,
            Map.merge(base, %{
              access: :publish,
              pattern: action.topic,
              source: {:action, action.name}
            })
          )

        if action.reply do
          reply =
            struct!(
              Grant,
              Map.merge(base, %{
                access: :subscribe,
                pattern: reply_pattern(action.topic),
                source: {:reply, action.name}
              })
            )

          [request, reply]
        else
          [request]
        end
      end)

    topic_grants ++ action_grants ++ command_grants(resource)
  end

  # The mirror image of an action: the device receives the request and
  # publishes the reply.
  defp command_grants(resource) do
    resource
    |> commands()
    |> Enum.flat_map(fn %Command{} = command ->
      policy = Info.effective_acl(resource, command)

      base = %{
        policy: policy,
        resource: resource,
        bind: bind_for(policy, command.topic)
      }

      request =
        struct!(
          Grant,
          Map.merge(base, %{
            access: :subscribe,
            pattern: command.topic,
            source: {:command, command.name}
          })
        )

      if command.reply do
        reply =
          struct!(
            Grant,
            Map.merge(base, %{
              access: :publish,
              pattern: reply_pattern(command.topic),
              source: {:command_reply, command.name}
            })
          )

        [request, reply]
      else
        [request]
      end
    end)
  end

  @doc "The identity placeholders a policy binds for a pattern."
  @spec bind_for(Topic.acl() | :owner, AshMqtt.pattern()) :: [:tenant_id | :device_id]
  def bind_for(:tenant_isolated, pattern), do: present(pattern, [:tenant_id])
  def bind_for(_owner, pattern), do: present(pattern, [:tenant_id, :device_id])

  defp present(pattern, names) do
    variables = AshMqtt.Topic.variables(pattern)
    Enum.filter(names, &(&1 in variables))
  end

  defp section_acl(resource) do
    if uses_resource_extension?(resource),
      do: Info.mqtt_acl!(resource),
      else: AshMqtt.Shadow.Info.mqtt_shadow_acl!(resource)
  end

  defp topic_grants(policy, direction, base) when policy in [:tenant_isolated, :device_owned] do
    [grant(base, direction_access(direction), bind_for(policy, base.pattern))]
  end

  defp topic_grants(:public_subscribe, direction, base) do
    public = grant(base, :subscribe, [])

    if direction in [:outbound, :bidirectional],
      do: [public, grant(base, :publish, bind_for(:owner, base.pattern))],
      else: [public]
  end

  defp topic_grants(:public_publish, direction, base) do
    public = grant(base, :publish, [])

    if direction in [:inbound, :bidirectional],
      do: [public, grant(base, :subscribe, bind_for(:owner, base.pattern))],
      else: [public]
  end

  defp grant(base, access, bind) do
    struct!(Grant, Map.merge(base, %{access: access, bind: bind}))
  end

  defp direction_access(:inbound), do: :subscribe
  defp direction_access(:outbound), do: :publish
  defp direction_access(:bidirectional), do: :all

  @doc "Whether the resource opted into the `mqtt do …` DSL."
  @spec uses_resource_extension?(module()) :: boolean()
  def uses_resource_extension?(resource), do: has_extension?(resource, AshMqtt.Resource)

  @doc "Whether the resource opted into the `mqtt_shadow do …` DSL."
  @spec uses_shadow_extension?(module()) :: boolean()
  def uses_shadow_extension?(resource), do: has_extension?(resource, AshMqtt.Shadow)

  defp base_topics(resource) do
    if uses_resource_extension?(resource) do
      AshMqtt.Resource.Info.topics(resource)
    else
      []
    end
  end

  defp shadow_topics(resource) do
    if uses_shadow_extension?(resource) do
      AshMqtt.Shadow.Info.topics(resource)
    else
      []
    end
  end

  defp has_extension?(resource, extension) do
    extensions = Spark.extensions(resource)
    extension in extensions
  rescue
    _ -> false
  end
end
