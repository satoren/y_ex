defmodule Yex.LocalDoc.Text do
  @moduledoc """
  A shared text of a `Yex.LocalDoc`. `Yex.LocalDoc.text/1` names a root one.

      iex> alias Yex.LocalDoc
      iex> text = LocalDoc.text("text")
      iex> doc = LocalDoc.new() |> LocalDoc.Text.insert(text, 0, "hello")
      iex> doc = LocalDoc.Text.format(doc, text, 0, 2, %{"bold" => true})
      iex> LocalDoc.Text.to_delta(doc, text)
      [%{insert: "he", attributes: %{"bold" => true}}, %{insert: "llo"}]
  """

  alias Yex.LocalDoc
  alias Yex.LocalDoc.Text.Index
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @doc "Inserts at `index`; a negative index counts from the end (-1 appends)."
  @spec insert(LocalDoc.t(), t(), integer(), String.t()) :: LocalDoc.t()
  def insert(%LocalDoc{} = doc, %__MODULE__{} = text, index, content)
      when is_integer(index) and is_binary(content),
      do: Ops.text_insert(doc, text, index, content)

  @doc "Inserts with formatting attributes."
  @spec insert(LocalDoc.t(), t(), integer(), String.t(), map()) :: LocalDoc.t()
  def insert(%LocalDoc{} = doc, %__MODULE__{} = text, index, content, attributes)
      when is_integer(index) and is_binary(content) and is_map(attributes),
      do: Ops.text_insert(doc, text, index, content, attributes)

  @doc "Inserts an embedded value, or a nested shared type given as a prelim."
  @spec insert_embed(LocalDoc.t(), t(), integer(), Yex.input_type(), map()) :: LocalDoc.t()
  def insert_embed(%LocalDoc{} = doc, %__MODULE__{} = text, index, embed, attributes \\ %{})
      when is_integer(index) and is_map(attributes),
      do: Ops.text_insert_embed(doc, text, index, embed, attributes)

  @spec delete(LocalDoc.t(), t(), integer(), non_neg_integer()) :: LocalDoc.t()
  def delete(%LocalDoc{} = doc, %__MODULE__{} = text, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.text_delete(doc, text, index, length)

  @spec format(LocalDoc.t(), t(), integer(), non_neg_integer(), map()) :: LocalDoc.t()
  def format(%LocalDoc{} = doc, %__MODULE__{} = text, index, length, attributes)
      when is_integer(index) and is_integer(length) and is_map(attributes),
      do: Ops.text_format(doc, text, index, length, attributes)

  @spec apply_delta(LocalDoc.t(), t(), Yex.Text.delta()) :: LocalDoc.t()
  def apply_delta(%LocalDoc{} = doc, %__MODULE__{} = text, delta) when is_list(delta),
    do: Ops.text_apply_delta(doc, text, delta)

  @spec to_delta(LocalDoc.t(), t()) :: Yex.Text.delta()
  def to_delta(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.text_to_delta(doc, text)

  @doc """
  The delta at `snapshot` (nil: now), marking what changed since the snapshot `previous`
  (nil: nothing). Needs a `:skip_gc` document.
  """
  @spec to_delta(LocalDoc.t(), t(), Yex.Snapshot.t() | nil, Yex.Snapshot.t() | nil) ::
          Yex.Text.delta()
  def to_delta(%LocalDoc{} = doc, %__MODULE__{} = text, snapshot, previous),
    do: Ops.text_to_delta(doc, text, bytes(snapshot), bytes(previous))

  defp bytes(nil), do: nil
  defp bytes(%Yex.Snapshot{reference: bytes}), do: bytes

  @spec length(LocalDoc.t(), t()) :: non_neg_integer()
  def length(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.text_length(doc, text)

  @doc "A weak link prelim quoting a range, to insert elsewhere."
  @spec quote_range(LocalDoc.t(), t(), integer(), non_neg_integer()) ::
          Yex.WeakPrelim.t() | {:error, :out_of_bounds}
  def quote_range(%LocalDoc{} = doc, %__MODULE__{} = text, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.text_quote(doc, text, index, length)

  @doc """
  An index of the text as it is in `doc`, for reading many positions of the same
  document quickly with `slice/3` and `sticky_index/3`. See `Yex.LocalDoc.Text.Index`.
  """
  @spec index(LocalDoc.t(), t()) :: Index.t()
  def index(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.text_index(doc, text)

  @doc """
  The text of `length` units from `from`, through an index made by `index/2`, cut short
  at the end of the text. Embeds are left out.
  """
  @spec slice(Index.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def slice(%Index{} = index, from, length)
      when is_integer(from) and from >= 0 and is_integer(length) and length >= 0,
      do: Index.slice(index, from, length)

  @doc """
  `Yex.LocalDoc.sticky_index/4` for the text, through an index made by `index/2`.
  """
  @spec sticky_index(Index.t(), integer(), :before | :after) :: Yex.StickyIndex.t()
  def sticky_index(%Index{} = index, i, assoc) when is_integer(i) and assoc in [:before, :after],
    do: Ops.text_index_sticky(index, i, assoc)

  @spec to_string(LocalDoc.t(), t()) :: String.t()
  def to_string(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.text_to_string(doc, text)
end
