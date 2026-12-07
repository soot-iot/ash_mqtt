# `ash_mqtt`

MQTT for Ash resources: declare topics, MQTT-invocable actions and
device commands on a resource, generate broker authorization rules from
the declarations, serve the actions and send the commands at runtime.

* **`AshMqtt.Resource`** adds an `mqtt do … end` section to a resource:
  topic patterns with QoS, retain, payload format and ACL policy, Ash
  actions exposed at MQTT topics, and commands the backend sends to
  devices (both optionally request/response over MQTT 5 response topics
  and correlation data).
* **`AshMqtt.Shadow`** adds an `mqtt_shadow do … end` section that
  declares a device shadow: a base pattern expanded into the four
  shadow topics (`desired`, `reported`, `delta`, `get`).
  **`AshMqtt.Runtime.ShadowListener`** is the backend side of that
  protocol; the state itself lives in your application, behind an
  `AshMqtt.Shadow.Store`.
* **`AshMqtt.BrokerConfig.Mosquitto`** and
  **`AshMqtt.BrokerConfig.EMQX`** render the declarations into a
  Mosquitto `acl_file` and an EMQX `acl.conf`;
  `AshMqtt.BrokerConfig.EMQX.Api` loads the latter into a running EMQX.
* **`AshMqtt.Runtime.Listener`** subscribes to the declared action
  topics and runs the Ash actions; **`AshMqtt.Runtime`** publishes,
  subscribes, calls actions and sends commands by declaration;
  **`AshMqtt.Runtime.Client`** is the MQTT 5 client underneath.

## Installation

```elixir
{:ash_mqtt, github: "soot-iot/ash_mqtt", branch: "main"},
# only if you use AshMqtt.Runtime.Transport.EMQTT:
{:emqtt, "~> 1.16"},
# only for payload_format :cbor / :arrow_ipc:
{:cbor, "~> 1.0"},
{:arrow, github: "lawik/arrow", branch: "main"}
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

    topic "tenants/:tenant_id/devices/:device_id/notices",
      as: :notices,
      direction: :inbound

    topic "tenants/:tenant_id/devices/:device_id/up",
      as: :events_out,
      direction: :outbound,
      qos: 0

    # Ash actions of this resource, served by the backend.
    action :check_in,
      topic: "tenants/:tenant_id/devices/:device_id/actions/check_in"

    action :register,
      topic: "tenants/:tenant_id/devices/:device_id/actions/register",
      reply: true,
      timeout: 5_000

    # Commands, handled by the device.
    command :reboot,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
      payload_format: :empty

    command :read_config,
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
    acl :device_owned

    desired_attributes [:led, :sample_rate, :firmware_version]
    reported_attributes [:led, :sample_rate, :firmware_version, :uptime_s]
  end
end
```

An `action` names an Ash action of the resource; a declaration that
does not is a compile error. So are a `:tenant_isolated` pattern without
`:tenant_id` and a `:device_owned` pattern without `:device_id`.

### Actions and commands

Both are requests with an optional reply; they differ in who handles
them.

|                      | `action`                          | `command`                             |
|----------------------|-----------------------------------|---------------------------------------|
| handled by           | the backend, as an Ash action     | the device                            |
| request published by | the device                        | the backend                           |
| request topic        | `topic`                           | `topic`                               |
| reply topic          | `<topic>/reply/<id>`              | `<topic>/reply/<id>`                  |
| sent with            | `AshMqtt.Runtime.call/6`          | `AshMqtt.Runtime.send_command/6`      |
| served by            | `AshMqtt.Runtime.Listener`        | the device's MQTT code                |
| payload formats      | `:json`, `:cbor`                  | any, plus `:empty`; `reply_format:`   |
| ACL                  | section default                   | `:device_owned` unless set            |

In both cases the requester picks `<id>` (32 hex characters from
`AshMqtt.Runtime`), sends `<topic>/reply/<id>` as the MQTT 5 response
topic together with correlation data, and the other side publishes its
answer there with the same correlation data.

A `command` name does not refer to anything on the resource. What the
reply of a command contains, including how a device reports a failure,
is between the backend and the device; `ash_mqtt` decodes it with
`reply_format` (default: the command's `payload_format`, or `:opaque`
for an `:empty` command).

`AshMqtt.BrokerConfig.command_descriptors/1` returns a resource's
commands with all defaults resolved, as maps with the keys `:name`,
`:topic`, `:reply`, `:reply_topic` (`"<topic>/reply/+"` or `nil`),
`:timeout`, `:payload_format`, `:reply_format`, `:qos` and `:acl`. It is
the interface for code that describes the commands to devices (a
contract bundle, a device code generator).

