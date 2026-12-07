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

The rules compare topics against the username and client id, and both
are values the client writes into its CONNECT packet. They isolate
devices only when the broker's authentication refuses a client that
claims someone else's; see "Devices with client certificates" below for
what each broker can and cannot do there. The backend that serves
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

## Devices with client certificates

A TLS client certificate proves which device connects. Neither broker
compares it with the username and client id in the CONNECT packet on
its own, so with mutual TLS alone **every device with a valid
certificate can connect as any other device of any tenant**. The
design this library generates configuration for:

* device certificates have the subject `/O=<tenant_id>/CN=<device_id>`;
* devices connect with username = tenant id and client id = device id,
  to a listener that requires a client certificate;
* backend users connect to another listener with a password.

### EMQX: the backend decides at connect

`AshMqtt.BrokerConfig.EMQX.Auth` generates an HTTP authenticator
(`mechanism = password_based`, `backend = http`) that sits in front of
the built-in database authenticator. For every CONNECT, EMQX posts

```json
{"clientid": "${clientid}", "username": "${username}",
 "cert_common_name": "${cert_common_name}", "cert_subject": "${cert_subject}",
 "peerhost": "${peerhost}"}
```

to your backend with an `authorization: Bearer <secret>` header, and
the backend answers `200` with `{"result": "allow", "is_superuser": false}`
only when the common name equals the client id, names a device that
may connect, and the username is that device's tenant;
`{"result": "deny"}` otherwise; `{"result": "ignore"}` when the request
has no certificate fields (empty strings), which sends backend users
on to the built-in database. `cert_subject` arrives as
`CN=<device_id>,O=<tenant_id>`.

```sh
# as configuration for emqx.conf (authentication chain + mTLS listener)
mix ash_mqtt.gen.emqx_auth --auth-url https://backend.example.com/mqtt/auth \
                           --secret "$BROKER_AUTH_SECRET" \
                           --auth-cacertfile /etc/emqx/certs/backend-ca.pem \
                           --cacertfile /etc/emqx/certs/device-ca.pem
# -> priv/broker/emqx_auth.hocon

# or into a running broker (creates/replaces the authenticator, moves it to the front)
mix ash_mqtt.push.emqx_auth --auth-url https://backend.example.com/mqtt/auth \
                            --secret "$BROKER_AUTH_SECRET" \
                            --auth-cacertfile /etc/emqx/certs/backend-ca.pem \
                            --url http://localhost:18083 \
                            --api-key "$EMQX_API_KEY" --api-secret "$EMQX_API_SECRET"
```

**Use an `https://` auth URL in production.** The request carries the
shared secret, and its answer decides who gets in; over plain HTTP
anyone between broker and backend can read the one and forge the
other. For an https URL EMQX verifies the backend's certificate and
host name. `--auth-cacertfile` (`cacertfile:` in
`AshMqtt.BrokerConfig.EMQX.Auth.authenticator/1`) is the path, on the
broker's disk, of the CA certificate to verify it with; leave it out
when the backend's certificate comes from a public CA, EMQX then uses
the operating system's trust store. `--no-auth-verify` (`verify:
false`) turns the verification off and is for development only.
`--cacertfile`, `--certfile` and `--keyfile` are something else: the
device CA and the broker's own certificate for the listener.

The listener part of the snippet is what makes the certificate
mandatory, and it cannot be pushed (the files live on the broker):

```hocon
listeners.ssl.default {
  bind = "0.0.0.0:8883"
  ssl_options {
    cacertfile = "/etc/emqx/certs/device-ca.pem"
    certfile = "/etc/emqx/certs/server.pem"
    keyfile = "/etc/emqx/certs/server.key"
    verify = "verify_peer"
    fail_if_no_peer_cert = true
  }
}
```

Things to know (all in the `AshMqtt.BrokerConfig.EMQX.Auth` docs):

* EMQX treats a failed request (status other than 200/204, timeout,
  backend down) as `ignore`. Devices are then refused as long as no
  later authenticator accepts them: do not create built-in database
  users named like tenants. A `204` counts as `allow`; the endpoint
  must not answer `204`.
* Every listener devices can reach must require a certificate. On a
  plain listener the endpoint sees no certificate and answers `ignore`.
* `emqx ctl conf load` merges the snippet into a running broker and
  leaves authenticators that were already there in front; run the push
  afterwards. Read from `emqx.conf` at boot, the order is the snippet's.
* The shared secret is stored in EMQX's configuration and readable
  through its API.

As a second line, `identity: :certificate` (`--identity certificate`)
makes the EMQX rules take the device id from the certificate instead
of the client id:

```
{allow, all, publish, ["tenants/${username}/devices/${cert_common_name}/telemetry"]}.
```

A device then reaches only the `:device_owned` topics of the device
its certificate names even if the authenticator is missing or lets
everyone in, and a client without a certificate matches none of these
rules. The tenant is still the username, which only the authenticator
vouches for. (EMQX documents `${clientid}`, `${username}` and
`${client_attrs.NAME}` for rule topics; `${cert_common_name}` works in
5.10 and 6.3 and the integration suite checks it on both.)

### Mosquitto: device isolation only, no tenant

Mosquitto has no hook to ask a backend without a third-party plugin,
and no setting that ties the client id to anything. What it does:

| listener setup | username (`%u`) | client id (`%c`) |
|---|---|---|
| password file | authenticated | chosen by the client |
| `require_certificate true` | chosen by the client | chosen by the client |
| `require_certificate true` + `use_subject_as_username true` | the whole subject, `CN=<device_id>,O=<tenant_id>` | chosen by the client |
| `require_certificate true` + `use_identity_as_username true` | the certificate's common name = device id | chosen by the client |

So the default rules (`%u` = tenant, `%c` = device) separate tenants
under password authentication and **never isolate the devices of one
tenant from each other**; with certificates and nothing else they
isolate nothing. The generated file says so in its header.

For devices with certificates, render with `identity: :certificate`
(`mix ash_mqtt.gen.mosquitto_acl --identity certificate`) and run the
device listener with `require_certificate true` and
`use_identity_as_username true`. The rules then bind `:device_id` to
the username, which is the certificate's common name:

```
pattern write tenants/+/devices/%u/telemetry
```

* Enforced: a device reaches only topics carrying its own device id,
  whatever client id and username it sends (device ids must be unique
  across tenants).
* Not enforced: the tenant. A device can use its own device id under
  another tenant's name (`tenants/<other>/devices/<own id>/…`); the
  backend must take the tenant from the device id, not from the topic.
* Not expressible: rules that bind the tenant without the device
  (`:tenant_isolated`, the owner side of a public topic without
  `:device_id`). The generator **refuses** to render them; with
  `unenforceable: :omit` (`--omit-unenforceable`) it leaves them out,
  which denies devices those topics.
* A device can still take over another device's session by using its
  client id (the other one is disconnected); it gains no access by it.
* The device CA must never issue a certificate whose common name is a
  backend username.

Use EMQX when tenant-wide topics or a connect-time check are needed.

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

`mix ash_mqtt.gen.emqx_auth` and `mix ash_mqtt.push.emqx_auth` are
described under "Devices with client certificates"; both `gen.*_acl`
tasks take `--identity certificate`.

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
# The brokers' TLS listeners need a CA and a server certificate
# (docker/pki, made with the openssl command line tool).
MIX_ENV=test mix run --no-start -e 'AshMqtt.Test.Pki.write!()'

# Mosquitto loads its ACL file at start, so render them first.
MIX_ENV=test mix ash_mqtt.gen.mosquitto_acl \
  --out docker/mosquitto/mosquitto.acl --backend-user backend \
  --resource AshMqtt.Test.Fixtures.Thing \
  --resource AshMqtt.Test.Fixtures.ThingShadow
MIX_ENV=test mix ash_mqtt.gen.mosquitto_acl \
  --out docker/mosquitto-mtls/mosquitto.acl --backend-user backend \
  --identity certificate --omit-unenforceable \
  --resource AshMqtt.Test.Fixtures.Thing \
  --resource AshMqtt.Test.Fixtures.ThingShadow

docker compose -f docker/docker-compose.yml up -d --wait

MQTT_BROKER=emqx       mix test --only integration
MQTT_BROKER=mosquitto  mix test --only integration
```

