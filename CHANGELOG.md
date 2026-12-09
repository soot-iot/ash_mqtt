# Changelog

All notable changes to `ash_mqtt` are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
the project adheres to semantic versioning.

## [Unreleased]

### Dependencies
- `ash ~> 3.40` (3.40.1 fixes CVE-2026-118894 and CVE-2026-141127, which
  affect 3.39); gun 2.9.0, cowlib 2.23.0. The EMQX 5.10 integration job
  runs on 5.10.6.

### Security
- The generated rules isolate devices by MQTT username (tenant) and
  client id (device), which a client chooses itself; a TLS client
  certificate alone did not stop a device from claiming another
  device's identity. New for deployments where devices authenticate
  with certificates (subject `/O=<tenant_id>/CN=<device_id>`):
  - `AshMqtt.BrokerConfig.EMQX.Auth`: the EMQX HTTP authenticator that
    lets the backend check client id and username against the
    certificate at connect, in front of the built-in database
    authenticator, and the TLS listener settings that require a client
    certificate. Rendered as HOCON (`render/1`,
    `mix ash_mqtt.gen.emqx_auth`) or pushed over the REST API
    (`AshMqtt.BrokerConfig.EMQX.Api.push_authenticator/2`,
    `authenticator_requests/1`, `mix ash_mqtt.push.emqx_auth`).
  - `identity: :certificate` for `AshMqtt.BrokerConfig.EMQX.render/2`
    and `rules/2` (`--identity certificate`): `:device_id` renders as
    `${cert_common_name}` instead of `${clientid}`.
  - `identity: :certificate` for `AshMqtt.BrokerConfig.Mosquitto.render/2`
    (`--identity certificate`), for listeners with
    `use_identity_as_username true`: `:device_id` renders as `%u`, the
    tenant is not bound, and declarations that need the tenant raise
    (or are left out with `unenforceable: :omit` /
    `--omit-unenforceable`).
  - The Mosquitto documentation and the header of the generated file
    now state that the default rules do not isolate the devices of one
    tenant from each other (the client id is never authenticated).

- `mix ash_mqtt.gen.emqx_auth` and `mix ash_mqtt.push.emqx_auth` take
  `--auth-cacertfile <path on the broker>`: the CA EMQX verifies an
  `https://` auth URL with (`cacertfile:` in
  `AshMqtt.BrokerConfig.EMQX.Auth.authenticator/1`). Until now the
  tasks had no way to name it, which pushed integrators with a private
  CA to plain HTTP for a request that carries the shared secret.
  Verification (`verify_peer`) is on for every https URL;
  `--no-auth-verify` / `verify: false` turns it off for development.
  Either option with an `http://` URL is an error. The auth URL should
  be https in production; the EMQX integration suite now runs with the
  endpoint behind TLS and checks that EMQX 5.10 and 6.3 refuse an
  endpoint whose certificate is from another CA or for another host.

### Changed
- The header of the generated Mosquitto ACL file has an added comment
  block on device identity (files rendered before differ in that).
- `AshMqtt.Topic.render/4` takes the identity source as an optional
  fourth argument.
- The integration compose stack needs a test PKI (`docker/pki`) before
  it starts, exposes an mTLS listener on EMQX (`8883`) and has a second
  Mosquitto service, `mosquitto-mtls`.

