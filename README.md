# `ash_mqtt`

MQTT topic declarations on Ash resources, broker ACL generation from
those declarations, and a small MQTT 5 runtime client. Two cooperating
extensions:

* **`AshMqtt.Resource`** — adds an `mqtt do … end` section to a resource
  for declaring topic patterns, QoS, retain, payload format, ACL policy,
  and named actions bound to MQTT topics (optionally request/response
  with MQTT 5 correlation).
* **`AshMqtt.Shadow`** — adds an `mqtt_shadow do … end` section that
  expands a base pattern into the four conventional shadow topics
  (`desired`, `reported`, `delta`, `get`) following the AWS / Azure
  shape so existing tooling and devices interop.

Topic declarations compile to broker-native configuration:

* `AshMqtt.BrokerConfig.Mosquitto.render/2` — Mosquitto ACL file.
* `AshMqtt.BrokerConfig.EMQX.render/2` (and `to_json/2`) — a JSON
  bundle for EMQX (`%{acl: [...], rules: [...]}`).

Both renderers go through `AshMqtt.BrokerConfig`, which combines
declarations from both DSLs so a resource using either or both is
rendered the same way.

## Installation

```elixir
{:ash_mqtt, github: "soot-iot/ash_mqtt", branch: "main"},
# only if you use AshMqtt.Runtime.Transport.EMQTT:
{:emqtt, "~> 1.16"}
```

`mix igniter.install ash_mqtt` (or `mix ash_mqtt.install` in a project
that already has `igniter`) adds `:ash_mqtt` to the formatter's
`import_deps` so the DSL formats without parentheses, creates
`priv/broker/`, and sets `config :ash_mqtt, broker_config_dir:
"priv/broker"`.

Requires Elixir `~> 1.18`; developed and tested on Elixir 1.20.5 /
OTP 29.1.3 (see `.tool-versions`).

## DSL surface

```elixir
defmodule MyApp.Device do
  use Ash.Resource, extensions: [AshMqtt.Resource]

  mqtt do
    qos 1
    retain false
    payload_format :json
    acl :tenant_isolated

    topic "tenants/:tenant_id/devices/:device_id/cmd",
      as: :cmd_in,
      direction: :inbound

    topic "tenants/:tenant_id/devices/:device_id/up",
      as: :events_out,
      direction: :outbound,
      qos: 0

    action :reboot,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot"

    action :read_config,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/read_config",
      reply: true,
      timeout: 5_000
  end
end

defmodule MyApp.Device.Shadow do
  use Ash.Resource, extensions: [AshMqtt.Shadow]

  mqtt_shadow do
    base "tenants/:tenant_id/devices/:device_id/shadow"
    as :device_shadow
    qos 1
    retain true
    payload_format :json
    acl :tenant_isolated

    desired_attributes [:led, :sample_rate, :firmware_version]
    reported_attributes [:led, :sample_rate, :firmware_version, :uptime_s]
  end
end
```

`:variable` placeholders in patterns are translated per broker:

| placeholder   | Mosquitto | EMQX            |
|---------------|-----------|-----------------|
| `:tenant_id`  | `%u`      | `${username}`   |
| `:device_id`  | `%c`      | `${clientid}`   |
| anything else | `+`       | `+`             |

## ACL policies

| name                 | meaning                                                           |
|----------------------|-------------------------------------------------------------------|
| `:tenant_isolated`   | per-cert (`%u` / `${username}`); the default                      |
| `:device_owned`      | per-client-id; pair with `clientid_must_match_username` listener  |
| `:public_subscribe`  | anyone subscribes; only the tenant publishes                      |
| `:public_publish`    | anyone publishes; only the tenant subscribes                      |

An `action ..., reply: true` additionally opens `<topic>/reply/+`, which
is where the runtime client puts its per-request response topics.

## Mix tasks

```sh
mix ash_mqtt.gen.mosquitto_acl --out priv/broker/mosquitto.acl \
                               --resource MyApp.Device \
                               --resource MyApp.Device.Shadow

mix ash_mqtt.gen.emqx_config --out priv/broker/emqx.json \
                             --resource MyApp.Device
```

`--out` is optional. It defaults to `mosquitto.acl` / `emqx.json` inside
the directory set by `config :ash_mqtt, broker_config_dir: ...`
(`priv/broker` when unset).

Pushing the EMQX bundle to a live broker is left to the operator; the
renderers stop at producing the artifacts (see "Not implemented").

## Runtime

`AshMqtt.Runtime.Client` is a `GenServer` that owns an MQTT
connection, publishes / subscribes, and tracks pending request/reply
correlations. It runs on top of any module implementing the
`AshMqtt.Runtime.Transport` behavior. Two implementations ship:

| transport                              | use                                                      |
|----------------------------------------|----------------------------------------------------------|
| `AshMqtt.Runtime.Transport.EMQTT`      | production; talks to a real broker via the `:emqtt` lib |
| `AshMqtt.Runtime.Transport.Test`       | in-memory; tests record published messages + inject inbound deliveries |

