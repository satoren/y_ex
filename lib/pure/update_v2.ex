defmodule Yex.Pure.UpdateV2 do
  @moduledoc false
  # Yjs update format v2 (UpdateEncoderV2 / UpdateDecoderV2 with the lib0 column encoders).
  #
  # `decode/1` reads the columns into the struct maps `Yex.Pure.Update.decode/1` returns,
  # `from_v1/1` converts a v1 update.

  import Bitwise
  import Yex.Pure.Item
  alias Yex.Pure.{Lib0, Content, Update, Store}

  # ================================================================== lib0 signed varint

  # returns {abs, negative?, rest}
  # (up to four bytes in one match: clocks are rarely more apart)
  defp read_var_int_signed(<<0::1, neg::1, a::6, rest::binary>>), do: {a, neg == 1, rest}

  defp read_var_int_signed(<<1::1, neg::1, a::6, 0::1, b::7, rest::binary>>),
    do: {a ||| b <<< 6, neg == 1, rest}

  defp read_var_int_signed(<<1::1, neg::1, a::6, 1::1, b::7, 0::1, c::7, rest::binary>>),
    do: {a ||| b <<< 6 ||| c <<< 13, neg == 1, rest}

  defp read_var_int_signed(
         <<1::1, neg::1, a::6, 1::1, b::7, 1::1, c::7, 0::1, d::7, rest::binary>>
       ),
       do: {a ||| b <<< 6 ||| c <<< 13 ||| d <<< 20, neg == 1, rest}

  defp read_var_int_signed(<<1::1, neg::1, a::6, rest::binary>>) do
    {more, rest} = read_rest(rest, 0, 0)
    {a ||| more <<< 6, neg == 1, rest}
  end

  defp read_var_int_signed(<<>>), do: throw(:unexpected_end_of_buffer)

  defp read_rest(_, _, shift) when shift >= 70, do: throw(:invalid_var_int)

  defp read_rest(<<b, rest::binary>>, acc, shift) do
    acc = acc ||| (b &&& 127) <<< shift
    if (b &&& 0x80) == 0, do: {acc, rest}, else: read_rest(rest, acc, shift + 7)
  end

  defp read_rest(<<>>, _, _), do: throw(:unexpected_end_of_buffer)

  # ================================================================== column encoders

  # Each encoder writes straight into one binary, in the order of `values`.

  defp enc_rle([]), do: <<>>
  defp enc_rle([v | t]), do: enc_rle(t, v, 1, <<v>>)

  defp enc_rle([v | t], v, count, out), do: enc_rle(t, v, count + 1, out)

  defp enc_rle([v | t], _last, count, out),
    do: enc_rle(t, v, 1, <<Update.put_uint(out, count - 1)::binary, v>>)

  # the last run's count is not written
  defp enc_rle([], _last, _count, out), do: out

  defp enc_uint_opt_rle(values), do: enc_uint(values, 0, 0, <<>>)

  defp enc_uint([v | t], v, count, out), do: enc_uint(t, v, count + 1, out)
  defp enc_uint([v | t], s, count, out), do: enc_uint(t, v, 1, flush_uint(out, s, count))
  defp enc_uint([], s, count, out), do: flush_uint(out, s, count)

  defp flush_uint(out, _s, 0), do: out
  defp flush_uint(out, s, 1), do: put_int(out, s, 0)
  defp flush_uint(out, s, count), do: out |> put_int(s, 0x40) |> Update.put_uint(count - 2)

  defp enc_int_diff_opt_rle(values), do: enc_diff(values, 0, 0, 0, <<>>)

  defp enc_diff([v | t], s, count, diff, out) when count > 0 and diff == v - s,
    do: enc_diff(t, v, count + 1, diff, out)

  defp enc_diff([v | t], s, count, diff, out),
    do: enc_diff(t, v, 1, v - s, flush_diff(out, count, diff))

  defp enc_diff([], _s, count, diff, out), do: flush_diff(out, count, diff)

  defp flush_diff(out, 0, _), do: out
  defp flush_diff(out, 1, diff), do: put_signed(out, diff * 2)

  defp flush_diff(out, count, diff),
    do: out |> put_signed(diff * 2 + 1) |> Update.put_uint(count - 2)

  defp put_signed(out, v) when v < 0, do: put_int(out, -v, 0x40)
  defp put_signed(out, v), do: put_int(out, v, 0)

  # lib0 var int: sign bit 0x40 in the first byte, which holds 6 bits of the value
  defp put_int(out, abs, sign) when abs < 64, do: <<out::binary, sign ||| abs>>

  defp put_int(out, abs, sign),
    do: put_rest(<<out::binary, 0x80 ||| sign ||| (abs &&& 63)>>, abs >>> 6)

  defp put_rest(out, n) when n < 128, do: <<out::binary, n>>
  defp put_rest(out, n), do: put_rest(<<out::binary, 0x80 ||| (n &&& 127)>>, n >>> 7)

  # strings: utf8 binaries
  defp enc_strings(strings) do
    {bins, lens} = str_parts(strings, <<>>, 0, 0, <<>>)

    <<Lib0.var_uint(byte_size(bins)) |> IO.iodata_to_binary()::binary, bins::binary,
      lens::binary>>
  end

  # The strings one after another, and their lengths as enc_uint/4 writes them, which has
  # written `out` and is at `count` times the length `s`.
  defp str_parts([], bins, s, count, out), do: {bins, flush_uint(out, s, count)}

  defp str_parts([v | t], bins, s, count, out) do
    bin = str_bin(v)
    bins = <<bins::binary, bin::binary>>

    case str_len(v) do
      ^s -> str_parts(t, bins, s, count + 1, out)
      len -> str_parts(t, bins, len, 1, flush_uint(out, s, count))
    end
  end

  # (the length of an item is that of its string)
  defp str_bin(itm(content: b)), do: b
  defp str_bin({b, _}), do: b
  defp str_bin(b), do: b

  defp str_len(itm(len: l)), do: l
  defp str_len({_, l}), do: l
  defp str_len(b), do: Content.len16(b)

  # ================================================================== encoder

  # The encoder state is one list holding `value, column` pairs, newest first: a push is two
  # conses instead of an update of a map of columns. `finish/1` splits it into columns.
  # The items there are most of (see write_struct/2) are one push, `item, :item`, instead of
  # one for each of their values: that is most of the garbage that encoding makes.
  defp new_enc, do: []

  @compile {:inline, push: 3, rest: 2, left_id: 2, right_id: 2}
  @compile {:inline, push_parent: 2, push_key: 2, read_parent: 2}

  defp push(e, col, v), do: [v, col | e]
  defp rest(e, io), do: [io, :rest | e]

  defp finish(e) do
    {kc, client, left, right, info, str, parent, type_ref, len, rest} =
      split(e, [], [], [], [], [], [], [], [], [], [])

    IO.iodata_to_binary([
      0,
      Lib0.var_buf(enc_int_diff_opt_rle(key_clocks(kc))),
      Lib0.var_buf(enc_uint_opt_rle(client)),
      Lib0.var_buf(enc_int_diff_opt_rle(left)),
      Lib0.var_buf(enc_int_diff_opt_rle(right)),
      Lib0.var_buf(enc_rle(info)),
      Lib0.var_buf(enc_strings(str)),
      Lib0.var_buf(enc_rle(parent)),
      Lib0.var_buf(enc_uint_opt_rle(type_ref)),
      Lib0.var_buf(enc_uint_opt_rle(len)),
      rest
    ])
  end

  # walking the newest-first list and prepending leaves every column in write order
  # (ten columns in progress: held in a tuple they would be copied for every value)
  # credo:disable-for-lines:58 Credo.Check.Refactor.FunctionArity
  defp split([], kc, cl, l, r, i, st, p, t, ln, rs), do: {kc, cl, l, r, i, st, p, t, ln, rs}

  defp split([it, :item | e], kc, cl, l, r, i, st, p, t, ln, rs) do
    itm(origin: {c, k} = o, right_origin: {rc, rk} = ro, content: content) = it
    i = [Update.info(Content.ref(content), o, ro, itm(it, :parent_sub)) | i]
    cl = [c, rc | cl]

    if is_binary(content),
      do: split(e, kc, cl, [k | l], [rk | r], i, [it | st], p, t, ln, rs),
      else: split(e, kc, cl, [k | l], [rk | r], i, st, p, t, [itm(it, :len) | ln], rs)
  end

  defp split([v, :info | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, [v | i], st, p, t, ln, rs)

  defp split([v, :client | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, [v | cl], l, r, i, st, p, t, ln, rs)

  defp split([v, :left | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, [v | l], r, i, st, p, t, ln, rs)

  defp split([v, :right | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, [v | r], i, st, p, t, ln, rs)

  defp split([v, :len | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, i, st, p, t, [v | ln], rs)

  defp split([v, :str | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, i, [v | st], p, t, ln, rs)

  defp split([v, :rest | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, i, st, p, t, ln, [v | rs])

  defp split([v, :parent | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, i, st, [v | p], t, ln, rs)

  defp split([v, :type_ref | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, kc, cl, l, r, i, st, p, [v | t], ln, rs)

  defp split([v, :key_clock | e], kc, cl, l, r, i, st, p, t, ln, rs),
    do: split(e, [v | kc], cl, l, r, i, st, p, t, ln, rs)

  # every key is written as a new one, so the key clocks count up from 0
  defp key_clocks([]), do: []
  defp key_clocks(kc), do: Enum.to_list(0..(length(kc) - 1))

  defp write_key(e, key), do: e |> push(:key_clock, :next) |> push(:str, key)
  defp left_id(e, {c, k}), do: e |> push(:client, c) |> push(:left, k)
  defp right_id(e, {c, k}), do: e |> push(:client, c) |> push(:right, k)

  @doc "Converts a v1 update to v2."
  def from_v1(v1) when is_binary(v1) do
    {clients, ds, _rest} = Update.decode_exact(v1)
    encode_decoded(clients, ds)
  end

  @doc "Encodes the structs newer than `remote_sv` plus the delete set, straight from the store."
  def encode_state_as_update(%Store{pending: nil, pending_ds: nil} = s, remote_sv) do
    specs = Update.client_specs(s, remote_sv)

    clients =
      for {c, clock} <- specs, into: %{} do
        # entries are written as they come (see write_struct/2), without an extra pass
        structs = Store.client_entries_from(s, c, clock)

        {c, structs}
      end

    encode_decoded(clients, {:encoded, store_ds(s)}, true)
  end

  # with something waiting for missing structs (see Update.encode_state_as_update/2). Not by
  # way of v1, whose embeds and formats are JSON: that has no binaries, undefined or NaN.
  def encode_state_as_update(%Store{} = s, remote_sv) do
    structs =
      Map.new(Update.client_specs(s, remote_sv), fn {c, clock} ->
        [{it, off} | items] = Store.client_entries_from(s, c, clock)
        {c, [item_struct(it, off) | Enum.map(items, &item_struct(&1, 0))]}
      end)

    {structs, ds} = Update.add_waiting(s, remote_sv, structs, Store.ds_from_store(s))
    encode_decoded(structs, ds)
  end

  # The store's delete set in one pass over it (see Store.reduce_ds/3).
  defp store_ds(s) do
    entries =
      Store.reduce_ds(s, fn _ -> {<<>>, 0} end, fn {bin, cur}, k, l ->
        {bin |> Update.put_uint(k - cur) |> Update.put_uint(l - 1), k + l}
      end)

    Enum.reduce(entries, Update.put_uint(<<>>, length(entries)), fn {c, n, {bin, _}}, acc ->
      <<acc |> Update.put_uint(c) |> Update.put_uint(n)::binary, bin::binary>>
    end)
  end

  defp item_struct(itm(content: {:gc}, id: {c, k}, len: len), off),
    do: %{kind: :gc, id: {c, k + off}, len: len - off}

  defp item_struct(it, 0) do
    %{
      kind: :item,
      id: itm(it, :id),
      len: itm(it, :len),
      origin: itm(it, :origin),
      right_origin: itm(it, :right_origin),
      parent: itm(it, :parent),
      parent_sub: itm(it, :parent_sub),
      content: itm(it, :content)
    }
  end

  defp item_struct(itm(id: {c, k}) = it, off) do
    content = Content.tail(itm(it, :content), off, itm(it, :len))

    %{
      item_struct(it, 0)
      | id: {c, k + off},
        len: itm(it, :len) - off,
        origin: {c, k + off - 1},
        content: content
    }
  end

  def encode_decoded(clients, ds, sorted \\ false) do
    # (the store has no gaps or overlaps)
    clients = if sorted, do: clients, else: Update.tile(clients)

    clients =
      clients
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    e = new_enc() |> rest(Lib0.var_uint(length(clients)))

    e =
      Enum.reduce(clients, e, fn {c, structs}, e ->
        k0 = first_clock(hd(structs))

        e =
          e
          |> rest(Lib0.var_uint(length(structs)))
          |> push(:client, c)
          |> rest(Lib0.var_uint(k0))

        Enum.reduce(structs, e, &write_struct(&2, &1))
      end)

    e |> write_ds(ds) |> finish()
  end

  defp first_clock({itm(id: {_, k}), off}), do: k + off
  defp first_clock(itm(id: {_, k})), do: k
  defp first_clock(%{id: {_, k}}), do: k

  # store entries and items are written as they are, without building a struct map
  defp write_struct(e, {it, 0}), do: write_struct(e, it)
  defp write_struct(e, {it, off}), do: write_struct(e, item_struct(it, off))

  defp write_struct(e, itm(content: {:gc}, len: len)), do: e |> push(:info, 0) |> push(:len, len)

  defp write_struct(e, itm(origin: o, right_origin: ro, content: content) = it)
       when o != nil and ro != nil and (is_binary(content) or content == {:deleted}),
       do: push(e, :item, it)

  defp write_struct(e, itm() = it) do
    write_fields(
      e,
      itm(it, :origin),
      itm(it, :right_origin),
      itm(it, :parent),
      itm(it, :parent_sub),
      itm(it, :content),
      itm(it, :len)
    )
  end

  defp write_struct(e, %{kind: :gc, len: len}), do: e |> push(:info, 0) |> push(:len, len)

  defp write_struct(e, %{kind: :skip, len: len}),
    do: e |> push(:info, 10) |> rest(Lib0.var_uint(len))

  defp write_struct(e, st),
    do: write_fields(e, st.origin, st.right_origin, st.parent, st.parent_sub, st.content, st.len)

  defp write_fields(e, origin, right_origin, parent, parent_sub, content, len) do
    e = push(e, :info, Update.info(Content.ref(content), origin, right_origin, parent_sub))
    e = if origin, do: left_id(e, origin), else: e
    e = if right_origin, do: right_id(e, right_origin), else: e
    e = if origin || right_origin, do: e, else: e |> push_parent(parent) |> push_key(parent_sub)
    write_content(e, content, len)
  end

  defp push_parent(e, {:root, name}), do: e |> push(:parent, 1) |> push(:str, name)
  defp push_parent(e, {_, id}), do: e |> push(:parent, 0) |> left_id(id)
  defp push_parent(e, nil), do: e |> push(:parent, 1) |> push(:str, "")

  defp push_key(e, nil), do: e
  defp push_key(e, key), do: push(e, :str, key)

  defp write_content(e, {:deleted}, len), do: push(e, :len, len)

  defp write_content(e, {:json, l}, _),
    do: Enum.reduce(l, push(e, :len, length(l)), fn v, e -> push(e, :str, json_str(v)) end)

  defp write_content(e, {:binary, b}, _), do: rest(e, Lib0.var_buf(b))
  # a string item's length is its UTF-16 length, so the string column need not recount it
  defp write_content(e, u, len) when is_binary(u), do: push(e, :str, {u, len})
  defp write_content(e, {:embed, v}, _), do: rest(e, Lib0.any(v))
  defp write_content(e, {:format, k, v}, _), do: e |> write_key(k) |> rest(Lib0.any(v))

  defp write_content(e, {:type, kind, tag}, _) do
    case kind do
      k when k in [:xml_element, :xml_hook] -> e |> push(:type_ref, type_ref(k)) |> write_key(tag)
      :weak_link -> e |> push(:type_ref, 7) |> rest(tag)
      k -> push(e, :type_ref, type_ref(k))
    end
  end

  defp write_content(e, {:any, l}, _),
    do: Enum.reduce(l, push(e, :len, length(l)), fn v, e -> rest(e, Lib0.any(v)) end)

  defp write_content(e, {:json_chunks, _, _} = c, o),
    do: write_content(e, {:json, Content.values(c)}, o)

  defp write_content(e, {:any_chunks, _, _} = c, o),
    do: write_content(e, {:any, Content.values(c)}, o)

  defp write_content(e, {:doc, guid, opts}, _), do: e |> push(:str, guid) |> rest(Lib0.any(opts))

  @type_refs %{
    array: 0,
    map: 1,
    text: 2,
    xml_element: 3,
    xml_fragment: 4,
    xml_hook: 5,
    xml_text: 6,
    weak_link: 7,
    undefined: 15
  }
  @type_refs_rev Map.new(@type_refs, fn {k, v} -> {v, k} end)
  defp type_ref(k), do: Map.get(@type_refs, k, 15)

  defp json_str(:undefined), do: "undefined"
  defp json_str(v), do: Content.json_encode(v)

  defp write_ds(e, {:encoded, bin}), do: rest(e, bin)

  defp write_ds(e, ds) do
    entries =
      ds
      |> Enum.map(fn {c, r} -> {c, Store.merge_ranges(r)} end)
      |> Enum.reject(fn {_, r} -> r == [] end)
      # the highest client first, as Yjs writes them
      |> Enum.sort(:desc)

    rest(e, [
      Lib0.var_uint(length(entries)),
      Enum.map(entries, fn {c, ranges} ->
        {body, _} =
          Enum.map_reduce(ranges, 0, fn {k, l}, cur ->
            {[Lib0.var_uint(k - cur), Lib0.var_uint(l - 1)], k + l}
          end)

        [Lib0.var_uint(c), Lib0.var_uint(length(ranges)), body]
      end)
    ])
  end

  # ================================================================== column decoders

  # A column is a tuple: what is left of it, the last value, and how many more times that (or
  # its difference to the one before) comes. Every value read makes a new one, so it is small.
  defp dec_rle(bin), do: {bin, nil, 0}
  defp dec_uint(bin), do: {bin, 0, 0}
  defp dec_diff(bin), do: {bin, 0, 0, 0}

  defp rle_read({<<v>>, _, 0}), do: {v, {<<>>, v, -1}}

  defp rle_read({<<v, rest::binary>>, _, 0}) do
    {count, rest} = Lib0.read_var_uint(rest)
    {v, {rest, v, count}}
  end

  defp rle_read({<<>>, _, 0}), do: throw(:unexpected_end_of_buffer)
  defp rle_read({bin, v, count}), do: {v, {bin, v, count - 1}}

  defp uint_read({bin, _, 0}) do
    case read_var_int_signed(bin) do
      {v, false, rest} ->
        {v, {rest, v, 0}}

      {v, true, rest} ->
        {count, rest} = Lib0.read_var_uint(rest)
        {v, {rest, v, count + 1}}
    end
  end

  defp uint_read({bin, v, count}), do: {v, {bin, v, count - 1}}

  defp diff_read({bin, last, 0, _diff}) do
    {abs, neg, rest} = read_var_int_signed(bin)
    # the lowest bit says whether a count follows
    n = if neg, do: -abs, else: abs
    diff = n >>> 1
    v = last + diff

    if (n &&& 1) == 1 do
      {count, rest} = Lib0.read_var_uint(rest)
      {v, {rest, v, count + 1, diff}}
    else
      {v, {rest, v, 0, diff}}
    end
  end

  defp diff_read({bin, last, count, diff}) do
    v = last + diff
    {v, {bin, v, count - 1, diff}}
  end

  # the strings as one, and the column of their lengths
  defp dec_strings(bin) do
    {str, rest} = Lib0.read_text(bin)
    {str, dec_uint(rest)}
  end

  # ================================================================== decoder

  # The columns are run-length encoded, so a few bytes can describe billions of structs.
  # A payload may decode to this many elements (structs and JSON values), the default
  # limit of yrs.
  @element_limit 100_000
  @elements_per_byte 16

  defp new_dec(bin) do
    {_feature, r} = Lib0.read_var_uint(bin)
    {kc, r} = Lib0.read_var_buf(r)
    {cl, r} = Lib0.read_var_buf(r)
    {lc, r} = Lib0.read_var_buf(r)
    {rc, r} = Lib0.read_var_buf(r)
    {inf, r} = Lib0.read_var_buf(r)
    {st, r} = Lib0.read_var_buf(r)
    {pi, r} = Lib0.read_var_buf(r)
    {tr, r} = Lib0.read_var_buf(r)
    {ln, r} = Lib0.read_var_buf(r)

    %{
      key_clock: dec_diff(kc),
      client: dec_uint(cl),
      left: dec_diff(lc),
      right: dec_diff(rc),
      info: dec_rle(inf),
      str: dec_strings(st),
      parent: dec_rle(pi),
      type_ref: dec_uint(tr),
      len: dec_uint(ln),
      keys: %{},
      rest: r,
      elements: @element_limit + @elements_per_byte * byte_size(bin)
    }
  end

  # takes `n` elements off the budget
  defp consume(%{elements: left} = d, n) when n <= left, do: %{d | elements: left - n}

  defp consume(_d, _n), do: too_many()

  defp too_many, do: throw("payload exceeds the limit of elements allowed to be decoded")

  for {col, read} <- [
        key_clock: :diff_read,
        client: :uint_read,
        parent: :rle_read,
        type_ref: :uint_read,
        len: :uint_read
      ] do
    defp rd(%{unquote(col) => c} = d, unquote(col)) do
      {v, c} = unquote(read)(c)
      {v, %{d | unquote(col) => c}}
    end
  end

  # takes the next string (its length is in UTF-16 units) off the column
  defp rd_str(%{str: {str, lens}} = d) do
    {n, lens} = uint_read(lens)
    {u, str} = Content.take16(str, n)
    {Lib0.own(u), %{d | str: {str, lens}}}
  end

  defp rd_rest(d, fun) do
    {v, r} = fun.(d.rest)
    {v, %{d | rest: r}}
  end

  defp rd_client(d) do
    {c, d} = rd(d, :client)
    {Lib0.check_client!(c), d}
  end

  # an id from the column of clients and one of clocks: `{id, clients, clocks}`
  defp read_id(clients, clocks) do
    {c, clients} = uint_read(clients)
    Lib0.check_client!(c)
    {k, clocks} = diff_read(clocks)
    if k < 0, do: throw(:unexpected_value)
    {{c, k}, clients, clocks}
  end

  defp read_id(false, clients, clocks), do: {nil, clients, clocks}
  defp read_id(true, clients, clocks), do: read_id(clients, clocks)

  defp rd_key(d) do
    {kc, d} = rd(d, :key_clock)

    case d.keys do
      %{^kc => key} ->
        {key, d}

      keys ->
        {key, d} = rd_str(d)
        {key, %{d | keys: Map.put(keys, map_size(keys), key)}}
    end
  end

  @doc "Decodes a v2 update into {structs_by_client, delete_set, rest}. Throws on bad input."
  def decode(bin) do
    d = new_dec(bin)
    {n, d} = rd_rest(d, &Lib0.read_var_uint/1)

    {clients, d} =
      Enum.reduce(1..n//1, {%{}, d}, fn _, {acc, d} ->
        {num, d} = rd_rest(d, &Lib0.read_var_uint/1)
        # each struct takes at least one element: reject an impossible count before building any
        _ = consume(d, num)
        {client, d} = rd_client(d)
        {clock, d} = rd_rest(d, &Lib0.read_var_uint/1)
        {structs, d, _} = read_structs(d, num, client, clock, [])
        {Map.update(acc, client, structs, &(&1 ++ structs)), d}
      end)

    {ds, rest} = decode_ds(d.rest)
    {clients, ds, rest}
  end

  defp read_structs(d, 0, _c, clock, acc), do: {Enum.reverse(acc), d, clock}

  defp read_structs(%{elements: left}, _n, _client, _clock, _acc) when left < 1, do: too_many()

  # (`d` is large: what a struct takes from several columns goes back there at once)
  defp read_structs(%{elements: left, info: infos} = d, n, client, clock, acc) do
    {info, infos} = rle_read(infos)

    case info &&& 0x1F do
      0 ->
        {len, d} = rd(%{d | elements: left - 1, info: infos}, :len)

        read_structs(d, n - 1, client, Lib0.clock_end(clock, len), [
          %{kind: :gc, id: {client, clock}, len: len} | acc
        ])

      10 ->
        {len, rest} = Lib0.read_var_uint(d.rest)
        d = %{d | elements: left - 1, info: infos, rest: rest}

        read_structs(d, n - 1, client, Lib0.clock_end(clock, len), [
          %{kind: :skip, id: {client, clock}, len: len} | acc
        ])

      ref ->
        {origin, clients, lefts} = read_id((info &&& 0x80) != 0, d.client, d.left)
        {right_origin, clients, rights} = read_id((info &&& 0x40) != 0, clients, d.right)

        d = %{
          d
          | elements: left - 1,
            info: infos,
            client: clients,
            left: lefts,
            right: rights
        }

        {parent, d} = read_parent(d, info)
        {parent_sub, d} = if (info &&& 0xE0) == 0x20, do: rd_str(d), else: {nil, d}
        {content, len, d} = read_content(d, ref)

        st = %{
          kind: :item,
          id: {client, clock},
          len: len,
          origin: origin,
          right_origin: right_origin,
          parent: parent,
          parent_sub: parent_sub,
          content: content
        }

        read_structs(d, n - 1, client, Lib0.clock_end(clock, len), [st | acc])
    end
  end

  # a struct with an origin gets its parent (and key) from there
  defp read_parent(d, info) when (info &&& 0xC0) != 0, do: {nil, d}

  defp read_parent(d, _info) do
    case rd(d, :parent) do
      {1, d} ->
        {name, d} = rd_str(d)
        {{:root, name}, d}

      {_, d} ->
        {id, clients, lefts} = read_id(d.client, d.left)
        {{:id, id}, %{d | client: clients, left: lefts}}
    end
  end

  defp read_content(d, 1) do
    {len, d} = rd(d, :len)
    {{:deleted}, len, d}
  end

  defp read_content(d, 2) do
    {n, d} = rd(d, :len)
    d = consume(d, n)

    {l, d} =
      Enum.map_reduce(1..n//1, d, fn _, d ->
        {s, d} = rd_str(d)
        {if(s == "undefined", do: :undefined, else: Content.json_decode(s)), d}
      end)

    {{:json, l}, n, d}
  end

  defp read_content(d, 3) do
    {b, d} = rd_rest(d, &Lib0.read_var_buf/1)
    {{:binary, Lib0.own(b)}, 1, d}
  end

  defp read_content(d, 4) do
    {u, d} = rd_str(d)
    {u, Content.len16(u), d}
  end

  defp read_content(d, 5) do
    {v, d} = rd_rest(d, &Lib0.read_any/1)
    {{:embed, v}, 1, d}
  end

  defp read_content(d, 6) do
    {k, d} = rd_key(d)
    {v, d} = rd_rest(d, &Lib0.read_any/1)
    {{:format, k, v}, 1, d}
  end

  defp read_content(d, 7) do
    {r, d} = rd(d, :type_ref)

    case Map.get(@type_refs_rev, r) || throw(:unexpected_value) do
      k when k in [:xml_element, :xml_hook] ->
        {tag, d} = rd_key(d)
        {{:type, k, tag}, 1, d}

      :weak_link ->
        {raw, rest} = Content.read_weak_source_raw(d.rest)
        {{:type, :weak_link, raw}, 1, %{d | rest: rest}}

      kind ->
        {{:type, kind, nil}, 1, d}
    end
  end

  defp read_content(d, 8) do
    {n, d} = rd(d, :len)
    {l, d} = Enum.map_reduce(1..n//1, d, fn _, d -> rd_rest(d, &Lib0.read_any/1) end)
    {{:any, l}, n, d}
  end

  defp read_content(d, 9) do
    {guid, d} = rd_str(d)
    {opts, d} = rd_rest(d, &Lib0.read_any/1)
    {{:doc, guid, opts}, 1, d}
  end

  defp read_content(_d, ref), do: throw({:unsupported_content, ref})

  @doc "Decodes a v2 delete set (from the rest buffer)."
  def decode_ds(bin) do
    {n, rest} = Lib0.read_var_uint(bin)

    Enum.reduce(1..n//1, {%{}, rest}, fn _, {acc, r} ->
      {client, r} = Lib0.read_client(r)
      {m, r} = Lib0.read_var_uint(r)

      {ranges, r, _} =
        Enum.reduce(1..m//1, {[], r, 0}, fn _, {l, r, cur} ->
          {diff, r} = Lib0.read_var_uint(r)
          {len1, r} = Lib0.read_var_uint(r)
          k = cur + diff
          len = len1 + 1
          {[{k, len} | l], r, Lib0.clock_end(k, len)}
        end)

      {Map.update(acc, client, Enum.reverse(ranges), &(&1 ++ Enum.reverse(ranges))), r}
    end)
  end

  @doc "yrs StateVector::encode_v2: the v1 bytes behind the v2 framing (empty columns)."
  def encode_sv_framed(sv), do: new_enc() |> rest(Update.encode_sv(sv)) |> finish()

  def decode_sv_framed(bin) do
    d = new_dec(bin)
    {sv, _rest} = Update.decode_sv(d.rest)
    sv
  end

  @doc "v2 framing around raw rest bytes plus strings for the string column."
  def frame(rest_io, strs \\ []) do
    e = Enum.reduce(strs, new_enc(), &push(&2, :str, &1))
    e |> rest(rest_io) |> finish()
  end

  @doc "Undoes `frame/2`: `{rest bytes, what next_string/1 reads}`."
  def unframe(bin) do
    d = new_dec(bin)
    {d.rest, d}
  end

  def next_string(d), do: rd_str(d)
end
