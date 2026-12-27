defmodule Yex.LocalDoc.Snapshot do
  @moduledoc """
  What a document held at some time: its state vector and what was deleted, not the content.
  `Yex.LocalDoc.snapshot/1` takes one, and `Yex.LocalDoc.encode_state_from_snapshot/3` and
  `Yex.LocalDoc.Text.to_delta/4` read a document through one, which needs a document with
  `skip_gc: true`.

  Two snapshots of the same state are equal (`==`). Yjs reads and writes the same bytes.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> old = LocalDoc.Text.insert(LocalDoc.new(skip_gc: true), text, 0, "Hello")
      iex> stored = LocalDoc.Snapshot.encode(LocalDoc.snapshot(old))
      iex> new = LocalDoc.Text.delete(old, text, 1, 4)
      iex> {:ok, snapshot} = LocalDoc.Snapshot.decode(stored)
      iex> LocalDoc.Text.to_delta(new, text, snapshot, nil)
      [%{insert: "Hello"}]
  """

  alias Yex.Pure.{Decode, Snapshot}

  @enforce_keys [:bytes]
  defstruct [:bytes]

  # (the v1 bytes in one form for each state, so that `==` compares states)
  @opaque t :: %__MODULE__{bytes: binary()}

  @doc "The bytes of Yjs `encodeSnapshot`, or with `:v2` of `encodeSnapshotV2`."
  @spec encode(t(), Yex.LocalDoc.version()) :: binary()
  def encode(snapshot, version \\ :v1)
  def encode(%__MODULE__{bytes: bytes}, :v1), do: bytes

  def encode(%__MODULE__{bytes: bytes}, :v2),
    do: bytes |> Snapshot.from_ref() |> Snapshot.encode(:v2)

  @doc "Reads what `encode/2` or Yjs wrote."
  @spec decode(binary(), Yex.LocalDoc.version()) :: {:ok, t()} | {:error, term()}
  def decode(bytes, version \\ :v1) when version in [:v1, :v2],
    do: Decode.guard(bytes, fn -> {:ok, new(Snapshot.decode(bytes, version))} end)

  @doc false
  @spec new({map(), map()}) :: t()
  def new(snapshot), do: %__MODULE__{bytes: Snapshot.encode(snapshot, :v1)}

  @doc false
  # what Yex.Pure.Snapshot works on: {state vector, delete set}
  @spec read(t() | nil) :: {map(), map()} | nil
  def read(nil), do: nil
  def read(%__MODULE__{bytes: bytes}), do: Snapshot.from_ref(bytes)
end
