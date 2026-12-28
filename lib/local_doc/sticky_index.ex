defmodule Yex.LocalDoc.StickyIndex do
  @moduledoc """
  A position in a text, array or XML type that moves with what surrounds it, such as a
  cursor (a "relative position" in Yjs). `Yex.LocalDoc.sticky_index/4` makes one and
  `Yex.LocalDoc.sticky_index_offset/2` tells where it is in a document.

  It names its place without a document, so it can be stored or sent to another client.
  Yjs reads and writes the same formats.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> doc = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "Hello")
      iex> stored = LocalDoc.StickyIndex.encode(LocalDoc.sticky_index(doc, text, 2, :after))
      iex> doc = LocalDoc.Text.insert(doc, text, 0, ">> ")
      iex> {:ok, sticky} = LocalDoc.StickyIndex.decode(stored)
      iex> LocalDoc.sticky_index_offset(doc, sticky)
      {:ok, %{index: 5, assoc: :after}}
  """

  alias Yex.Pure.{Decode, Sticky}

  @enforce_keys [:scope, :assoc]
  defstruct [:scope, :assoc]

  @typedoc "`assoc` is the side it holds on to; `scope` what it names its place by."
  @type t :: %__MODULE__{
          scope:
            {:relative | :nested, {client :: non_neg_integer(), clock :: non_neg_integer()}}
            | {:root, String.t()},
          assoc: :before | :after
        }

  @doc "The bytes of Yjs `encodeRelativePosition`; `:v2` for the v2 format of yrs."
  @spec encode(t(), Yex.LocalDoc.version()) :: binary()
  def encode(%__MODULE__{scope: scope, assoc: assoc}, version \\ :v1) when version in [:v1, :v2],
    do:
      if(version == :v1,
        do: Sticky.encode_v1({scope, assoc}),
        else: Sticky.encode_v2({scope, assoc})
      )

  @doc "Reads what `encode/2` or Yjs wrote."
  @spec decode(binary(), Yex.LocalDoc.version()) :: {:ok, t()} | {:error, term()}
  def decode(bytes, version \\ :v1) when version in [:v1, :v2] do
    Decode.guard(bytes, fn ->
      {:ok, new(if version == :v1, do: Sticky.decode_v1(bytes), else: Sticky.decode_v2(bytes))}
    end)
  end

  @doc """
  The JSON of a Yjs relative position, for example for the cursor in an awareness state.

      iex> alias Yex.LocalDoc
      iex> LocalDoc.StickyIndex.to_json(%LocalDoc.StickyIndex{scope: {:root, "t"}, assoc: :after})
      ~s({"tname":"t","assoc":0})
  """
  @spec to_json(t()) :: String.t()
  def to_json(%__MODULE__{scope: scope, assoc: assoc}), do: Sticky.to_json({scope, assoc})

  @doc "Reads what `to_json/1` or `JSON.stringify` of a Yjs relative position wrote."
  @spec from_json(String.t()) :: {:ok, t()} | {:error, :invalid_json}
  def from_json(json) when is_binary(json) do
    case Sticky.from_json(json) do
      {:ok, sticky} -> {:ok, new(sticky)}
      :error -> {:error, :invalid_json}
    end
  end

  @doc false
  def new({scope, assoc}), do: %__MODULE__{scope: scope, assoc: assoc}
end
