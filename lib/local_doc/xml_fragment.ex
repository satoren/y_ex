defmodule Yex.LocalDoc.XmlFragment do
  @moduledoc """
  An XML fragment of a `Yex.LocalDoc`. `Yex.LocalDoc.xml_fragment/1` names a root one.

      iex> alias Yex.LocalDoc
      iex> xml = LocalDoc.xml_fragment("xml")
      iex> p = Yex.XmlElementPrelim.new("p", [Yex.XmlTextPrelim.from("hi")])
      iex> {doc, %LocalDoc.XmlElement{} = p} = LocalDoc.XmlFragment.insert_and_get(LocalDoc.new(), xml, 0, p)
      iex> doc = LocalDoc.XmlElement.set_attribute(doc, p, "id", "1")
      iex> LocalDoc.XmlFragment.to_string(doc, xml)
      ~s(<p id="1">hi</p>)
  """

  alias Yex.LocalDoc
  alias Yex.Pure.Ops

  @enforce_keys [:id]
  defstruct [:id]

  @typedoc "Names the type; holds no data."
  @type t :: %__MODULE__{id: Yex.SharedType.branch_id()}

  @doc "Inserts a node at `index`; a negative index counts from the end (-1 appends)."
  @spec insert(LocalDoc.t(), t(), integer(), LocalDoc.xml_prelim()) :: LocalDoc.t()
  def insert(%LocalDoc{} = doc, %__MODULE__{} = fragment, index, node) when is_integer(index),
    do: Ops.xml_insert(doc, fragment, index, node)

  @doc "Like `insert/4`, also returning the new node."
  @spec insert_and_get(LocalDoc.t(), t(), integer(), LocalDoc.xml_prelim()) ::
          {LocalDoc.t(), LocalDoc.xml_node()}
  def insert_and_get(%LocalDoc{} = doc, %__MODULE__{} = fragment, index, node)
      when is_integer(index),
      do: Ops.xml_insert_and_get(doc, fragment, index, node)

  @spec delete(LocalDoc.t(), t(), integer(), non_neg_integer()) :: LocalDoc.t()
  def delete(%LocalDoc{} = doc, %__MODULE__{} = fragment, index, length)
      when is_integer(index) and is_integer(length),
      do: Ops.xml_delete(doc, fragment, index, length)

  @doc "The child node at `index`, `:error` when out of bounds."
  @spec fetch(LocalDoc.t(), t(), integer()) :: {:ok, LocalDoc.xml_node()} | :error
  def fetch(%LocalDoc{} = doc, %__MODULE__{} = fragment, index) when is_integer(index),
    do: Ops.xml_fetch(doc, fragment, index)

  @spec children(LocalDoc.t(), t()) :: [LocalDoc.xml_node()]
  def children(%LocalDoc{} = doc, %__MODULE__{} = fragment), do: Ops.xml_children(doc, fragment)

  @doc "The position of the child `node`, nil when it is not a child."
  @spec child_index(LocalDoc.t(), t(), LocalDoc.xml_node()) :: non_neg_integer() | nil
  def child_index(%LocalDoc{} = doc, %__MODULE__{} = fragment, %mod{} = node)
      when mod in [LocalDoc.XmlElement, LocalDoc.XmlText, LocalDoc.XmlFragment],
      do: Ops.xml_child_index(doc, fragment, node)

  @doc "Every node below this one, in document order."
  @spec descendants(LocalDoc.t(), t()) :: [LocalDoc.xml_node()]
  def descendants(%LocalDoc{} = doc, %__MODULE__{} = fragment),
    do: Ops.xml_descendants(doc, fragment)

  @doc "The elements below this one with the given tag, ignoring case. `limit` caps how many."
  @spec elements(LocalDoc.t(), t(), String.t(), pos_integer() | :all) :: [LocalDoc.XmlElement.t()]
  def elements(%LocalDoc{} = doc, %__MODULE__{} = fragment, tag, limit \\ :all)
      when is_binary(tag),
      do: Ops.xml_query(doc, fragment, tag, limit)

  @doc "The number of children."
  @spec length(LocalDoc.t(), t()) :: non_neg_integer()
  def length(%LocalDoc{} = doc, %__MODULE__{} = fragment), do: Ops.xml_length(doc, fragment)

  @spec to_string(LocalDoc.t(), t()) :: String.t()
  def to_string(%LocalDoc{} = doc, %__MODULE__{} = fragment), do: Ops.xml_to_string(doc, fragment)
end
