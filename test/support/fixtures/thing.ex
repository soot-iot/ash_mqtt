defmodule AshMqtt.Test.Fixtures.Thing do
  @moduledoc """
  Fixture that uses every ACL policy, every action type and commands. The broker
  enforcement tests render it into real broker configuration and the
  action tests serve it through `AshMqtt.Runtime.Listener`.
  """

  use Ash.Resource,
    domain: AshMqtt.Test.Fixtures.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshMqtt.Resource]

  ets do
    private? false
  end

  attributes do
    uuid_primary_key :id
    attribute :tenant_id, :string, allow_nil?: false, public?: true
    attribute :device_id, :string, allow_nil?: false, public?: true
    attribute :label, :string, public?: true
    attribute :secret, :string, public?: false
  end

  actions do
    defaults [:read]

    create :register do
      accept [:tenant_id, :device_id, :label]
    end

    read :list_mine do
      argument :tenant_id, :string, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
    end

    update :rename do
      accept [:label]
      require_atomic? false
    end

    destroy :retire do
      require_atomic? false
    end

    action :echo, :map do
      argument :tenant_id, :string, allow_nil?: false
      argument :device_id, :string, allow_nil?: false
      argument :value, :integer, allow_nil?: false

      run fn input, context ->
        {:ok,
         %{
           tenant_id: input.arguments.tenant_id,
           device_id: input.arguments.device_id,
           value: input.arguments.value,
           actor_tenant: context.actor.tenant_id,
           actor_device: context.actor.device_id
         }}
      end
    end
  end

  policies do
    # Records are only visible to, and changeable by, their own tenant.
    policy action_type([:read, :update, :destroy]) do
      authorize_if expr(tenant_id == ^actor(:tenant_id))
    end

    policy action_type([:create, :action]) do
      authorize_if actor_present()
    end
  end

  mqtt do
    qos 1
    payload_format :json
    acl :device_owned

    topic "tenants/:tenant_id/devices/:device_id/telemetry",
      as: :telemetry,
      direction: :outbound

    topic "tenants/:tenant_id/devices/:device_id/commands",
      as: :commands,
      direction: :inbound

    topic "tenants/:tenant_id/devices/:device_id/state",
      as: :state,
      direction: :bidirectional,
      payload_format: :cbor

    topic "tenants/:tenant_id/devices/:device_id/presence",
      as: :presence,
      direction: :bidirectional,
      acl: :tenant_isolated

    topic "tenants/:tenant_id/announcements",
      as: :announcements,
      direction: :outbound,
      acl: :public_subscribe

    topic "tenants/:tenant_id/feedback",
      as: :feedback,
      direction: :inbound,
      acl: :public_publish

    action :register,
      topic: "tenants/:tenant_id/devices/:device_id/actions/register",
      reply: true

    action :echo,
      topic: "tenants/:tenant_id/devices/:device_id/actions/echo",
      reply: true,
      payload_format: :cbor,
      timeout: 4_000

    action :rename,
      topic: "tenants/:tenant_id/devices/:device_id/actions/rename",
      reply: true

    action :list_mine,
      topic: "tenants/:tenant_id/actions/list",
      reply: true,
      acl: :tenant_isolated

    action :retire,
      topic: "tenants/:tenant_id/devices/:device_id/actions/retire"

    # Handled by the device; the layout is the one soot_device uses.
    command :reboot,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
      payload_format: :empty

    command :read_config,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/read_config",
      reply: true,
      timeout: 3_000

    command :blob,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/blob",
      reply: true,
      payload_format: :opaque,
      reply_format: :cbor,
      qos: 2

    command :locate,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/locate",
      reply: true,
      acl: :tenant_isolated
  end
end
