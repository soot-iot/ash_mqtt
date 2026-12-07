defmodule AshMqtt.BrokerConfig.EMQX.Api do
  @moduledoc """
  Load a rendered `acl.conf` (`AshMqtt.BrokerConfig.EMQX.render/2`) into
  a running EMQX 5.x / 6.x through its REST API.

  The rules go into the `file` authorization source, whose content EMQX
  replaces as a whole and distributes to the cluster:

    1. `PUT /api/v5/authorization/sources/file` with
       `{"type": "file", "enable": true, "rules": "<acl.conf text>"}`.
       EMQX answers `204`.
    2. Only when that answers `404` (the broker has no `file` source):
       `POST /api/v5/authorization/sources` with the same body.

  Both requests use HTTP basic auth with an EMQX API key and secret.

  `update_request/1` and `create_request/1` describe the two requests as
  data, for callers that bring their own HTTP client. `push/2` performs
  them with OTP's `:httpc`.
  """

  @source_path "/api/v5/authorization/sources/file"
  @sources_path "/api/v5/authorization/sources"

  @type request :: %{method: :put | :post, path: String.t(), body: map()}

  @doc "The JSON body (as a map) that carries the rules."
  @spec source_body(String.t()) :: map()
  def source_body(acl_conf) when is_binary(acl_conf) do
    %{type: "file", enable: true, rules: acl_conf}
  end

  @doc "The request that replaces the rules of an existing `file` source."
  @spec update_request(String.t()) :: request()
  def update_request(acl_conf) do
    %{method: :put, path: @source_path, body: source_body(acl_conf)}
  end

  @doc "The request that creates the `file` source when the broker has none."
  @spec create_request(String.t()) :: request()
  def create_request(acl_conf) do
    %{method: :post, path: @sources_path, body: source_body(acl_conf)}
  end

  @doc """
  Push the rules to a broker.

  Options:

    * `:url` — base URL of the EMQX dashboard/API listener, e.g.
      `"http://localhost:18083"` (required).
    * `:api_key`, `:api_secret` — EMQX API key credentials (required).
    * `:timeout` — per-request timeout in milliseconds (default 15_000).
    * `:request_fun` — `(request, opts -> {:ok, status, body} | {:error, term})`,
      replaces the built-in `:httpc` call.

  Returns `{:ok, :updated}` or `{:ok, :created}`. A response outside
  2xx is `{:error, {:http_error, status, body}}` (EMQX reports a rule
  file it cannot parse as `400`); a failed connection is
  `{:error, {:transport_error, reason}}`.
  """
  @spec push(String.t(), keyword()) ::
          {:ok, :updated | :created}
          | {:error, {:http_error, pos_integer(), String.t()} | {:transport_error, term()}}
  def push(acl_conf, opts) when is_binary(acl_conf) and is_list(opts) do
    request_fun = Keyword.get(opts, :request_fun, &httpc_request/2)

    case request_fun.(update_request(acl_conf), opts) do
      {:ok, status, _body} when status in 200..299 ->
        {:ok, :updated}

      {:ok, 404, _body} ->
        case request_fun.(create_request(acl_conf), opts) do
          {:ok, status, _body} when status in 200..299 -> {:ok, :created}
          other -> error(other)
        end

      other ->
        error(other)
    end
  end

  defp error({:ok, status, body}), do: {:error, {:http_error, status, body}}
  defp error({:error, reason}), do: {:error, {:transport_error, reason}}

  @doc false
  @spec httpc_request(%{method: atom(), path: String.t()}, keyword()) ::
          {:ok, pos_integer(), String.t()} | {:error, term()}
  def httpc_request(%{method: method, path: path} = request, opts) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    base = opts |> Keyword.fetch!(:url) |> String.trim_trailing("/")
    url = String.to_charlist(base <> path)

    credentials = Keyword.fetch!(opts, :api_key) <> ":" <> Keyword.fetch!(opts, :api_secret)
    headers = [{~c"authorization", ~c"Basic " ++ String.to_charlist(Base.encode64(credentials))}]

    http_request =
      case request[:body] do
        nil -> {url, headers}
        body -> {url, headers, ~c"application/json", Jason.encode!(body)}
      end

    timeout = Keyword.get(opts, :timeout, 15_000)

    http_opts = [
      timeout: timeout,
      connect_timeout: timeout,
      autoredirect: false,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]

    case :httpc.request(method, http_request, http_opts, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, body}} -> {:ok, status, body}
      {:error, reason} -> {:error, reason}
    end
  end
end