## Identity and ACL policies

The generated rules are written for **devices** that the broker has
authenticated with the tenant as MQTT username and the device id as
MQTT client id. Two placeholder names are tied to that identity; every
other placeholder is a free single-level wildcard:

| placeholder   | bound to   | Mosquitto | EMQX            |
|---------------|------------|-----------|-----------------|
| `:tenant_id`  | username   | `%u`      | `${username}`   |
| `:device_id`  | client id  | `%c`      | `${clientid}`   |
| anything else | nothing    | `+`       | `+`             |

The policy decides which of the two a rule binds:

| policy               | a client may use the topic…                                                                 |
|----------------------|---------------------------------------------------------------------------------------------|
| `:tenant_isolated`   | of any device of its own tenant (`:tenant_id` bound, `:device_id` is `+`); the default        |
| `:device_owned`      | of its own device only (`:device_id` bound, and `:tenant_id` when the pattern has one)       |
| `:public_subscribe`  | to subscribe: every client. To publish: the owner (both placeholders bound)                  |
| `:public_publish`    | to publish: every client. To subscribe: the owner                                            |

`direction` is from the device's point of view: `:inbound` lets the
device subscribe, `:outbound` lets it publish, `:bidirectional` both.
For the public policies the owner's side is only granted when the
direction includes it.

For an `action`, devices may publish on the action topic and, with
`reply: true`, subscribe to `<topic>/reply/+`. Actions take
`:tenant_isolated` or `:device_owned` (`acl:` on the action, else the
section default).

A `command` is the reverse: devices may subscribe to the command topic
and, with `reply: true`, publish on `<topic>/reply/+`. Commands are
`:device_owned` whatever the section default is, so a device receives
only its own commands and can answer only for itself;
`acl: :tenant_isolated` on a command opens it to the whole tenant.
Publishing commands and reading replies is left to the backend users.

The rules compare topics against the username and client id; making
sure a client cannot pick someone else's is the job of the broker's
authentication (for example mutual TLS with the certificate identity
as username, and the client id tied to it). The backend that serves
actions and consumes device traffic needs access across tenants: name
its username with `backend_users:` / `--backend-user`, or make it a
superuser in the broker.

What that looks like in the two files (`mosquitto.acl` on the left,
`emqx_acl.conf` on the right):

```
pattern read tenants/%u/devices/+/notices             {allow, all, subscribe, ["tenants/${username}/devices/+/notices"]}.
pattern write tenants/%u/devices/%c/telemetry         {allow, all, publish, ["tenants/${username}/devices/${clientid}/telemetry"]}.
pattern read tenants/+/announcements                  {allow, all, subscribe, ["tenants/+/announcements"]}.
user backend / topic readwrite #                      {allow, {username, "backend"}, all, ["#"]}.
(acl_file denies the rest)                            {deny, all}.
```

## Mix tasks

```sh
mix ash_mqtt.gen.mosquitto_acl --resource MyApp.Device \
                               --resource MyApp.Device.Shadow \
                               --backend-user backend
# -> priv/broker/mosquitto.acl

mix ash_mqtt.gen.emqx_acl --resource MyApp.Device --backend-user backend
# -> priv/broker/emqx_acl.conf

mix ash_mqtt.push.emqx_acl --url http://localhost:18083 \
                           --api-key "$EMQX_API_KEY" --api-secret "$EMQX_API_SECRET"
```

`--out` overrides the output path, which otherwise is `mosquitto.acl` /
`emqx_acl.conf` inside the directory set by
`config :ash_mqtt, broker_config_dir: ...` (`priv/broker` when unset).
Both files are plain text with one rule per line, meant to be committed
and diffed.

* **Mosquitto**: point `acl_file` at the file and run the listener with
  `allow_anonymous false`. An `acl_file` denies whatever it does not
  allow, but it cannot refuse a subscription, shared ones included:
  see "Serving actions" before giving a listener a `share_group:`.
* **EMQX 5.x / 6.x**: the file is the content of the `file`
  authorization source. Mount it as `etc/acl.conf`, or push it:
  `mix ash_mqtt.push.emqx_acl` (`AshMqtt.BrokerConfig.EMQX.Api.push/2`)
  sends `PUT /api/v5/authorization/sources/file` with
  `{"type": "file", "enable": true, "rules": "<file content>"}` and
  falls back to `POST /api/v5/authorization/sources` when the broker
  has no file source. The file ends in `{deny, all}.`; the broker needs
  an authenticator so that `${username}` means something.

