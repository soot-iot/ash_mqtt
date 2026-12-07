defmodule Mix.Tasks.AshMqtt.Gen.EmqxAcl do
  @shortdoc "Render an EMQX authorization rule file (acl.conf) from Ash resources"

  @moduledoc """
  Render the EMQX `acl.conf` for a list of resources that use
  `AshMqtt.Resource` and/or `AshMqtt.Shadow`.

      mix ash_mqtt.gen.emqx_acl --out priv/broker/emqx_acl.conf \\
                                --resource MyApp.Device \\
                                --resource MyApp.Device.Shadow \\
                                --backend-user backend

  `--out` defaults to `emqx_acl.conf` inside the directory configured as
  `config :ash_mqtt, broker_config_dir: ...` (`priv/broker` when unset;
  `mix ash_mqtt.install` writes that config).

  `--backend-user` (repeatable) names a username that is allowed
  everything. `--no-deny-unmatched` leaves out the closing
  `{deny, all}.` rule.

  `--identity certificate` binds `:device_id` to the common name of the
  client's TLS certificate (`${cert_common_name}`) instead of the
  client id.

  Mount the file as EMQX's `etc/acl.conf`, or load it into a running
  broker with `mix ash_mqtt.push.emqx_acl`. See
  `AshMqtt.BrokerConfig.EMQX`, and `mix ash_mqtt.gen.emqx_auth` for the
  authentication side.
  """

  use Mix.Task

  @switches [
    out: :string,
    resource: [:string, :keep],
    backend_user: [:string, :keep],
    deny_unmatched: :boolean,
    identity: :string
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    out = Keyword.get_lazy(opts, :out, &default_out/0)
    resources = opts |> Keyword.get_values(:resource) |> Enum.map(&load_module/1)

    if resources == [] do
      Mix.raise("at least one --resource <module> is required")
    end

    render_opts = [
      backend_users: Keyword.get_values(opts, :backend_user),
      deny_unmatched: Keyword.get(opts, :deny_unmatched, true),
      identity: identity!(opts)
    ]

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, AshMqtt.BrokerConfig.EMQX.render(resources, render_opts))
    Mix.shell().info("wrote #{out}")
  end

  @doc false
  def identity!(opts) do
    case Keyword.get(opts, :identity, "credentials") do
      "credentials" -> :credentials
      "certificate" -> :certificate
      other -> Mix.raise("--identity must be credentials or certificate, got: #{other}")
    end
  end

  @doc false
  def default_out do
    :ash_mqtt
    |> Application.get_env(:broker_config_dir, "priv/broker")
    |> Path.join("emqx_acl.conf")
  end

  defp load_module(name) do
    mod = Module.concat([name])
    Code.ensure_loaded!(mod)
    mod
  end
end
