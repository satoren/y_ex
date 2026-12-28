defmodule Yex.XmlText do
  @moduledoc """
  A shared type that represents an XML text node.
  Extends Y.Text to provide functionality for manipulating text content within XML nodes,
  including text formatting and navigation.

  > #### Goes away in the next major version {: .info}
  >
  > This module belongs to the implementation on yrs, which the next major version of y_ex
  > removes in favour of `Yex.LocalDoc`. See
  > [Moving from Yex.Doc to Yex.LocalDoc](moving_to_local_doc.md).
  """

  defstruct [
    :doc,
    :reference
  ]

  alias Yex.Doc
  require Yex.Doc
  import Yex.Doc, only: [cur_txn: 1]

  @type t :: %__MODULE__{
          doc: Yex.Doc.t(),
          reference: reference()
        }

  @type delta :: Yex.Text.delta()

  @doc """
  Inserts text content at the specified index.
  Returns :ok on success, :error on failure.
  """
  @spec insert(t, integer(), Yex.input_type()) :: :ok | :error
  def insert(%__MODULE__{doc: doc} = xml_text, index, content) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_insert(xml_text, cur_txn(xml_text), index, content)
    )
  end

  @doc """
  Inserts text content with attributes at the specified index.
  Returns :ok on success, :error on failure.
  """
  @spec insert(t, integer(), Yex.input_type(), map()) :: :ok | :error
  def insert(%__MODULE__{doc: doc} = xml_text, index, content, attr) do
    Doc.run_in_worker_process(doc,
      do:
        Yex.Nif.xml_text_insert_with_attributes(xml_text, cur_txn(xml_text), index, content, attr)
    )
  end

  @doc """
  Inserts an embed value at the specified index.
  Returns :ok on success, :error on failure.
  """
  @spec insert_embed(t, integer(), Yex.input_type()) :: :ok | :error
  def insert_embed(%__MODULE__{doc: doc} = xml_text, index, embed) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_insert_embed(xml_text, cur_txn(xml_text), index, embed)
    )
  end

  @doc """
  Inserts an embed value with attributes at the specified index.
  Returns :ok on success, :error on failure.
  """
  @spec insert_embed(t, integer(), Yex.input_type(), map()) :: :ok | :error
  def insert_embed(%__MODULE__{doc: doc} = xml_text, index, embed, attr) do
    Doc.run_in_worker_process(doc,
      do:
        Yex.Nif.xml_text_insert_embed_with_attributes(
          xml_text,
          cur_txn(xml_text),
          index,
          embed,
          attr
        )
    )
  end

  @doc """
  Deletes text content starting at the specified index.
  Supports negative indices for deletion from the end.
  Returns :ok on success, :error on failure.
  """
  @spec delete(t, integer(), integer()) :: :ok | :error
  def delete(%__MODULE__{doc: doc} = xml_text, index, length) do
    Doc.run_in_worker_process doc do
      Yex.Nif.xml_text_delete(xml_text, cur_txn(xml_text), index, length)
    end
  end

  @doc """
  Applies formatting attributes to a range of text.
  Returns :ok on success, :error on failure.
  """
  @spec format(t, integer(), integer(), map()) :: :ok | :error
  def format(%__MODULE__{doc: doc} = xml_text, index, length, attr) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_format(xml_text, cur_txn(xml_text), index, length, attr)
    )
  end

  @doc """
  Applies a delta of changes to the text content.
  Returns :ok on success, :error on failure.
  """
  @spec apply_delta(t, delta) :: :ok | :error
  def apply_delta(%__MODULE__{doc: doc} = xml_text, delta) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_apply_delta(xml_text, cur_txn(xml_text), delta)
    )
  end

  @doc """
  Returns the text content as a delta format, including any formatting attributes.
  """
  @spec to_delta(t) :: delta()
  def to_delta(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_to_delta(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns the text content as a string, including any formatting tags.
  """
  @spec to_string(t) :: binary()
  def to_string(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_to_string(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns the length of the text content.
  """
  @spec length(t) :: integer()
  def length(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_length(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns the next sibling node of this text node.
  Returns nil if this is the last child of its parent.
  """
  @spec next_sibling(t) :: Yex.XmlElement.t() | Yex.XmlText.t() | nil
  def next_sibling(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_next_sibling(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns the previous sibling node of this text node.
  Returns nil if this is the first child of its parent.
  """
  @spec prev_sibling(t) :: Yex.XmlElement.t() | Yex.XmlText.t() | nil
  def prev_sibling(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_prev_sibling(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns the parent node of this text node.
  Returns nil if this is a top-level XML node.
  """
  @spec parent(t) :: Yex.XmlElement.t() | Yex.XmlFragment.t() | nil
  def parent(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_parent(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Sets the node attribute `key` to `value`, replacing any previous value.

  Node attributes belong to the text node itself (yjs `setAttribute`), separate from
  the inline formatting attributes used by `insert/4`, `format/4` and `to_delta/1`.
  """
  @spec insert_attribute(t, binary(), Yex.input_type()) :: :ok
  def insert_attribute(%__MODULE__{doc: doc} = xml_text, key, value) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_insert_attribute(xml_text, cur_txn(xml_text), key, value)
    )
  end

  @doc """
  Removes the node attribute `key`. Removing a missing key is a no-op.
  """
  @spec remove_attribute(t, binary()) :: :ok
  def remove_attribute(%__MODULE__{doc: doc} = xml_text, key) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_remove_attribute(xml_text, cur_txn(xml_text), key)
    )
  end

  @doc """
  Returns the value of the node attribute `key`, or nil when it is not set.

  ## Examples
      iex> doc = Yex.Doc.new()
      iex> xml = Yex.Doc.get_xml_fragment(doc, "xml")
      iex> text = Yex.XmlFragment.push_and_get(xml, Yex.XmlTextPrelim.from("hi"))
      iex> Yex.XmlText.insert_attribute(text, "lang", "en")
      iex> Yex.XmlText.get_attribute(text, "lang")
      "en"
  """
  @spec get_attribute(t, binary()) :: term()
  def get_attribute(%__MODULE__{doc: doc} = xml_text, key) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_get_attribute(xml_text, cur_txn(xml_text), key)
    )
  end

  @doc """
  Returns all node attributes of this text node as a map.
  """
  @spec get_attributes(t) :: %{binary() => term()}
  def get_attributes(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_get_attributes(xml_text, cur_txn(xml_text))
    )
  end

  @doc """
  Returns true when the text node has the node attribute `key`, even if its value is nil.
  """
  @spec has_attribute?(t, binary()) :: boolean()
  def has_attribute?(%__MODULE__{} = xml_text, key) do
    Map.has_key?(get_attributes(xml_text), key)
  end

  @doc """
  Returns the text as a delta as of `snapshot`, like yjs `YXmlText.toDelta(snapshot, prevSnapshot)`.

  With only `snapshot`, returns the content visible at that snapshot. With
  `prev_snapshot` too, returns everything visible at either snapshot; string chunks
  visible only at `prev_snapshot` get a `"ychange"` attribute of type `"removed"`,
  and chunks visible only at `snapshot` one of type `"added"`:

      %{"ychange" => %{"type" => "added", "id" => %{"client" => 1, "clock" => 4}}}

  `"id"` is a y_ex addition (yjs puts only `"type"` there by default): the id of the
  chunk's first item, so callers can attribute the change to the client that made it.
  Embeds and nested types never carry a `"ychange"`.

  A `nil` `snapshot` means the current state. Unlike yjs, which then lists text deleted
  since `prev_snapshot` without a marker, that text is marked `"removed"`. When both
  are `nil` this is `to_delta/1`.

  Limit: when the document holds a client's later updates but not its first ones (yrs
  integrates them behind a gap and reports that client at clock 0), a snapshot taken on
  it, including the current state used for a `nil` `snapshot`, does not see that
  client's items, so they can show up marked `"removed"`.

  Raises `ArgumentError` when a snapshot is given and the document has garbage
  collection enabled. Inside an open `Yex.Doc.transaction/3` the call joins it; the items
  it splits at snapshot boundaries are merged back when that transaction commits.
  """
  @spec to_delta(t, Yex.Snapshot.t() | nil, Yex.Snapshot.t() | nil) :: Yex.Text.delta()
  def to_delta(text, snapshot, prev_snapshot \\ nil)
  def to_delta(%__MODULE__{} = text, nil, nil), do: to_delta(text)

  def to_delta(%__MODULE__{} = text, snapshot, prev_snapshot),
    do:
      Yex.Snapshot.to_delta(
        text,
        &Yex.Nif.xml_text_to_delta_with_snapshots/4,
        snapshot,
        prev_snapshot
      )

  @doc """
  Converts the XML text node to a preliminary representation.
  This is useful when you need to serialize or transfer the text node's content,
  formatting and node attributes.

  Node attributes whose values are shared types are copied as prelims too, like the
  values of `Yex.Map.as_prelim/1`.
  """
  @spec as_prelim(t) :: Yex.XmlTextPrelim.t()
  def as_prelim(%__MODULE__{doc: doc} = xml_text) do
    Doc.run_in_worker_process doc do
      attributes =
        Map.new(get_attributes(xml_text), fn {k, v} -> {k, Yex.Output.as_prelim(v)} end)

      delta = xml_text |> to_delta() |> Yex.Text.embeds_as_prelim()
      %{Yex.XmlTextPrelim.from(delta) | attributes: attributes}
    end
  end

  @doc """
  ### ⚠️ Experimental
  Returns [WeakPrelim] to a given range of elements, if it's in a boundaries of a current quotable collection.
  """
  @spec quote(t(), integer(), integer()) :: Yex.WeakPrelim.t() | {:error, term()}
  def quote(%__MODULE__{doc: doc} = text, index, length)
      when is_integer(index) and is_integer(length) and length > 0 do
    Doc.run_in_worker_process(doc,
      do: Yex.Nif.xml_text_quote(text, cur_txn(text), index, length)
    )
  end

  def quote(_text, _index, _length) do
    {:error, :out_of_bounds}
  end

  defimpl Yex.Output do
    @doc """
    Implementation of the Yex.Output protocol for XmlText.
    Converts the XML text node to its preliminary representation.
    """
    def as_prelim(xml_text) do
      Yex.XmlText.as_prelim(xml_text)
    end
  end

  defimpl Yex.Xml do
    @doc """
    Implementation of the Yex.Xml protocol for XmlText.
    Delegates XML node operations to the XmlText module functions.
    """
    defdelegate next_sibling(xml), to: Yex.XmlText
    defdelegate prev_sibling(xml), to: Yex.XmlText
    defdelegate parent(xml), to: Yex.XmlText
    defdelegate to_string(xml), to: Yex.XmlText
    defdelegate get_attribute(xml, key), to: Yex.XmlText
    defdelegate get_attributes(xml), to: Yex.XmlText
  end

  defimpl String.Chars do
    @doc """
    Converts an XML text node to its string representation including formatting tags.
    """
    @spec to_string(Yex.XmlText.t()) :: String.t()
    def to_string(xml_text), do: Yex.XmlText.to_string(xml_text)
  end
end

defmodule Yex.XmlTextPrelim do
  @moduledoc """
  A preliminary xml text. It can be used to early initialize the contents of a XmlText.

  ## Examples
      iex> doc = Yex.Doc.new()
      iex> xml = Yex.Doc.get_xml_fragment(doc, "xml")
      iex> Yex.XmlFragment.insert(xml, 0,  Yex.XmlTextPrelim.from("Hello World"))
      iex> {:ok, %Yex.XmlText{} = text} = Yex.XmlFragment.fetch(xml, 0)
      iex> Yex.XmlText.to_delta(text)
      [%{insert: "Hello World"}]

  """
  defstruct [
    :delta,
    :attributes
  ]

  @type t :: %__MODULE__{
          delta: Yex.Text.delta(),
          attributes: %{binary() => Yex.input_type()}
        }

  @doc """
  Transforms a Text to a TextPrelim
  ## Examples with a binary
      iex> doc = Yex.Doc.new()
      iex> map = Yex.Doc.get_map(doc, "map")
      iex> Yex.Map.set(map, "key", Yex.XmlTextPrelim.from("Hello World"))
      iex> {:ok, %Yex.XmlText{} = text} = Yex.Map.fetch(map, "key")
      iex> Yex.XmlText.to_delta(text)
      [%{insert: "Hello World"}]


  ## Examples with delta
      iex> doc = Yex.Doc.new()
      iex> map = Yex.Doc.get_map(doc, "map")
      iex> Yex.Map.set(map, "key", Yex.XmlTextPrelim.from([%{insert: "Hello"},%{insert: " World", attributes: %{ "bold" => true }},]))
      iex> {:ok,%Yex.XmlText{} = text} = Yex.Map.fetch(map, "key")
      iex> Yex.XmlText.to_delta(text)
      [%{insert: "Hello"}, %{attributes: %{"bold" => true}, insert: " World"}]
  """
  @spec from(binary()) :: t
  def from(text) when is_binary(text) do
    %__MODULE__{delta: [%{insert: text}], attributes: %{}}
  end

  @spec from(Yex.Text.delta()) :: t
  def from(delta) do
    %__MODULE__{delta: delta, attributes: %{}}
  end
end
