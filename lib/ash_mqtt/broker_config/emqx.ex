defmodule AshMqtt.BrokerConfig.EMQX do
  @moduledoc """
  Render an MQTT-enabled set of resources to an EMQX 5.x / 6.x
  authorization rule file (`acl.conf`, the `file` authorization source).

  Every grant from `AshMqtt.BrokerConfig.grants/1` becomes one rule
  that applies to all clients and compares the topic against the
  client's own username and client id through EMQX's topic
  placeholders:

      {allow, all, subscribe, ["tenants/${username}/devices/+/cmd"]}.
      {allow, all, publish, ["tenants/${username}/devices/${clientid}/up"]}.

  The file ends with `{deny, all}.`, so a client gets nothing but what
  the declarations grant. See `AshMqtt.BrokerConfig` for how policies
  and directions turn into grants.

  ## Loading it

  The same text works both ways:

    * as a file: mount it as `etc/acl.conf` (the default path of the
      `file` source);
    * over the REST API: `AshMqtt.BrokerConfig.EMQX.Api.push/2` (or
      `mix ash_mqtt.push.emqx_acl`) replaces the `file` source's rules
      cluster-wide in one request.

  ## What the broker has to provide

  The rules are only as good as the identity behind `${username}` and
  `${clientid}`: both are whatever the client wrote into its CONNECT
  packet unless the broker's authentication checks them. Enable an
  authenticator (anonymous clients would otherwise match rules that
  have no placeholder) that refuses a client claiming another tenant's
  username or another device's client id.

  For devices that authenticate with a TLS client certificate,
  `AshMqtt.BrokerConfig.EMQX.Auth` generates that side of the
  configuration: an HTTP authenticator that sends the claimed client
  id and username together with the certificate's common name and
  subject to the backend, which decides, and a listener that requires
  a client certificate.

  ## Binding the device id to the certificate

  With `identity: :certificate` the rules do not use the client id at
  all. `:device_id` renders as `${cert_common_name}`, the common name
  of the certificate the client presented on a TLS listener:

      {allow, all, publish, ["tenants/${username}/devices/${cert_common_name}/up"]}.

  A device then reaches only the topics of the device its certificate
  names, whatever client id it claims and whether or not the
  authenticator is in place. A client without a certificate (any
  client on a plain TCP listener) matches none of these rules. This is
  a second line behind the authenticator, not a replacement: the
  tenant is still `${username}`, which only the authenticator can
  vouch for, so without it a device could claim another tenant's
  username and use that tenant's `:tenant_isolated` topics (never
  another device's `:device_owned` ones), or claim a `:backend_users`
  name.

  The certificate authority is trusted not to issue a common name
  containing `+`, `#` or `/`; unlike for username and client id there
  is no rule that can refuse such a client (see below).

  EMQX's documentation lists only `${clientid}`, `${username}` and
  `${client_attrs.NAME}` as topic placeholders of the file source.
  `${cert_common_name}` is accepted there by EMQX 5.10 and 6.3 (it is
  in the allowed variables of `emqx_authz_rule`), and this library's
  integration suite checks on both versions that it is enforced.

  EMQX 5.x substitutes placeholder values into the rule's topic filter
  as they are, so a client that manages to authenticate with the
  username or client id `+` would match every tenant's or device's
  topics (EMQX 6.3 no longer does this). The file therefore starts
  with two rules that deny everything to a client whose username or
  client id contains `+`, `#` or `/`, which is also what Mosquitto does
  for its `%u` / `%c` patterns.

  If other authorization sources are meant to run after the file
  source, pass `deny_unmatched: false` and set
  `authorization.no_match = deny` in the broker instead.

  ## Backend access

  The process that serves actions and consumes device traffic needs
  access across all tenants. Either mark its user as a superuser in the
  authenticator, or name its username(s) in `:backend_users` to get an
  `{allow, {username, "<name>"}, all, ["#"]}.` rule for each. EMQX
  authorizes a shared subscription (`$share/<group>/<filter>`, which
  `AshMqtt.Runtime.Listener` uses when given a `:share_group`) by its
  `<filter>`, so that rule covers it, and a device cannot join the
  listeners' group because the rules give it no subscription to the
  action topics.
  """

  alias AshMqtt.BrokerConfig
  alias AshMqtt.BrokerConfig.Grant

  @typedoc "One structured rule, as returned by `rules/2`."
  @type rule :: %{
          permission: :allow | :deny,
          who: :all | {:username, String.t()} | {:username_re | :clientid_re, String.t()},
          action: :publish | :subscribe | :all,
          topics: [String.t()],
          resource: module() | nil
        }

  @doc """
  The rules as data, in the order they are written to the file.

  Rules are ordered by resource name, so the result does not depend on
  the order the resources were passed in.

  Options:

    * `:backend_users` — usernames allowed everything (default `[]`).
    * `:deny_unmatched` — end with a deny-all rule (default `true`).
    * `:identity` — `:credentials` (default) binds `:device_id` to the
      client id, `:certificate` to the common name of the client's
      certificate (see the module documentation).

  The first two rules are always the identity guards described in the
  module documentation.
  """
  @spec rules([module()], keyword()) :: [rule()]
  def rules(resources, opts \\ []) when is_list(resources) do
    identity = identity!(opts)

    backend =
      opts
      |> Keyword.get(:backend_users, [])
      |> Enum.map(fn username when is_binary(username) and username != "" ->
        %{
          permission: :allow,
          who: {:username, username},
          action: :all,
          topics: ["#"],
          resource: nil
        }
      end)

    grants =
      resources
      |> Enum.sort_by(&inspect/1)
      |> Enum.flat_map(&BrokerConfig.grants/1)
      |> Enum.map(fn %Grant{} = grant ->
        %{
          permission: :allow,
          who: :all,
          action: grant.access,
          topics: [AshMqtt.Topic.render(grant.pattern, :emqx, grant.bind, identity)],
          resource: grant.resource
        }
      end)

    terminal =
      if Keyword.get(opts, :deny_unmatched, true),
        do: [%{permission: :deny, who: :all, action: :all, topics: ["#"], resource: nil}],
        else: []

    identity_guards() ++ backend ++ grants ++ terminal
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

  @unsafe_identity "[+#/]"

  defp identity_guards do
    for who <- [:username_re, :clientid_re] do
      %{
        permission: :deny,
        who: {who, @unsafe_identity},
        action: :all,
        topics: ["#"],
        resource: nil
      }
    end
  end

  @doc """
  Render the `acl.conf` text for a list of resources.

  Takes the options of `rules/2`, plus `:header` to replace the
  generated comment header. Output ends with a newline and is
  byte-stable for a given set of resources.
  """
  @spec render([module()], keyword()) :: String.t()
  def render(resources, opts \\ []) when is_list(resources) do
    header = Keyword.get(opts, :header, default_header(resources))

    body =
      resources
      |> rules(opts)
      |> Enum.chunk_by(&section/1)
      |> Enum.map_join("\n", fn [first | _] = chunk ->
        Enum.join([section_comment(first) | Enum.map(chunk, &rule_line/1)], "\n") <> "\n"
      end)

    header <> body
  end

  defp default_header(resources) do
    list = resources |> Enum.map(&inspect/1) |> Enum.sort() |> Enum.join(", ")

    """
    %% Generated by AshMqtt.BrokerConfig.EMQX.
    %% Resources: #{list}
    %% Edit the resource declarations, not this file.

    """
  end

  defp section(%{resource: nil, permission: :deny, who: {_, _}}), do: :guards
  defp section(%{resource: nil, permission: :deny}), do: :terminal
  defp section(%{resource: nil}), do: :backend
  defp section(%{resource: resource}), do: resource

  defp section_comment(%{resource: nil, permission: :deny, who: {_, _}}),
    do: "%% identity values that would act as wildcards or extra topic levels"

  defp section_comment(%{resource: nil, permission: :deny}), do: "%% everything else"
  defp section_comment(%{resource: nil}), do: "%% backend"
  defp section_comment(%{resource: resource}), do: "%% resource: #{inspect(resource)}"

  defp rule_line(%{permission: :deny, who: :all, action: :all, topics: ["#"]}), do: "{deny, all}."

  defp rule_line(rule) do
    topics = Enum.map_join(rule.topics, ", ", &erl_string/1)
    "{#{rule.permission}, #{who(rule.who)}, #{rule.action}, [#{topics}]}."
  end

  defp who(:all), do: "all"
  defp who({:username, username}), do: "{username, #{erl_string(username)}}"
  defp who({:username_re, regex}), do: "{username, {re, #{erl_string(regex)}}}"
  defp who({:clientid_re, regex}), do: "{clientid, {re, #{erl_string(regex)}}}"

  # acl.conf is a file of Erlang terms; topics and usernames are Erlang
  # strings.
  defp erl_string(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")

    "\"" <> escaped <> "\""
  end
end
