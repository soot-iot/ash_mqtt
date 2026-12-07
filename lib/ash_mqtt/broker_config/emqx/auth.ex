defmodule AshMqtt.BrokerConfig.EMQX.Auth do
  @moduledoc """
  The authentication side of an EMQX 5.x / 6.x configuration for
  devices that connect with a TLS client certificate.

  The rules from `AshMqtt.BrokerConfig.EMQX` compare topics against the
  client's username (the tenant) and client id (the device). Both are
  values the client writes into its CONNECT packet. A client
  certificate proves which device is connecting, but EMQX does not
  compare it with those two values on its own: without the
  configuration generated here, every device with a valid certificate
  can connect as any other device of any tenant.

  ## The design

    * Device certificates carry the device id as the subject's common
      name and the tenant as its organization:
      `/O=<tenant_id>/CN=<device_id>`.
    * Devices connect to a TLS listener that requires a client
      certificate (`verify = verify_peer`,
      `fail_if_no_peer_cert = true`), with username = tenant id and
      client id = device id.
    * EMQX asks the backend whether that combination is right, through
      an HTTP authenticator (`mechanism = password_based`,
      `backend = http`) that is first in the authentication chain.
    * The built-in database authenticator comes after it, for the
      backend's own users, which connect without a certificate.

  ## The request

  For every CONNECT, EMQX sends a `POST` to the configured URL with
  the configured headers and this JSON body (`request_body/0`):

      {
        "clientid": "${clientid}",
        "username": "${username}",
        "cert_common_name": "${cert_common_name}",
        "cert_subject": "${cert_subject}",
        "peerhost": "${peerhost}"
      }

  What EMQX 5.10 and 6.3 put in there:

    * `cert_common_name` and `cert_subject` are **empty strings** when
      the client presented no certificate (a plain TCP listener, or a
      TLS listener that does not ask for one);
    * `cert_subject` is the distinguished name with the most specific
      part first: `CN=<device_id>,O=<tenant_id>`;
    * `username` is an empty string when the client sent none;
    * `peerhost` is the address EMQX sees, which is a proxy's or NAT
      gateway's address when there is one in between.

  ## The answer

  The endpoint answers `200` with `content-type: application/json` and

      {"result": "allow", "is_superuser": false}
      {"result": "deny"}
      {"result": "ignore"}

    * `allow` — the client is in.
    * `deny` — the connection is refused (CONNACK "not authorized").
    * `ignore` — EMQX asks the next authenticator. The endpoint answers
      this when the request has no certificate fields, so that backend
      users reach the built-in database.

  The endpoint has to answer `allow` only when `cert_common_name`
  equals `clientid`, names a device that may connect, and `username`
  is that device's tenant.

  **EMQX treats every failure as `ignore`**: a status other than
  `200`/`204`, a `200` whose body is not JSON or has no `result`, a
  timeout, an unreachable backend. The client then goes to the next
  authenticator, and is refused when none accepts it. That is safe as
  long as no later authenticator accepts a device: never create
  built-in database users named like a tenant, and keep the passwords
  of the backend users away from devices.

  **A `204` is `allow`.** The endpoint must never answer `204`.

  ## Shared secret

  Anyone who can reach the endpoint can ask it which
  client-id/username/common-name combinations it accepts, so it should
  only answer the broker. `:secret` adds
  `authorization: Bearer <secret>` to the request; `:headers` sets any
  other header. EMQX stores the header in its configuration and
  returns it from `GET /api/v5/authentication`, so treat the EMQX API
  credentials as holders of the secret.

  ## Use https

  The request carries the shared secret and the answer decides who gets
  in, so **the URL should be `https://` in production**. Over plain
  HTTP, anyone on the path between broker and backend reads the secret
  and can answer in the backend's place. Plain `http://` is for a
  backend on the broker's own host or a development setup.

  For an `https://` URL the authenticator verifies the backend's
  certificate and host name (`verify = verify_peer`). `:cacertfile`
  names the CA certificate file, on the broker's disk, to verify it
  with; without one EMQX uses the operating system's trust store,
  which is right for a publicly issued certificate and wrong for a
  private CA. `verify: false` turns verification off and is only for
  development.

  ## Getting it into the broker

    * As configuration: `render/1` gives a HOCON snippet with the
      authentication chain and the listener, to put into `emqx.conf`
      (or `mix ash_mqtt.gen.emqx_auth`). Read at boot, the chain is in
      the order of the snippet.
    * Into a running broker: `AshMqtt.BrokerConfig.EMQX.Api.push_authenticator/2`
      (or `mix ash_mqtt.push.emqx_auth`) creates or replaces the HTTP
      authenticator and moves it to the front of the chain. The
      listener's TLS settings are not pushed; they need the
      certificate files on the broker's disk.

  `emqx ctl conf load <file>` accepts the snippet too, but it merges
  into the running configuration: authenticators that are already
  there stay in front of the new one. Run the push afterwards, which
  moves the HTTP authenticator to the front.

  ## What still depends on the operator

    * Every listener devices can reach must require a client
      certificate. On a plain listener the endpoint sees no
      certificate and answers `ignore`.
    * The certificate authority in the listener's `cacertfile` must
      issue device certificates only, with the subject layout above.
    * `identity: :certificate` in `AshMqtt.BrokerConfig.EMQX.render/2`
      additionally ties `:device_owned` rules to the certificate, in
      case this authenticator is missing or disabled.
  """

  @body %{
    clientid: "${clientid}",
    username: "${username}",
    cert_common_name: "${cert_common_name}",
    cert_subject: "${cert_subject}",
    peerhost: "${peerhost}"
  }

  @authenticator_id "password_based:http"

  @doc """
  The id EMQX gives the authenticator (`mechanism:backend`). There can
  be only one HTTP authenticator in the chain.
  """
  @spec authenticator_id() :: String.t()
  def authenticator_id, do: @authenticator_id

  @doc "The JSON body template of the authentication request."
  @spec request_body() :: %{atom() => String.t()}
  def request_body, do: @body

  @doc """
  The HTTP authenticator as the map EMQX's REST API and configuration
  take.

  Options:

    * `:url` — the backend's authentication endpoint (required),
      `http://` or `https://`.
    * `:secret` — shared secret, sent as `authorization: Bearer <secret>`.
    * `:headers` — map of further request headers (lower-case names).
      An `"authorization"` entry here wins over `:secret`.
    * `:request_timeout` — how long EMQX waits for the answer before it
      treats the request as `ignore` (default `"5s"`).
    * `:cacertfile` — path, on the broker's disk, of the CA certificate
      (PEM) EMQX verifies the backend's certificate with. Only for an
      `https://` URL. Without it EMQX uses the operating system's trust
      store.
    * `:verify` — `false` makes EMQX accept any certificate from the
      backend (`verify_none`), for development. Default `true`. Only
      for an `https://` URL.
    * `:ssl` — map merged last into the authenticator's `ssl` settings,
      for anything else EMQX takes there (`server_name_indication`,
      `certfile` and `keyfile` for a backend that wants a client
      certificate from the broker, ...). For an `https://` URL the
      settings start as `%{enable: true, verify: "verify_peer"}`.

  Returns a map with atom keys that encodes to the JSON EMQX expects.
  """
  @spec authenticator(keyword()) :: map()
  def authenticator(opts) when is_list(opts) do
    url = url!(opts)

    headers =
      %{"content-type" => "application/json"}
      |> Map.merge(secret_header(Keyword.get(opts, :secret)))
      |> Map.merge(headers!(Keyword.get(opts, :headers, %{})))

    base = %{
      mechanism: "password_based",
      backend: "http",
      enable: true,
      method: "post",
      url: url,
      headers: headers,
      body: @body,
      request_timeout: Keyword.get(opts, :request_timeout, "5s")
    }

    case ssl(url, opts) do
      nil -> base
      ssl -> Map.put(base, :ssl, ssl)
    end
  end

  defp url!(opts) do
    url = Keyword.get(opts, :url)

    with true <- is_binary(url),
         %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) <-
           URI.parse(url),
         true <- host != "" do
      url
    else
      _ ->
        raise ArgumentError,
              ":url must be the http(s) URL of the authentication endpoint, got: #{inspect(url)}"
    end
  end

  defp secret_header(nil), do: %{}

  defp secret_header(secret) when is_binary(secret) and secret != "" do
    if String.contains?(secret, ["\r", "\n"]) do
      raise ArgumentError, ":secret must not contain line breaks"
    end

    %{"authorization" => "Bearer " <> secret}
  end

  defp secret_header(other) do
    raise ArgumentError, ":secret must be a non-empty string, got: #{inspect(other)}"
  end

  defp headers!(headers) when is_map(headers) do
    Map.new(headers, fn {name, value} ->
      name = name |> to_string() |> String.downcase()
      value = to_string(value)

      if name == "" or String.contains?(name <> value, ["\r", "\n"]) do
        raise ArgumentError, "invalid header #{inspect(name)}"
      end

      {name, value}
    end)
  end

  defp headers!(other) do
    raise ArgumentError, ":headers must be a map, got: #{inspect(other)}"
  end

  defp ssl(url, opts) do
    https? = URI.parse(url).scheme == "https"
    extra = ssl_map!(Keyword.get(opts, :ssl, %{}))
    cacertfile = cacertfile!(Keyword.get(opts, :cacertfile))
    verify = verify!(Keyword.get(opts, :verify, true))

    cond do
      https? ->
        %{enable: true, verify: if(verify, do: "verify_peer", else: "verify_none")}
        |> Map.merge(if cacertfile, do: %{cacertfile: cacertfile}, else: %{})
        |> Map.merge(extra)

      cacertfile != nil or verify == false ->
        raise ArgumentError,
              ":cacertfile and :verify are for an https:// :url, and #{inspect(url)} is not one: " <>
                "the request would go out unencrypted and unverified"

      map_size(extra) > 0 ->
        extra

      true ->
        nil
    end
  end

  defp ssl_map!(extra) when is_map(extra), do: extra

  defp ssl_map!(other) do
    raise ArgumentError, ":ssl must be a map, got: #{inspect(other)}"
  end

  defp cacertfile!(nil), do: nil
  defp cacertfile!(path) when is_binary(path) and path != "", do: path

  defp cacertfile!(other) do
    raise ArgumentError,
          ":cacertfile must be a path on the broker's disk, got: #{inspect(other)}"
  end

  defp verify!(verify) when is_boolean(verify), do: verify

  defp verify!(other) do
    raise ArgumentError, ":verify must be true or false, got: #{inspect(other)}"
  end

  @doc """
  The settings of a TLS listener that requires a client certificate,
  as a map (`ssl_options` of `listeners.ssl.<name>`).

  Options: `:cacertfile` (the CA that issues device certificates),
  `:certfile` and `:keyfile` (the broker's own certificate and key),
  all paths on the broker's disk. They default to placeholders under
  `/etc/emqx/certs`.
  """
  @spec listener_ssl_options(keyword()) :: map()
  def listener_ssl_options(opts \\ []) do
    %{
      cacertfile: Keyword.get(opts, :cacertfile, "/etc/emqx/certs/device-ca.pem"),
      certfile: Keyword.get(opts, :certfile, "/etc/emqx/certs/server.pem"),
      keyfile: Keyword.get(opts, :keyfile, "/etc/emqx/certs/server.key"),
      verify: "verify_peer",
      fail_if_no_peer_cert: true
    }
  end

  @doc """
  Render the HOCON snippet for `emqx.conf`: the authentication chain
  (HTTP authenticator first, then the built-in database for backend
  users) and the TLS listener that requires a client certificate.

  Takes the options of `authenticator/1` (its `:cacertfile` is the CA
  of the backend's https certificate; the CA of the device certificates
  goes into `:listener`), plus:

    * `:listener` — keyword list for the listener: `:name` (default
      `"default"`, the listener EMQX ships on port 8883), `:bind`
      (default `"0.0.0.0:8883"`) and the options of
      `listener_ssl_options/1`. `false` leaves the listener out.
    * `:built_in_database` — `false` leaves the built-in database
      authenticator out of the chain (default `true`).

  The snippet contains the shared secret.
  """
  @spec render(keyword()) :: String.t()
  def render(opts) when is_list(opts) do
    authn = authenticator(opts)

    chain =
      if Keyword.get(opts, :built_in_database, true),
        do: [authn, built_in_database()],
        else: [authn]

    sections = [
      """
      ## Generated by AshMqtt.BrokerConfig.EMQX.Auth.
      ## Devices authenticate with a TLS client certificate; the backend
      ## checks that client id and username belong to that certificate.

      ## Authentication chain. Order matters: the HTTP authenticator
      ## decides for every client that presents a certificate and answers
      ## "ignore" for the others, which then go to the built-in database
      ## (backend users).
      authentication = [
      #{Enum.map_join(chain, ",\n", &hocon_object(&1, 1))}
      ]
      """
    ]

    sections =
      case Keyword.get(opts, :listener, []) do
        false -> sections
        listener when is_list(listener) -> sections ++ [listener_section(listener)]
      end

    Enum.join(sections, "\n")
  end

  defp built_in_database do
    %{mechanism: "password_based", backend: "built_in_database", user_id_type: "username"}
  end

  defp listener_section(listener) do
    name = Keyword.get(listener, :name, "default")

    if not (is_binary(name) and name =~ ~r/\A[A-Za-z0-9_-]+\z/) do
      raise ArgumentError, "listener :name must match [A-Za-z0-9_-]+, got: #{inspect(name)}"
    end

    config = %{
      bind: Keyword.get(listener, :bind, "0.0.0.0:8883"),
      ssl_options: listener_ssl_options(listener)
    }

    """
    ## The listener devices connect to. A client that presents no
    ## certificate, or one the CA in cacertfile did not issue, does not get
    ## past the TLS handshake. Do not offer devices a listener without
    ## these two settings.
    listeners.ssl.#{name} #{String.trim_leading(hocon_object(config, 0))}
    """
  end

  # HOCON is a superset of JSON: keys are written bare (or quoted when
  # they are not plain identifiers) and every string as a JSON string,
  # which HOCON never interpolates, so "${clientid}" reaches EMQX as is.
  @key_order ~w(mechanism backend enable user_id_type method url headers body request_timeout
                ssl bind ssl_options cacertfile certfile keyfile verify fail_if_no_peer_cert
                clientid username cert_common_name cert_subject peerhost)

  defp hocon_object(map, depth) do
    pad = String.duplicate("  ", depth)

    lines =
      map
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(fn {key, _} ->
        {Enum.find_index(@key_order, &(&1 == key)) || length(@key_order), key}
      end)
      |> Enum.map(fn {key, value} -> hocon_field(key, value, depth + 1) end)

    Enum.join([pad <> "{" | lines] ++ [pad <> "}"], "\n")
  end

  defp hocon_field(key, value, depth) when is_map(value) do
    pad = String.duplicate("  ", depth)
    pad <> hocon_key(key) <> " " <> String.trim_leading(hocon_object(value, depth))
  end

  defp hocon_field(key, value, depth) do
    String.duplicate("  ", depth) <> hocon_key(key) <> " = " <> hocon_value(value)
  end

  defp hocon_key(key) do
    if key =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, do: key, else: Jason.encode!(key)
  end

  defp hocon_value(value) when is_binary(value), do: Jason.encode!(value)
  defp hocon_value(value) when is_boolean(value) or is_number(value), do: to_string(value)
  defp hocon_value(value) when is_atom(value), do: Jason.encode!(Atom.to_string(value))
end
