defmodule Yex.LocalDoc.XmlText do
  @moduledoc """
  An XML text node of a `Yex.LocalDoc`: a text with attributes, inside an element or fragment.
  """

  alias Yex.LocalDoc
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

  @spec to_string(LocalDoc.t(), t()) :: String.t()
  def to_string(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.xml_to_string(doc, text)

  @spec set_attribute(LocalDoc.t(), t(), String.t(), Yex.input_type()) :: LocalDoc.t()
  def set_attribute(%LocalDoc{} = doc, %__MODULE__{} = text, key, value) when is_binary(key),
    do: Ops.xml_set_attribute(doc, text, key, value)

  @spec delete_attribute(LocalDoc.t(), t(), String.t()) :: LocalDoc.t()
  def delete_attribute(%LocalDoc{} = doc, %__MODULE__{} = text, key) when is_binary(key),
    do: Ops.xml_delete_attribute(doc, text, key)

  @doc "The value of an attribute, nil when there is none."
  @spec attribute(LocalDoc.t(), t(), String.t()) :: LocalDoc.value()
  def attribute(%LocalDoc{} = doc, %__MODULE__{} = text, key) when is_binary(key),
    do: Ops.xml_attribute(doc, text, key)

  @spec attributes(LocalDoc.t(), t()) :: %{String.t() => LocalDoc.value()}
  def attributes(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.xml_attributes(doc, text)

  @doc "The element or fragment this node is in, nil when there is none."
  @spec parent(LocalDoc.t(), t()) :: LocalDoc.XmlElement.t() | LocalDoc.XmlFragment.t() | nil
  def parent(%LocalDoc{} = doc, %__MODULE__{} = text), do: Ops.xml_parent(doc, text)

  @spec next_sibling(LocalDoc.t(), t()) :: LocalDoc.xml_node() | nil
  def next_sibling(%LocalDoc{} = doc, %__MODULE__{} = text),
    do: Ops.xml_sibling(doc, text, :next)

  @spec previous_sibling(LocalDoc.t(), t()) :: LocalDoc.xml_node() | nil
  def previous_sibling(%LocalDoc{} = doc, %__MODULE__{} = text),
    do: Ops.xml_sibling(doc, text, :previous)
end
