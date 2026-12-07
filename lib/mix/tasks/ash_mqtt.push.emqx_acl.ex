defmodule Mix.Tasks.AshMqtt.Push.EmqxAcl do
  @shortdoc "Load a rendered EMQX acl.conf into a running broker over its REST API"

  @moduledoc """
  Push an `acl.conf` rendered by `mix ash_mqtt.gen.emqx_acl` to a
  running EMQX 5.x / 6.x. It replaces the rules of the broker's `file`
  authorization source (creating the source when there is none).

      mix ash_mqtt.push.emqx_acl --url http://localhost:18083 \\
                                 --api-key $EMQX_API_KEY \\
                                 --api-secret $EMQX_API_SECRET \\
                                 [--in priv/broker/emqx_acl.conf] \\
                                 [--dry-run]

  Arguments win over the environment variables `EMQX_API_URL`,
  `EMQX_API_KEY` and `EMQX_API_SECRET`. The URL defaults to
  `http://localhost:18083`; `--in` defaults to the path
  `mix ash_mqtt.gen.emqx_acl` writes to.

  `--dry-run` prints the request without contacting the broker. The
  task exits non-zero with the broker's answer when the push fails. See
  `AshMqtt.BrokerConfig.EMQX.Api` for the exact requests.
  """

  use Mix.Task

  alias AshMqtt.BrokerConfig.EMQX.Api

  @switches [url: :string, api_key: :string, api_secret: :string, in: :string, dry_run: :boolean]
  @aliases [u: :url, k: :api_key, s: :api_secret, i: :in]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches, aliases: @aliases)

    path = Keyword.get_lazy(opts, :in, &Mix.Tasks.AshMqtt.Gen.EmqxAcl.default_out/0)
    url = opts[:url] || System.get_env("EMQX_API_URL") || "http://localhost:18083"

    acl_conf =
      case File.read(path) do
        {:ok, body} ->
          body

        {:error, reason} ->
          Mix.raise(
            "cannot read #{path} (#{:file.format_error(reason)}); " <>
              "render it with `mix ash_mqtt.gen.emqx_acl` or pass --in <path>"
          )
      end

    if opts[:dry_run] do
      request = Api.update_request(acl_conf)

      Mix.shell().info("""
      DRY RUN, would send to #{url}:
        #{String.upcase(to_string(request.method))} #{request.path}
        (falling back to POST #{Api.create_request(acl_conf).path} on 404)
        rules: #{path} (#{byte_size(acl_conf)} bytes)
      """)
    else
      push(acl_conf, path, url, opts)
    end
  end

  defp push(acl_conf, path, url, opts) do
    push_opts = [
      url: url,
      api_key: credential(opts, :api_key, "EMQX_API_KEY", "--api-key"),
      api_secret: credential(opts, :api_secret, "EMQX_API_SECRET", "--api-secret")
    ]

    case Api.push(acl_conf, push_opts) do
      {:ok, outcome} ->
        Mix.shell().info("pushed #{path} to #{url} (file authorization source #{outcome})")

      {:error, {:http_error, status, body}} ->
        Mix.raise("EMQX rejected #{path} (status #{status}): #{body}")

      {:error, {:transport_error, reason}} ->
        Mix.raise("could not reach EMQX at #{url}: #{inspect(reason)}")
    end
  end

  defp credential(opts, key, env, flag) do
    opts[key] || System.get_env(env) || Mix.raise("missing #{flag} (or #{env} env)")
  end
end
