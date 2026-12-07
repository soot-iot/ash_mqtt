defmodule AshMqtt.Resource do
  @moduledoc """
  Ash resource extension that adds an `mqtt do … end` section.

  ## Surface

      defmodule MyApp.Device do
        use Ash.Resource, extensions: [AshMqtt.Resource]

        mqtt do
          # Section defaults; topic-level overrides take precedence.
          qos 1
          retain false
          payload_format :json
          acl :tenant_isolated

          topic "tenants/:tenant_id/devices/:device_id/cmd",
            as: :cmd_in,
            direction: :inbound

          topic "tenants/:tenant_id/devices/:device_id/up",
            as: :events_out,
            direction: :outbound

          # An Ash action of this resource, served by the backend:
          # devices publish requests, the backend replies.
          action :register,
            topic: "tenants/:tenant_id/devices/:device_id/actions/register",
            reply: true,
            timeout: 5_000

          # A command handled by the device: the backend publishes, the
          # device subscribes and (with `reply: true`) answers.
          command :reboot,
            topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
            payload_format: :empty

          command :read_config,
            topic: "tenants/:tenant_id/devices/:device_id/cmd/read_config",
            reply: true,
            timeout: 5_000
        end
      end

  ## Actions and commands

  The two are mirror images:

  |                      | `action`                              | `command`                               |
  |----------------------|---------------------------------------|-----------------------------------------|
  | handled by           | the backend (an Ash action)           | the device                              |
  | request published by | the device                            | the backend                             |
  | request topic        | `topic`                               | `topic`                                 |
  | reply topic          | `<topic>/reply/<id>`                  | `<topic>/reply/<id>`                    |
  | sent with            | `AshMqtt.Runtime.call/6`              | `AshMqtt.Runtime.send_command/6`        |
  | served by            | `AshMqtt.Runtime.Listener`            | the device's own MQTT code              |
  | default ACL          | the section's `acl`                   | `:device_owned`                         |

  Use `AshMqtt.Resource.Info` to introspect a resource's MQTT
  declarations at runtime, or `AshMqtt.BrokerConfig` to render
  broker-specific configuration.
  """

  @topic %Spark.Dsl.Entity{
    name: :topic,
    target: AshMqtt.Resource.Topic,
    args: [:pattern],
    schema: [
      pattern: [
        type: :string,
        required: true,
        doc: "The topic pattern. Use `:variable` for placeholders."
      ],
      as: [
        type: :atom,
        doc: "A short name used to refer to this topic from code or other declarations."
      ],
      direction: [
        type: {:one_of, [:inbound, :outbound, :bidirectional]},
        default: :bidirectional,
        doc: "Who is allowed to publish vs. subscribe."
      ],
      qos: [
        type: {:one_of, [0, 1, 2]},
        doc: "Per-topic QoS override. Defaults to the section-level qos."
      ],
      retain: [
        type: :boolean,
        doc: "Per-topic retain override. Defaults to the section-level retain."
      ],
      payload_format: [
        type: {:one_of, [:json, :cbor, :arrow_ipc, :opaque]},
        doc: "Per-topic payload format. Defaults to the section-level payload_format."
      ],
      acl: [
        type: {:one_of, [:tenant_isolated, :device_owned, :public_subscribe, :public_publish]},
        doc: "Per-topic ACL override. Defaults to the section-level acl."
      ]
    ]
  }

  @action %Spark.Dsl.Entity{
    name: :action,
    target: AshMqtt.Resource.Action,
    args: [:name],
    schema: [
      name: [
        type: :atom,
        required: true,
        doc:
          "Name of the Ash action on this resource that a message on the topic invokes. Checked at compile time."
      ],
      topic: [
        type: :string,
        required: true,
        doc:
          "Topic pattern at which the action is invoked. Placeholder values are passed to the action as inputs of the same name."
      ],
      reply: [
        type: :boolean,
        default: false,
        doc:
          "If true, the action is request/response: the caller supplies an MQTT 5 response topic under `<topic>/reply/` and the result is published there with the request's correlation data."
      ],
      timeout: [
        type: :pos_integer,
        default: 5_000,
        doc: "Milliseconds `AshMqtt.Runtime.call/6` waits for the reply when `reply: true`."
      ],
      payload_format: [
        type: {:one_of, [:json, :cbor]},
        doc:
          "Payload format for the request and (if applicable) reply body. Defaults to the section-level payload_format, which must then be `:json` or `:cbor`."
      ],
      qos: [
        type: {:one_of, [0, 1, 2]},
        doc: "Per-action QoS override. Defaults to the section-level qos."
      ],
      acl: [
        type: {:one_of, [:tenant_isolated, :device_owned]},
        doc: "Per-action ACL override. Defaults to the section-level acl."
      ]
    ]
  }

  @command %Spark.Dsl.Entity{
    name: :command,
    target: AshMqtt.Resource.Command,
    args: [:name],
    schema: [
      name: [
        type: :atom,
        required: true,
        doc:
          "Name of the command. Unlike an `action` it does not refer to anything on the resource; the device handles it."
      ],
      topic: [
        type: :string,
        required: true,
        doc:
          "Topic pattern the backend publishes the command on and the device subscribes to, e.g. `tenants/:tenant_id/devices/:device_id/cmd/reboot`."
      ],
      reply: [
        type: :boolean,
        default: false,
        doc:
          "If true, the device answers: the backend supplies an MQTT 5 response topic `<topic>/reply/<id>` and the device publishes its reply there with the request's correlation data."
      ],
      timeout: [
        type: :pos_integer,
        default: 5_000,
        doc:
          "Milliseconds `AshMqtt.Runtime.send_command/6` waits for the reply when `reply: true`."
      ],
      payload_format: [
        type: {:one_of, [:json, :cbor, :arrow_ipc, :opaque, :empty]},
        doc:
          "Format of the command payload. Defaults to the section-level payload_format. `:empty` is a command without a payload."
      ],
      reply_format: [
        type: {:one_of, [:json, :cbor, :arrow_ipc, :opaque, :empty]},
        doc:
          "Format of the device's reply. Defaults to the command's payload format, or `:opaque` when that is `:empty`."
      ],
      qos: [
        type: {:one_of, [0, 1, 2]},
        doc: "Per-command QoS override. Defaults to the section-level qos."
      ],
      acl: [
        type: {:one_of, [:device_owned, :tenant_isolated]},
        default: :device_owned,
        doc:
          "ACL policy. `:device_owned` (the default, whatever the section-level acl is) lets a device subscribe only to its own command topic and publish only its own replies. `:tenant_isolated` opens both to every client of the tenant."
      ]
    ]
  }

  @mqtt %Spark.Dsl.Section{
    name: :mqtt,
    describe: "MQTT topic declarations, action exposure and device commands for this resource.",
    entities: [@topic, @action, @command],
    schema: [
      qos: [
        type: {:one_of, [0, 1, 2]},
        default: 1,
        doc: "Section-level QoS default."
      ],
      retain: [
        type: :boolean,
        default: false,
        doc: "Section-level retain default."
      ],
      payload_format: [
        type: {:one_of, [:json, :cbor, :arrow_ipc, :opaque]},
        default: :json,
        doc: "Section-level payload format default."
      ],
      acl: [
        type: {:one_of, [:tenant_isolated, :device_owned, :public_subscribe, :public_publish]},
        default: :tenant_isolated,
        doc: "Section-level ACL policy default."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@mqtt],
    transformers: [AshMqtt.Resource.Transformers.ValidateDeclarations]
end