## Runtime

### Serving actions

`AshMqtt.Runtime.Listener` subscribes to every declared action topic
and turns each message into a call of the Ash action:

```elixir
children = [
  {AshMqtt.Runtime.Listener,
   resources: [MyApp.Device],
   transport: AshMqtt.Runtime.Transport.EMQTT,
   transport_opts: [host: ~c"broker.example.com", port: 8883, username: "backend", ssl: true, ...]}
]
```

* The topic's placeholder values are passed to the action as inputs of
  the same name (when the action accepts them) and override the
  payload, which is decoded per `payload_format` (`:json` or `:cbor`)
  and must be a map.
* The action runs with `authorize?: true` and an `AshMqtt.Actor`
  holding the tenant and device the ACL policy vouches for
  (`device_id` only under `:device_owned`). `actor:` and `tenant:`
  options map it to your own actor / Ash tenant; by default the tenant
  is `:tenant_id` for resources with multitenancy.
* `:create`, `:read` and generic actions are called directly. `:update`
  and `:destroy` first fetch the record by primary key, taken from the
  topic variables or the payload.
* Several listeners (one per backend node) each get every request
  unless they are given the same `share_group:`. With one they
  subscribe with MQTT 5 shared subscriptions
  (`$share/<share_group>/<filter>`) and the broker hands each request
  to one of them. There is no default group, because not every broker
  guards it: EMQX refuses a device that tries to join, so any name
  works there, but a Mosquitto `acl_file` cannot refuse a subscription.
  On Mosquitto a device that knows the group name can join, is
  delivered nothing, and the requests assigned to it are dropped. Use
  a long random string from the backend's configuration as the group
  name on Mosquitto, or run a single listener.
* With `reply: true` the result goes to the request's response topic
  (which must be `<request topic>/reply/<id>`) as
  `{"ok": true, "result": ...}` or
  `{"ok": false, "error": {"class": ..., "errors": [...]}}`.

### Device shadows

A shadow is two documents per device: `desired`, which the backend
sets, and `reported`, which the device sends. `mqtt_shadow` declares
the topics they travel on:

| topic             | published by | content                                               |
|-------------------|--------------|-------------------------------------------------------|
| `<base>/desired`  | backend      | the complete desired state                            |
| `<base>/delta`    | backend      | the desired attributes whose reported value differs   |
| `<base>/reported` | device       | the device's complete reported state                  |
| `<base>/get`      | device       | a request to be sent the desired state (payload unused) |

`desired` and `reported` are published with the section's `retain`
(default `true`), `delta` and `get` never retained. All payloads are
maps in the section's `payload_format`.

`ash_mqtt` does not store shadows. You give the listener a module that
does:

```elixir
defmodule MyApp.ShadowStore do
  @behaviour AshMqtt.Shadow.Store

  @impl true
  def fetch(_resource, %{tenant_id: tenant, device_id: device}) do
    # {:ok, %{desired: map, reported: map}} | {:error, reason}
  end

  @impl true
  def put_reported(_resource, %{tenant_id: tenant, device_id: device}, reported) do
    # store, then {:ok, %{desired: map, reported: map}} | {:error, reason}
  end
end

children = [
  {AshMqtt.Runtime.ShadowListener,
   resources: [MyApp.Device.Shadow],
   store: MyApp.ShadowStore,
   transport: AshMqtt.Runtime.Transport.EMQTT,
   transport_opts: [...]}
]
```

* When a device publishes `reported`, the listener stores it through
  `put_reported/3` and, if `AshMqtt.Shadow.delta(desired, reported)` is
  not empty, publishes that on `delta`. Only top-level keys are
  compared.
* When a device publishes `get`, the listener publishes the stored
  desired state on `desired`.
* When your application changes the desired state, it calls
  `AshMqtt.Runtime.ShadowListener.publish_desired(client, MyApp.Device.Shadow, vars, desired)`.
* A non-empty `reported_attributes` restricts what is stored from a
  report, a non-empty `desired_attributes` what is sent on `desired`
  and `delta`; `publish_desired/5` refuses other keys.
* The listener takes `client:` and `reconnect:` like the action
  listener. It does not share its subscriptions: a device sends its
  whole reported state without a version, so the order of arrival is
  the only order, and an unshared subscription keeps it. Several shadow
  listeners each store every report (the last one stored is the
  device's latest) and each send the delta. `share_group:` is there
  for brokers that dispatch a group's messages by publisher (EMQX
  `shared_subscription_strategy = hash_clientid`); with any other
  dispatch an older report can overwrite a newer one.

