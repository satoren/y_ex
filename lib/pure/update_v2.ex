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

  defp var_int_signed(abs, neg) do
    first = if(abs > 63, do: 0x80, else: 0) ||| if(neg, do: 0x40, else: 0) ||| (abs &&& 63)
    [first | var_rest(abs >>> 6)]
  end

  defp var_rest(0), do: []
  defp var_rest(n) when n > 127, do: [0x80 ||| (n &&& 127) | var_rest(n >>> 7)]
  defp var_rest(n), do: [n]

  defp var_int(v) when v < 0, do: var_int_signed(-v, true)
  defp var_int(v), do: var_int_signed(v, false)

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

  defp enc_rle(values) do
    {out, last, count} =
      Enum.reduce(values, {[], nil, 0}, fn v, {out, last, count} ->
        cond do
          count > 0 and v == last -> {out, last, count + 1}
          count > 0 -> {[<<v>>, Lib0.var_uint(count - 1) | out], v, 1}
          true -> {[<<v>> | out], v, 1}
        end
      end)

    _ = {last, count}
    out |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp enc_uint_opt_rle(values) do
    {out, s, count} =
      Enum.reduce(values, {[], 0, 0}, fn v, {out, s, count} ->
        if v == s, do: {out, s, count + 1}, else: {flush_uint(out, s, count), v, 1}
      end)

    flush_uint(out, s, count) |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp flush_uint(out, _s, 0), do: out
  defp flush_uint(out, s, 1), do: [var_int_signed(s, false) | out]
  defp flush_uint(out, s, count), do: [Lib0.var_uint(count - 2), var_int_signed(s, true) | out]

  defp enc_int_diff_opt_rle(values) do
    {out, _s, count, diff} =
      Enum.reduce(values, {[], 0, 0, 0}, fn v, {out, s, count, diff} ->
        if count > 0 and diff == v - s,
          do: {out, v, count + 1, diff},
          else: {flush_diff(out, count, diff), v, 1, v - s}
      end)

    flush_diff(out, count, diff) |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp flush_diff(out, 0, _), do: out
  defp flush_diff(out, 1, diff), do: [var_int(diff * 2) | out]
  defp flush_diff(out, count, diff), do: [Lib0.var_uint(count - 2), var_int(diff * 2 + 1) | out]

  # strings: utf8 binaries
  defp enc_strings(strings) do
    joined = IO.iodata_to_binary(strings)
    lens = Enum.map(strings, &Content.len16/1)
    IO.iodata_to_binary([Lib0.var_string(joined), enc_uint_opt_rle(lens)])
  end

  # ================================================================== encoder

  defp new_enc do
    %{
      key_clock: [],
      client: [],
      left: [],
      right: [],
      info: [],
      str: [],
      parent: [],
      type_ref: [],
      len: [],
      rest: [],
      keys: 0
    }
  end

  # one clause per column: a literal-key map update is much cheaper than Map.update!/3
  for col <- [:key_clock, :client, :left, :right, :info, :str, :parent, :type_ref, :len] do
    defp push(%{unquote(col) => l} = e, unquote(col), v), do: %{e | unquote(col) => [v | l]}
  end

  defp rest(e, io), do: %{e | rest: [io | e.rest]}

  defp finish(e) do
    r = fn col -> Enum.reverse(Map.fetch!(e, col)) end

    IO.iodata_to_binary([
      0,
      Lib0.var_buf(enc_int_diff_opt_rle(r.(:key_clock))),
      Lib0.var_buf(enc_uint_opt_rle(r.(:client))),
      Lib0.var_buf(enc_int_diff_opt_rle(r.(:left))),
      Lib0.var_buf(enc_int_diff_opt_rle(r.(:right))),
      Lib0.var_buf(enc_rle(r.(:info))),
      Lib0.var_buf(enc_strings(r.(:str))),
      Lib0.var_buf(enc_rle(r.(:parent))),
      Lib0.var_buf(enc_uint_opt_rle(r.(:type_ref))),
      Lib0.var_buf(enc_uint_opt_rle(r.(:len))),
      Enum.reverse(e.rest)
    ])
  end

  defp write_key(e, key), do: %{push(e, :key_clock, e.keys) | keys: e.keys + 1} |> push(:str, key)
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

    case Native.encode_store_v2(s.items, s.index, specs, Update.store_ds_bin(s, true)) do
      {:ok, bin} -> bin
      :fallback -> encode_state_as_update_elixir(s, specs, Store.ds_from_store(s))
    end
  end

  @doc false
  # The Elixir encoder: the reference for the NIF, and its fallback.
  def encode_state_as_update_elixir(s, specs, ds) do
    clients =
      for {c, clock, _lo} <- specs, into: %{} do
        structs =
          s
          |> Store.client_entries_from(c, clock)
          |> Enum.map(fn
            {:item, id, 0} -> stored(Store.item(s, id))
            {:item, id, off} -> item_struct(Store.item(s, id), off)
            {:skip, k, len} -> %{kind: :skip, id: {c, k}, len: len}
          end)

        {c, structs}
      end

    encode_decoded_elixir(clients, ds, true)
  end

  defp stored(itm(content: {:gc}, id: id, len: len)), do: %{kind: :gc, id: id, len: len}
  defp stored(it), do: item_struct(it, 0)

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
        [%{id: {_, k0}} | _] = structs

        e =
          e
          |> rest(Lib0.var_uint(length(structs)))
          |> push(:client, c)
          |> rest(Lib0.var_uint(k0))

        Enum.reduce(structs, e, &write_struct(&2, &1))
      end)

    e |> write_ds(ds) |> finish()
  end

  defp write_struct(e, %{kind: :gc, len: len}), do: e |> push(:info, 0) |> push(:len, len)

  defp write_struct(e, %{kind: :skip, len: len}),
    do: e |> push(:info, 10) |> rest(Lib0.var_uint(len))

  defp write_struct(e, st) do
    content = st.content

    info =
      (Content.ref(content) &&& 0x1F) ||| if(st.origin, do: 0x80, else: 0) |||
        if(st.right_origin, do: 0x40, else: 0) ||| if(st.parent_sub, do: 0x20, else: 0)

    e = push(e, :info, info)
    e = if st.origin, do: left_id(e, st.origin), else: e
    e = if st.right_origin, do: right_id(e, st.right_origin), else: e

    e =
      if st.origin == nil and st.right_origin == nil do
        e =
          case st.parent do
            {:root, name} -> e |> push(:parent, 1) |> push(:str, name)
            {:id, id} -> e |> push(:parent, 0) |> left_id(id)
            {:item, id} -> e |> push(:parent, 0) |> left_id(id)
            nil -> e |> push(:parent, 1) |> push(:str, "")
          end

        if st.parent_sub, do: push(e, :str, st.parent_sub), else: e
      else
        e
      end

    write_content(e, content, st.len)
  end

  defp write_content(e, {:deleted}, len), do: push(e, :len, len)

  defp write_content(e, {:json, l}, _),
    do: Enum.reduce(l, push(e, :len, length(l)), fn v, e -> push(e, :str, json_str(v)) end)

  defp write_content(e, {:binary, b}, _), do: rest(e, Lib0.var_buf(b))
  defp write_content(e, {:string, u}, _), do: push(e, :str, Content.to_utf8(u))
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
  def encode_ds_elixir(ds),
    do: new_enc() |> write_ds(ds) |> Map.fetch!(:rest) |> Enum.reverse() |> IO.iodata_to_binary()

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