```elixir
{:ok, client} =
  AshMqtt.Runtime.Client.start_link(
    transport: AshMqtt.Runtime.Transport.EMQTT,
    transport_opts: [
      host: ~c"broker.example.com",
      port: 8883,
      ssl: true,
      ssl_opts: [
        certfile: "priv/pki/client_chain.pem",
        keyfile:  "priv/pki/client_key.pem",
        cacertfile: "priv/pki/trust_bundle.pem",
        verify: :verify_peer
      ]
    ]
  )

# Fire-and-forget
:ok = AshMqtt.Runtime.Client.publish(client, "topic/up", "hello")

# Request / reply (MQTT 5 correlation). The response topic is
# "<request topic>/reply/<correlation hex>" unless the client was
# started with :reply_prefix.
{:ok, reply} =
  AshMqtt.Runtime.Client.invoke(client,
    "tenants/acme/devices/d1/cmd/read_config",
    payload: <<>>, timeout: 5_000)

# Server-side dispatcher: the handler may return :ok / {:reply, body} /
# {:reply, body, opts}. {:reply, _} publishes the body to the request's
# response_topic with the same correlation_data.
:ok =
  AshMqtt.Runtime.Client.dispatch(client,
    "tenants/+/devices/+/cmd/reboot",
    fn msg -> handle_reboot(msg) end)
```

`:emqtt` is an `optional: true` dependency — operators who only use
the DSL + broker-config generators don't pull it (and its
`:quicer` C-NIF) into their build.

Building `:emqtt` compiles the `:quicer` NIF (msquic) from source,
which needs `cmake` and a C toolchain. With emqtt 1.16.2 / quicer
0.2.15 that build works with GCC 13 (Ubuntu 24.04) and fails with
GCC 15 (Ubuntu 26.04); CI is pinned to `ubuntu-24.04` for that reason.

## Not implemented

* The DSL and the runtime are not connected. `action :name, topic: ...`
  records a name, topic, `reply`, `timeout`, `qos` and `payload_format`;
  nothing checks that an Ash action of that name exists, and
  `AshMqtt.Runtime.Client` neither calls Ash actions nor reads the
  declarations. `invoke/3` and `dispatch/3` take plain topic strings
  and binaries; encoding payloads per `payload_format` is up to the
  caller.
* The `acl` entries of the EMQX bundle are this library's own shape
  (`permission` / `action` / `topic` plus a `username` or `clientid`
  placeholder), not a body that EMQX's authorization REST API accepts
  as is. Whoever pushes the bundle has to map them onto the
  authorization source in use. The `rules` entries are
  `SELECT * FROM "<topic>"` statements without actions or a schema
  binding, and their topic keeps the `${username}` / `${clientid}`
  placeholders, which the rule engine does not expand, so on their own
  they validate nothing.
* `:device_owned` renders the same Mosquitto lines as
  `:tenant_isolated` plus a comment; the difference only exists on
  EMQX (`clientid` instead of `username` match).

## Out of scope (v0.1)

* Topic alias optimisation, custom QoS upgrade/downgrade flows, sticky
  session management beyond MQTT 5 defaults.
* Reconnect / backoff policy in the runtime client. Operators wrap the
  GenServer in a `Supervisor` for restart; smarter retry comes later.
* Live EMQX dashboard push (the renderer's output is REST-shaped, but
  the HTTP client lives in operator code).

## Tests

```sh
mix test
```

The unit suite covers the topic helpers, DSL parsing and `Info`
functions, broker-config dispatch, Mosquitto ACL and EMQX JSON
rendering, shadow expansion, the mix tasks and installer, and the
runtime client over the in-memory `Test` transport.

### Integration tests (optional, opt-in)

A second suite under `test/integration/` exercises the runtime client
against a real MQTT 5 broker via the `:emqtt`-backed transport. It is
tagged `:integration` and excluded by default, so plain `mix test`
never starts a broker.

Bring the brokers up locally with the bundled compose file:

```sh
docker compose -f docker/docker-compose.yml up -d
```

This runs `emqx/emqx:5.8.0` on port `1883` and
`eclipse-mosquitto:2.0` on port `1884`, both with anonymous MQTT 5
enabled.

Run the suite against either broker:

```sh
MQTT_BROKER=emqx       mix test --only integration
MQTT_BROKER=mosquitto  mix test --only integration
```

Override `MQTT_HOST`, `MQTT_EMQX_PORT`, `MQTT_MOSQUITTO_PORT` to point
at a non-local stack.

The integration suite covers connect/disconnect lifecycle, connect
failure to a closed port, QoS 0 and QoS 1 publish→subscribe delivery,
single-level (`+`) and multi-level (`#`) wildcard subscriptions,
retained-message delivery to a late subscriber, MQTT 5 property
round-trip (Content-Type), and the full `invoke` ↔ `dispatch`
request/reply flow including timeout, two concurrent invokes routed by
correlation-data, handler returning `:ok`, and a raising handler
leaving both clients alive.

CI (`.github/workflows/ci.yml`) has two jobs: static checks plus the
unit suite, and the integration suite once per broker.
