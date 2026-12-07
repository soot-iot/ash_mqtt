defmodule Mix.Tasks.AshMqtt.Push.EmqxAuth do
  @shortdoc "Install the HTTP authenticator for certificate devices in a running EMQX"

  @moduledoc """
  Create or replace the HTTP authenticator of a running EMQX 5.x / 6.x
  and move it to the front of the authentication chain, so that the
  backend decides whether a device's client id and username belong to
  its TLS client certificate.

      mix ash_mqtt.push.emqx_auth --auth-url https://backend.example.com/mqtt/auth \\
                                  --secret $BROKER_AUTH_SECRET \\
                                  [--auth-cacertfile /etc/emqx/certs/backend-ca.pem] \\
                                  [--no-auth-verify] \\
                                  --url http://localhost:18083 \\
                                  --api-key $EMQX_API_KEY \\
                                  --api-secret $EMQX_API_SECRET \\
                                  [--dry-run]

  Arguments win over the environment variables `EMQX_AUTH_URL`,
  `EMQX_AUTH_SECRET`, `EMQX_API_URL`, `EMQX_API_KEY` and
  `EMQX_API_SECRET`. The API URL defaults to `http://localhost:18083`.

  The auth URL should be `https://` in production: the request carries
  the secret. For an https URL EMQX verifies the backend's certificate;
  `--auth-cacertfile` is the path, **on the broker's disk**, of the CA
  certificate to verify it with (without it EMQX uses the operating
  system's trust store), and `--no-auth-verify` turns the verification
  off (development only).

  `--dry-run` prints the requests (with header values redacted) without
  contacting the broker. The task exits non-zero with the broker's
  answer when the push fails.

  This does not touch listeners: the listener devices connect to must
  require a client certificate (`mix ash_mqtt.gen.emqx_auth` renders
  the settings). See `AshMqtt.BrokerConfig.EMQX.Auth` and
  `AshMqtt.BrokerConfig.EMQX.Api`.
  """

  use Mix.Task

  alias AshMqtt.BrokerConfig.EMQX.{Api, Auth}
  alias Mix.Tasks.AshMqtt.Gen.EmqxAuth, as: Gen

  @switches [
    auth_url: :string,
    secret: :string,
    auth_cacertfile: :string,
    auth_verify: :boolean,
    url: :string,
    api_key: :string,
    api_secret: :string,
    dry_run: :boolean
  ]
  @aliases [u: :url, k: :api_key, s: :api_secret]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches, aliases: @aliases)

    url = opts[:url] || System.get_env("EMQX_API_URL") || "http://localhost:18083"

    authenticator =
      try do
        Auth.authenticator(Gen.authenticator_opts(opts))
      rescue
        e in ArgumentError -> Mix.raise(Exception.message(e))
      end

    if opts[:dry_run] do
      dry_run(authenticator, url)
    else
      push(authenticator, url, opts)
    end
  end

  defp dry_run(authenticator, url) do
    requests = Api.authenticator_requests(authenticator)

    redacted =
      Map.update!(authenticator, :headers, fn headers ->
        Map.new(headers, fn
          {"content-type", value} -> {"content-type", value}
          {name, _secret} -> {name, "<redacted>"}
        end)
      end)

    Mix.shell().info("""
    DRY RUN, would send to #{url}:
      #{line(requests.update)}
      (falling back to #{line(requests.create)} on 404)
      #{line(requests.move_to_front)}
      authenticator: #{Jason.encode!(redacted)}
    """)
  end

  defp line(request), do: "#{String.upcase(to_string(request.method))} #{request.path}"

  defp push(authenticator, url, opts) do
    push_opts = [
      url: url,
      api_key: credential(opts, :api_key, "EMQX_API_KEY", "--api-key"),
      api_secret: credential(opts, :api_secret, "EMQX_API_SECRET", "--api-secret")
    ]

    case Api.push_authenticator(authenticator, push_opts) do
      {:ok, outcome} ->
        Mix.shell().info(
          "HTTP authenticator #{outcome} on #{url} and moved to the front of the chain " <>
            "(asks #{authenticator.url})"
        )

      {:error, {:http_error, status, body}} ->
        Mix.raise("EMQX rejected the authenticator (status #{status}): #{body}")

      {:error, {:transport_error, reason}} ->
        Mix.raise("could not reach EMQX at #{url}: #{inspect(reason)}")
    end
  end

  defp credential(opts, key, env, flag) do
    opts[key] || System.get_env(env) || Mix.raise("missing #{flag} (or #{env} env)")
  end
end
