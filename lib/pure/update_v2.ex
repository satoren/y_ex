defmodule Yex.Pure.UpdateV2 do
  @moduledoc false
  # Yjs update format v2 (UpdateEncoderV2 / UpdateDecoderV2 with the lib0 column encoders).
  #
  # v2 updates are converted to and from v1: `to_v1/1` decodes the columns into the same
  # struct maps `Yex.Pure.Update.decode/1` returns and re-encodes them as v1, `from_v1/1`
  # does the opposite. Everything else (integration, merging, diffing) runs on v1.

  import Bitwise
  import Yex.Pure.Item
  alias Yex.Pure.{Lib0, Content, Native, Update, Store}

  # ================================================================== lib0 signed varint

  # returns {abs, negative?, rest}
  defp read_var_int_signed(<<b, rest::binary>>) do
    abs = b &&& 63
    neg = (b &&& 0x40) != 0

    if (b &&& 0x80) == 0 do
      {abs, neg, rest}
    else
      {more, rest} = read_rest(rest, 0, 0)
      {abs ||| more <<< 6, neg, rest}
    end
  end

  defp read_var_int_signed(<<>>), do: throw(:unexpected_end_of_buffer)

  defp read_rest(_, _, shift) when shift >= 70, do: throw(:invalid_var_int)

  defp read_rest(<<b, rest::binary>>, acc, shift) do
    acc = acc ||| (b &&& 127) <<< shift
    if (b &&& 0x80) == 0, do: {acc, rest}, else: read_rest(rest, acc, shift + 7)
  end

  defp read_rest(<<>>, _, _), do: throw(:unexpected_end_of_buffer)

  defp read_var_int(bin) do
    {abs, neg, rest} = read_var_int_signed(bin)
    {if(neg, do: -abs, else: abs), rest}
  end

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
    {bins, lens} = str_parts(strings, <<>>, [])

    <<Lib0.var_uint(byte_size(bins)) |> IO.iodata_to_binary()::binary, bins::binary,
      enc_uint_opt_rle(lens)::binary>>
  end

  defp str_parts([], bins, lens), do: {bins, :lists.reverse(lens)}

  defp str_parts([{b, l} | t], bins, lens),
    do: str_parts(t, <<bins::binary, b::binary>>, [l | lens])

  defp str_parts([b | t], bins, lens),
    do: str_parts(t, <<bins::binary, b::binary>>, [Content.len16(b) | lens])

  # ================================================================== encoder

  # The encoder state is one list holding `value, column` pairs, newest first: a push is two
  # conses instead of an update of a map of columns. `finish/1` splits it into columns.
  defp new_enc, do: []

  @compile {:inline, push: 3, rest: 2, left_id: 2, right_id: 2}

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
  defp split([], kc, cl, l, r, i, st, p, t, ln, rs), do: {kc, cl, l, r, i, st, p, t, ln, rs}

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
  def encode_state_as_update(%Store{} = s, remote_sv) do
    specs = Update.client_specs(s, remote_sv)

    ds = Update.store_ds_bin(s, true)

    native =
      if Update.few?(s, specs) do
        :fallback
      else
        wanted = Update.wanted(s, specs)
        Native.encode_store_v2(s.items, s.index, Update.native_specs(s, specs), ds, wanted)
      end

    case native do
      {:ok, bin} -> bin
      :fallback -> encode_state_as_update_elixir(s, specs, {:encoded, ds})
    end
  end

  @doc false
  # The Elixir encoder: the reference for the NIF, and its fallback.
  def encode_state_as_update_elixir(s, specs, ds) do
    clients =
      for {c, clock} <- specs, into: %{} do
        # entries are written as they come (see write_struct/2), without an extra pass
        structs = Store.client_entries_from(s, c, clock)

        {c, structs}
      end

    encode_decoded_elixir(clients, ds, true)
  end

  @doc "The store's delete set (v2) in one pass over it (see Store.reduce_ds/3)."
  def store_ds(s) do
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
    content =
      case itm(it, :content) do
        {:deleted} -> {:deleted}
        other -> elem(Content.split(other, off), 1)
      end

    %{
      item_struct(it, 0)
      | id: {c, k + off},
        len: itm(it, :len) - off,
        origin: {c, k + off - 1},
        content: content
    }
  end

  def encode_decoded(clients, ds, sorted \\ false) do
    list =
      clients
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)
      |> Enum.map(fn {c, structs} ->
        {c, if(sorted, do: structs, else: Enum.sort_by(structs, fn %{id: {_, k}} -> k end))}
      end)

    case Native.encode_decoded_v2(list, encode_ds(ds)) do
      {:ok, bin} -> bin
      :fallback -> encode_decoded_elixir(list, ds, true)
    end
  end

  @doc false
  def encode_decoded_elixir(clients, ds, sorted \\ false) do
    clients =
      clients
      |> Enum.reject(fn {_, l} -> l == [] end)
      |> Enum.sort_by(fn {c, _} -> -c end)

    e = new_enc() |> rest(Lib0.var_uint(length(clients)))

    e =
      Enum.reduce(clients, e, fn {c, structs}, e ->
        structs = if sorted, do: structs, else: Enum.sort_by(structs, fn %{id: {_, k}} -> k end)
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

  defp first_clock({:item, itm(id: {_, k}), off}), do: k + off
  defp first_clock({:skip, k, _len}), do: k
  defp first_clock(itm(id: {_, k})), do: k
  defp first_clock(%{id: {_, k}}), do: k

  # store entries and items are written as they are, without building a struct map
  defp write_struct(e, {:item, it, 0}), do: write_struct(e, it)
  defp write_struct(e, {:item, it, off}), do: write_struct(e, item_struct(it, off))
  defp write_struct(e, {:skip, _k, len}), do: e |> push(:info, 10) |> rest(Lib0.var_uint(len))

  defp write_struct(e, itm(content: {:gc}, len: len)), do: e |> push(:info, 0) |> push(:len, len)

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
    info =
      (Content.ref(content) &&& 0x1F) ||| if(origin, do: 0x80, else: 0) |||
        if(right_origin, do: 0x40, else: 0) ||| if(parent_sub, do: 0x20, else: 0)

    e = push(e, :info, info)
    e = if origin, do: left_id(e, origin), else: e
    e = if right_origin, do: right_id(e, right_origin), else: e

    e =
      if origin == nil and right_origin == nil do
        e =
          case parent do
            {:root, name} -> e |> push(:parent, 1) |> push(:str, name)
            {:id, id} -> e |> push(:parent, 0) |> left_id(id)
            {:item, id} -> e |> push(:parent, 0) |> left_id(id)
            nil -> e |> push(:parent, 1) |> push(:str, "")
          end

        if parent_sub, do: push(e, :str, parent_sub), else: e
      else
        e
      end

    write_content(e, content, len)
  end

  defp write_content(e, {:deleted}, len), do: push(e, :len, len)

  defp write_content(e, {:json, l}, _),
    do: Enum.reduce(l, push(e, :len, length(l)), fn v, e -> push(e, :str, json_str(v)) end)

  defp write_content(e, {:binary, b}, _), do: rest(e, Lib0.var_buf(b))
  # a string item's length is its UTF-16 length, so the string column need not recount it
  defp write_content(e, {:string, u}, len), do: push(e, :str, {Content.to_utf8(u), len})
  defp write_content(e, {:embed, v}, _), do: rest(e, Lib0.any(v))
  defp write_content(e, {:format, k, v}, _), do: e |> write_key(k) |> rest(Lib0.any(v))

  defp write_content(e, {:type, kind, tag}, _) do
    case kind do
      :xml_hook when tag == nil -> push(e, :type_ref, 5)
      k when k in [:xml_element, :xml_hook] -> e |> push(:type_ref, type_ref(k)) |> write_key(tag)
      :weak_link -> e |> push(:type_ref, 7) |> rest(tag)
      k -> push(e, :type_ref, type_ref(k))
    end
  end

  defp write_content(e, {:any, l}, _),
    do: Enum.reduce(l, push(e, :len, length(l)), fn v, e -> rest(e, Lib0.any(v)) end)

  defp write_content(e, {:any_chunks, _, _} = c, o),
    do: write_content(e, {:any, Content.values(c)}, o)

  defp write_content(e, {:doc, guid, opts}, _), do: e |> push(:str, guid) |> rest(Lib0.any(opts))
  defp write_content(_e, {:move, _}, _), do: throw(:move_not_supported_in_v2)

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
      |> Enum.sort_by(fn {c, _} -> -c end)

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

  @doc "v2 delete set bytes"
  def encode_ds(ds) do
    case Native.encode_ds(ds, [], true) do
      {:ok, bin} -> bin
      :fallback -> encode_ds_elixir(ds)
    end
  end

  @doc false
  def encode_ds_elixir(ds) do
    [io, :rest] = write_ds(new_enc(), ds)
    IO.iodata_to_binary(io)
  end

  # ================================================================== column decoders

  defp dec_rle(bin), do: %{t: :rle, bin: bin, s: nil, count: 0}
  defp dec_uint(bin), do: %{t: :uint, bin: bin, s: 0, count: 0}
  defp dec_diff(bin), do: %{t: :diff, bin: bin, s: 0, count: 0, diff: 0}

  defp col_read(%{t: :rle, count: 0, bin: bin} = d) do
    case bin do
      <<v, rest::binary>> ->
        {count, rest} =
          if rest == <<>>,
            do: {-1, rest},
            else: (fn {c, r} -> {c + 1, r} end).(Lib0.read_var_uint(rest))

        {v, %{d | s: v, count: count - 1, bin: rest}}

      <<>> ->
        throw(:unexpected_end_of_buffer)
    end
  end

  defp col_read(%{t: :rle} = d), do: {d.s, %{d | count: d.count - 1}}

  defp col_read(%{t: :uint, count: 0, bin: bin} = d) do
    {abs, neg, rest} = read_var_int_signed(bin)

    {count, rest} =
      if neg, do: (fn {c, r} -> {c + 2, r} end).(Lib0.read_var_uint(rest)), else: {1, rest}

    {abs, %{d | s: abs, count: count - 1, bin: rest}}
  end

  defp col_read(%{t: :uint} = d), do: {d.s, %{d | count: d.count - 1}}

  defp col_read(%{t: :diff, count: 0, bin: bin} = d) do
    {v, rest} = read_var_int(bin)
    has_count = (v &&& 1) == 1
    diff = Integer.floor_div(v, 2)

    {count, rest} =
      if has_count, do: (fn {c, r} -> {c + 2, r} end).(Lib0.read_var_uint(rest)), else: {1, rest}

    s = d.s + diff
    {s, %{d | s: s, diff: diff, count: count - 1, bin: rest}}
  end

  defp col_read(%{t: :diff} = d) do
    s = d.s + d.diff
    {s, %{d | s: s, count: d.count - 1}}
  end

  defp dec_strings(bin) do
    {str, rest} = Lib0.read_var_string(bin)
    %{t: :str, u: Content.internal(str), lens: dec_uint(rest)}
  end

  # takes the next string (its length is in UTF-16 units) off the column
  defp str_read(%{t: :str} = d) do
    {n, lens} = col_read(d.lens)
    {slice, rest} = Content.take16(d.u, n)
    {slice, %{d | u: rest, lens: lens}}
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

  defp consume(_d, _n),
    do: throw("payload exceeds the limit of elements allowed to be decoded")

  for col <- [:key_clock, :client, :left, :right, :info, :parent, :type_ref, :len] do
    defp rd(%{unquote(col) => c} = d, unquote(col)) do
      {v, c} = col_read(c)
      {v, %{d | unquote(col) => c}}
    end
  end

  defp rd_str(d) do
    {u, c} = str_read(d.str)
    {Content.to_utf8(u), %{d | str: c}}
  end

  defp rd_str16(d) do
    {u, c} = str_read(d.str)
    {u, %{d | str: c}}
  end

  defp rd_rest(d, fun) do
    {v, r} = fun.(d.rest)
    {v, %{d | rest: r}}
  end

  defp rd_left(d) do
    {c, d} = rd(d, :client)
    {k, d} = rd(d, :left)
    if k < 0, do: throw(:unexpected_value)
    {{c, k}, d}
  end

  defp rd_right(d) do
    {c, d} = rd(d, :client)
    {k, d} = rd(d, :right)
    if k < 0, do: throw(:unexpected_value)
    {{c, k}, d}
  end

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
  def decode(bin, known \\ "") do
    case Native.decode_v2(bin, known) do
      {:ok, decoded} -> decoded
      :fallback -> decode_elixir(bin, known)
    end
  end

  @doc false
  # The Elixir decoder: the reference for the NIF, and what runs when it falls back.
  def decode_elixir(bin, known \\ "") do
    d = new_dec(bin)
    {n, d} = rd_rest(d, &Lib0.read_var_uint/1)

    {clients, d} =
      Enum.reduce(1..n//1, {%{}, d}, fn _, {acc, d} ->
        {num, d} = rd_rest(d, &Lib0.read_var_uint/1)
        # each struct takes at least one element: reject an impossible count before building any
        _ = consume(d, num)
        {client, d} = rd(d, :client)
        {clock, d} = rd_rest(d, &Lib0.read_var_uint/1)
        {structs, d, _} = read_structs(d, num, client, clock, [])
        {Map.update(acc, client, structs, &(&1 ++ structs)), d}
      end)

    {ds, rest} = decode_ds(d.rest, known)
    {clients, ds, rest}
  end

  defp read_structs(d, 0, _c, clock, acc), do: {Enum.reverse(acc), d, clock}

  defp read_structs(d, n, client, clock, acc) do
    {info, d} = d |> consume(1) |> rd(:info)

    case info &&& 0x1F do
      0 ->
        {len, d} = rd(d, :len)

        read_structs(d, n - 1, client, Lib0.clock_end(clock, len), [
          %{kind: :gc, id: {client, clock}, len: len} | acc
        ])

      10 ->
        {len, d} = rd_rest(d, &Lib0.read_var_uint/1)

        read_structs(d, n - 1, client, Lib0.clock_end(clock, len), [
          %{kind: :skip, id: {client, clock}, len: len} | acc
        ])

      ref ->
        {origin, d} = if (info &&& 0x80) != 0, do: rd_left(d), else: {nil, d}
        {right_origin, d} = if (info &&& 0x40) != 0, do: rd_right(d), else: {nil, d}
        cant_copy = (info &&& 0xC0) == 0

        {parent, d} =
          if cant_copy do
            {is_key, d} = rd(d, :parent)

            if is_key == 1 do
              {name, d} = rd_str(d)
              {{:root, name}, d}
            else
              {id, d} = rd_left(d)
              {{:id, id}, d}
            end
          else
            {nil, d}
          end

        {parent_sub, d} = if cant_copy and (info &&& 0x20) != 0, do: rd_str(d), else: {nil, d}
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
    {{:binary, b}, 1, d}
  end

  defp read_content(d, 4) do
    {u, d} = rd_str16(d)
    {{:string, u}, Content.len16(u), d}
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

    case Map.get(@type_refs_rev, r, :undefined) do
      :xml_element ->
        {tag, d} = rd_key(d)
        {{:type, :xml_element, tag}, 1, d}

      :xml_hook ->
        {{:type, :xml_hook, nil}, 1, d}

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
      {client, r} = Lib0.read_var_uint(r)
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

  # as Yex.Pure.Update.decode_ds/2
  defp decode_ds(bin, known) do
    if known != "" and String.starts_with?(bin, known),
      do: {%{}, binary_part(bin, byte_size(known), byte_size(bin) - byte_size(known))},
      else: decode_ds(bin)
  end

  @doc "yrs StateVector::encode_v2: the v1 bytes behind the v2 framing (empty columns)."
  def encode_sv_framed(sv), do: new_enc() |> rest(Update.encode_sv(sv)) |> finish()

  def decode_sv_framed(bin) do
    d = new_dec(bin)
    {sv, rest} = Update.decode_sv(d.rest)
    if rest != <<>>, do: throw(:trailing_bytes)
    sv
  end

  @doc "v2 framing around raw rest bytes plus strings for the string column (sync messages)."
  def frame(rest_io, strs \\ []) do
    e = Enum.reduce(strs, new_enc(), &push(&2, :str, &1))
    e |> rest(rest_io) |> finish()
  end

  def unframe(bin) do
    d = new_dec(bin)
    {d.rest, d}
  end

  def next_string(d), do: rd_str(d)

  @doc "Converts a v2 update to v1."
  def to_v1(v2) when is_binary(v2) do
    {clients, ds, _rest} = decode(v2)
    Update.encode_decoded(clients, ds)
  end
end
