defmodule Yex.Pure.Text do
  @moduledoc false
  # Port of yrs `types/text.rs` (rich text over the item list).
  alias Yex.Pure.{Store, Content, Types}
  import Yex.Pure.Item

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
  def str_len(_s, u), do: Content.utf8_len_of_utf16(u)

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
    start =
      case Store.branch(s, bid) do
        nil -> nil
        b -> b.start
      end

    s |> collect_str(start, []) |> IO.iodata_to_binary() |> Content.to_utf8()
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
            off =
              case itm(it, :content) do
                {:string, u} -> block_offset(s, u, remaining)
                _ -> remaining
              end

            {s, _l, _r} = Store.split_item(s, it, off)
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
      if not itm(it, :deleted) do
        case itm(it, :content) do
          {:string, _} -> %{pos | index: pos.index + index_len(s, it)}
          {:embed, _} -> %{pos | index: pos.index + itm(it, :len)}
          {:type, _, _} -> %{pos | index: pos.index + itm(it, :len)}
          {:format, k, v} -> %{pos | attrs: update_attrs(pos.attrs, k, v)}
          _ -> pos
        end
      else
        pos
      end

    %{pos | left: pos.right, right: itm(it, :right)}
  end

  # ------------------------------------------------------------------ operations

  def insert(s, bid, index, str, attrs \\ nil) do
    u = Content.internal(str)

    if u == "" do
      s
    else
      {s, pos} = find_position(s, bid, index)

      case attrs do
        nil ->
          pos = skip_deleted(s, pos)
          marks = Store.marks(s, bid)
          before = length(s, bid)
          at = pos.index

          case Store.extend_own_string(s, bid, pos.left, pos.right, u) do
            nil ->
              {s, id} = Types.create_item(s, bid, pos.left, pos.right, {:string, u})
              shift_marks(s, bid, marks, at, length(s, bid) - before, {at, id, pos.attrs})

            s ->
              shift_marks(s, bid, marks, at, length(s, bid) - before, nil)
          end

        attrs ->
          s |> insert_marked(bid, pos, {:string, u}, attrs) |> elem(0)
      end
    end
  end

  def insert_embed(s, bid, index, input, attrs \\ nil) do
    {s, pos} = find_position(s, bid, index)

    input =
      case input do
        {:any, v} -> {:embed, v}
        other -> other
      end

    case attrs do
      nil ->
        marks = Store.marks(s, bid)
        before = length(s, bid)
        {s, _} = Types.create_item(s, bid, pos.left, pos.right, input)
        shift_marks(s, bid, marks, pos.index, length(s, bid) - before, nil)

      attrs ->
        s |> insert_marked(bid, pos, input, attrs) |> elem(0)
    end
  end

  # insert_at/5, keeping the markers: past the insert the formats are what they were
  defp insert_marked(s, bid, pos, input, attrs) do
    marks = Store.marks(s, bid)
    before = length(s, bid)
    {s, new_pos, _id} = insert_at(s, bid, pos, input, attrs)
    s = shift_marks(s, bid, marks, pos.index, length(s, bid) - before, nil)
    {mark_start(s, bid, pos), new_pos}
  end

  defp skip_deleted(_s, %{right: nil} = pos), do: pos

  defp skip_deleted(s, pos) do
    if itm(Store.item(s, pos.right), :deleted), do: skip_deleted(s, forward(s, pos)), else: pos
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

        if Map.has_key?(attrs, k) and Map.get(attrs, k) == v,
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
    {s, pos, remaining} = remove_loop(s, pos, len, bid)

    if remaining > 0 do
      raise ArgumentError, "Index out of bounds"
    end

    # Like yrs, formats around the gap are cleaned up only when the position knows its
    # attributes: when formatting was active where a plain delete starts, and always in
    # apply_delta (`fmt?`). Yjs always cleans up.
    if start != nil and (start_attrs != %{} or Map.get(pos, :fmt?, false)) do
      # a probe marker: any delete in the branch drops the markers
      s = Store.put_marks(s, bid, [{-1, nil, nil}])
      {end_id, end_attrs} = advance_end(s, pos.right, pos.attrs)
      s = clean_between(s, start, end_id, start_attrs, end_attrs)
      # the attributes at the position are the ones past the formats that follow it
      # (the position keeps its place: its attributes are no longer those there, so no
      # marker is taken from it, see mark_start/3)
      pos =
        if end_attrs == pos.attrs,
          do: pos,
          else: Map.put(%{pos | attrs: end_attrs}, :moved_attrs, true)

      {s, pos, Store.marks_list(s, bid) != []}
    else
      {s, pos, true}
    end
  end

  # Whole structs are deleted without touching the branch's lengths, which are taken
  # off once at the end: `taken` is {len, ilen} so far.
  defp remove_loop(s, pos, remaining, bid), do: remove_loop(s, pos, remaining, bid, {0, 0})

  defp remove_loop(s, %{right: nil} = pos, rem, bid, taken),
    do: {take_len(s, bid, taken), pos, rem}

  defp remove_loop(s, pos, 0, bid, taken), do: {take_len(s, bid, taken), pos, 0}

  defp remove_loop(s, pos, remaining, bid, {dl, di} = taken) do
    it = Store.item(s, pos.right)

    if (not itm(it, :deleted) and
          match?({k, _} when k in [:string, :embed], itm(it, :content))) or
         (not itm(it, :deleted) and match?({:type, _, _}, itm(it, :content))) do
      clen = index_len(s, it)

      if remaining < clen do
        off =
          case itm(it, :content) do
            {:string, u} -> block_offset(s, u, remaining)
            _ -> remaining
          end

        {s, _, _} = Store.split_item(s, it, off)
        s = Store.delete(s, itm(it, :id))
        remove_loop(s, forward(s, pos), 0, bid, taken)
      else
        s = Store.delete_uncounted(s, it)
        # what forward/2 does past a deleted struct
        pos = %{pos | left: pos.right, right: itm(it, :right)}
        remove_loop(s, pos, remaining - clen, bid, {dl + itm(it, :len), di + clen})
      end
    else
      remove_loop(s, forward(s, pos), remaining, bid, taken)
    end
  end

  defp take_len(s, _bid, {0, 0}), do: s

  defp take_len(s, bid, {dl, di}),
    do: Store.update_branch(s, bid, fn b -> %{b | len: b.len - dl, ilen: b.ilen - di} end)

  defp advance_end(_s, nil, attrs), do: {nil, attrs}

  defp advance_end(s, id, attrs) do
    it = Store.item(s, id)

    # like yrs's clean_format_gap: text and embeds end the gap even when deleted, as long
    # as the garbage collection left their content (Yjs passes over deleted ones)
    case itm(it, :content) do
      {:string, _} ->
        {id, attrs}

      {:embed, _} ->
        {id, attrs}

      {:format, k, v} when not itm(it, :deleted) ->
        advance_end(s, itm(it, :right), update_attrs(attrs, k, v))

      _ ->
        advance_end(s, itm(it, :right), attrs)
    end
  end

  defp clean_between(s, start, end_id, _sa, _ea) when start == end_id, do: s
  defp clean_between(s, nil, _end_id, _sa, _ea), do: s

  defp clean_between(s, start, end_id, sa, ea) do
    it = Store.item(s, start)

    s =
      case it do
        itm(deleted: false, content: {:format, k, v}) ->
          if Map.get(ea, k) != v or Map.get(sa, k) == v, do: Store.delete(s, start), else: s

        _ ->
          s
      end

    clean_between(s, itm(it, :right), end_id, sa, ea)
  end

  def format(s, bid, index, len, attrs) do
    {s, pos} = find_position(s, bid, index)
    {s, _} = insert_format(s, bid, pos, len, attrs)
    s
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
  defp mark_start(s, _bid, %{moved_attrs: true}), do: s

  defp mark_start(s, bid, pos), do: Store.mark_after(s, bid, pos.left, pos.index, pos.attrs, true)

  defp do_insert_format(s, bid, pos, len, attrs) do
    pos = minimize_attr_changes(s, pos, attrs)
    {s, pos, neg} = insert_attributes(s, bid, pos, attrs)
    {s, pos, neg} = format_loop(s, pos, len, attrs, neg)
    insert_negated(s, bid, pos, neg)
  end

  defp format_loop(s, %{right: nil} = pos, _len, _attrs, neg), do: {s, pos, neg}

  defp format_loop(s, pos, len, attrs, neg) do
    it = Store.item(s, pos.right)
    valid_target = itm(it, :deleted) or match?({:format, _, _}, itm(it, :content))

    if not (len > 0 or (neg != %{} and valid_target)) do
      {s, pos, neg}
    else
      cond do
        itm(it, :deleted) ->
          format_loop(s, forward(s, pos), len, attrs, neg)

        match?({:format, _, _}, itm(it, :content)) ->
          {:format, k, v} = itm(it, :content)

          {s, neg} =
            if Map.has_key?(attrs, k) do
              neg = if Map.get(attrs, k) == v, do: Map.delete(neg, k), else: Map.put(neg, k, v)
              {Store.delete(s, itm(it, :id)), neg}
            else
              {s, neg}
            end

          format_loop(s, forward(s, pos), len, attrs, neg)

        true ->
          clen = index_len(s, it)

          if len < clen do
            off =
              case itm(it, :content) do
                {:string, u} -> block_offset(s, u, len)
                _ -> len
              end

            {s, l, r} = Store.split_item(s, it, off)

            {s, %{pos | left: l, right: r, index: pos.index + index_len(s, Store.item(s, l))},
             neg}
          else
            format_loop(s, forward(s, pos), len - clen, attrs, neg)
          end
      end
    end
  end

  # ------------------------------------------------------------------ delta

  def apply_delta(s, bid, delta) do
    ops =
      Enum.map(delta, fn d ->
        d = normalize_delta(d)

        cond do
          Map.has_key?(d, :insert) ->
            attrs = to_attrs(Map.get(d, :attributes) || %{})

            input =
              case d.insert do
                v when is_binary(v) -> {:string, Content.internal(v)}
                v -> embed_input(v)
              end

            {:insert, input, attrs}

          Map.has_key?(d, :delete) ->
            {:delete, d.delete}

          Map.has_key?(d, :retain) ->
            {:retain, d.retain, to_attrs(Map.get(d, :attributes) || %{})}

          true ->
            :noop
        end
      end)

    apply_ops(s, bid, ops)
  end

  def embed_input(v) do
    case Types.to_input(v) do
      {:any, a} -> {:embed, a}
      other -> other
    end
  end

  def apply_ops(s, bid, ops) do
    b = Store.branch(s, bid)
    pos = %{left: nil, right: b.start, index: 0, attrs: %{}, fmt?: true}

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
          if pos.index + n <= length(s, bid),
            do:
              s
              |> find_position(bid, pos.index + n)
              |> then(fn {s, p} -> {s, Map.put(p, :fmt?, true)} end),
            else: insert_format(s, bid, pos, n, attrs)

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

  def to_attrs(attrs) when is_map(attrs),
    do: Map.new(attrs, fn {k, v} -> {Kernel.to_string(k), Types.to_any!(v)} end)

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
    str = buf |> Enum.reverse() |> IO.iodata_to_binary() |> Content.to_utf8()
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
    str = buf |> Enum.reverse() |> IO.iodata_to_binary() |> Content.to_utf8()
    [{{:str, str}, attrs} | ops]
  end

  # ------------------------------------------------------------------ snapshots

  @doc "Port of yrs Text::diff_range (hi/lo are {sv, ds} snapshots; hi is required)."
  def diff_range(s, doc, bid, hi, lo) do
    s = %{s | txn: nil} |> Yex.Pure.Snapshot.split_by(hi) |> Yex.Pure.Snapshot.split_by(lo)
    b = Store.branch(s, bid)
    acc = %{attrs: %{}, buf: [], ychange: nil, ops: []}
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
      if seen(hi, it) or (lo != nil and seen(lo, it)) do
        case itm(it, :content) do
          {:string, u} ->
            acc =
              cond do
                hi == nil ->
                  acc

                not seen(hi, it) ->
                  %{diff_pack(acc) | ychange: {"removed", itm(it, :id)}}

                lo != nil and not seen(lo, it) ->
                  %{diff_pack(acc) | ychange: {"added", itm(it, :id)}}

                lo != nil and acc.ychange != nil ->
                  diff_pack(acc)

                true ->
                  acc
              end

            %{acc | buf: [u | acc.buf]}

          {:embed, v} ->
            acc = diff_pack(acc)
            %{acc | ops: [with_attrs(%{insert: Types.out_any(v)}, acc.attrs) | acc.ops]}

          {:type, _, _} ->
            acc = diff_pack(acc)

            %{
              acc
              | ops: [with_attrs(%{insert: Types.out_value(s, doc, it)}, acc.attrs) | acc.ops]
            }

          {:format, k, v} ->
            if seen(hi, it) do
              acc = diff_pack(acc)
              %{acc | attrs: update_attrs(acc.attrs, k, v)}
            else
              acc
            end

          _ ->
            acc
        end
      else
        acc
      end

    diff_loop(s, doc, itm(it, :right), hi, lo, acc)
  end

  defp diff_pack(%{buf: []} = acc), do: acc

  defp diff_pack(acc) do
    str = acc.buf |> Enum.reverse() |> IO.iodata_to_binary() |> Content.to_utf8()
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
  # yrs's Transaction::cleanup_fmt: a type where a format was inserted is cleaned whole;
  # around a deleted struct of another type that holds formats, repeated keys of the gap
  # it leaves are removed ("contextless").
  def cleanup_formatting(%Store{txn: t} = s) do
    whole =
      Enum.reduce(Map.get(t, :format_cleanup, []), MapSet.new(), fn id, acc ->
        case s.items do
          %{^id => itm(deleted: false, parent: p)} -> MapSet.put(acc, p)
          _ -> acc
        end
      end)

    {whole, gaps} =
      t.ds
      |> Enum.sort()
      |> Enum.reduce({whole, []}, fn {c, ranges}, acc ->
        Enum.reduce(ranges, acc, fn {k, l}, acc -> ds_walk(s, c, k, k + l, acc) end)
      end)

    s = gaps |> Enum.reverse() |> Enum.reduce(s, &cleanup_gap_contextless(&2, &1))
    Enum.reduce(whole, s, &cleanup_text_fmt(&2, &1))
  end

  defp ds_walk(_s, _c, k, stop, acc) when k >= stop, do: acc

  defp ds_walk(s, c, k, stop, {whole, gaps} = acc) do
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
            match?({:format, _, _}, itm(it, :content)) -> {MapSet.put(whole, p), gaps}
            true -> {whole, [id | gaps]}
          end

        ds_walk(s, c, sk + itm(it, :len), stop, acc)
    end
  end

  defp visible?(it), do: not itm(it, :deleted) and Store.countable?(it)

  defp cleanup_gap_contextless(s, id) do
    gap_back(s, gap_last(s, Store.item(s, id)), MapSet.new())
  end

  defp gap_last(s, it) do
    case itm(it, :right) do
      nil ->
        it

      r ->
        r = Store.item(s, r)
        if visible?(r), do: it, else: gap_last(s, r)
    end
  end

  defp gap_back(s, nil, _keys), do: s

  defp gap_back(s, it, keys) do
    if visible?(it) do
      s
    else
      {s, keys} =
        case it do
          itm(deleted: false, content: {:format, k, _}, id: id) ->
            if MapSet.member?(keys, k),
              do: {Store.delete(s, id), keys},
              else: {s, MapSet.put(keys, k)}

          _ ->
            {s, keys}
        end

      gap_back(s, itm(it, :left) && Store.item(s, itm(it, :left)), keys)
    end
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

    {s, start, sa, ca} =
      case it do
        itm(deleted: true) ->
          {s, start, sa, ca}

        itm(content: {:format, k, v}) ->
          {s, start, sa, update_attrs(ca, k, v)}

        _ ->
          {s, ca} = fmt_gap(s, start, e, sa, ca)
          {s, e, ca, ca}
      end

    text_fmt_loop(s, start, itm(it, :right), sa, ca)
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

          if Map.get(ef, k) != id or sv == v do
            # either overwritten or not needed: the attribute already held
            s = Store.delete(s, id)

            ca =
              if not reached and Map.get(ca, k) == v and sv != v,
                do: if(v == nil, do: Map.delete(ca, k), else: Map.put(ca, k, sv)),
                else: ca

            {s, ca}
          else
            {s, if(reached, do: ca, else: update_attrs(ca, k, v))}
          end

        _ ->
          {s, ca}
      end

    fmt_gap_clean(s, itm(it, :right), end_id, curr, reached, sa, ca, ef)
  end
end
