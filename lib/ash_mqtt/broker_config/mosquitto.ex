defmodule AshMqtt.BrokerConfig.Mosquitto do
  @moduledoc """
  Render an MQTT-enabled set of resources to a Mosquitto ACL file
  (the `acl_file` option of `mosquitto.conf`).

  Every grant from `AshMqtt.BrokerConfig.grants/1` becomes one `pattern`
  line. `pattern` lines apply to every client and substitute `%u` with
  the client's username and `%c` with its client id:

      pattern read tenants/%u/devices/+/cmd
      pattern write tenants/%u/devices/%c/up

  `publish` grants render as `write`, `subscribe` as `read`, and `all`
  as `readwrite`. See `AshMqtt.BrokerConfig` for how policies and
  directions turn into grants.

  ## What the broker has to provide

  An `acl_file` denies everything it does not allow, so the file is
  deny-by-default on its own. Run every listener with
  `allow_anonymous false`.

  The rules are only as good as the identity behind `%u` and `%c`, and
  Mosquitto can only vouch for one of them:

    * `%u`, the username, is authenticated: by the password file, or
      taken from the client certificate on a listener with
      `use_identity_as_username true`.
    * `%c`, the client id, is **whatever the client writes into its
      CONNECT packet**. Mosquitto has no setting that ties it to a
      password or to a certificate (`clientid_prefixes` only restricts
      how ids begin, for all clients alike), and no hook to ask a
      backend without a third-party plugin.

  ## Password authentication (`identity: :credentials`, the default)

  `:tenant_id` is `%u` and `:device_id` is `%c`. Tenants are isolated
  from each other as long as every tenant has its own password.
  **Devices of one tenant are not isolated from each other**: a device
  that connects with another device's client id gets that device's
  `:device_owned` topics. With one username and password per tenant
  that is all Mosquitto can do. Only an authentication plugin that
  refuses a CONNECT whose client id does not belong to the credentials
  changes this.

  The same holds, and worse, for a listener with
  `require_certificate true` and nothing else: the certificate only
  decides whether the client may connect, and username and client id
  are both still chosen by the client. `use_subject_as_username true`
  makes the username the certificate's whole subject
  (`CN=<device_id>,O=<tenant_id>`), which is not the tenant the
  patterns expect, and still leaves the client id free. Do not use the
  default rules for devices that authenticate by certificate.

  ## Certificate authentication (`identity: :certificate`)

  For devices whose certificates carry the device id as the subject's
  common name (`/O=<tenant_id>/CN=<device_id>`), on a listener with

      listener 8883
      cafile /mosquitto/certs/device-ca.pem
      certfile /mosquitto/certs/server.pem
      keyfile /mosquitto/certs/server.key
      require_certificate true
      use_identity_as_username true

  Mosquitto sets the username to the certificate's common name and
  ignores the username and password the client sent. With
  `identity: :certificate` the rules bind `:device_id` to that
  username and use nothing else:

      pattern write tenants/+/devices/%u/up

  What this enforces, and what it does not:

    * A device reaches only topics that carry its own device id,
      whatever client id or username it claims. Devices are isolated
      from each other, across all tenants, provided device ids are
      unique across tenants (UUIDs are).
    * **The tenant is not bound.** `:tenant_id` renders as `+`: a
      device can publish and subscribe under another tenant's name, on
      its own device id only (`tenants/<other>/devices/<its own id>/…`).
      It cannot read or write another device's topics that way, but the
      backend must not trust the tenant segment of a topic: look the
      tenant up from the device id.
    * Rules that bind the tenant without the device (`:tenant_isolated`
      topics, actions and commands, and the owner side of a
      `:public_subscribe` / `:public_publish` topic without
      `:device_id`) cannot be enforced, because nothing carries the
      tenant. `render/2` raises for them; with `unenforceable: :omit`
      it leaves them out (devices are then denied those topics) and
      lists them in comments.
    * The client id stays free. Two certificates cannot collide on
      topics, but a device can still take over another device's
      session by connecting with its client id, which disconnects the
      other one.
    * The certificate authority in `cafile` must issue device
      certificates only, and never one whose common name is a
      `:backend_users` name: that certificate would be the backend.

  Backend users connect to another listener with a password; a
  listener with `use_identity_as_username true` does not consult the
  password file.

  EMQX can check client id and username against the certificate
  through its HTTP authenticator (`AshMqtt.BrokerConfig.EMQX.Auth`) and
  keeps tenant-wide rules; use it when those are needed.

  Mosquitto never substitutes a username or client id that contains
  `+`, `#` or `/`; such clients match no `pattern` line.

  Mosquitto checks `read` access when a message is delivered, not when
  the client subscribes: a SUBSCRIBE to a topic the client may not read
  is acknowledged and then never receives anything.

  ## Shared subscriptions

  For the same reason an `acl_file` cannot keep a client out of a
  shared subscription group (`$share/<group>/<filter>`). Mosquitto's
  ACL file has no rule for subscribing (up to 2.1 every SUBSCRIBE
  passes it, `deny` lines included), so any authenticated client can
  join a group whose name it knows. It receives nothing it may not
  read, but the messages the broker assigns to it are not given to
  another member of the group.

  `AshMqtt.Runtime.Listener` and `AshMqtt.Runtime.ShadowListener`
  therefore do not use shared subscriptions unless given a
  `:share_group`. On Mosquitto, only give them one that devices cannot
  know or guess: a long random string from the backend's configuration.
  With a guessable name any device can make action requests go
  unanswered. EMQX checks a shared subscription against the rules when
  the client subscribes and refuses it.

  ## Backend access

  The process that serves actions and consumes device traffic needs
  access across all tenants. Name its username(s) in `:backend_users`
  to get a `user` block with `topic readwrite #` for each, which also
  covers the listener's shared subscriptions.
  """

  alias AshMqtt.BrokerConfig
  alias AshMqtt.BrokerConfig.Grant

  @doc """
  Render an ACL file body for a list of resources.

  Options:

    * `:backend_users` — usernames granted `readwrite #` (default `[]`).
    * `:identity` — `:credentials` (default) or `:certificate`; see the
      module documentation for what each one enforces.
    * `:unenforceable` — with `identity: :certificate`, what to do with
      grants that need the tenant: `:raise` (default) raises
      `ArgumentError` naming them, `:omit` leaves them out.
    * `:header` — replaces the generated comment header.

  Output ends with a newline.
  """
  @spec render([module()], keyword()) :: String.t()
  def render(resources, opts \\ []) when is_list(resources) do
    identity = identity!(opts)
    unenforceable = unenforceable!(opts)
    header = Keyword.get(opts, :header, default_header(resources, identity))
    backend_users = Keyword.get(opts, :backend_users, [])

    Enum.each(backend_users, &validate_username!/1)

    grants = Enum.map(resources, &{&1, BrokerConfig.grants(&1)})

    if identity == :certificate and unenforceable == :raise do
      refuse_unenforceable!(grants)
    end

    blocks =
      Enum.map(grants, &resource_block(&1, identity)) ++
        Enum.map(backend_users, &backend_block/1)

    header <> Enum.join(blocks, "\n")
  end

  defp identity!(opts) do
    case Keyword.get(opts, :identity, :credentials) do
      identity when identity in [:credentials, :certificate] ->
        identity

      other ->
        raise ArgumentError,
              ":identity must be :credentials or :certificate, got: #{inspect(other)}"
    end
  end

  defp unenforceable!(opts) do
    case Keyword.get(opts, :unenforceable, :raise) do
      mode when mode in [:raise, :omit] ->
        mode

      other ->
        raise ArgumentError, ":unenforceable must be :raise or :omit, got: #{inspect(other)}"
    end
  end

  defp default_header(resources, identity) do
    list = Enum.map_join(resources, ", ", &inspect/1)

    """
    # Generated by AshMqtt.BrokerConfig.Mosquitto.
    # Resources: #{list}
    # Edit the resource declarations, not this file.
    #
    #{identity_note(identity)}
    """
  end

  defp identity_note(:credentials) do
    """
    # Device identity: username (%u) = tenant, client id (%c) = device.
    # Mosquitto authenticates the username only. The client id is chosen
    # by the client: these rules separate tenants, they do NOT keep a
    # device from using the topics of another device of its own tenant.
    """
  end

  defp identity_note(:certificate) do
    """
    # Device identity: certificate common name = device id, as the
    # username (%u). Requires `require_certificate true` and
    # `use_identity_as_username true` on every listener devices use.
    # The tenant is NOT bound: a device can use its own device id under
    # any tenant's topics. Rules that need the tenant are not in this file.
    """
  end

  # With the certificate's common name as the only identity, a grant
  # that binds the tenant but not the device has nothing to bind to.
  defp enforceable?(%Grant{bind: bind}, :certificate),
    do: :tenant_id not in bind or :device_id in bind

  defp enforceable?(%Grant{}, :credentials), do: true

  defp refuse_unenforceable!(grants) do
    offending =
      for {_resource, list} <- grants, grant <- list, not enforceable?(grant, :certificate) do
        "  #{inspect(grant.resource)} #{describe(grant)}"
      end

    if offending != [] do
      raise ArgumentError, """
      Mosquitto cannot enforce these grants when devices are identified by their \
      certificate (identity: :certificate): they bind the tenant, and the only \
      identity Mosquitto takes from a certificate is its common name, the device id.

      #{Enum.join(offending, "\n")}

      Declare them `acl :device_owned` (with a :device_id placeholder), pass \
      `unenforceable: :omit` to leave them out (devices are then denied these \
      topics), or use EMQX, which can bind both (AshMqtt.BrokerConfig.EMQX.Auth).
      """
    end
  end

  defp describe(%Grant{source: {kind, name}, policy: policy, access: access, pattern: pattern}) do
    "#{kind} #{inspect(name)} (#{inspect(policy)}, #{access}): #{pattern}"
  end

  defp resource_block({resource, grants}, identity) do
    lines = Enum.map(grants, &grant_line(&1, identity))
    Enum.join(["# resource: #{inspect(resource)}" | lines], "\n") <> "\n"
  end

  # `user` blocks go last: a `user` line scopes every following `topic`
  # line, while `pattern` lines are global wherever they appear.
  defp backend_block(username) do
    """
    # backend: #{username}
    user #{username}
    topic readwrite #
    """
  end

  defp grant_line(%Grant{} = grant, identity) do
    if enforceable?(grant, identity) do
      # With the certificate as identity there is nothing to bind the
      # tenant to; it stays a wildcard.
      bind = if identity == :certificate, do: grant.bind -- [:tenant_id], else: grant.bind
      topic = AshMqtt.Topic.render(grant.pattern, :mosquitto, bind, identity)
      "pattern #{mode(grant.access)} #{topic}"
    else
      "# not enforceable without a tenant identity, left out: #{describe(grant)}"
    end
  end

  defp mode(:subscribe), do: "read"
  defp mode(:publish), do: "write"
  defp mode(:all), do: "readwrite"

  defp validate_username!(username) do
    if !is_binary(username) or username == "" or String.contains?(username, ["\n", "\r"]) do
      raise ArgumentError,
            "backend user must be a non-empty single-line string, got: #{inspect(username)}"
    end
  end
end
