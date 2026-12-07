defmodule Mix.Tasks.AshMqtt.Gen.MosquittoAcl do
  @shortdoc "Render a Mosquitto ACL file from one or more Ash resources"

  @moduledoc """
  Render an ACL file from a list of resources that use `AshMqtt.Resource`
  and/or `AshMqtt.Shadow`.

      mix ash_mqtt.gen.mosquitto_acl --out priv/broker/mosquitto.acl \\
                                    --resource MyApp.Device \\
                                    --resource MyApp.Device.Shadow \\
                                    --backend-user backend

  `--backend-user` (repeatable) names a username that gets
  `readwrite #`. Pass `--resource` once per resource. Modules must be loadable —
  `Mix.Task.run("app.start")` is invoked for you.

  `--identity certificate` renders the rules for devices that
  authenticate with a client certificate on a listener with
  `use_identity_as_username true` (the device id is the certificate's
  common name; the tenant cannot be bound). Declarations that need the
  tenant make the task fail unless `--omit-unenforceable` is given,
  which leaves them out. Read `AshMqtt.BrokerConfig.Mosquitto` before
  choosing: the default rules do not isolate the devices of one tenant
  from each other.

  `--out` defaults to `mosquitto.acl` inside the directory configured as
  `config :ash_mqtt, broker_config_dir: ...` (`priv/broker` when unset;
  `mix ash_mqtt.install` writes that config).
  """

  use Mix.Task

  @switches [
    out: :string,
    resource: [:string, :keep],
    backend_user: [:string, :keep],
    identity: :string,
    omit_unenforceable: :boolean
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
      identity: Mix.Tasks.AshMqtt.Gen.EmqxAcl.identity!(opts),
      unenforceable: if(opts[:omit_unenforceable], do: :omit, else: :raise)
    ]

    body =
      try do
        AshMqtt.BrokerConfig.Mosquitto.render(resources, render_opts)
      rescue
        e in ArgumentError -> Mix.raise(Exception.message(e))
      end

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, body)

    Mix.shell().info("wrote #{out}")
  end

  defp default_out do
    :ash_mqtt
    |> Application.get_env(:broker_config_dir, "priv/broker")
    |> Path.join("mosquitto.acl")
  end

  defp load_module(name) do
    mod = Module.concat([name])
    Code.ensure_loaded!(mod)
    mod
  end
end
