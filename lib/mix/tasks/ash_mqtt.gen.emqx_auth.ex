defmodule Mix.Tasks.AshMqtt.Gen.EmqxAuth do
  @shortdoc "Render the EMQX authentication chain and mTLS listener for certificate devices"

  @moduledoc """
  Render the HOCON snippet that makes EMQX 5.x / 6.x check a device's
  client id and username against its TLS client certificate: an HTTP
  authenticator that asks the backend, in front of the built-in
  database authenticator, and a TLS listener that requires a client
  certificate.

      mix ash_mqtt.gen.emqx_auth --auth-url https://backend.example.com/mqtt/auth \\
                                 --secret $BROKER_AUTH_SECRET \\
                                 [--auth-cacertfile /etc/emqx/certs/backend-ca.pem] \\
                                 [--no-auth-verify] \\
                                 [--out priv/broker/emqx_auth.hocon] \\
                                 [--cacertfile /etc/emqx/certs/device-ca.pem] \\
                                 [--certfile /etc/emqx/certs/server.pem] \\
                                 [--keyfile /etc/emqx/certs/server.key] \\
                                 [--listener default] [--bind 0.0.0.0:8883] \\
                                 [--no-listener]

  `--auth-url` and `--secret` default to the environment variables
  `EMQX_AUTH_URL` and `EMQX_AUTH_SECRET`. The secret is sent as
  `authorization: Bearer <secret>` and **is written into the file**.
  The auth URL should be `https://` in production: the request carries
  the secret. For an https URL EMQX verifies the backend's certificate;
  `--auth-cacertfile` is the path, on the broker's disk, of the CA
  certificate to verify it with (without it EMQX uses the operating
  system's trust store), and `--no-auth-verify` turns the verification
  off (development only). `--cacertfile`, `--certfile` and `--keyfile`
  are the listener's: the CA of the device certificates and the
  broker's own certificate.

  `--out` defaults to `emqx_auth.hocon` inside the directory configured
  as `config :ash_mqtt, broker_config_dir: ...`.

  Include the file from `emqx.conf`. To change a running broker
  instead, use `mix ash_mqtt.push.emqx_auth`. See
  `AshMqtt.BrokerConfig.EMQX.Auth` for the request the backend receives
  and what it has to answer.
  """

  use Mix.Task

  alias AshMqtt.BrokerConfig.EMQX.Auth

  @switches [
    out: :string,
    auth_url: :string,
    secret: :string,
    auth_cacertfile: :string,
    auth_verify: :boolean,
    cacertfile: :string,
    certfile: :string,
    keyfile: :string,
    listener: :string,
    bind: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [{:no_listener, :boolean} | @switches])

    out = Keyword.get_lazy(opts, :out, &default_out/0)

    listener =
      if opts[:no_listener] do
        false
      else
        opts
        |> Keyword.take([:cacertfile, :certfile, :keyfile, :bind])
        |> Keyword.merge(if opts[:listener], do: [name: opts[:listener]], else: [])
      end

    body =
      try do
        Auth.render(authenticator_opts(opts) ++ [listener: listener])
      rescue
        e in ArgumentError -> Mix.raise(Exception.message(e))
      end

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, body)
    Mix.shell().info("wrote #{out}")
  end

  @doc false
  def authenticator_opts(opts) do
    url =
      opts[:auth_url] || System.get_env("EMQX_AUTH_URL") ||
        Mix.raise("missing --auth-url (or EMQX_AUTH_URL env)")

    secret =
      opts[:secret] || System.get_env("EMQX_AUTH_SECRET") ||
        Mix.raise("missing --secret (or EMQX_AUTH_SECRET env)")

    [url: url, secret: secret] ++
      if(opts[:auth_cacertfile], do: [cacertfile: opts[:auth_cacertfile]], else: []) ++
      if(opts[:auth_verify] == false, do: [verify: false], else: [])
  end

  defp default_out do
    :ash_mqtt
    |> Application.get_env(:broker_config_dir, "priv/broker")
    |> Path.join("emqx_auth.hocon")
  end
end
