defmodule AshMqtt.Test.BrokerEnv do
  @moduledoc """
  Helpers for the optional integration tests that talk to a real
  broker. Selection between `emqx` and `mosquitto` is controlled by the
  `MQTT_BROKER` env var; ports default to `1883` (emqx) and `1884`
  (mosquitto), matching `docker/docker-compose.yml`.

  Both brokers require authentication and enforce the authorization
  rules generated from `AshMqtt.Test.Fixtures.Thing` and
  `AshMqtt.Test.Fixtures.ThingShadow`. `provision!/1`
  gets those rules into the broker the way an operator would.
  """

  alias AshMqtt.BrokerConfig
  alias AshMqtt.BrokerConfig.EMQX.Api
  alias AshMqtt.Test.Fixtures.{Thing, ThingShadow}

  @resources [Thing, ThingShadow]
  @backend "backend"

  # username (= tenant) => password. Mirrors docker/mosquitto/entrypoint.sh.
  @users %{
    "backend" => "backend-secret",
    "acme" => "acme-secret",
    "globex" => "globex-secret",
    "+" => "plus-secret"
  }

  @api_key "ash_mqtt_test"
  @api_secret "ash_mqtt_test_secret"
  @mosquitto_acl "docker/mosquitto/mosquitto.acl"
  @mosquitto_mtls_acl "docker/mosquitto-mtls/mosquitto.acl"

  @doc "Password of a test user."
  @spec password(String.t()) :: String.t()
  def password(username), do: Map.fetch!(@users, username)

  @doc "The backend username the generated rules grant everything to."
  @spec backend() :: String.t()
  def backend, do: @backend

  @doc "emqtt connect options for a test user with the given client id."
  @spec connect_opts(endpoint(), String.t(), String.t()) :: keyword()
  def connect_opts(endpoint, username, clientid) do
    [
      host: String.to_charlist(endpoint.host),
      port: endpoint.port,
      username: username,
      password: password(username),
      clientid: clientid,
      clean_start: true,
      keepalive: 30
    ]
  end

  @doc """
  Load the authorization rules for the fixture resources into the
  broker, through the mix tasks an operator uses.

    * EMQX: create the test users, render with
      `mix ash_mqtt.gen.emqx_acl` and push with
      `mix ash_mqtt.push.emqx_acl`.
    * Mosquitto: the broker loaded `#{@mosquitto_acl}` when it started;
      check that the file is what `mix ash_mqtt.gen.mosquitto_acl`
      renders now.
  """
  @spec provision!(endpoint(), keyword()) :: :ok
  def provision!(endpoint, opts \\ [])

  def provision!(%{broker: :emqx} = endpoint, opts) do
    api = emqx_api(endpoint)
    await_api!(api)

    Enum.each(@users, fn {username, password} ->
      request = %{
        method: :post,
        path: "/api/v5/authentication/password_based%3Abuilt_in_database/users",
        body: %{user_id: username, password: password}
      }

      case Api.httpc_request(request, api) do
        {:ok, status, _} when status in [201, 409] -> :ok
        other -> raise "could not create EMQX user #{username}: #{inspect(other)}"
      end
    end)

    dir = Path.join(System.tmp_dir!(), "ash_mqtt_it_" <> rand_hex())
    acl = Path.join(dir, "emqx_acl.conf")
    identity = opts |> Keyword.get(:identity, :credentials) |> Atom.to_string()

    quietly(fn ->
      Mix.Task.rerun(
        "ash_mqtt.gen.emqx_acl",
        ["--out", acl, "--backend-user", @backend, "--identity", identity] ++ resource_args()
      )

      Mix.Task.rerun("ash_mqtt.push.emqx_acl", ["--in", acl | api_args(api)])
    end)

    File.rm_rf!(dir)
    :ok
  end

  def provision!(%{broker: :mosquitto} = endpoint, _opts) do
    {path, render_opts, flags} =
      if endpoint[:mtls],
        do:
          {@mosquitto_mtls_acl, [identity: :certificate, unenforceable: :omit],
           "--identity certificate --omit-unenforceable "},
        else: {@mosquitto_acl, [], ""}

    expected =
      BrokerConfig.Mosquitto.render(@resources, [backend_users: [@backend]] ++ render_opts)

    case File.read(path) do
      {:ok, ^expected} ->
        :ok

      _ ->
        raise """
        #{path} is missing or stale. Render it and restart the brokers:

            MIX_ENV=test mix ash_mqtt.gen.mosquitto_acl --out #{path} #{flags}\\
              --backend-user #{@backend} #{Enum.join(resource_args(), " ")}
            docker compose -f docker/docker-compose.yml up -d --force-recreate mosquitto mosquitto-mtls
        """
    end
  end

  @doc """
  Install the HTTP authenticator in EMQX with
  `mix ash_mqtt.push.emqx_auth`, pointing at the test's stub endpoint
  on `port` of the host, over https. `extra` are further arguments of
  the task; by default the broker verifies the endpoint with the test
  CA (`--auth-cacertfile`).
  """
  @spec push_emqx_authenticator!(endpoint(), pos_integer(), String.t(), [String.t()]) :: :ok
  def push_emqx_authenticator!(
        %{broker: :emqx} = endpoint,
        port,
        secret,
        extra \\ ["--auth-cacertfile", broker_cacertfile()]
      ) do
    api = emqx_api(endpoint)
    await_api!(api)

    quietly(fn ->
      Mix.Task.rerun(
        "ash_mqtt.push.emqx_auth",
        ["--auth-url", auth_stub_url(port), "--secret", secret] ++ extra ++ api_args(api)
      )
    end)

    :ok
  end

  @doc "The name under which the broker reaches the test's host."
  @spec auth_stub_host() :: String.t()
  def auth_stub_host, do: System.get_env("MQTT_AUTH_STUB_HOST", "host.docker.internal")

  @doc "The https URL under which the broker reaches a port of the test's host."
  @spec auth_stub_url(pos_integer()) :: String.t()
  def auth_stub_url(port), do: "https://#{auth_stub_host()}:#{port}/mqtt/auth"

  @doc """
  Path of the test CA's certificate inside the broker's container (the
  compose stack mounts `docker/pki` at `/pki`).
  """
  @spec broker_cacertfile() :: String.t()
  def broker_cacertfile, do: System.get_env("MQTT_BROKER_CACERTFILE", "/pki/ca.pem")

  @doc "Remove the HTTP authenticator again, leaving the built-in database."
  @spec remove_emqx_authenticator!(endpoint()) :: :ok
  def remove_emqx_authenticator!(%{broker: :emqx} = endpoint) do
    request = %{method: :delete, path: "/api/v5/authentication/password_based%3Ahttp"}

    case Api.httpc_request(request, emqx_api(endpoint)) do
      {:ok, status, _} when status in [204, 404] -> :ok
      other -> raise "could not remove the EMQX HTTP authenticator: #{inspect(other)}"
    end
  end

  @doc "The HTTP authenticator as EMQX's REST API returns it."
  @spec emqx_authenticator(endpoint()) :: map()
  def emqx_authenticator(%{broker: :emqx} = endpoint) do
    request = %{method: :get, path: "/api/v5/authentication/password_based%3Ahttp"}
    {:ok, 200, body} = Api.httpc_request(request, emqx_api(endpoint))
    Jason.decode!(body)
  end

  @doc "Ids of the authenticators in EMQX's global chain, in order."
  @spec emqx_authenticators(endpoint()) :: [String.t()]
  def emqx_authenticators(%{broker: :emqx} = endpoint) do
    request = %{method: :get, path: "/api/v5/authentication"}
    {:ok, 200, body} = Api.httpc_request(request, emqx_api(endpoint))
    body |> Jason.decode!() |> Enum.map(& &1["id"])
  end

  @doc """
  Load a HOCON snippet into the running EMQX with `emqx ctl conf load`,
  if the environment says how: `MQTT_EMQX_CONF_LOAD_CMD` is a shell
  command that reads the snippet on standard input (see README).
  Returns `:skip` when it is not set.
  """
  @spec emqx_conf_load!(String.t()) :: :ok | :skip
  def emqx_conf_load!(hocon) do
    case System.get_env("MQTT_EMQX_CONF_LOAD_CMD") do
      cmd when cmd in [nil, ""] ->
        :skip

      cmd ->
        path = Path.join(System.tmp_dir!(), "ash_mqtt_conf_" <> rand_hex() <> ".hocon")
        File.write!(path, hocon)

        try do
          {output, status} = System.shell("#{cmd} < #{path}", stderr_to_stdout: true)
          if status != 0, do: raise("#{cmd} failed (#{status}): #{output}")
          :ok
        after
          File.rm(path)
        end
    end
  end

  defp emqx_api(endpoint) do
    [url: emqx_api_url(endpoint), api_key: @api_key, api_secret: @api_secret]
  end

  defp api_args(api) do
    ["--url", api[:url], "--api-key", @api_key, "--api-secret", @api_secret]
  end

  defp quietly(fun) do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Quiet)

    try do
      fun.()
    after
      Mix.shell(shell)
    end
  end

  defp resource_args, do: Enum.flat_map(@resources, &["--resource", inspect(&1)])

  defp emqx_api_url(endpoint) do
    System.get_env("MQTT_EMQX_API_URL") ||
      "http://#{endpoint.host}:#{env_int("MQTT_EMQX_API_PORT", 18_083)}"
  end

  defp await_api!(api, attempts \\ 120) do
    case Api.httpc_request(%{method: :get, path: "/api/v5/authorization/sources"}, api) do
      {:ok, 200, _} ->
        :ok

      other when attempts == 0 ->
        raise "EMQX REST API at #{api[:url]} not ready: #{inspect(other)}"

      _ ->
        Process.sleep(250)
        await_api!(api, attempts - 1)
    end
  end

  @default_host "127.0.0.1"
  @default_emqx_port 1883
  @default_mosquitto_port 1884

  @default_emqx_tls_port 8883
  @default_mosquitto_tls_port 8884
  @default_mosquitto_mtls_backend_port 1885

  @type endpoint :: %{
          required(:broker) => :emqx | :mosquitto,
          required(:host) => String.t(),
          required(:port) => pos_integer(),
          optional(:mtls) => true,
          optional(:tls_port) => pos_integer()
        }

  @spec endpoint() :: endpoint()
  def endpoint do
    broker = broker_name()
    host = System.get_env("MQTT_HOST", @default_host)
    port = port_for(broker)
    %{broker: broker, host: host, port: port}
  end

  @doc """
  The broker devices with a client certificate connect to: `:tls_port`
  is the listener that requires the certificate, `:port` the plain
  listener of the same broker for the backend user. For EMQX that is
  the same broker as `endpoint/0`; for Mosquitto it is the
  `mosquitto-mtls` service.
  """
  @spec mtls_endpoint() :: endpoint()
  def mtls_endpoint do
    host = System.get_env("MQTT_HOST", @default_host)

    case broker_name() do
      :emqx ->
        %{
          broker: :emqx,
          host: host,
          mtls: true,
          port: port_for(:emqx),
          tls_port: env_int("MQTT_EMQX_TLS_PORT", @default_emqx_tls_port)
        }

      :mosquitto ->
        %{
          broker: :mosquitto,
          host: host,
          mtls: true,
          port: env_int("MQTT_MOSQUITTO_MTLS_BACKEND_PORT", @default_mosquitto_mtls_backend_port),
          tls_port: env_int("MQTT_MOSQUITTO_TLS_PORT", @default_mosquitto_tls_port)
        }
    end
  end

  @doc """
  emqtt connect options for a device on the listener that requires a
  client certificate. `identity` is `nil` for a client without one, or
  the `%{certfile:, keyfile:}` of `AshMqtt.Test.Pki.issue_device!/3`.
  `claims` are the `:username`, `:password` and `:clientid` the client
  puts into its CONNECT packet.
  """
  @spec tls_connect_opts(endpoint(), map() | nil, keyword()) :: keyword()
  def tls_connect_opts(endpoint, identity, claims) do
    ssl_opts =
      [
        cacertfile: AshMqtt.Test.Pki.cacertfile(),
        verify: :verify_peer,
        server_name_indication: String.to_charlist(endpoint.host),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ] ++ if(identity, do: [certfile: identity.certfile, keyfile: identity.keyfile], else: [])

    [
      host: String.to_charlist(endpoint.host),
      port: endpoint.tls_port,
      ssl: true,
      ssl_opts: ssl_opts,
      clean_start: true,
      keepalive: 30
    ] ++ claims
  end

  @spec broker_name() :: :emqx | :mosquitto
  def broker_name do
    case System.get_env("MQTT_BROKER", "emqx") do
      "emqx" -> :emqx
      "mosquitto" -> :mosquitto
      other -> raise ~s|Unknown MQTT_BROKER #{inspect(other)}; expected "emqx" or "mosquitto"|
    end
  end

  defp port_for(:emqx),
    do: env_int("MQTT_EMQX_PORT", @default_emqx_port)

  defp port_for(:mosquitto),
    do: env_int("MQTT_MOSQUITTO_PORT", @default_mosquitto_port)

  defp env_int(var, default) do
    case System.get_env(var) do
      nil -> default
      val -> String.to_integer(val)
    end
  end

  @doc """
  Block until the broker accepts a full MQTT 5 CONNECT (not just TCP).
  Raises with a hint to start the docker-compose stack if it does not
  come up in time.

  EMQX in particular opens its TCP listener several seconds before it
  is ready to handle MQTT, so a TCP-only probe can race the broker's
  boot sequence and the runtime client then sees `:tcp_closed`.
  """
  @spec await_broker!(endpoint(), pos_integer()) :: :ok
  def await_broker!(%{host: host, port: port}, deadline_ms \\ 30_000) do
    # (for an mTLS endpoint this is the backend's plain listener)
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    do_wait(host, port, deadline)
  end

  defp do_wait(host, port, deadline) do
    case probe_mqtt(host, port) do
      :ok ->
        :ok

      {:error, _reason} ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise """
          MQTT broker not reachable at #{host}:#{port} after waiting for it to come up.

          Start the local stack with:

              docker compose -f docker/docker-compose.yml up -d

          and re-run with `mix test --only integration` (or set MQTT_BROKER
          to select emqx/mosquitto).
          """
        else
          Process.sleep(250)
          do_wait(host, port, deadline)
        end
    end
  end

  defp probe_mqtt(host, port) do
    Process.flag(:trap_exit, true)

    opts = [
      host: String.to_charlist(host),
      port: port,
      proto_ver: :v5,
      clean_start: true,
      connect_timeout: 2,
      username: @backend,
      password: password(@backend),
      clientid: "ash_mqtt_probe_" <> rand_hex()
    ]

    with {:ok, pid} <- :emqtt.start_link(opts),
         {:ok, _} <- :emqtt.connect(pid) do
      _ = :emqtt.disconnect(pid)
      drain_exits(pid)
      :ok
    else
      # The EMQX users only exist once `provision!/1` has run; a refused
      # CONNECT still shows that the broker speaks MQTT.
      {:error, {reason, _}} when reason in [:bad_username_or_password, :not_authorized] ->
        drain_exits(:any)
        :ok

      {:error, _} = err ->
        drain_exits(:any)
        err
    end
  catch
    :exit, reason ->
      drain_exits(:any)
      {:error, reason}
  end

  defp drain_exits(_pid) do
    receive do
      {:EXIT, _, _} -> drain_exits(:any)
    after
      0 -> :ok
    end
  end

  @doc """
  Make the broker drop the connection of `clientid`: a second client
  connects with the same client id, which makes the broker disconnect
  the first one (MQTT session takeover). The second client then goes
  away when the first one reconnects and takes the id back.

  The caller must trap exits; the intruding client is linked to it.
  """
  @spec take_over!(endpoint(), String.t(), String.t()) :: :ok
  def take_over!(endpoint, username, clientid) do
    opts = endpoint |> connect_opts(username, clientid) |> Keyword.put(:proto_ver, :v5)
    {:ok, pid} = :emqtt.start_link(opts)
    {:ok, _} = :emqtt.connect(pid)
    :ok
  end

  @doc "Remove the retained messages on `topics` (as the backend user)."
  @spec clear_retained!(endpoint(), [String.t()]) :: :ok
  def clear_retained!(endpoint, topics) do
    opts =
      endpoint
      |> connect_opts(@backend, "ash_mqtt_cleanup_" <> rand_hex())
      |> Keyword.put(:proto_ver, :v5)

    {:ok, pid} = :emqtt.start_link(opts)
    {:ok, _} = :emqtt.connect(pid)
    Enum.each(topics, &:emqtt.publish(pid, &1, %{}, "", qos: 1, retain: true))
    :emqtt.disconnect(pid)
    :ok
  end

  @doc """
  Restart the broker, if the environment says how: `MQTT_BROKER_RESTART_CMD`
  is a shell command that restarts the broker under test (for the
  compose stack: `docker compose -f docker/docker-compose.yml restart
  emqx`). Returns `:skip` when it is not set.
  """
  @spec restart_broker!() :: :ok | :skip
  def restart_broker! do
    case System.get_env("MQTT_BROKER_RESTART_CMD") do
      cmd when cmd in [nil, ""] ->
        :skip

      cmd ->
        {output, status} = System.shell(cmd, stderr_to_stdout: true)
        if status != 0, do: raise("#{cmd} failed (#{status}): #{output}")
        :ok
    end
  end

  @doc """
  Stop a client or listener from an `on_exit` callback. The process is
  linked to the test process and may be going down already.
  """
  @spec stop(pid()) :: :ok
  def stop(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Random hex string for unique clientids / topic prefixes per test."
  @spec rand_hex(pos_integer()) :: String.t()
  def rand_hex(bytes \\ 6),
    do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)
end
