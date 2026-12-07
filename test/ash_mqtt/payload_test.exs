defmodule AshMqtt.PayloadTest do
  use ExUnit.Case, async: true

  alias AshMqtt.Payload

  test "json round trip, with string keys on the way back" do
    assert {:ok, body} = Payload.encode(:json, %{led: true, rate: 5})
    assert Payload.decode(:json, body) == {:ok, %{"led" => true, "rate" => 5}}
    assert Payload.content_type(:json) == "application/json"
  end

  test "json errors are tagged" do
    assert {:error, {:invalid_payload, _}} = Payload.decode(:json, "{nope")
    assert {:error, {:invalid_payload, _}} = Payload.encode(:json, {:a, :tuple})
  end

  test "cbor round trip" do
    term = %{"led" => true, "rate" => 5, "tags" => ["a", "b"], "blob" => 1.5}
    assert {:ok, body} = Payload.encode(:cbor, term)
    refute body == Jason.encode!(term)
    assert Payload.decode(:cbor, body) == {:ok, term}
    assert Payload.content_type(:cbor) == "application/cbor"
  end

  test "cbor rejects garbage and trailing bytes" do
    {:ok, body} = Payload.encode(:cbor, %{"a" => 1})
    assert {:error, {:invalid_payload, _}} = Payload.decode(:cbor, body <> <<0>>)
    assert {:error, {:invalid_payload, _}} = Payload.decode(:cbor, <<0xFF>>)
  end

  test "arrow_ipc round trip of a record batch stream" do
    schema = Arrow.schema([Arrow.field("temp", Arrow.Type.float64(), nullable: false)])

    batch =
      Arrow.record_batch(schema, [Arrow.Array.from_list(Arrow.Type.float64(), [20.5, 21.0])])

    assert {:ok, body} = Payload.encode(:arrow_ipc, %{schema: schema, batches: [batch]})
    assert is_binary(body)

    assert {:ok, %{schema: ^schema, batches: [decoded]}} = Payload.decode(:arrow_ipc, body)
    assert Enum.map(decoded.columns, &Arrow.Array.to_list/1) == [[20.5, 21.0]]
    assert Payload.content_type(:arrow_ipc) == "application/vnd.apache.arrow.stream"
  end

  test "arrow_ipc rejects other terms and malformed bodies" do
    assert {:error, {:invalid_payload, _}} = Payload.encode(:arrow_ipc, %{"a" => 1})
    assert {:error, {:invalid_payload, _}} = Payload.decode(:arrow_ipc, "not arrow")
  end

  test "opaque passes binaries through and has no content type" do
    assert Payload.encode(:opaque, <<1, 2, 3>>) == {:ok, <<1, 2, 3>>}
    assert Payload.decode(:opaque, <<1, 2, 3>>) == {:ok, <<1, 2, 3>>}
    assert {:error, {:invalid_payload, _}} = Payload.encode(:opaque, %{})
    assert Payload.content_type(:opaque) == nil
  end

  test "formats/0 is what the DSL accepts" do
    assert Payload.formats() == [:json, :cbor, :arrow_ipc, :opaque, :empty]
  end

  test ":empty is a zero-byte body" do
    assert Payload.encode(:empty, nil) == {:ok, ""}
    assert Payload.decode(:empty, "") == {:ok, nil}
    assert {:error, {:invalid_payload, _}} = Payload.encode(:empty, %{})
    assert {:error, {:invalid_payload, _}} = Payload.decode(:empty, "x")
    assert Payload.content_type(:empty) == nil
  end
end