### Added
- `command` declaration in the `mqtt` section: a request the backend
  sends to a device, with `topic`, `reply`, `timeout`, `payload_format`,
  `reply_format`, `qos` and `acl` (`:device_owned` by default,
  regardless of the section's `acl`). Devices get subscribe on the
  command topic and publish on `<topic>/reply/+` in both ACL renderers.
- `AshMqtt.Runtime.send_command/6` publishes a declared command and,
  for `reply: true`, waits for the device's reply on
  `<topic>/reply/<id>`.
- `AshMqtt.BrokerConfig.commands/1`, `command_descriptors/1` (commands
  with every default resolved, for contract bundles) and
  `reply_pattern/1`; `AshMqtt.Resource.Info.commands/1`, `command/2`
  and `effective_reply_format/2`.
- Payload format `:empty` (a zero-byte body), for commands.
- `AshMqtt.Runtime.Client` reconnects with exponential backoff when the
  connection drops and restores its `dispatch/4` subscriptions
  (`:reconnect` option, `connected?/1`). `AshMqtt.Runtime.Listener`
  keeps serving across a broker restart, and stops when a client it
  was given dies.
- `AshMqtt.Runtime.ShadowListener`, the backend side of `mqtt_shadow`:
  stores what devices report through an `AshMqtt.Shadow.Store`,
  publishes the delta against the desired state, answers `get`, and
  `publish_desired/5` sends a desired state. `AshMqtt.Shadow.delta/2`
  computes the delta.
- Shared subscriptions: `share:` option of
  `AshMqtt.Runtime.Client.dispatch/4`; with a `:share_group`,
  `AshMqtt.Runtime.Listener` subscribes under
  `$share/<share_group>/...` so several listeners run each request
  once.
- `AshMqtt.Runtime.Listener` serves declared actions: it subscribes to
  the action topics, turns each message into a call of the Ash action
  (topic placeholders as trusted input, `AshMqtt.Actor` as actor,
  `authorize?: true`) and publishes the result for `reply: true`
  actions.
- `AshMqtt.Runtime.publish/6`, `subscribe/5` and `call/6` use a
  resource's declarations from a client: pattern expansion, payload
  encoding, and the declared `qos`, `retain` and `timeout`.
- `AshMqtt.Payload` implements the payload formats: `:json`, `:cbor`
  (optional dep `cbor`), `:arrow_ipc` (optional dep `arrow`) and
  `:opaque`.
- `AshMqtt.BrokerConfig.grants/1` exposes the broker-neutral
  permissions both renderers work from.
- `AshMqtt.BrokerConfig.EMQX.Api` and `mix ash_mqtt.push.emqx_acl` load
  the rendered rules into a running EMQX over its REST API.
- `:backend_users` option on both renderers and `--backend-user` on the
  generator tasks, to grant the backend's broker user every topic.
- `acl:` option on `action`.
- `AshMqtt.Topic.expand/2`, `extract/2`, `matches?/2`, `render/3` and
  `match_filter/1`.
- Integration tests that load the generated configuration into EMQX
  6.3, EMQX 5.10 and Mosquitto 2.1 (authentication required, deny by
  default) and check enforcement with real clients.

### Changed
- **EMQX output is now an `acl.conf`** for EMQX's `file` authorization
  source (`{allow, all, publish, ["tenants/${username}/..."]}.` lines
  ending in `{deny, all}.`). `AshMqtt.BrokerConfig.EMQX.render/2`
  returns that text; `rules/2` returns the rules as data. The previous
  `%{acl: [...], rules: [...]}` bundle was not something EMQX accepts:
  posting an `acl` entry to `/api/v5/authorization/sources` answers
  `400 missing_type_field`, and the rule-engine entries had no actions.
  `to_json/2` and the `rules` output are gone.
- `mix ash_mqtt.gen.emqx_config` (writing `emqx.json`) is replaced by
  `mix ash_mqtt.gen.emqx_acl` (writing `emqx_acl.conf`).
- **`:tenant_isolated` and `:device_owned` now differ.**
  `:tenant_isolated` binds only `:tenant_id` to the client's username
  and renders `:device_id` as `+`; `:device_owned` binds `:device_id`
  to the client id (and `:tenant_id` when present). Before, both bound
  both placeholders on Mosquitto. Declarations that relied on
  `:tenant_isolated` for per-device isolation must switch to
  `:device_owned`.
- For `:public_subscribe` / `:public_publish` the owner's side is only
  granted when the topic's `direction` includes it.
- Action topics are publish-only for devices and `<topic>/reply/+` is
  subscribe-only (both were read-write).
- **Breaking: `mqtt_shadow` defaults to `acl :device_owned`** (it was
  `:tenant_isolated`). A shadow belongs to one device: by default a
  device now reaches only its own four shadow topics, and `base` needs
  a `:device_id` placeholder (compile error otherwise). Under the old
  default every client of a tenant could read the desired state and
  write the reported state of every device of that tenant. Declare
  `acl :tenant_isolated` to keep that; regenerate and reload the
  broker rules either way.
- **Breaking: listeners do not use shared subscriptions unless given
  a `:share_group`.** There is no default group any more (earlier in
  this cycle it was `"ash_mqtt"`) and
  `AshMqtt.Runtime.Listener.default_share_group/0` is gone. Several
  `AshMqtt.Runtime.Listener`s without a common `:share_group` each run
  every request, so a multi-node backend has to set one. See
  "Security" for why, and `AshMqtt.Runtime.ShadowListener` ("Ordering")
  for why shadow listeners should normally not share at all.
- `AshMqtt.Runtime.Transport.EMQTT` is compiled without its calls into
  `:emqtt` when that optional dependency is absent, so depending on
  `ash_mqtt` without `emqtt` no longer prints `:emqtt.* is undefined`
  warnings. Using the transport without it raises an error naming the
  missing dependency (`connect/2` used to return
  `{:error, :emqtt_not_available}`).
- A lost connection no longer takes the client process down: it
  reconnects. `publish/4`, `invoke/3` and `dispatch/4` return
  `{:error, :disconnected}` in the meantime. `reconnect: false` stops
  the client with `{:shutdown, {:disconnected, reason}}`.
- `AshMqtt.Runtime.Transport`: a transport reports a lost connection
  with `{:ash_mqtt_disconnect, reason}` or through the exit of the
  linked process under `:pid` in its state; `disconnect/1` must accept
  a connection that is already gone. The EMQTT transport forces
  `reconnect: 0` on `:emqtt` and defaults `connect_timeout` to 4 s.
- Shadow topics: **`<base>/get` is now published by the device**
  (direction `:outbound`; it was `:inbound`, a topic nothing used), so
  the generated rules give devices publish instead of subscribe on it.
  `delta` and `get` are no longer marked retained
  (`AshMqtt.Shadow.Info.topics/1`).
- `desired_attributes` / `reported_attributes` are applied by the
  shadow listener when not empty; they were documentation only.
- Two actions or commands of a resource can no longer share a name
  (per kind) or a topic pattern; both are compile errors.
- Compile-time validation: an `action` must name an Ash action of the
  resource; its payload format must be `:json` or `:cbor` and its ACL
  `:tenant_isolated` or `:device_owned`; a `:tenant_isolated` pattern
  must contain `:tenant_id` and a `:device_owned` pattern `:device_id`
  (also for `mqtt_shadow`'s `base`).
- `AshMqtt.Runtime.Transport.EMQTT` reports a subscription the broker
  refuses as `{:error, {:subscribe_refused, code}}` and a QoS 1/2
  publish acknowledged with a failure code as
  `{:error, {:publish_refused, code}}`; both used to return `:ok`.
- `AshMqtt.Runtime.Client.dispatch/4` takes a `:qos` option.
- `AshMqtt.Topic.match_filter/2` (with an unused broker argument) is
  now `match_filter/1`.
- The application now lists `:inets`, `:ssl` and `:public_key` (used
  by the EMQX API client).
- Earlier in this cycle: targets Elixir 1.20 / OTP 29, ash `~> 3.39`,
  emqtt `~> 1.16`, igniter `~> 0.9`; the runtime client's default
  response topic is `<request topic>/reply/<id>`; the formatter config
  exports the DSL's `locals_without_parens`; Mosquitto public policies
  use `pattern` lines.

### Removed
- The `:protobuf` payload format, which had no implementation.
- The `--example` flag of `mix ash_mqtt.install`, which did nothing.

### Security
- A Mosquitto `acl_file` cannot refuse a subscription (Mosquitto up to
  2.1 checks it on delivery only; `deny` lines for `$share/#` change
  nothing), so any authenticated device can join a shared-subscription
  group whose name it knows. It is delivered nothing, but the requests
  the broker assigns to it are dropped: with the previous default
  group every device could make backend actions go unanswered.
  Listeners now share only under an explicit `:share_group`, which on
  Mosquitto has to be a secret (a long random string). EMQX refuses
  the device's subscription, so any name is safe there.
- With a shared subscription two reports of one device could reach two
  shadow listeners and be stored in the wrong order, leaving an older
  reported state in the store. Unshared (now the default) every
  listener receives a device's reports in the order they were sent.
- The EMQX file starts with rules that deny everything to clients
  whose username or client id contains `+`, `#` or `/`. EMQX 5.10
  substitutes `${username}` / `${clientid}` into the rule's topic
  filter unescaped, so such a client would otherwise match other
  tenants' or devices' topics.
- The listener only replies on `<request topic>/reply/<id>`, so a
  request cannot make the backend publish to an arbitrary topic.
