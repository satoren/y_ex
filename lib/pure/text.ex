defmodule Yex.Pure.Text do
  @moduledoc false
  # Rich text over the item list. Behaves like Yjs `types/YText.js`.
  alias Yex.Pure.{Store, Content, Types}
  import Yex.Pure.Item
  @compile {:inline, split_at: 3, insert_plain: 4, format_visible: 6, drop_format: 6}

  # pos: %{left, right, index, attrs}

  # ------------------------------------------------------------------ measuring

  def index_len(%{offset_kind: :utf16}, it), do: itm(it, :len)

  def index_len(s, it) do
    case it do
      itm(content: {:string, _}, ulen: n) when is_integer(n) -> n
      itm(content: {:string, u}) -> str_len(s, u)
      _ -> itm(it, :len)
    end
  end

  def str_len(%{offset_kind: :utf16}, u), do: Content.len16(u)
  def str_len(_s, u), do: byte_size(u)

  # clock offset inside a string item for an index offset
  defp block_offset(%{offset_kind: :utf16}, _u, n), do: n
  defp block_offset(_s, u, n), do: Content.utf16_offset_for_bytes(u, n)

  # visible length in offset-kind units, kept up to date by Store.integrate / delete
  def length(s, bid) do
    case Store.branch(s, bid) do
      nil -> 0
      b -> b.ilen
    end
  end

  def to_string(s, bid) do
    {start, len} =
      case Store.branch(s, bid) do
        nil -> {nil, 0}
        b -> {b.start, b.len}
      end

    case Yex.Pure.Native.text_string(s.items, start, len) do
      {:ok, bin} -> bin
      :fallback -> s |> collect_str(start, []) |> IO.iodata_to_binary()
    end
  end

  @doc "Like to_string/2, also returning the store with the string cached."
  def to_string_cached(s, bid) do
    case Store.kept_string(s, bid) do
      nil ->
        str = to_string(s, bid)
        {str, Store.keep_string(s, bid, str)}

      str ->
        {str, s}
    end
  end

  defp collect_str(_s, nil, acc), do: Enum.reverse(acc)

  defp collect_str(s, id, acc) do
    it = Store.item(s, id)

    acc =
      case it do
        itm(deleted: false, content: {:string, u}) -> [u | acc]
        _ -> acc
      end

    collect_str(s, itm(it, :right), acc)
  end

  # ------------------------------------------------------------------ positions

  def find_position(s, bid, index) do
    {pos, remaining} = start_position(s, bid, index)
    {s, pos} = find_next(s, pos, remaining)

    s =
      if pos.index > 0 and pos.right != nil,
        do: Store.add_marker(s, bid, {pos.index, pos.right, pos.attrs}),
        else: s

    {s, pos}
  end

  # Where to start walking for `index`: the closest search marker (walking back from
  # one past `index` when that is closer), else the branch start. The walk then always
  # reaches a struct start below `index` with something left to walk, so it ends where
  # a walk from the branch start would.
  defp start_position(s, bid, index) do
    {lo, hi} = if index > 0, do: Store.markers_around(s, bid, index), else: {nil, nil}

    back =
      case {lo, hi} do
        {_, nil} -> nil
        {{lvi, _, _}, {hvi, _, _}} when index - lvi <= hvi - index -> nil
        {_, {hvi, id, attrs}} -> walk_back(s, itm(Store.item(s, id), :left), hvi, index, attrs)
      end

    cond do
      back != nil ->
        back

      lo != nil ->
        {vi, id, attrs} = lo
        {%{left: itm(Store.item(s, id), :left), right: id, index: vi, attrs: attrs}, index - vi}

      true ->
        {%{left: nil, right: Store.branch(s, bid).start, index: 0, attrs: %{}}, index}
    end
  end

  # Walks left from a marker to the first counted struct starting below `index`.
  # Gives up (nil) on a live format struct, whose attributes would have to be undone.
  defp walk_back(_s, nil, _vi, _index, _attrs), do: nil

  defp walk_back(s, id, vi, index, attrs) do
    it = Store.item(s, id)

    cond do
      itm(it, :deleted) ->
        walk_back(s, itm(it, :left), vi, index, attrs)

      match?({:format, _, _}, itm(it, :content)) ->
        nil

      true ->
        start = vi - index_len(s, it)

        if start < index,
          do: {%{left: itm(it, :left), right: id, index: start, attrs: attrs}, index - start},
          else: walk_back(s, itm(it, :left), start, index, attrs)
    end
  end

  defp find_next(s, %{right: nil} = pos, remaining) do
    if remaining > 0, do: raise(ArgumentError, "Index out of bounds"), else: {s, pos}
  end

  defp find_next(s, pos, 0), do: {s, pos}

  defp find_next(s, pos, remaining) do
    it = Store.item(s, pos.right)

    {s, pos, remaining} =
      cond do
        itm(it, :deleted) ->
          {s, pos, remaining}

        match?({:format, _, _}, itm(it, :content)) ->
          {:format, k, v} = itm(it, :content)
          {s, %{pos | attrs: update_attrs(pos.attrs, k, v)}, remaining}

        true ->
          clen = index_len(s, it)

          if remaining < clen do
            {s, _l, _r} = split_at(s, it, remaining)
            # visible units actually passed (less than asked inside a multi-byte char)
            {s, %{pos | index: pos.index + index_len(s, Store.item(s, itm(it, :id)))}, 0}
          else
            {s, %{pos | index: pos.index + clen}, remaining - clen}
          end
      end

    it = Store.item(s, pos.right)
    find_next(s, %{pos | left: pos.right, right: itm(it, :right)}, remaining)
  end

  defp update_attrs(attrs, k, nil), do: Map.delete(attrs, k)
  defp update_attrs(attrs, k, v), do: Map.put(attrs, k, v)

  # one struct on; `index` counts what is visible
  def forward(_s, %{right: nil} = pos), do: pos

  def forward(s, pos) do
    it = Store.item(s, pos.right)

    pos =
      if itm(it, :deleted) do
        pos
      else
        case itm(it, :content) do
          {:string, _} -> %{pos | index: pos.index + index_len(s, it)}
          {:embed, _} -> %{pos | index: pos.index + itm(it, :len)}
          {:type, _, _} -> %{pos | index: pos.index + itm(it, :len)}
          {:format, k, v} -> %{pos | attrs: update_attrs(pos.attrs, k, v)}
          _ -> pos
        end
      end

    %{pos | left: pos.right, right: itm(it, :right)}
  end

  # ------------------------------------------------------------------ operations

  # `u` is UTF-8 (Types.name!/1)
  def insert(s, bid, index, u, attrs \\ nil) do
    if u == "" do
      s
    else
      {s, pos} = find_position(s, bid, index)

      # without `attrs` the text gets the formats in effect: none has to be inserted
      if attrs == nil,
        do: insert_plain(s, bid, minimize_attr_changes(s, pos, pos.attrs), u),
        else: s |> insert_marked(bid, pos, {:string, u}, attrs) |> elem(0)
    end
  end

  defp insert_plain(s, bid, %{left: left, right: right, index: at} = pos, u) do
    marks = Store.marks(s, bid)
    before = length(s, bid)

    case Store.extend_own_string(s, bid, left, right, u) do
      nil ->
        {s, id} = Types.create_item(s, bid, left, right, {:string, u})
        shift_marks(s, bid, marks, at, length(s, bid) - before, {at, id, pos.attrs})

      s ->
        shift_marks(s, bid, marks, at, length(s, bid) - before, nil)
    end
  end

  def insert_embed(s, bid, index, input, attrs \\ nil) do
    {s, pos} = find_position(s, bid, index)

    input =
      case input do
        {:any, v} -> {:embed, v}
        other -> other
      end

    # (without `attrs` an embed has no formats, unlike text)
    s |> insert_marked(bid, pos, input, attrs || %{}) |> elem(0)
  end

  # insert_at/5, keeping the markers: past the insert the formats are what they were
  defp insert_marked(s, bid, pos, input, attrs) do
    marks = Store.marks(s, bid)
    before = length(s, bid)
    {s, new_pos, _id} = insert_at(s, bid, pos, input, attrs)
    s = shift_marks(s, bid, marks, pos.index, length(s, bid) - before, nil)
    {mark_start(s, bid, pos), new_pos}
  end

  defp insert_at(s, bid, pos, input, attrs) do
    attrs = Enum.reduce(pos.attrs, attrs, fn {k, _}, a -> Map.put_new(a, k, nil) end)
    pos = minimize_attr_changes(s, pos, attrs)
    {s, pos, negated} = insert_attributes(s, bid, pos, attrs)
    {s, id} = Types.create_item(s, bid, pos.left, pos.right, input)
    pos = forward(s, %{pos | right: id})
    {s, pos} = insert_negated(s, bid, pos, negated)
    {s, pos, id}
  end

  defp minimize_attr_changes(_s, %{right: nil} = pos, _attrs), do: pos

  defp minimize_attr_changes(s, pos, attrs) do
    it = Store.item(s, pos.right)

    cond do
      itm(it, :deleted) ->
        minimize_attr_changes(s, forward(s, pos), attrs)

      match?({:format, _, _}, itm(it, :content)) ->
        {:format, k, v} = itm(it, :content)

        # (no attribute is the same as a null one)
        if Map.get(attrs, k) == v,
          do: minimize_attr_changes(s, forward(s, pos), attrs),
          else: pos

      true ->
        pos
    end
  end

  defp insert_attributes(s, bid, pos, attrs) do
    Enum.reduce(Enum.sort(attrs), {s, pos, %{}}, fn {k, v}, {s, pos, neg} ->
      current = Map.get(pos.attrs, k)

      if v != current do
        neg = Map.put(neg, k, current)
        {s, id} = Types.create_item(s, bid, pos.left, pos.right, {:format, k, v})
        pos = forward(s, %{pos | right: id})
        {s, pos, neg}
      else
        {s, pos, neg}
      end
    end)
  end

  defp insert_negated(s, bid, pos, neg) do
    {pos, neg} = skip_negated(s, pos, neg)

    Enum.reduce(Enum.sort(neg), {s, pos}, fn {k, v}, {s, pos} ->
      {s, id} = Types.create_item(s, bid, pos.left, pos.right, {:format, k, v})
      {s, forward(s, %{pos | right: id})}
    end)
  end

  defp skip_negated(_s, %{right: nil} = pos, neg), do: {pos, neg}

  defp skip_negated(s, pos, neg) do
    it = Store.item(s, pos.right)

    cond do
      itm(it, :deleted) ->
        skip_negated(s, forward(s, pos), neg)

      match?({:format, _, _}, itm(it, :content)) ->
        {:format, k, v} = itm(it, :content)

        if Map.has_key?(neg, k) and Map.get(neg, k) == v,
          do: skip_negated(s, forward(s, pos), Map.delete(neg, k)),
          else: {pos, neg}

      true ->
        {pos, neg}
    end
  end

  def delete(s, bid, index, len) do
    {s, pos} = find_position(s, bid, index)
    s |> remove(pos, len, bid) |> elem(0)
  end

  # After a plain text insert of `n` units at `index`: structs past it moved by `n`,
  # with the same formats before them; the new struct starts at `index`.
  defp shift_marks(s, bid, marks, index, n, new),
    do: Store.insert_marks(s, bid, marks, index, n, if(index > 0, do: new))

  defp remove(s, pos, len, bid) do
    marks = Store.marks(s, bid)
    before = length(s, bid)
    {s, new_pos, formats_kept} = remove_range(s, pos, len, bid)
    d = before - length(s, bid)

    # Markers before the range still hold. Past it they moved back by the deleted
    # length, unless a format struct went too (their attributes may have changed).
    s = Store.delete_marks(s, bid, marks, pos.index, d, formats_kept)
    {mark_start(s, bid, pos), new_pos}
  end

  # The third element tells whether no format struct was deleted.
  defp remove_range(s, pos, len, bid) do
    start = pos.right
    start_attrs = pos.attrs
    {s, pos, remaining, removed} = remove_loop(s, pos, len, 0)
    s = take_len(s, bid, removed, len - remaining)

    # formats that the deletion made redundant go too, in a text that has any
    if start != nil and match?(%{fmt: true}, Store.branch(s, bid)) do
      # a probe marker: any delete in the branch drops the markers
      s = Store.put_marks(s, bid, [{-1, nil, nil}])
      {s, attrs} = fmt_gap(s, start, pos.right, start_attrs, pos.attrs)
      {s, %{pos | attrs: attrs}, Store.marks_list(s, bid) != []}
    else
      {s, pos, true}
    end
  end

  # Deletes structs from `pos` on, up to `remaining` visible units (cutting inside a
  # character takes all of it, hence below 0). The branch's lengths are taken off once at
  # the end: `len` was deleted so far.
  defp remove_loop(s, %{right: right} = pos, remaining, len)
       when right == nil or remaining <= 0,
       do: {s, pos, remaining, len}

  defp remove_loop(s, pos, remaining, len) do
    it = Store.item(s, pos.right)

    if visible?(it) do
      {s, it} = cut_to(s, it, remaining)
      s = Store.delete_uncounted(s, it)
      # what forward/2 does past a deleted struct
      pos = %{pos | left: pos.right, right: itm(it, :right)}
      remove_loop(s, pos, remaining - index_len(s, it), len + itm(it, :len))
    else
      remove_loop(s, forward(s, pos), remaining, len)
    end
  end

  # the item, or only its first `n` units
  defp cut_to(s, it, n) do
    if n < index_len(s, it) do
      {s, id, _right} = split_at(s, it, n)
      {s, Store.item(s, id)}
    else
      {s, it}
    end
  end

  defp split_at(s, it, n) do
    off =
      case itm(it, :content) do
        {:string, u} -> block_offset(s, u, n)
        _ -> n
      end

    Store.split_item(s, it, off)
  end

  defp take_len(s, _bid, 0, _ilen), do: s

  defp take_len(s, bid, len, ilen),
    do: Store.update_branch(s, bid, &%{&1 | len: &1.len - len, ilen: &1.ilen - ilen})

  def format(s, bid, index, len, attrs) do
    {s, pos} = find_position(s, bid, index)

    if len == 0 or pos.right == nil,
      do: s,
      else: s |> insert_format(bid, pos, len, attrs) |> elem(0)
  end

  # Formats change only from here to the next visible unit after the range: the markers
  # before and after that still hold.
  defp insert_format(s, bid, pos, len, attrs) do
    marks = Store.marks(s, bid)
    {s, new_pos} = do_insert_format(s, bid, pos, len, attrs)
    s = Store.format_marks(s, bid, marks, pos.index, new_pos.index)
    {mark_start(s, bid, pos), new_pos}
  end

  # where an edit started: the next one is often near
  defp mark_start(s, bid, pos), do: Store.mark_after(s, bid, pos.left, pos.index, pos.attrs, true)

  defp do_insert_format(s, bid, pos, len, attrs) do
    pos = minimize_attr_changes(s, pos, attrs)
    {s, pos, neg} = insert_attributes(s, bid, pos, attrs)
    stop = pos.index + len
    {s, pos, neg} = format_loop(s, pos, len, attrs, neg)
    {s, pos} = add_newlines(s, bid, pos, stop - pos.index)
    insert_negated(s, bid, pos, neg)
  end

  # Yjs: a range that goes past the end makes the text longer. Quill takes every text to end
  # with a newline, which its deltas count, and which is not in the text.
  defp add_newlines(s, bid, %{right: nil} = pos, n) when n > 0 do
    content = {:string, String.duplicate("\n", n)}
    {s, id} = Types.create_item(s, bid, pos.left, nil, content)
    {s, forward(s, %{pos | right: id})}
  end

  defp add_newlines(s, _bid, pos, _n), do: {s, pos}

  defp format_loop(s, %{right: nil} = pos, _len, _attrs, neg), do: {s, pos, neg}

  defp format_loop(s, pos, len, attrs, neg) when len <= 0, do: format_past(s, pos, attrs, neg)

  defp format_loop(s, pos, len, attrs, neg) do
    case Store.item(s, pos.right) do
      itm(deleted: true) ->
        format_loop(s, forward(s, pos), len, attrs, neg)

      itm(content: {:format, k, v}) = it ->
        {s, neg} = drop_format(s, it, k, v, attrs, neg)
        format_loop(s, forward(s, pos), len, attrs, neg)

      it ->
        format_visible(s, pos, it, len, attrs, neg)
    end
  end

  # past the range, on to the end of the formats there, while some have to be negated
  defp format_past(s, pos, _attrs, neg) when neg == %{}, do: {s, pos, neg}
  defp format_past(s, %{right: nil} = pos, _attrs, neg), do: {s, pos, neg}

  defp format_past(s, pos, attrs, neg) do
    case Store.item(s, pos.right) do
      itm(deleted: true) ->
        format_past(s, forward(s, pos), attrs, neg)

      # a format to another value ends the search
      itm(content: {:format, k, v})
      when is_map_key(attrs, k) and :erlang.map_get(k, attrs) != v ->
        {s, pos, neg}

      itm(content: {:format, k, v}) = it ->
        {s, neg} = drop_format(s, it, k, v, attrs, neg)
        format_past(s, forward(s, pos), attrs, neg)

      _ ->
        {s, pos, neg}
    end
  end

  defp drop_format(s, it, k, v, attrs, neg) do
    case attrs do
      %{^k => new} ->
        neg = if new == v, do: Map.delete(neg, k), else: Map.put(neg, k, v)
        {Store.delete(s, itm(it, :id)), neg}

      _ ->
        {s, neg}
    end
  end

  defp format_visible(s, pos, it, len, attrs, neg) do
    clen = index_len(s, it)

    if len < clen do
      {s, l, r} = split_at(s, it, len)
      index = pos.index + index_len(s, Store.item(s, l))
      {s, %{pos | left: l, right: r, index: index}, neg}
    else
      format_loop(s, forward(s, pos), len - clen, attrs, neg)
    end
  end

  # ------------------------------------------------------------------ delta

  def apply_delta(s, bid, delta) when is_list(delta) do
    apply_ops(s, bid, Enum.map(delta, &(&1 |> normalize_delta() |> delta_op())))
  end

  def apply_delta(_s, _bid, _delta), do: raise(ArgumentError, "argument error")

  @doc "`apply_delta/3` for the delta of a prelim, which raises as its other contents do."
  def fill(s, bid, delta) do
    apply_delta(s, bid, delta)
  rescue
    ArgumentError -> :erlang.error(:invalid_variant)
  end

  defp delta_op(%{insert: v} = d) do
    # (a binary that is no text goes in as a Yex.Buffer)
    input = if is_binary(v) and String.valid?(v), do: {:string, v}, else: embed_input(v)
    {:insert, input, to_attrs(Map.get(d, :attributes) || %{})}
  end

  defp delta_op(%{delete: n}), do: {:delete, Types.length!(n)}

  defp delta_op(%{retain: n} = d),
    do: {:retain, Types.length!(n), to_attrs(Map.get(d, :attributes) || %{})}

  defp delta_op(_d), do: raise(ArgumentError, "argument error")

  def embed_input(v) do
    case Types.to_input(v) do
      {:any, a} -> {:embed, a}
      other -> other
    end
  end

  def apply_ops(s, bid, ops) do
    b = Store.branch(s, bid)
    pos = %{left: nil, right: b.start, index: 0, attrs: %{}}

    {s, _} =
      Enum.reduce(ops, {s, pos}, fn
        {:insert, {:string, ""}, _}, acc ->
          acc

        {:insert, input, attrs}, {s, pos} ->
          insert_marked(s, bid, pos, input, attrs)

        {:delete, n}, {s, pos} ->
          remove(s, pos, n, bid)

        {:retain, n, attrs}, {s, pos} when attrs == %{} and n > 0 ->
          # passes over the text only: search markers know the way
          if pos.index + n <= length(s, bid) do
            find_position(s, bid, pos.index + n)
          else
            insert_format(s, bid, pos, n, attrs)
          end

        {:retain, n, attrs}, {s, pos} ->
          insert_format(s, bid, pos, n, attrs)

        _, acc ->
          acc
      end)

    s
  end

  defp normalize_delta(d) when is_map(d) do
    Enum.reduce(d, %{}, fn
      {"insert", v}, acc -> Map.put(acc, :insert, v)
      {"delete", v}, acc -> Map.put(acc, :delete, v)
      {"retain", v}, acc -> Map.put(acc, :retain, v)
      {"attributes", v}, acc -> Map.put(acc, :attributes, v)
      {k, v}, acc when is_atom(k) -> Map.put(acc, k, v)
      _, acc -> acc
    end)
  end

  defp normalize_delta(_), do: raise(ArgumentError, "argument error")

  def to_attrs(attrs) when is_map(attrs) and not is_struct(attrs),
    do: Map.new(attrs, fn {k, v} -> {attr_name!(k), Types.to_plain!(v)} end)

  def to_attrs(_), do: raise(ArgumentError, "argument error")

  defp attr_name!(k) when is_atom(k), do: Atom.to_string(k)
  defp attr_name!(k), do: Types.name!(k)

  @doc "Delta of the current content."
  def to_delta(s, doc, bid) do
    b = Store.branch(s, bid)
    delta_loop(s, doc, b && b.start, %{}, [], [])
  end

  defp delta_loop(_s, _doc, nil, attrs, buf, ops) do
    ops |> pack(buf, attrs) |> Enum.reverse()
  end

  defp delta_loop(s, doc, id, attrs, buf, ops) do
    it = Store.item(s, id)

    if itm(it, :deleted) do
      delta_loop(s, doc, itm(it, :right), attrs, buf, ops)
    else
      case itm(it, :content) do
        {:string, u} ->
          delta_loop(s, doc, itm(it, :right), attrs, [u | buf], ops)

        {:format, k, v} ->
          ops = pack(ops, buf, attrs)
          delta_loop(s, doc, itm(it, :right), update_attrs(attrs, k, v), [], ops)

        {:embed, v} ->
          ops = pack(ops, buf, attrs)
          op = with_attrs(%{insert: Types.out_any(v)}, attrs)
          delta_loop(s, doc, itm(it, :right), attrs, [], [op | ops])

        {:type, _, _} ->
          ops = pack(ops, buf, attrs)
          op = with_attrs(%{insert: Types.out_value(s, doc, it)}, attrs)
          delta_loop(s, doc, itm(it, :right), attrs, [], [op | ops])

        _ ->
          delta_loop(s, doc, itm(it, :right), attrs, buf, ops)
      end
    end
  end

  defp pack(ops, [], _attrs), do: ops

  defp pack(ops, buf, attrs) do
    str = buf |> Enum.reverse() |> IO.iodata_to_binary()
    [with_attrs(%{insert: str}, attrs) | ops]
  end

  defp with_attrs(op, attrs) when map_size(attrs) == 0, do: op

  defp with_attrs(op, attrs),
    do: Map.put(op, :attributes, Map.new(attrs, fn {k, v} -> {k, Types.out_any(v)} end))

  @doc "Delta with internal values: [{{:str, utf8} | {:any, v} | {:type, id}, attrs}]"
  def to_delta_raw(s, bid) do
    b = Store.branch(s, bid)
    raw_loop(s, b && b.start, %{}, [], [])
  end

  defp raw_loop(_s, nil, attrs, buf, ops), do: ops |> raw_pack(buf, attrs) |> Enum.reverse()

  defp raw_loop(s, id, attrs, buf, ops) do
    it = Store.item(s, id)

    if itm(it, :deleted) do
      raw_loop(s, itm(it, :right), attrs, buf, ops)
    else
      case itm(it, :content) do
        {:string, u} ->
          raw_loop(s, itm(it, :right), attrs, [u | buf], ops)

        {:format, k, v} ->
          raw_loop(s, itm(it, :right), update_attrs(attrs, k, v), [], raw_pack(ops, buf, attrs))

        {:embed, v} ->
          raw_loop(s, itm(it, :right), attrs, [], [{{:any, v}, attrs} | raw_pack(ops, buf, attrs)])

        {:type, _, _} ->
          raw_loop(s, itm(it, :right), attrs, [], [
            {{:type, itm(it, :id)}, attrs} | raw_pack(ops, buf, attrs)
          ])

        _ ->
          raw_loop(s, itm(it, :right), attrs, buf, ops)
      end
    end
  end

  defp raw_pack(ops, [], _attrs), do: ops

  defp raw_pack(ops, buf, attrs) do
    str = buf |> Enum.reverse() |> IO.iodata_to_binary()
    [{{:str, str}, attrs} | ops]
  end

  # ------------------------------------------------------------------ snapshots

  @doc "Port of yrs Text::diff_range (hi/lo are {sv, ds} snapshots; hi is required)."
  def diff_range(s, doc, bid, hi, lo) do
    s = %{s | txn: nil} |> Yex.Pure.Snapshot.split_by(hi) |> Yex.Pure.Snapshot.split_by(lo)
    b = Store.branch(s, bid)
    acc = %{attrs: %{}, buf: [], ychange: nil, ops: []}
    {hi, lo} = {Yex.Pure.Snapshot.lookup(hi), Yex.Pure.Snapshot.lookup(lo)}
    acc = diff_loop(s, doc, b && b.start, hi, lo, acc)
    acc = diff_pack(acc)
    Enum.reverse(acc.ops)
  end

  defp seen(nil, it), do: not itm(it, :deleted)
  defp seen(snap, it), do: Yex.Pure.Snapshot.visible?(snap, itm(it, :id))

  defp diff_loop(_s, _doc, nil, _hi, _lo, acc), do: acc

  defp diff_loop(s, doc, id, hi, lo, acc) do
    it = Store.item(s, id)

    acc =
      if seen(hi, it) or (lo != nil and seen(lo, it)),
        do: diff_item(s, doc, it, itm(it, :content), hi, lo, acc),
        else: acc

    diff_loop(s, doc, itm(it, :right), hi, lo, acc)
  end

  defp diff_item(_s, _doc, it, {:string, u}, hi, lo, acc) do
    acc = if hi == nil, do: acc, else: diff_change(it, hi, lo, acc)
    %{acc | buf: [u | acc.buf]}
  end

  defp diff_item(_s, _doc, _it, {:embed, v}, _hi, _lo, acc),
    do: diff_value(acc, Types.out_any(v))

  defp diff_item(s, doc, it, {:type, _, _}, _hi, _lo, acc),
    do: diff_value(acc, Types.out_value(s, doc, it))

  defp diff_item(_s, _doc, it, {:format, k, v}, hi, _lo, acc) do
    if seen(hi, it) do
      acc = diff_pack(acc)
      %{acc | attrs: update_attrs(acc.attrs, k, v)}
    else
      acc
    end
  end

  defp diff_item(_s, _doc, _it, _content, _hi, _lo, acc), do: acc

  defp diff_change(it, hi, lo, acc) do
    cond do
      not seen(hi, it) -> %{diff_pack(acc) | ychange: {"removed", itm(it, :id)}}
      lo == nil -> acc
      not seen(lo, it) -> %{diff_pack(acc) | ychange: {"added", itm(it, :id)}}
      acc.ychange != nil -> diff_pack(acc)
      true -> acc
    end
  end

  defp diff_value(acc, value) do
    acc = diff_pack(acc)
    %{acc | ops: [with_attrs(%{insert: value}, acc.attrs) | acc.ops]}
  end

  defp diff_pack(%{buf: []} = acc), do: acc

  defp diff_pack(acc) do
    str = acc.buf |> Enum.reverse() |> IO.iodata_to_binary()
    op = %{insert: str}

    op =
      case acc.ychange do
        nil ->
          with_attrs(op, acc.attrs)

        {kind, {c, k}} ->
          attrs =
            acc.attrs
            |> Map.delete("ychange")
            |> Map.new(fn {k2, v} -> {k2, Types.out_any(v)} end)
            |> Map.put("ychange", %{"type" => kind, "id" => %{"client" => c, "clock" => k}})

          Map.put(op, :attributes, attrs)
      end

    %{acc | buf: [], ychange: nil, ops: [op | acc.ops]}
  end

  # ------------------------------------------------------------------ remote formatting cleanup

  #
  # What Yjs does after a remote change (cleanupYTextAfterTransaction): a text where a
  # format was inserted or deleted is cleaned whole; around another struct deleted from a
  # text with formats, repeated keys of the gap it leaves are removed ("contextless").
  # `s.txn` is the transaction to clean up in, `t` the one with the change.
  def cleanup_formatting(%Store{} = s, t) do
    whole =
      Enum.reduce(t.format_cleanup, MapSet.new(), fn id, acc ->
        case s.items do
          %{^id => itm(deleted: false, parent: p)} -> MapSet.put(acc, p)
          _ -> acc
        end
      end)

    {s, whole} =
      for c <- Enum.reverse(t.ds_order), {k, l} <- Map.fetch!(t.ds, c), reduce: {s, whole} do
        acc -> cleanup_deleted(acc, c, k, k + l)
      end

    cleanup_formats(s, whole)
  end

  @doc "Cleans the formats of the whole texts `bids`."
  def cleanup_formats(s, bids), do: Enum.reduce(bids, s, &cleanup_text_fmt(&2, &1))

  defp cleanup_deleted(acc, _c, k, stop) when k >= stop, do: acc

  defp cleanup_deleted({s, whole} = acc, c, k, stop) do
    case Store.find_start(s, {c, k}) do
      nil ->
        acc

      {_, sk} = id ->
        it = Store.item(s, id)
        p = itm(it, :parent)

        acc =
          cond do
            itm(it, :content) == {:gc} -> acc
            MapSet.member?(whole, p) -> acc
            not match?(%{^p => %{fmt: true}}, s.branches) -> acc
            match?({:format, _, _}, itm(it, :content)) -> {s, MapSet.put(whole, p)}
            true -> {cleanup_gap_contextless(s, id), whole}
          end

        cleanup_deleted(acc, c, sk + itm(it, :len), stop)
    end
  end

  defp visible?(it), do: not itm(it, :deleted) and Store.countable?(it)

  # Around a deleted struct, up to what is visible on both sides: of the formats of one key
  # only the last has an effect. A long run of deletions is walked again for each one that
  # makes it longer, so the walk only reads.
  defp cleanup_gap_contextless(%{items: items} = s, id) do
    itm(left: left, right: right) = :erlang.map_get(id, items)

    items
    |> gap_formats(right, :right, [])
    |> Enum.concat(items |> gap_formats(left, :left, []) |> Enum.reverse())
    |> delete_repeated(s, [])
  end

  # the live formats from `id` on, `{key, id}`, the farthest first
  defp gap_formats(_items, nil, _dir, acc), do: acc

  defp gap_formats(items, id, dir, acc) do
    itm(left: left, right: right, deleted: deleted?, content: content) =
      it = :erlang.map_get(id, items)

    next = if dir == :left, do: left, else: right

    case content do
      _ when deleted? -> gap_formats(items, next, dir, acc)
      {:format, k, _} -> gap_formats(items, next, dir, [{k, id} | acc])
      _ -> if Store.countable?(it), do: acc, else: gap_formats(items, next, dir, acc)
    end
  end

  defp delete_repeated([], s, _keys), do: s

  defp delete_repeated([{k, id} | formats], s, keys) do
    if k in keys,
      do: delete_repeated(formats, Store.delete(s, id), keys),
      else: delete_repeated(formats, s, [k | keys])
  end

  defp cleanup_text_fmt(s, bid) do
    case Store.branch(s, bid) do
      nil -> s
      b -> text_fmt_loop(s, b.start, b.start, %{}, %{})
    end
  end

  defp text_fmt_loop(s, _start, nil, _sa, _ca), do: s

  defp text_fmt_loop(s, start, e, sa, ca) do
    it = Store.item(s, e)

    case it do
      itm(deleted: true) ->
        text_fmt_loop(s, start, itm(it, :right), sa, ca)

      itm(content: {:format, k, v}) ->
        text_fmt_loop(s, start, itm(it, :right), sa, update_attrs(ca, k, v))

      _ ->
        {s, ca} = fmt_gap(s, start, e, sa, ca)

        # From here on Yjs (cleanupYTextFormatting) looks at gaps that start at a visible
        # struct, and those end where they start: nothing more is cleaned up.
        if Store.countable?(it),
          do: s,
          else: text_fmt_loop(s, e, itm(it, :right), ca, ca)
    end
  end

  defp fmt_gap(s, start, curr, sa, ca) do
    {end_id, end_fmts} = fmt_gap_end(s, start, %{})
    fmt_gap_clean(s, start, end_id, curr, false, sa, ca, end_fmts)
  end

  defp fmt_gap_end(_s, nil, fmts), do: {nil, fmts}

  defp fmt_gap_end(s, id, fmts) do
    case Store.item(s, id) do
      it when not itm(it, :deleted) and elem(itm(it, :content), 0) != :format ->
        if Store.countable?(it),
          do: {id, fmts},
          else: fmt_gap_end(s, itm(it, :right), fmts)

      itm(deleted: false, content: {:format, k, _}) = it ->
        fmt_gap_end(s, itm(it, :right), Map.put(fmts, k, id))

      it ->
        fmt_gap_end(s, itm(it, :right), fmts)
    end
  end

  defp fmt_gap_clean(s, id, id, _curr, _reached, _sa, ca, _ef), do: {s, ca}
  defp fmt_gap_clean(s, nil, _end, _curr, _reached, _sa, ca, _ef), do: {s, ca}

  defp fmt_gap_clean(s, id, end_id, curr, reached, sa, ca, ef) do
    reached = reached or curr == id
    it = Store.item(s, id)

    {s, ca} =
      case it do
        itm(deleted: false, content: {:format, k, v}) ->
          sv = Map.get(sa, k)

          if Map.get(ef, k) != id or sv == v,
            # either overwritten or not needed: the attribute already held
            do: {Store.delete(s, id), if(reached, do: ca, else: undo_attr(ca, k, v, sv))},
            else: {s, if(reached, do: ca, else: update_attrs(ca, k, v))}

        _ ->
          {s, ca}
      end

    fmt_gap_clean(s, itm(it, :right), end_id, curr, reached, sa, ca, ef)
  end

  # the attributes without a format `k: v` that is gone; before it `k` was `old`
  defp undo_attr(attrs, k, v, old) do
    cond do
      Map.get(attrs, k) != v or old == v -> attrs
      old == nil -> Map.delete(attrs, k)
      true -> Map.put(attrs, k, old)
    end
  end
end
