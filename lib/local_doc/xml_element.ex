defmodule Yex.LocalDoc.XmlElement do
  @moduledoc """
  An XML element of a `Yex.LocalDoc`: children, a tag and attributes.
  """

  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @spec tag(LocalDoc.t(), t()) :: String.t()
  def tag(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_tag(doc, element)

  @doc "Inserts a node at `index`; a negative index counts from the end (-1 appends)."
  @spec insert(LocalDoc.t(), t(), integer(), LocalDoc.xml_prelim()) :: LocalDoc.t()
  def insert(%LocalDoc{} = doc, %__MODULE__{} = element, index, node) when is_integer(index),
    do: Ops.xml_insert(doc, element, index, node)

  @doc "Like `insert/4`, also returning the new node."
  @spec insert_and_get(LocalDoc.t(), t(), integer(), LocalDoc.xml_prelim()) ::
          {LocalDoc.t(), LocalDoc.xml_node()}
  def insert_and_get(%LocalDoc{} = doc, %__MODULE__{} = element, index, node)
      when is_integer(index),
      do: Ops.xml_insert_and_get(doc, element, index, node)

  @spec delete(LocalDoc.t(), t(), integer(), non_neg_integer()) :: LocalDoc.t()
  def delete(%LocalDoc{} = doc, %__MODULE__{} = element, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.xml_delete(doc, element, index, length)

  @doc "The child node at `index`, `:error` when out of bounds."
  @spec fetch(LocalDoc.t(), t(), integer()) :: {:ok, LocalDoc.xml_node()} | :error
  def fetch(%LocalDoc{} = doc, %__MODULE__{} = element, index) when is_integer(index),
    do: Ops.xml_fetch(doc, element, index)

  @spec children(LocalDoc.t(), t()) :: [LocalDoc.xml_node()]
  def children(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_children(doc, element)

  @doc "The position of the child `node`, nil when it is not a child."
  @spec child_index(LocalDoc.t(), t(), LocalDoc.xml_node()) :: non_neg_integer() | nil
  def child_index(%LocalDoc{} = doc, %__MODULE__{} = element, %mod{} = node)
      when mod in [LocalDoc.XmlElement, LocalDoc.XmlText, LocalDoc.XmlFragment],
      do: Ops.xml_child_index(doc, element, node)

  @doc "Every node below this one, in document order."
  @spec descendants(LocalDoc.t(), t()) :: [LocalDoc.xml_node()]
  def descendants(%LocalDoc{} = doc, %__MODULE__{} = element),
    do: Ops.xml_descendants(doc, element)

  @doc "The elements below this one with the given tag, ignoring case. `limit` caps how many."
  @spec elements(LocalDoc.t(), t(), String.t(), pos_integer() | :all) :: [LocalDoc.XmlElement.t()]
  def elements(%LocalDoc{} = doc, %__MODULE__{} = element, tag, limit \\ :all)
      when is_binary(tag),
      do: Ops.xml_query(doc, element, tag, limit)

  @doc "The number of children."
  @spec length(LocalDoc.t(), t()) :: non_neg_integer()
  def length(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_length(doc, element)

  @spec to_string(LocalDoc.t(), t()) :: String.t()
  def to_string(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_to_string(doc, element)

  @spec set_attribute(LocalDoc.t(), t(), String.t(), Yex.input_type()) :: LocalDoc.t()
  def set_attribute(%LocalDoc{} = doc, %__MODULE__{} = element, key, value) when is_binary(key),
    do: Ops.xml_set_attribute(doc, element, key, value)

  @spec delete_attribute(LocalDoc.t(), t(), String.t()) :: LocalDoc.t()
  def delete_attribute(%LocalDoc{} = doc, %__MODULE__{} = element, key) when is_binary(key),
    do: Ops.xml_delete_attribute(doc, element, key)

  @doc "The value of an attribute, nil when there is none."
  @spec attribute(LocalDoc.t(), t(), String.t()) :: LocalDoc.value()
  def attribute(%LocalDoc{} = doc, %__MODULE__{} = element, key) when is_binary(key),
    do: Ops.xml_attribute(doc, element, key)

  @spec attributes(LocalDoc.t(), t()) :: %{String.t() => LocalDoc.value()}
  def attributes(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_attributes(doc, element)

  @doc "The element or fragment this node is in, nil when there is none."
  @spec parent(LocalDoc.t(), t()) :: LocalDoc.XmlElement.t() | LocalDoc.XmlFragment.t() | nil
  def parent(%LocalDoc{} = doc, %__MODULE__{} = element), do: Ops.xml_parent(doc, element)

  @spec next_sibling(LocalDoc.t(), t()) :: LocalDoc.xml_node() | nil
  def next_sibling(%LocalDoc{} = doc, %__MODULE__{} = element),
    do: Ops.xml_sibling(doc, element, :next)

  @spec previous_sibling(LocalDoc.t(), t()) :: LocalDoc.xml_node() | nil
  def previous_sibling(%LocalDoc{} = doc, %__MODULE__{} = element),
    do: Ops.xml_sibling(doc, element, :previous)
end
