defmodule Yex.Pure.Ops do
  @moduledoc false
  # Operations on the shared types of a `Yex.LocalDoc`. A `type` is a handle: a struct of
  # `Yex.LocalDoc.*` (what the public modules there pass on) or, inside a document process,
  # of `Yex.Doc` (`%Yex.Map{}` ...). Nested types come out as the same family of handles.

  import Yex.Pure.Item
  alias Yex.LocalDoc
  alias Yex.Pure.{Ref, Snapshot, Sticky, Store, Text, Txn, Types, Undo, Weak, Xml}

  # `fun` maps the store; it runs in the open transaction, or in one of its own
  def write(%LocalDoc{store: %{txn: nil} = s} = doc, fun),
    do: %{doc | store: s |> Txn.begin(nil, make_ref()) |> fun.() |> Txn.commit()}

  def write(%LocalDoc{store: s} = doc, fun), do: %{doc | store: fun.(s)}

  # `fun` returns {store, value}
  def write_value(%LocalDoc{store: %{txn: nil} = s} = doc, fun) do
    {s, value} = s |> Txn.begin(nil, make_ref()) |> fun.()
    {%{doc | store: Txn.commit(s)}, value}
  end

  def write_value(%LocalDoc{store: s} = doc, fun) do
    {s, value} = fun.(s)
    {%{doc | store: s}, value}
  end

  # ------------------------------------------------------------------ shared types

  # The store's id of `type`, which must be alive. A root is created when it does not
  # exist, or gets its kind when it only arrived through an update (it has none then).
  # A root of a LocalDoc keeps its kind: using it as another raises, as in Yjs. (Yex.Doc
  # lets `get_map/2` and the like change the kind of a root.)
  def open(s, type) do
    kind = kind_of(type)

    {s, bid} =
      case id_of(type) do
        {:root, name} -> open_root(s, name, kind)
        {:item, id} -> open_nested(s, id, kind)
      end

    if is_map_key(type, :id), do: check_kind!(s, bid, kind)
    {s, bid}
  end

  defp check_kind!(s, bid, kind) do
    case Store.branch(s, bid).kind do
      ^kind ->
        :ok

      other ->
        raise ArgumentError,
              "#{inspect(Ref.to_branch_id(bid))} is a #{type_name(other)}, not a #{type_name(kind)}"
    end
  end

  def id_of(%{reference: ref}), do: Ref.decode(ref)
  def id_of(%{id: branch_id}), do: Ref.from_branch_id!(branch_id)

  defp open_root(s, name, kind) do
    case Store.branch(s, {:root, name}) do
      %{kind: k} when k != :undefined -> {s, {:root, name}}
      _ -> Store.get_or_create_root(s, name, kind)
    end
  end

  defp open_nested(s, id, kind) do
    if Types.alive?(s, {:item, id}),
      do: {s, {:item, id}},
      else: raise(Yex.DeletedSharedTypeError, "#{type_name(kind)} has been deleted")
  end

  for {mods, kind} <- [
        {[Yex.Text, LocalDoc.Text], :text},
        {[Yex.Array, LocalDoc.Array], :array},
        {[Yex.Map, LocalDoc.Map], :map},
        {[Yex.XmlFragment, LocalDoc.XmlFragment], :xml_fragment},
        {[Yex.XmlElement, LocalDoc.XmlElement], :xml_element},
        {[Yex.XmlText, LocalDoc.XmlText], :xml_text},
        {[Yex.WeakLink, LocalDoc.WeakLink], :weak_link}
      ],
      mod <- mods do
    defp kind_of(%{__struct__: unquote(mod)}), do: unquote(kind)
  end

  defp kind_of(_), do: :undefined

  defp type_name(:text), do: "Text"
  defp type_name(:array), do: "Array"
  defp type_name(:map), do: "Map"
  defp type_name(:xml_fragment), do: "XmlFragment"
  defp type_name(:xml_element), do: "XmlElement"
  defp type_name(:xml_text), do: "XmlText"
  defp type_name(:weak_link), do: "WeakLink"
  defp type_name(_), do: "Shared type"

  # fun.(store, id) -> store
  def edit(doc, type, fun) do
    write(doc, fn s ->
      {s, bid} = open(s, type)
      fun.(s, bid)
    end)
  end

  # fun.(store, id) -> value
  def look(%LocalDoc{store: s}, type, fun) do
    {s, bid} = open(s, type)
    fun.(s, bid)
  end

  # The root `name` as a `kind`, whatever it was before.
  def root(%LocalDoc{store: s, handle: h} = doc, name, kind) do
    Types.name!(name)
    {s, bid} = Store.get_or_create_root(s, name, kind)
    {%{doc | store: s}, Types.out_type(s, h, bid)}
  end

  def alive?(%LocalDoc{store: s}, type), do: Types.alive?(s, id_of(type))

  def resolve(%LocalDoc{store: s, handle: h}, branch_id) do
    bid = Ref.from_branch_id!(branch_id)

    case {Store.branch(s, bid), bid} do
      {nil, {:item, {c, k}}} ->
        if Map.get(s.sv, c, 0) > k,
          do: {:error, :deleted},
          else: {:error, :not_found}

      {nil, _} ->
        {:error, :not_found}

      {%{kind: :undefined}, {:root, _}} ->
        {:error, :untyped}

      {%{kind: kind}, _} ->
        resolve_type(s, h, bid, kind)
    end
  end

  defp resolve_type(s, h, bid, kind) do
    cond do
      not Types.alive?(s, bid) -> {:error, :deleted}
      kind == :undefined or kind == :xml_hook -> {:error, :unsupported}
      true -> {:ok, Types.out_type(s, h, bid)}
    end
  end

  def to_json(doc, type), do: look(doc, type, &Types.to_json/2)

  # ------------------------------------------------------------------ text

  # The text functions also work on XML texts.

  def text_insert(doc, type, index, content) do
    Types.name!(content)

    edit(doc, type, fn s, bid ->
      Text.insert(s, bid, insert_index(index, Text.length(s, bid)), content)
    end)
  end

  def text_insert(doc, type, index, content, attributes) do
    Types.name!(content)

    edit(doc, type, fn s, bid ->
      index = insert_index(index, Text.length(s, bid))
      Text.insert(s, bid, index, content, Text.to_attrs(attributes))
    end)
  end

  def text_insert_embed(doc, type, index, embed, attributes \\ %{}) do
    edit(doc, type, fn s, bid ->
      index = insert_index(index, Text.length(s, bid))
      ops = if index > 0, do: [{:retain, index, %{}}], else: []
      insert = {:insert, Text.embed_input(embed), Text.to_attrs(attributes)}
      Text.apply_ops(s, bid, ops ++ [insert])
    end)
  end

  def text_delete(doc, type, index, length) do
    edit(doc, type, fn s, bid ->
      case range(index, length, Text.length(s, bid)) do
        nil -> s
        {index, length} -> Text.delete(s, bid, index, length)
      end
    end)
  end

  def text_format(doc, type, index, length, attributes) do
    Types.index!(index)
    Types.length!(length)
    attributes = Text.to_attrs(attributes)

    edit(doc, type, fn s, bid ->
      len = Text.length(s, bid)
      index = if index < 0, do: len + index, else: index

      # (the length may go past the end)
      if index in 0..len//1 and length > 0,
        do: Text.format(s, bid, index, length, attributes),
        else: s
    end)
  end

  def text_apply_delta(doc, type, delta),
    do: edit(doc, type, &Text.apply_delta(&1, &2, delta))

  def text_to_delta(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Text.to_delta(&1, h, &2))

  def text_to_delta(%LocalDoc{handle: h} = doc, type, snapshot, previous) do
    hi = snapshot && Snapshot.from_ref(snapshot)
    lo = previous && Snapshot.from_ref(previous)

    look(doc, type, fn s, bid ->
      unless s.skip_gc do
        raise ArgumentError,
              "garbage collection must be disabled (skip_gc: true) to read a document through a snapshot"
      end

      Text.diff_range(s, h, bid, hi || Snapshot.take(s), lo)
    end)
  end

  def text_to_string(doc, type), do: look(doc, type, &Text.to_string/2)

  # -> {string, doc}: the doc keeps the string until its next change
  def text_to_string_cached(%LocalDoc{store: s} = doc, type) do
    {opened, bid} = open(s, type)
    {string, opened} = Text.to_string_cached(opened, bid)
    {string, %{doc | store: Store.keep_caches(s, opened)}}
  end

  def text_length(doc, type), do: look(doc, type, &Text.length/2)

  def text_index(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &LocalDoc.Text.Index.new(&1, h, &2))

  def text_index_sticky(%LocalDoc.Text.Index{handle: h} = index, i, assoc) do
    i = if i < 0, do: LocalDoc.Text.Index.length(index) + i, else: i

    case i >= 0 && LocalDoc.Text.Index.sticky(index, i, assoc) do
      none when none == nil or none == false -> raise ArgumentError, "argument error"
      sticky -> %Yex.StickyIndex{doc: h, reference: Sticky.encode_v1(sticky), assoc: assoc}
    end
  end

  def text_quote(doc, type, index, length),
    do: look(doc, type, &quote_range(&1, &2, index, length, Text.length(&1, &2)))

  # ------------------------------------------------------------------ array

  def array_insert(doc, type, index, value),
    do: list_insert(doc, type, index, [Types.to_input(value)])

  def array_insert_and_get(doc, type, index, value),
    do: list_insert_and_get(doc, type, index, Types.to_input(value))

  def array_insert_list(doc, type, index, values) when is_list(values),
    do: list_insert(doc, type, index, Enum.map(values, &{:any, Types.to_plain!(&1)}))

  def array_insert_list(_doc, _type, _index, _values),
    do: raise(ArgumentError, "argument error")

  def array_delete(doc, type, index, length), do: list_delete(doc, type, index, length)

  def array_to_list(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Types.list_values(&1, h, &2))

  @doc "`fetch.(doc, type, index)` and the document with a search marker where that was."
  def fetch_marked(%LocalDoc{store: s} = doc, type, index, fetch) do
    {s, bid} = open(s, type)
    at = if index < 0, do: Types.list_length(s, bid) + index, else: index
    doc = %{doc | store: Types.mark_found(s, bid, at, Types.list_get(s, bid, at))}
    {fetch.(doc, type, index), doc}
  end

  def array_index(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &LocalDoc.Array.Index.new(&1, h, Types.list_items(&1, &2)))

  def array_fetch(%LocalDoc{handle: h} = doc, type, index) when is_integer(index) do
    look(doc, type, fn s, bid ->
      case list_get(s, bid, index) do
        nil -> :error
        {it, offset} -> {:ok, Types.out_value(s, h, it, offset)}
      end
    end)
  end

  def array_length(doc, type), do: look(doc, type, &Types.list_length/2)

  def array_quote(doc, type, index, length),
    do: look(doc, type, &quote_range(&1, &2, index, length, Types.list_length(&1, &2)))

  # ------------------------------------------------------------------ map

  def map_set(doc, type, key, value) do
    Types.name!(key)
    input = Types.to_input(value)
    edit(doc, type, &Types.map_set(&1, &2, key, input))
  end

  def map_delete(doc, type, key) do
    Types.name!(key)
    edit(doc, type, &Types.map_delete(&1, &2, key))
  end

  def map_clear(doc, type), do: edit(doc, type, &Types.map_clear/2)

  def map_to_map(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Types.map_values(&1, h, &2))

  def map_keys(doc, type),
    do: look(doc, type, fn s, bid -> for {k, _} <- Types.map_entries(s, bid), do: k end)

  def map_size(doc, type), do: look(doc, type, &Types.map_size(&1, &2))

  def map_fetch(%LocalDoc{handle: h} = doc, type, key) do
    Types.name!(key)

    look(doc, type, fn s, bid ->
      case Types.map_get_item(s, bid, key) do
        nil -> :error
        it -> {:ok, Types.item_value(s, h, it)}
      end
    end)
  end

  def map_has_key?(doc, type, key) do
    Types.name!(key)
    look(doc, type, &(Types.map_get_item(&1, &2, key) != nil))
  end

  def map_link(doc, type, key) do
    Types.name!(key)
    look(doc, type, &Weak.link(&1, &2, key))
  end

  # ------------------------------------------------------------------ xml

  def xml_insert(doc, type, index, node),
    do: list_insert(doc, type, index, [Xml.xml_input(node)])

  def xml_insert_and_get(doc, type, index, node),
    do: list_insert_and_get(doc, type, index, Xml.xml_input(node))

  def xml_delete(doc, type, index, length),
    do: list_delete(doc, type, index, length)

  def xml_length(doc, type), do: look(doc, type, &Types.list_length/2)

  def xml_to_string(doc, type), do: look(doc, type, &Xml.to_string/2)

  def xml_fetch(%LocalDoc{handle: h} = doc, type, index) do
    look(doc, type, fn s, bid ->
      case list_get(s, bid, index) do
        nil -> :error
        {it, _} -> nested(s, h, it)
      end
    end)
  end

  def xml_children(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Xml.children(&1, h, &2))

  def xml_child_index(doc, type, node),
    do: look(doc, type, &index_of(Types.list_items(&1, &2), id_of(node), 0))

  defp index_of([], _bid, _index), do: nil
  defp index_of([itm(id: id) | _], {:item, id}, index), do: index
  defp index_of([it | items], bid, index), do: index_of(items, bid, index + itm(it, :len))

  def xml_descendants(%LocalDoc{handle: h} = doc, type) do
    look(doc, type, fn s, bid ->
      s |> Xml.tree_walk(bid) |> Enum.map(&Types.out_value(s, h, &1))
    end)
  end

  def xml_query(%LocalDoc{handle: h} = doc, type, tag, limit \\ :all) do
    look(doc, type, fn s, bid ->
      found = Xml.elements_by_tag(s, bid, tag)
      found = if limit == :all, do: found, else: Enum.take(found, limit)
      Enum.map(found, &Types.out_value(s, h, &1))
    end)
  end

  def xml_parent(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Xml.parent(&1, h, &2))

  def xml_sibling(%LocalDoc{handle: h} = doc, type, direction) do
    side = if direction == :next, do: :right, else: :left
    look(doc, type, &Xml.sibling(&1, h, &2, side))
  end

  def xml_tag(doc, type), do: look(doc, type, &Store.branch(&1, &2).tag)

  def xml_set_attribute(doc, type, key, value) do
    Types.name!(key)
    input = Types.to_input(value)
    edit(doc, type, &Types.map_set(&1, &2, key, input))
  end

  def xml_delete_attribute(doc, type, key), do: map_delete(doc, type, key)

  def xml_attribute(%LocalDoc{handle: h} = doc, type, key) do
    Types.name!(key)

    look(doc, type, fn s, bid ->
      it = Types.map_get_item(s, bid, key)
      it && Types.item_value(s, h, it)
    end)
  end

  def xml_attributes(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Types.map_values(&1, h, &2))

  # ------------------------------------------------------------------ weak links

  def weak_to_string(doc, type), do: look(doc, type, &Weak.to_string/2)

  def weak_unquote(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Weak.unquote(&1, h, &2))

  def weak_deref(%LocalDoc{handle: h} = doc, type),
    do: look(doc, type, &Weak.deref(&1, h, &2))

  def weak_as_prelim(doc, type), do: look(doc, type, &Weak.as_prelim/2)

  # ------------------------------------------------------------------ sticky index

  def sticky_index(%LocalDoc{handle: h} = doc, type, index, assoc) do
    look(doc, type, fn s, bid ->
      index = if index < 0, do: Text.length(s, bid) + index, else: index

      case index >= 0 && Sticky.at(s, bid, index, assoc) do
        none when none == nil or none == false -> raise ArgumentError, "argument error"
        sticky -> %Yex.StickyIndex{doc: h, reference: Sticky.encode_v1(sticky), assoc: assoc}
      end
    end)
  end

  def sticky_index_offset(%LocalDoc{store: s}, sticky),
    do: Sticky.get_offset(s, Sticky.from_struct!(sticky))

  # ------------------------------------------------------------------ lists

  defp list_insert(doc, type, index, inputs) do
    edit(doc, type, fn s, bid ->
      Types.list_insert(s, bid, insert_index(index, Types.list_length(s, bid)), inputs)
    end)
  end

  defp list_insert_and_get(%LocalDoc{handle: h} = doc, type, index, input) do
    write_value(doc, fn s ->
      {s, bid} = open(s, type)
      index = insert_index(index, Types.list_length(s, bid))
      s = Types.list_insert(s, bid, index, [input])
      {it, offset} = Types.list_get(s, bid, index)
      {s, Types.out_value(s, h, it, offset)}
    end)
  end

  defp list_delete(doc, type, index, length) do
    edit(doc, type, fn s, bid ->
      case range(index, length, Types.list_length(s, bid)) do
        nil -> s
        {index, length} -> Types.list_delete(s, bid, index, length)
      end
    end)
  end

  defp list_get(s, bid, index) do
    index = if Types.index!(index) < 0, do: Types.list_length(s, bid) + index, else: index
    Types.list_get(s, bid, index)
  end

  defp nested(s, h, it),
    do: if(Types.nested?(it), do: {:ok, Types.out_value(s, h, it)}, else: :error)

  defp quote_range(s, bid, index, length, total) do
    with {index, length} <- range(index, length, total),
         {:ok, prelim} <- Weak.quote(s, bid, index, length) do
      prelim
    else
      _ -> {:error, :out_of_bounds}
    end
  end

  # insertion point: -1 is the end
  defp insert_index(index, len) do
    if Types.index!(index) < 0, do: max(0, len + index + 1), else: min(index, len)
  end

  # existing part of a range: -1 is the last unit; nil when empty
  defp range(index, length, len) do
    index = if Types.index!(index) < 0, do: len + index, else: index
    length = min(Types.length!(length), len - index)
    if index < 0 or length <= 0, do: nil, else: {index, length}
  end

  # ------------------------------------------------------------------ observing

  def subscribe(doc, type, sub) do
    {_, bid} = open(doc.store, type)
    LocalDoc.subscribe(doc, Map.put(sub, :target, bid))
  end

  def undo_manager(%LocalDoc{store: s, handle: h} = doc, scope, opts) do
    LocalDoc.check_no_transaction!(doc)
    check_undo_options!(opts)
    um = %Yex.UndoManager{reference: make_ref(), doc: h}
    {s, bid} = open(s, scope)
    {%{doc | store: Undo.new(s, um, bid, opts.capture_timeout, opts.tracked_origins || [])}, um}
  end

  def check_undo_options!(%{capture_timeout: timeout, tracked_origins: origins}) do
    unless is_integer(timeout) and timeout >= 0,
      do: raise(ArgumentError, "invalid value for :capture_timeout: #{inspect(timeout)}")

    unless origins == nil or is_list(origins),
      do: raise(ArgumentError, "invalid value for :tracked_origins: #{inspect(origins)}")
  end

  def undo_expand_scope(%LocalDoc{store: s} = doc, um, scope) do
    LocalDoc.check_no_transaction!(doc)
    {s, bid} = open(s, scope)
    %{doc | store: Undo.expand_scope(s, Undo.key(um), bid)}
  end
end