This is the protocol `SootDeviceProtocol.Shadow.Sync` speaks on the
device. In a Soot application the state is `SootCore.DeviceShadow`;
the store module that maps topic variables to that resource belongs
to the application (or to `soot`), not to this library.

The section's `acl` covers all four topics. The default,
`:device_owned`, lets a device reach only its own shadow and needs a
`:device_id` placeholder in `base`. Under `acl :tenant_isolated` every
client of a tenant can read the desired and write the reported state
of all the tenant's shadows.

### Using declarations from a client

```elixir
{:ok, client} =
  AshMqtt.Runtime.Client.start_link(
    transport: AshMqtt.Runtime.Transport.EMQTT,
    transport_opts: [host: ~c"broker.example.com", username: "acme", clientid: "d1", ...]
  )

vars = %{tenant_id: "acme", device_id: "d1"}

# Declared topic: pattern expanded, payload encoded, declared qos/retain applied.
:ok = AshMqtt.Runtime.publish(client, MyApp.Device, :events_out, vars, %{"temp" => 21.5})

:ok =
  AshMqtt.Runtime.subscribe(client, MyApp.Device, :notices,
    fn payload, vars, _message -> handle(payload, vars) end, vars: vars)

# Declared action, served by a Listener elsewhere. Waits for the reply
# (up to the declared timeout) when the action is `reply: true`.
{:ok, record} = AshMqtt.Runtime.call(client, MyApp.Device, :register, vars, %{"label" => "kitchen"})
```

### Sending commands to devices

From a backend client (one of the `backend_users`):

```elixir
vars = %{tenant_id: "acme", device_id: "d1"}

# No reply declared: :ok once the broker has the message.
:ok = AshMqtt.Runtime.send_command(backend, MyApp.Device, :reboot, vars)

# reply: true: waits for the device, up to the declared timeout.
case AshMqtt.Runtime.send_command(backend, MyApp.Device, :read_config, vars, %{"section" => "net"}) do
  {:ok, reply} -> reply                  # decoded with the command's reply_format
  {:error, :timeout} -> :device_silent   # offline, not handling the command, or too slow
end
```

The device subscribes to its command topic and publishes its answer to
the response topic of the request, with the request's correlation
data. `ash_mqtt` has no device-side command dispatcher;
`soot_device_protocol` is one.

### Payload formats

| format       | Elixir term                              | dependency                            |
|--------------|------------------------------------------|---------------------------------------|
| `:json`      | anything `Jason` encodes                 | —                                     |
| `:cbor`      | anything `CBOR` encodes                  | `{:cbor, "~> 1.0"}`                   |
| `:arrow_ipc` | `%{schema: schema, batches: [batch]}`    | `{:arrow, github: "lawik/arrow"}`     |
| `:opaque`    | a binary, untouched                      | —                                     |
| `:empty`     | `nil`; a zero-byte body                  | —                                     |

Actions take `:json` or `:cbor`; shadows `:json` or `:cbor`; `:empty`
is for commands only.

### The client

`AshMqtt.Runtime.Client` is a `GenServer` that owns an MQTT connection
and works on plain topics and binaries: `publish/4`, `invoke/3`
(request/reply with a response topic of
`<request topic>/reply/<correlation hex>`, or under `:reply_prefix`)
and `dispatch/4` (subscribe with a handler that may return
`{:reply, body}`). It runs on any `AshMqtt.Runtime.Transport`:

| transport                              | use                                                      |
|----------------------------------------|----------------------------------------------------------|
| `AshMqtt.Runtime.Transport.EMQTT`      | production; talks to a real broker via the `:emqtt` lib |
| `AshMqtt.Runtime.Transport.Test`       | in-memory; tests record published messages + inject inbound deliveries |

A subscription the broker refuses is
`{:error, {:subscribe_refused, reason_code}}`; a QoS 1/2 publish
acknowledged with a failure code is
`{:error, {:publish_refused, reason_code}}`.

`dispatch/4` takes `share: "group"` for an MQTT 5 shared subscription.

When the connection drops, the client connects again (first retry
after 500 ms, doubling up to 30 s; `reconnect: [initial: ms, max: ms]`)
and restores every `dispatch/4` subscription, so listeners and
`AshMqtt.Runtime.subscribe/5` handlers keep working across a broker
restart. While it is down, `publish/4`, `invoke/3` and `dispatch/4`
return `{:error, :disconnected}`, as do `invoke/3` calls that were
waiting; nothing is queued, and what was published to the client's
topics in the meantime is not delivered later unless you configure a
persistent session in `transport_opts`. `connected?/1` tells which
state it is in. `reconnect: false` makes the client stop instead, for
a supervisor to restart.

