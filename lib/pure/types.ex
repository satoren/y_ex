defmodule Yex.Pure.Types do
  @moduledoc false
  # Operations on shared types (list / map semantics) over the pure store.
  import Yex.Pure.Item
  @compile {:inline, input_content: 2}
  alias Yex.LocalDoc
  alias Yex.Pure.{Store, Content}

  # ------------------------------------------------------------------ inputs

  @doc "Converts an Elixir input value into an internal input."
  def to_input(%Yex.MapPrelim{map: m}), do: {:prelim, :map, m}
  def to_input(%Yex.ArrayPrelim{list: l}), do: {:prelim, :array, l}
  def to_input(%Yex.TextPrelim{delta: d}), do: {:prelim, :text, d}
  def to_input(%Yex.XmlTextPrelim{} = p), do: {:prelim, :xml_text, p}
  def to_input(%Yex.XmlElementPrelim{tag: tag} = p), do: {:prelim, {:xml_element, tag}, p}
  def to_input(%Yex.XmlFragmentPrelim{} = p), do: {:prelim, :xml_fragment, p}
  def to_input(%Yex.WeakPrelim{} = p), do: {:prelim, :weak, p}
  def to_input(%Yex.Doc{} = d), do: {:subdoc, d}
  def to_input(v), do: {:any, to_any!(v)}

  # a document inside a prelim cannot be decoded by the NIF's derived decoders
  defp nested_input(%Yex.Doc{}), do: :erlang.error(:invalid_variant)
  defp nested_input(v), do: to_input(v)

  def to_any!(v) do
    case to_any(v) do
      {:ok, a} ->
        a

      :error ->
        if has_struct?(v),
          do: :erlang.error({:invalid_value, v}),
          else: raise(ArgumentError, "argument error")
    end
  end

  # a struct other than a valid Yex.Buffer cannot be decoded (rustler raises ErlangError)
  defp has_struct?(%Yex.Buffer{data: d}) when is_binary(d), do: false
  defp has_struct?(%_{}), do: true
  defp has_struct?(l) when is_list(l), do: Enum.any?(l, &has_struct?/1)
  defp has_struct?(m) when is_map(m), do: Enum.any?(m, fn {_, v} -> has_struct?(v) end)
  defp has_struct?(_), do: false

  def to_any(nil), do: {:ok, nil}
  def to_any(true), do: {:ok, true}
  def to_any(false), do: {:ok, false}
  def to_any(:undefined), do: {:ok, :undefined}

  def to_any(n) when is_integer(n),
    do:
      if(n >= -9_223_372_036_854_775_808 and n <= 9_223_372_036_854_775_807,
        do: {:ok, n},
        else: :error
      )

  def to_any(f) when is_float(f), do: {:ok, f}

  def to_any(b) when is_binary(b) do
    if String.valid?(b), do: {:ok, b}, else: {:ok, {:buffer, b}}
  end

  def to_any(%Yex.Buffer{data: d}) when is_binary(d), do: {:ok, {:buffer, d}}
  def to_any(%_{}), do: :error

  def to_any(l) when is_list(l) do
    Enum.reduce_while(l, {:ok, []}, fn v, {:ok, acc} ->
      case to_any(v) do
        {:ok, a} -> {:cont, {:ok, [a | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  def to_any(m) when is_map(m) do
    Enum.reduce_while(m, {:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_binary(k) ->
        case to_any(v) do
          {:ok, a} -> {:cont, {:ok, Map.put(acc, k, a)}}
          :error -> {:halt, :error}
        end

      _, _ ->
        {:halt, :error}
    end)
  end

  def to_any(_), do: :error

  # ------------------------------------------------------------------ outputs

  @doc "Converts an internal any value to the Elixir representation y_ex exposes."
  def out_any(n)
      when is_integer(n) and n >= -9_007_199_254_740_991 and n <= 9_007_199_254_740_991,
      do: n * 1.0

  def out_any({:buffer, b}), do: %Yex.Buffer{data: b}
  def out_any(l) when is_list(l), do: Enum.map(l, &out_any/1)
  def out_any(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, out_any(v)} end)
  def out_any(v), do: v

  @doc """
  Elixir value for item content at unit `i`. Nested shared types come out as handles of
  `doc` (a `%Yex.Doc{}`), or as `Yex.LocalDoc` ones when `doc` is nil.
  """
  def out_value(s, doc, it, i \\ 0) do
    case itm(it, :content) do
      {:type, _, _} -> out_type(s, doc, {:item, itm(it, :id)})
      {:doc, _, _} -> Yex.Pure.Subdocs.out(s, doc, it)
      {:string, _} -> Enum.at(Content.values(itm(it, :content)), i)
      c -> c |> Content.values() |> Enum.at(i) |> out_any()
    end
  end

  def out_type(s, nil, bid0) do
    id = Yex.Pure.Ref.to_branch_id(bid0)

    case Store.branch(s, bid0) do
      %{kind: :text} -> %LocalDoc.Text{id: id}
      %{kind: :array} -> %LocalDoc.Array{id: id}
      %{kind: :map} -> %LocalDoc.Map{id: id}
      %{kind: :xml_element} -> %LocalDoc.XmlElement{id: id}
      %{kind: :xml_fragment} -> %LocalDoc.XmlFragment{id: id}
      %{kind: :xml_text} -> %LocalDoc.XmlText{id: id}
      %{kind: :weak_link} -> %LocalDoc.WeakLink{id: id}
      _ -> %Yex.UndefinedRef{doc: nil}
    end
  end

  def out_type(s, doc, bid0) do
    case Store.branch(s, bid0) do
      nil -> %Yex.UndefinedRef{doc: doc}
      b -> out_handle(b.kind, doc, Yex.Pure.Ref.encode(bid0))
    end
  end

  defp out_handle(:text, doc, ref), do: %Yex.Text{doc: doc, reference: ref}
  defp out_handle(:array, doc, ref), do: %Yex.Array{doc: doc, reference: ref}
  defp out_handle(:map, doc, ref), do: %Yex.Map{doc: doc, reference: ref}
  defp out_handle(:xml_element, doc, ref), do: %Yex.XmlElement{doc: doc, reference: ref}
  defp out_handle(:xml_fragment, doc, ref), do: %Yex.XmlFragment{doc: doc, reference: ref}
  defp out_handle(:xml_text, doc, ref), do: %Yex.XmlText{doc: doc, reference: ref}
  defp out_handle(:weak_link, doc, ref), do: %Yex.WeakLink{doc: doc, reference: ref}
  defp out_handle(_kind, doc, _ref), do: %Yex.UndefinedRef{doc: doc}

  @doc "Whether the item holds a nested shared type."
  def nested?(it), do: match?({:type, _, _}, itm(it, :content))

  @doc "Whether the shared type exists and is not deleted. Roots always count."
  def alive?(_s, {:root, _}), do: true

  def alive?(s, {:item, id} = bid),
    do: Store.branch(s, bid) != nil and match?(itm(deleted: false), Store.get_item(s, id))

  # ------------------------------------------------------------------ item creation

  @doc "Creates and integrates an item for `input` between left and right. Returns {s, id}."
  def create_item(s, bid, left, right, input, parent_sub \\ nil) do
    id = {s.client_id, Store.get_state(s, s.client_id)}
    origin = if left, do: Store.last_id(Store.item(s, left)), else: nil

    {content, rest} = input_content(s, input)

    it =
      itm(
        id: id,
        len: Content.len(content),
        left: left,
        right: right,
        origin: origin,
        right_origin: right,
        parent: bid,
        parent_sub: parent_sub,
        content: content,
        ulen: Store.string_bytes(content)
      )

    {s, id} = Store.integrate(s, it)
    s = if rest, do: fill_prelim(s, {:item, id}, rest), else: s
    {s, id}
  end

  # {content, what to fill the new type with}
  defp input_content(_s, {:string, _} = content), do: {content, nil}
  defp input_content(_s, {:any, v}), do: {{:any, [v]}, nil}
  defp input_content(_s, {:any_list, vs}), do: {{:any, vs}, nil}
  defp input_content(_s, {:embed, _} = content), do: {content, nil}
  defp input_content(_s, {:format, _, _} = content), do: {content, nil}
  defp input_content(s, {:prelim, :weak, p}), do: Yex.Pure.Weak.prelim_content(s, p)

  defp input_content(_s, {:prelim, {:xml_element, tag}, p}),
    do: {{:type, :xml_element, tag}, {:xml_element, p}}

  defp input_content(_s, {:prelim, kind, data}), do: {{:type, kind, nil}, {kind, data}}
  defp input_content(s, {:subdoc, d}), do: Yex.Pure.Subdocs.content(s, d)

  def fill_prelim(s, bid, {:map, m}) do
    Enum.reduce(m, s, fn {k, v}, s -> map_set(s, bid, k, nested_input(v)) end)
  end

  def fill_prelim(s, bid, {:array, l}) do
    list_insert(s, bid, 0, Enum.map(l, &nested_input/1))
  end

  def fill_prelim(s, bid, {:text, delta}), do: Yex.Pure.Text.apply_delta(s, bid, delta)
  def fill_prelim(s, bid, {:xml_text, p}), do: Yex.Pure.Xml.fill_text(s, bid, p)
  def fill_prelim(s, bid, {:xml_element, p}), do: Yex.Pure.Xml.fill_element(s, bid, p)
  def fill_prelim(s, bid, {:xml_fragment, p}), do: Yex.Pure.Xml.fill_fragment(s, bid, p)
  def fill_prelim(s, bid, {:weak, p}), do: Yex.Pure.Weak.fill(s, bid, p)

  # ------------------------------------------------------------------ lists

  @doc "Visible items in a list branch: [{id, item}]"
  def list_items(s, bid) do
    b = Store.branch(s, bid)
    collect(s, b && b.start, [])
  end

  defp collect(_s, nil, acc), do: Enum.reverse(acc)

  defp collect(s, id, acc) do
    it = Store.item(s, id)
    acc = if not itm(it, :deleted) and Store.countable?(it), do: [it | acc], else: acc
    collect(s, itm(it, :right), acc)
  end

  def list_values(s, doc, bid) do
    list_items(s, bid)
    |> Enum.flat_map(fn it ->
      case itm(it, :content) do
        {:type, _, _} -> [out_value(s, doc, it)]
        {:doc, _, _} -> [out_value(s, doc, it)]
        c -> c |> Content.values() |> Enum.map(&out_any/1)
      end
    end)
  end

  def list_length(s, bid) do
    case Store.branch(s, bid) do
      nil -> 0
      b -> b.len
    end
  end

  @doc """
  Finds (left, right) ids for inserting at `index` in a list, splitting if needed.

  In an array the position goes past the deleted and uncounted structs that follow it,
  so a new struct comes after them, as yrs does for arrays (BlockIter.try_forward). Yjs,
  and yrs for XML children (Branch.insert_at), put it before them. Both are valid; this
  way the updates are the same as the ones yrs writes.
  """
  def list_position(s, bid, index) do
    b = Store.branch(s, bid)
    skip? = b.kind == :array

    if index == 0 do
      {left, right} = if skip?, do: skip_dead(s, nil, b.start), else: {nil, b.start}
      {s, left, right}
    else
      {id, rem} = list_start(s, bid, b, index)
      {s, left, right} = walk_pos(s, id, rem, skip?)
      s = if right != nil, do: Store.add_marker(s, bid, {index, right, nil}), else: s
      {s, left, right}
    end
  end

  defp skip_dead(_s, left, nil), do: {left, nil}

  defp skip_dead(s, left, right) do
    it = Store.item(s, right)

    if itm(it, :deleted) or not Store.countable?(it),
      do: skip_dead(s, right, itm(it, :right)),
      else: {left, right}
  end

  # Where a walk to list `index` (> 0) starts: the closest search marker (see
  # Store.marker/3), walking back from one at or past `index` when that is closer.
  # Either way the walk resumes at a counted struct starting below `index`.
  defp list_start(s, bid, b, index) do
    case Store.markers_around(s, bid, index) do
      {nil, nil} ->
        {b.start, index}

      {{lvi, id, _}, hi} when hi == nil or index - lvi <= elem(hi, 0) - index ->
        {id, index - lvi}

      {_, {hvi, id, _}} ->
        list_back(s, itm(Store.item(s, id), :left), hvi, index) || {b.start, index}
    end
  end

  defp list_back(_s, nil, _vi, _index), do: nil

  defp list_back(s, id, vi, index) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      start = vi - itm(it, :len)
      if start < index, do: {id, index - start}, else: list_back(s, itm(it, :left), start, index)
    else
      list_back(s, itm(it, :left), vi, index)
    end
  end

  defp walk_pos(_s, nil, _index, _skip?), do: raise(ArgumentError, "Index out of bounds")

  defp walk_pos(s, id, index, skip?) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      cond do
        index < itm(it, :len) ->
          {s, _l, r} = Store.split_item(s, it, index)
          {s, id, r}

        index == itm(it, :len) and skip? ->
          {left, right} = skip_dead(s, id, itm(Store.item(s, id), :right))
          {s, left, right}

        index == itm(it, :len) ->
          {s, id, itm(Store.item(s, id), :right)}

        true ->
          walk_pos(s, itm(it, :right), index - itm(it, :len), skip?)
      end
    else
      walk_pos(s, itm(it, :right), index, skip?)
    end
  end

  def list_insert(s, bid, index, inputs) do
    len = list_length(s, bid)
    if index > len or index < 0, do: raise(ArgumentError, "Index out of bounds")
    {s, left, right} = list_position(s, bid, index)
    marks = Store.marks(s, bid)

    # appending plain values right after one's own last struct extends it in place
    {s, ids} =
      with [{:anys, vs}] <- normalize_groups(inputs),
           %Store{} = s <- Store.extend_own(s, bid, left, right, {:any, vs}) do
        {s, []}
      else
        _ -> insert_after(s, bid, left, right, inputs)
      end

    n = list_length(s, bid) - len

    # structs past `index` moved by the inserted length; the first new one starts at it
    new =
      case ids do
        [first | _] when index > 0 -> {index, first, nil}
        _ -> nil
      end

    Store.insert_marks(s, bid, marks, index, n, new)
  end

  @doc "Inserts inputs between left/right, packing consecutive any values. Returns {s, ids}."
  def insert_after(s, bid, left, right, inputs) do
    groups = normalize_groups(inputs)

    Enum.reduce(groups, {s, left, []}, fn g, {s, left, ids} ->
      input =
        case g do
          {:anys, vs} -> {:any_list, vs}
          {:single, i} -> i
        end

      {s, id} = create_item(s, bid, left, right, input)
      {s, id, [id | ids]}
    end)
    |> then(fn {s, _l, ids} -> {s, Enum.reverse(ids)} end)
  end

  # consecutive plain values are packed into one ContentAny item, like yrs insert_range
  defp normalize_groups(inputs) do
    {groups, acc} =
      Enum.reduce(inputs, {[], []}, fn
        {:any, v}, {gs, acc} -> {gs, [v | acc]}
        other, {gs, []} -> {[{:single, other} | gs], []}
        other, {gs, acc} -> {[{:single, other}, {:anys, Enum.reverse(acc)} | gs], []}
      end)

    groups = if acc == [], do: groups, else: [{:anys, Enum.reverse(acc)} | groups]
    Enum.reverse(groups)
  end

  def list_delete(s, bid, index, length) do
    total = list_length(s, bid)

    if index < 0 or index + length > total do
      raise ArgumentError, "Index out of bounds"
    end

    if length == 0 do
      s
    else
      b = Store.branch(s, bid)
      {id, rem} = list_from(s, bid, b, index)
      {s, start} = skip_to(s, id, rem)
      marks = Store.marks(s, bid)
      {s, next} = delete_n(s, start, length)
      d = total - list_length(s, bid)
      s = Store.delete_marks(s, bid, marks, index, d, true)

      # what followed the range now starts at `index`: the next delete there finds it
      # without passing the deleted structs again
      if index > 0 and next != nil, do: Store.add_marker(s, bid, {index, next, nil}), else: s
    end
  end

  defp skip_to(s, id, 0), do: {s, id}

  defp skip_to(s, id, index) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      if index < itm(it, :len) do
        {s, _l, r} = Store.split_item(s, it, index)
        {s, r}
      else
        skip_to(s, itm(it, :right), index - itm(it, :len))
      end
    else
      skip_to(s, itm(it, :right), index)
    end
  end

  # returns {s, id of the struct after the last one deleted}
  defp delete_n(s, id, 0), do: {s, id}
  defp delete_n(s, nil, _), do: {s, nil}

  defp delete_n(s, id, n) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      s =
        if n < itm(it, :len) do
          {s, _, _} = Store.split_item(s, it, n)
          s
        else
          s
        end

      it = Store.item(s, id)
      s = Store.delete(s, id)
      delete_n(s, itm(it, :right), n - itm(it, :len))
    else
      delete_n(s, itm(it, :right), n)
    end
  end

  # Like list_start/4, for a walk to the unit at `index` rather than the place before it:
  # it may also start right at a marker of `index`, past deleted structs.
  defp list_from(_s, _bid, b, 0), do: {b.start, 0}

  defp list_from(s, bid, b, index) do
    case Store.markers_around(s, bid, index) do
      {_, {^index, id, _}} -> {id, 0}
      _ -> list_start(s, bid, b, index)
    end
  end

  @doc "Returns {item, offset} for list index or nil."
  def list_get(s, bid, index) do
    b = Store.branch(s, bid)

    if index < 0 or b == nil or index >= b.len do
      nil
    else
      {id, rem} = list_from(s, bid, b, index)
      get_at(s, id, rem)
    end
  end

  @doc "Remembers where `found`, the result of list_get/3 for `index`, is."
  def mark_found(s, bid, index, {it, offset}) when index > offset,
    do: Store.add_marker(s, bid, {index - offset, itm(it, :id), nil})

  def mark_found(s, _bid, _index, _found), do: s

  defp get_at(_s, nil, _), do: nil

  defp get_at(s, id, index) do
    it = Store.item(s, id)

    if not itm(it, :deleted) and Store.countable?(it) do
      if index < itm(it, :len),
        do: {it, index},
        else: get_at(s, itm(it, :right), index - itm(it, :len))
    else
      get_at(s, itm(it, :right), index)
    end
  end

  # ------------------------------------------------------------------ maps

  def map_set(s, bid, key, input) do
    b = Store.branch(s, bid)
    left = Map.get(b.map, key)
    {s, _id} = create_item(s, bid, left, nil, input, key)
    s
  end

  def map_get_item(s, bid, key) do
    with %{map: %{^key => id}} <- Store.branch(s, bid),
         itm(deleted: false) = it <- Store.item(s, id) do
      it
    else
      _ -> nil
    end
  end

  def map_delete(s, bid, key) do
    case map_get_item(s, bid, key) do
      nil -> s
      it -> Store.delete(s, itm(it, :id))
    end
  end

  def map_entries(s, bid) do
    case Store.branch(s, bid) do
      nil ->
        []

      b ->
        for {k, id} <- b.map, itm(deleted: false) = it <- [Store.item(s, id)], do: {k, it}
    end
  end

  def item_value(s, doc, it) do
    case itm(it, :content) do
      {:any, l} -> out_any(List.last(l))
      {:any_chunks, [l | _], _} -> out_any(List.last(l))
      {:json, l} -> out_any(List.last(l))
      _ -> out_value(s, doc, it, itm(it, :len) - 1)
    end
  end

  def map_values(s, doc, bid),
    do: s |> map_entries(bid) |> Map.new(fn {k, it} -> {k, item_value(s, doc, it)} end)

  def map_clear(s, bid),
    do:
      s |> map_entries(bid) |> Enum.reduce(s, fn {_, it}, s -> Store.delete(s, itm(it, :id)) end)

  # ------------------------------------------------------------------ JSON

  def to_json(s, bid) do
    b = Store.branch(s, bid)

    case b.kind do
      :map ->
        map_entries(s, bid) |> Map.new(fn {k, it} -> {k, item_json(s, it, itm(it, :len) - 1)} end)

      :array ->
        s |> list_items(bid) |> Enum.flat_map(&items_json(s, &1, itm(&1, :content)))

      k when k in [:text, :xml_text] ->
        Yex.Pure.Text.to_string(s, bid)

      k when k in [:xml_element, :xml_fragment] ->
        Yex.Pure.Xml.to_string(s, bid)

      _ ->
        nil
    end
  end

  defp items_json(s, it, content) when elem(content, 0) in [:type, :doc],
    do: [item_json(s, it, 0)]

  defp items_json(_s, _it, content),
    do: content |> Content.values() |> Enum.map(&json_any/1)

  defp item_json(s, it, i) do
    case itm(it, :content) do
      {:type, _, _} -> to_json(s, {:item, itm(it, :id)})
      {:doc, guid, _} -> %{"guid" => guid}
      c -> c |> Content.values() |> Enum.at(i) |> json_any()
    end
  end

  defp json_any(v), do: out_any(v)
end
