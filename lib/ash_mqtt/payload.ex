defmodule AshMqtt.Payload do
  @moduledoc """
  Encode and decode message bodies for the declared `payload_format`.

  | format       | Elixir side                                   | content type                       | needs                    |
  |--------------|-----------------------------------------------|------------------------------------|--------------------------|
  | `:json`      | anything `Jason` encodes; decodes to string keys | `application/json`              | —                        |
  | `:cbor`      | anything `CBOR` encodes                        | `application/cbor`                 | `{:cbor, "~> 1.0"}`      |
  | `:arrow_ipc` | `%{schema: schema, batches: [batch]}` (Arrow IPC stream) | `application/vnd.apache.arrow.stream` | `{:arrow, github: "lawik/arrow"}` |
  | `:opaque`    | a binary, passed through untouched             | none                               | —                        |
  | `:empty`     | `nil`; the body is zero bytes                  | none                               | —                        |

  `:empty` is for commands that carry no payload; `topic` and `action`
  declarations do not take it.

  `:cbor` and `:arrow_ipc` use optional dependencies; without the
  library in the host application both functions return
  `{:error, {:missing_dependency, app}}`.
  """

  @compile {:no_warn_undefined, [CBOR, Arrow.Ipc.Stream]}

  @type format :: :json | :cbor | :arrow_ipc | :opaque | :empty

  @formats [:json, :cbor, :arrow_ipc, :opaque, :empty]

  @doc "The supported formats."
  @spec formats() :: [format(), ...]
  def formats, do: @formats

  @doc "The MQTT 5 content type published with a format, or `nil` for `:opaque`."
  @spec content_type(format()) :: String.t() | nil
  def content_type(:json), do: "application/json"
  def content_type(:cbor), do: "application/cbor"
  def content_type(:arrow_ipc), do: "application/vnd.apache.arrow.stream"
  def content_type(:opaque), do: nil
  def content_type(:empty), do: nil

  @doc "Encode a term to a message body."
  @spec encode(format(), term()) :: {:ok, binary()} | {:error, term()}
  def encode(:json, term) do
    case Jason.encode(term) do
      {:ok, body} -> {:ok, body}
      {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
    end
  end

  def encode(:cbor, term) do
    with :ok <- ensure(CBOR, :cbor) do
      {:ok, CBOR.encode(term)}
    end
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def encode(:arrow_ipc, %{schema: schema, batches: batches}) when is_list(batches) do
    with :ok <- ensure(Arrow.Ipc.Stream, :arrow) do
      {:ok, IO.iodata_to_binary(Arrow.Ipc.Stream.encode(schema, batches))}
    end
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def encode(:arrow_ipc, _other) do
    {:error, {:invalid_payload, "expected %{schema: schema, batches: [batch]}"}}
  end

  def encode(:opaque, body) when is_binary(body), do: {:ok, body}
  def encode(:opaque, _other), do: {:error, {:invalid_payload, "expected a binary"}}

  def encode(:empty, empty) when empty in [nil, ""], do: {:ok, ""}
  def encode(:empty, _other), do: {:error, {:invalid_payload, "expected no payload (nil)"}}

  @doc "Decode a message body."
  @spec decode(format(), binary()) :: {:ok, term()} | {:error, term()}
  def decode(:json, body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, term} -> {:ok, term}
      {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
    end
  end

  def decode(:cbor, body) when is_binary(body) do
    with :ok <- ensure(CBOR, :cbor) do
      case CBOR.decode(body) do
        {:ok, term, ""} -> {:ok, term}
        {:ok, _term, _rest} -> {:error, {:invalid_payload, "trailing bytes after CBOR item"}}
        {:error, reason} -> {:error, {:invalid_payload, inspect(reason)}}
      end
    end
  rescue
    error -> {:error, {:invalid_payload, Exception.message(error)}}
  end

  def decode(:arrow_ipc, body) when is_binary(body) do
    with :ok <- ensure(Arrow.Ipc.Stream, :arrow) do
      case Arrow.Ipc.Stream.decode(body) do
        {:ok, %{schema: _, batches: _} = stream} -> {:ok, stream}
        {:error, error} -> {:error, {:invalid_payload, Exception.message(error)}}
      end
    end
  end

  def decode(:opaque, body) when is_binary(body), do: {:ok, body}

  def decode(:empty, ""), do: {:ok, nil}

  def decode(:empty, body) when is_binary(body),
    do: {:error, {:invalid_payload, "expected an empty body"}}

  defp ensure(module, app) do
    if Code.ensure_loaded?(module), do: :ok, else: {:error, {:missing_dependency, app}}
  end
end