The compose file runs `emqx/emqx:6.3.3` (MQTT on `1883`, MQTT over TLS
with a required client certificate on `8883`, REST API on `18083`),
`eclipse-mosquitto:2.1.4-alpine` with passwords (`1884`), and a second
Mosquitto for devices with certificates (`mosquitto-mtls`: TLS on
`8884`, the backend's password listener on `1885`). Override with
`EMQX_IMAGE`, `MOSQUITTO_IMAGE`, `MQTT_HOST`, `MQTT_EMQX_PORT`,
`MQTT_EMQX_TLS_PORT`, `MQTT_EMQX_API_PORT`, `MQTT_MOSQUITTO_PORT`,
`MQTT_MOSQUITTO_TLS_PORT`, `MQTT_MOSQUITTO_MTLS_BACKEND_PORT`. After
changing the fixture's declarations, re-render and
`docker compose ... up -d --force-recreate mosquitto mosquitto-mtls`;
for EMQX the suite pushes the rules itself. EMQX calls the suite's
stub authentication endpoint on the host over https as
`host.docker.internal` (`MQTT_AUTH_STUB_HOST` to change the name) and
verifies it with `/pki/ca.pem` inside the container
(`MQTT_BROKER_CACERTFILE`).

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

* `emqx_identity_integration_test.exs` (EMQX only) installs the HTTP
  authenticator with `mix ash_mqtt.push.emqx_auth`, pointing at a stub
  endpoint in the test, and connects devices with certificates from the
  test CA to the listener that requires one: a device with its own
  identity is accepted and confined to its topics; the same certificate
  with another device's client id, another tenant as username, or the
  backend's name and password is refused at connect; so are clients
  without a certificate or with one from another CA; backend users
  still log in through the built-in database; a failing endpoint lets
  no device in. The stub serves HTTPS with a certificate from the test
  CA and the broker verifies it (`--auth-cacertfile /pki/ca.pem`): an
  endpoint with a certificate from elsewhere, or for another host
  name, is never sent the request, and `--no-auth-verify` lifts that.
  It also checks the exact request EMQX sends, the
  `identity: :certificate` rules against an authenticator that lets
  everyone in, and, with `MQTT_EMQX_CONF_LOAD_CMD` set to a command
  that feeds its standard input to `emqx ctl conf load`, that EMQX
  accepts the rendered snippet.
* `mosquitto_identity_integration_test.exs` (Mosquitto only) runs
  against `mosquitto-mtls` with the `identity: :certificate` rules: a
  device is confined to its own device id whatever client id, username
  or password it sends; no certificate, no connection; and it pins the
  documented gaps (the tenant segment is free, tenant-wide topics are
  left out).

CI (`.github/workflows/ci.yml`) runs static checks plus the unit suite,
and the integration suite against EMQX 6.3, EMQX 5.10 and Mosquitto 2.1.