`:emqtt` is an `optional: true` dependency — operators who only use
the DSL + broker-config generators don't pull it (and its
`:quicer` C-NIF) into their build.
Without it `ash_mqtt` compiles without warnings and
`AshMqtt.Runtime.Transport.EMQTT` raises an error that names the
missing dependency when it is used.

Building `:emqtt` compiles the `:quicer` NIF (msquic) from source,
which needs `cmake` and a C toolchain. With emqtt 1.16.2 / quicer
0.2.15 that build works with GCC 13 (Ubuntu 24.04) and fails with
GCC 15 (Ubuntu 26.04); CI is pinned to `ubuntu-24.04` for that reason.

## Limits

* Nothing is buffered while the client is disconnected, and by default
  each connection is a fresh MQTT session: requests published while
  no listener was connected are not served later.
* Shadow state is not stored by this library; see "Device shadows".
  Deltas compare top-level keys only, and there are no shadow versions
  or timestamps on the wire.

## Tests

```sh
mix test
```

The unit suite covers the topic helpers, DSL parsing and compile-time
validation, grant derivation, Mosquitto and EMQX rendering, the EMQX
API client against a stubbed HTTP function, payload codecs, the mix
tasks and installer, and the runtime (client, declaration helpers,
listener) over the in-memory transport.

### Integration tests

`test/integration/` runs against real brokers that require
authentication and deny by default. It is tagged `:integration` and
excluded from plain `mix test`.

```sh
# Mosquitto loads its ACL file at start, so render it first.
MIX_ENV=test mix ash_mqtt.gen.mosquitto_acl \
  --out docker/mosquitto/mosquitto.acl --backend-user backend \
  --resource AshMqtt.Test.Fixtures.Thing \
  --resource AshMqtt.Test.Fixtures.ThingShadow

docker compose -f docker/docker-compose.yml up -d --wait

MQTT_BROKER=emqx       mix test --only integration
MQTT_BROKER=mosquitto  mix test --only integration
```

The compose file runs `emqx/emqx:6.3.3` (MQTT on `1883`, REST API on
`18083`) and `eclipse-mosquitto:2.1.4-alpine` (`1884`). Override with
`EMQX_IMAGE`, `MOSQUITTO_IMAGE`, `MQTT_HOST`, `MQTT_EMQX_PORT`,
`MQTT_EMQX_API_PORT`, `MQTT_MOSQUITTO_PORT`. After changing the
fixture's declarations, re-render and
`docker compose ... up -d --force-recreate mosquitto`; for EMQX the
suite pushes the rules itself.

* `broker_enforcement_integration_test.exs` gets the rules generated
  from `AshMqtt.Test.Fixtures.Thing` and `ThingShadow` into the broker the way an
  operator does (EMQX: `mix ash_mqtt.gen.emqx_acl` then
  `mix ash_mqtt.push.emqx_acl` over the REST API; Mosquitto: the
  rendered `acl_file`) and checks with real clients what is delivered:
  a device on its own topics, against another device's and another
  tenant's, each direction, each policy, undeclared topics, usernames
  and client ids that look like wildcards, and unauthenticated
  connects. It then serves the fixture's actions through
  `AshMqtt.Runtime.Listener` and calls them from device clients.
  It also covers commands (a simulated device answers the backend's
  `send_command`; other devices can neither receive its commands nor
  answer for it), several listeners with and without a share group, and
  a device trying to join one.
* `shadow_integration_test.exs` runs `AshMqtt.Runtime.ShadowListener`
  against a simulated device that follows the device-side shadow
  protocol: desired to reported, deltas, `get`, and the rules that keep
  other devices out.
* `runtime_integration_test.exs` exercises the client and the `:emqtt`
  transport: lifecycle, QoS 0/1, wildcards, retained messages, MQTT 5
  properties, `invoke`/`dispatch` request-reply, shared subscriptions,
  and reconnecting after the broker drops the connection. With
  `MQTT_BROKER_RESTART_CMD` set to a command that restarts the broker
  (`docker compose -f docker/docker-compose.yml restart emqx`) it also
  restarts the broker under the client.

CI (`.github/workflows/ci.yml`) runs static checks plus the unit suite,
and the integration suite against EMQX 6.3, EMQX 5.10 and Mosquitto 2.1.
