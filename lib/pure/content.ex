defmodule Yex.Pure.Content do
  @moduledoc false
  # Item contents. Text, which most items have, is a plain binary: a tuple around it would take
  # as much memory as a short text. All others are tuples.
  #
  #   {:gc}                      GC struct (no parent)
  #   {:deleted}                 ContentDeleted (length in the item)
  #   {:json, [term]}            ContentJSON
  #   {:binary, bin}             ContentBinary
  #   utf8 (a binary)            ContentString (valid UTF-8; clock length = UTF-16 units)
  #   {:embed, term}             ContentEmbed
  #   {:format, key, term}       ContentFormat
  #   {:type, kind, tag}         ContentType (branch lives in state.branches)
  #   {:any, [term]}             ContentAny
  #   {:any_chunks, chunks, n}   ContentAny in pieces: {length, [term]}, the last one first,
  #                              n values in all. Appending to a list copies it, so merges
  #                              collect chunks instead, and long lists are cut that way
  #   {:json_chunks, chunks, n}  ContentJSON, the same
  #   {:doc, guid, opts}         ContentDoc

  import Bitwise
  alias Yex.Pure.Lib0

  def ref({:gc}), do: 0
  def ref({:deleted}), do: 1
  def ref({:json, _}), do: 2
  def ref({:json_chunks, _, _}), do: 2
  def ref({:binary, _}), do: 3
  def ref(s) when is_binary(s), do: 4
  def ref({:embed, _}), do: 5
  def ref({:format, _, _}), do: 6
  def ref({:type, _, _}), do: 7
  def ref({:any, _}), do: 8
  def ref({:any_chunks, _, _}), do: 8
  def ref({:doc, _, _}), do: 9

  def countable?({:deleted}), do: false
  def countable?({:format, _, _}), do: false
  def countable?({:gc}), do: false
  def countable?(_), do: true

  def len(s) when is_binary(s), do: len16(s)
  def len({:any, l}), do: length(l)
  def len({:any_chunks, _, n}), do: n
  def len({:json, l}), do: length(l)
  def len({:json_chunks, _, n}), do: n
  def len(_), do: 1

  # the values in a chunk, where a list is cut into chunks, and what counts as a long list
  @chunk 256
  @long 1024

  @doc """
  `split/2` for content of `len` units. The place in a string is looked for from the nearer
  end: a text that is cut into pieces from its end would otherwise be read whole each time.
  Lists put what is in front of the place into chunks, for the same reason.
  """
  def split(s, offset, len) when is_binary(s) and byte_size(s) == len, do: cut({:ok, offset}, s)

  def split(s, offset, len) when is_binary(s) and 4 * (len - offset) < offset,
    do: s |> byte_from_end(len - offset, byte_size(s)) |> cut(s)

  # (merges can leave many short chunks)
  def split({kind, chunks, len} = c, offset, len)
      when kind in [:any_chunks, :json_chunks] and len > @long do
    if length(chunks) > div(len, div(@chunk, 8)),
      do: c |> flat() |> split(offset),
      else: split(c, offset)
  end

  def split(c, offset, _len), do: split(c, offset)

  # Splits at `offset` (offset in clock units). Deleted/gc length lives in the item.
  def split(s, offset) when is_binary(s), do: s |> byte_at16(offset) |> cut(s)

  def split({:any, l}, offset) when offset > @long do
    {chunks, rest} = chunks(l, offset, [])
    {{:any_chunks, chunks, offset}, {:any, rest}}
  end

  def split({:any, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:any, a}, {:any, b}}
  end

  def split({kind, chunks, n}, offset) when kind in [:any_chunks, :json_chunks] do
    {left, right} = split_chunks(chunks, n - offset, [])
    {{kind, left, offset}, {kind, right, n - offset}}
  end

  def split({:json, l}, offset) when offset > @long do
    {chunks, rest} = chunks(l, offset, [])
    {{:json_chunks, chunks, offset}, {:json, rest}}
  end

  def split({:json, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:json, a}, {:json, b}}
  end

  def split({:deleted} = c, _), do: {c, c}
  def split({:gc} = c, _), do: {c, c}

  # the first `len` values in chunks, in front of `acc`, and the rest
  defp chunks(rest, 0, acc), do: {acc, rest}

  defp chunks(l, len, acc) do
    n = min(len, @chunk)
    {chunk, rest} = Enum.split(l, n)
    chunks(rest, len - n, [{n, chunk} | acc])
  end

  defp flat({:any_chunks, _, _} = c), do: {:any, values(c)}
  defp flat({:json_chunks, _, _} = c), do: {:json, values(c)}

  # the last `n` values go to the right
  defp split_chunks(left, 0, right), do: {left, :lists.reverse(right)}

  defp split_chunks([{len, _} = chunk | left], n, right) when len <= n,
    do: split_chunks(left, n - len, [chunk | right])

  defp split_chunks([{len, l} | left], n, right) do
    {left, rest} = chunks(l, len - n, left)
    {left, :lists.reverse(right, [{n, rest}])}
  end

  defp cut({:ok, b}, s) do
    :erlang.split_binary(s, b)
  end

  # the offset falls inside a surrogate pair: both halves become U+FFFD (as yrs does)
  defp cut({:mid, b}, s) do
    {a, <<_::binary-size(4), rest::binary>>} = :erlang.split_binary(s, b)
    {a <> "\uFFFD", "\uFFFD" <> rest}
  end

  @doc "Content that was split, for the document to keep (see Lib0.own/1)."
  def own(s) when is_binary(s), do: Lib0.own(s)
  def own(c), do: c

  @doc """
  What `split/2` has on the right, for content of `len` units, found from the end: a
  keystroke goes out as the last unit of all the text it was merged into.
  """
  def tail(s, offset, len) when is_binary(s) and byte_size(s) == len,
    do: binary_part(s, offset, len - offset)

  def tail(s, offset, len) when is_binary(s) do
    case byte_from_end(s, len - offset, byte_size(s)) do
      {:ok, b} -> binary_part(s, b, byte_size(s) - b)
      {:mid, _} -> elem(split(s, offset), 1)
    end
  end

  def tail({:any_chunks, chunks, _}, offset, len),
    do: {:any, last_values(chunks, len - offset, [])}

  def tail(c, offset, _len), do: elem(split(c, offset), 1)

  # Byte offset of the last `n` UTF-16 units of what ends at byte `b`, as byte_at16/2 has it.
  defp byte_from_end(_s, 0, b), do: {:ok, b}
  defp byte_from_end(_s, n, b) when n < 0, do: {:mid, b}

  defp byte_from_end(s, n, b) do
    case :binary.at(s, b - 1) do
      c when c < 0x80 -> byte_from_end(s, n - 1, b - 1)
      # the last byte of a longer character: look for its first one
      _ -> byte_from_end(s, n, b - 2, 2)
    end
  end

  defp byte_from_end(s, n, b, size) do
    case :binary.at(s, b) do
      c when c in 0x80..0xBF -> byte_from_end(s, n, b - 1, size + 1)
      _ -> byte_from_end(s, if(size == 4, do: n - 2, else: n - 1), b)
    end
  end

  defp last_values([{len, chunk} | older], n, acc) when len < n,
    do: last_values(older, n - len, chunk ++ acc)

  defp last_values([{len, chunk} | _], n, acc), do: Enum.drop(chunk, len - n) ++ acc

  def mergeable?(a, b) when is_binary(a) or is_binary(b), do: is_binary(a) and is_binary(b)

  def mergeable?(a, b) when elem(a, 0) in [:any, :any_chunks],
    do: elem(b, 0) in [:any, :any_chunks]

  def mergeable?(a, b) when elem(a, 0) in [:json, :json_chunks],
    do: elem(b, 0) in [:json, :json_chunks]

  def mergeable?({:deleted}, {:deleted}), do: true
  def mergeable?({:gc}, {:gc}), do: true
  def mergeable?(_, _), do: false

  # (`<>` leaves room to append more, outside of the heap and 256 bytes at least: too much for
  # a word. Up to 64 bytes this makes a binary on the heap.)
  def merge(a, b) when is_binary(a) and byte_size(a) + byte_size(b) <= 64,
    do: IO.iodata_to_binary([a, b])

  def merge(a, b) when is_binary(a), do: a <> b
  def merge({:deleted}, {:deleted}), do: {:deleted}
  def merge({:gc}, {:gc}), do: {:gc}

  def merge(a, b) do
    {kind, left, n} = in_chunks(a)
    {^kind, right, m} = in_chunks(b)
    {kind, right ++ left, n + m}
  end

  defp in_chunks({:any, l}), do: one_chunk(:any_chunks, l, length(l))
  defp in_chunks({:json, l}), do: one_chunk(:json_chunks, l, length(l))
  defp in_chunks(c), do: c

  defp one_chunk(kind, l, n), do: {kind, [{n, l}], n}

  # values exposed to list readers (one per clock unit)
  def values({:any, l}), do: l
  def values({:json, l}), do: l

  def values({kind, chunks, _}) when kind in [:any_chunks, :json_chunks],
    do: List.foldl(chunks, [], fn {_, l}, acc -> l ++ acc end)

  def values({:binary, b}), do: [{:buffer, b}]
  def values({:embed, e}), do: [e]

  def values(s) when is_binary(s),
    do:
      s |> String.codepoints() |> Enum.flat_map(&if(byte_size(&1) == 4, do: [&1, ""], else: [&1]))

  def values(_), do: []

  # ---- string helpers ----
  # Strings are kept as UTF-8. Yjs counts clocks and (by default) indexes in UTF-16
  # code units, so these walk the UTF-8 bytes by their lead byte: 1-3 byte
  # sequences are one unit, 4 byte sequences (astral characters) are two.

  @doc "UTF-16 length of a UTF-8 string."
  def len16(s), do: len16(s, 0)

  defp len16(<<x::56, rest::binary>>, n) when (x &&& 0x80808080808080) == 0,
    do: len16(rest, n + 7)

  defp len16(<<c, rest::binary>>, n) when c < 0x80, do: len16(rest, n + 1)
  defp len16(<<c, _, rest::binary>>, n) when c < 0xE0, do: len16(rest, n + 1)
  defp len16(<<c, _, _, rest::binary>>, n) when c < 0xF0, do: len16(rest, n + 1)
  defp len16(<<_, _, _, _, rest::binary>>, n), do: len16(rest, n + 2)
  defp len16(_, n), do: n

  @doc "A decoded string content and its length: `{content, len}`. One pass checks the UTF-8 and counts."
  def string_content(s) do
    len = valid_len16(s, 0)
    {Lib0.own(s), len}
  end

  # UTF-16 length of a valid UTF-8 string, throws otherwise (same rules as String.valid?/1).
  # ASCII goes seven bytes at a time (what fits in a small integer).
  defp valid_len16(<<x::56, rest::binary>>, n) when (x &&& 0x80808080808080) == 0,
    do: valid_len16(rest, n + 7)

  defp valid_len16(<<c, rest::binary>>, n) when c < 0x80, do: valid_len16(rest, n + 1)

  defp valid_len16(<<c, c2, rest::binary>>, n)
       when c in 0xC2..0xDF and c2 in 0x80..0xBF,
       do: valid_len16(rest, n + 1)

  defp valid_len16(<<0xE0, c2, c3, rest::binary>>, n)
       when c2 in 0xA0..0xBF and c3 in 0x80..0xBF,
       do: valid_len16(rest, n + 1)

  defp valid_len16(<<0xED, c2, c3, rest::binary>>, n)
       when c2 in 0x80..0x9F and c3 in 0x80..0xBF,
       do: valid_len16(rest, n + 1)

  defp valid_len16(<<c, c2, c3, rest::binary>>, n)
       when (c in 0xE1..0xEC or c in 0xEE..0xEF) and c2 in 0x80..0xBF and c3 in 0x80..0xBF,
       do: valid_len16(rest, n + 1)

  defp valid_len16(<<0xF0, c2, c3, c4, rest::binary>>, n)
       when c2 in 0x90..0xBF and c3 in 0x80..0xBF and c4 in 0x80..0xBF,
       do: valid_len16(rest, n + 2)

  defp valid_len16(<<c, c2, c3, c4, rest::binary>>, n)
       when c in 0xF1..0xF3 and c2 in 0x80..0xBF and c3 in 0x80..0xBF and c4 in 0x80..0xBF,
       do: valid_len16(rest, n + 2)

  defp valid_len16(<<0xF4, c2, c3, c4, rest::binary>>, n)
       when c2 in 0x80..0x8F and c3 in 0x80..0xBF and c4 in 0x80..0xBF,
       do: valid_len16(rest, n + 2)

  defp valid_len16(<<>>, n), do: n
  defp valid_len16(_, _n), do: throw(:invalid_utf8)

  @doc "Byte offset of UTF-16 offset `n`: {:ok, byte} or {:mid, byte of the astral char it splits}."
  def byte_at16(s, n), do: byte_at16(s, n, 0)

  # Every clause matches on the binary, so that the loop keeps one match context: a clause
  # for `n == 0` in front would make a new sub-binary for each character. ASCII goes seven
  # bytes at a time (what fits in a small integer).
  defp byte_at16(<<x::56, rest::binary>>, n, b) when n >= 7 and (x &&& 0x80808080808080) == 0,
    do: byte_at16(rest, n - 7, b + 7)

  defp byte_at16(<<c, rest::binary>>, n, b) when n > 0 and c < 0x80,
    do: byte_at16(rest, n - 1, b + 1)

  defp byte_at16(<<c, _, rest::binary>>, n, b) when n > 0 and c < 0xE0,
    do: byte_at16(rest, n - 1, b + 2)

  defp byte_at16(<<c, _, _, rest::binary>>, n, b) when n > 0 and c < 0xF0,
    do: byte_at16(rest, n - 1, b + 3)

  defp byte_at16(<<_, _, _, _, rest::binary>>, n, b) when n > 1,
    do: byte_at16(rest, n - 2, b + 4)

  defp byte_at16(<<_, _, _, _, _::binary>>, 1, b), do: {:mid, b}
  defp byte_at16(<<_::binary>>, 0, b), do: {:ok, b}
  defp byte_at16(<<>>, _n, b), do: {:ok, b}

  @doc "Takes `n` UTF-16 units off the front: {taken, rest}."
  def take16(s, n) do
    case byte_at16(s, n) do
      {:ok, b} when b <= byte_size(s) ->
        {binary_part(s, 0, b), binary_part(s, b, byte_size(s) - b)}

      _ ->
        throw(:unexpected_end_of_buffer)
    end
  end

  @doc "Substring by UTF-16 units (from, count)."
  def slice16(s, from, n) do
    {_, rest} = split(s, from)
    {taken, _} = split(rest, n)
    taken
  end

  @doc "UTF-8 bytes of the first `n` UTF-16 units (a pair cut in two counts whole, as in yrs)."
  def bytes_for_units(s, n) do
    case byte_at16(s, n) do
      {:ok, b} -> min(b, byte_size(s))
      {:mid, b} -> b + 4
    end
  end

  @doc "UTF-16 units in the first `nbytes` bytes (a partly covered character counts whole)."
  def units_for_bytes(s, nbytes), do: ufb(s, nbytes, 0)

  # The first bytes of characters are counted, and those of four bytes, which are two units,
  # twice: that is right wherever a character is cut. Seven bytes at a time (what fits in a
  # small integer), with a bit for each byte that counts, which `rem 255` adds up.
  defp ufb(<<x::56, rest::binary>>, nb, u) when nb >= 7 and (x &&& 0x80808080808080) == 0,
    do: ufb(rest, nb - 7, u + 7)

  defp ufb(<<x::56, rest::binary>>, nb, u) when nb >= 7 do
    high = x >>> 7 &&& 0x01010101010101
    second = x >>> 6 &&& high
    four = second &&& x >>> 5 &&& x >>> 4
    ufb(rest, nb - 7, u + 7 - rem(high - second, 255) + rem(four, 255))
  end

  defp ufb(<<c, rest::binary>>, nb, u) when nb > 0 and c >= 0x80 and c < 0xC0,
    do: ufb(rest, nb - 1, u)

  defp ufb(<<c, rest::binary>>, nb, u) when nb > 0 and c < 0xF0, do: ufb(rest, nb - 1, u + 1)
  defp ufb(<<_, rest::binary>>, nb, u) when nb > 0, do: ufb(rest, nb - 1, u + 2)
  defp ufb(_, _, u), do: u

  def utf16_offset_for_bytes(s, byte_off), do: units_for_bytes(s, byte_off)

  # ---- encoding (v1) ----
  def encode({:gc}), do: []
  def encode({:deleted}), do: raise("deleted content is encoded with its length")

  def encode({:json, l}),
    do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.var_string(json_encode(&1)))]

  def encode({:json_chunks, _, _} = c), do: encode({:json, values(c)})
  def encode({:binary, b}), do: Lib0.var_buf(b)
  def encode(s) when is_binary(s), do: Lib0.var_string(s)
  # (JSON has no undefined, which peers take only in a ContentJSON)
  def encode({:embed, e}), do: Lib0.var_string(embed_json(e))
  def encode({:format, k, v}), do: [Lib0.var_string(k), Lib0.var_string(embed_json(v))]
  def encode({:type, kind, tag}), do: encode_type_ref(kind, tag)
  def encode({:any, l}), do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.any/1)]
  def encode({:any_chunks, _, n} = c), do: [Lib0.var_uint(n), Enum.map(values(c), &Lib0.any/1)]
  def encode({:doc, guid, opts}), do: [Lib0.var_string(guid), Lib0.any(opts)]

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

  def encode_type_ref(kind, tag) when kind in [:xml_element, :xml_hook],
    do: [Lib0.var_uint(@type_refs[kind]), Lib0.var_string(tag)]

  def encode_type_ref(:weak_link, tag), do: [Lib0.var_uint(7), tag]
  def encode_type_ref(kind, _), do: Lib0.var_uint(Map.get(@type_refs, kind, 15))

  def decode(1, bin, _len) do
    {l, rest} = Lib0.read_var_uint(bin)
    {{:deleted}, l, rest}
  end

  def decode(2, bin, _) do
    {n, rest} = Lib0.read_var_uint(bin)

    {l, rest} =
      Lib0.read_n(rest, n, fn b ->
        {s, r} = Lib0.read_text(b)
        {if(s == "undefined", do: :undefined, else: json_decode(s)), r}
      end)

    {{:json, l}, n, rest}
  end

  def decode(3, bin, _) do
    {b, rest} = Lib0.read_var_buf(bin)
    {{:binary, Lib0.own(b)}, 1, rest}
  end

  def decode(4, bin, _) do
    {s, rest} = Lib0.read_var_string(bin)
    {content, len} = string_content(s)
    {content, len, rest}
  end

  def decode(5, bin, _) do
    {s, rest} = Lib0.read_text(bin)
    {{:embed, json_decode(s)}, 1, rest}
  end

  def decode(6, bin, _) do
    {k, rest} = Lib0.read_text(bin)
    {v, rest} = Lib0.read_text(rest)
    {{:format, k, json_decode(v)}, 1, rest}
  end

  def decode(7, bin, _) do
    {r, rest} = Lib0.read_var_uint(bin)
    kind = Map.get(@type_refs_rev, r) || throw(:unexpected_value)

    case kind do
      # with the tag or the hook's name
      k when k in [:xml_element, :xml_hook] ->
        {tag, rest} = Lib0.read_text(rest)
        {{:type, k, tag}, 1, rest}

      :weak_link ->
        {weak, rest} = read_weak_source(rest)
        {{:type, :weak_link, weak}, 1, rest}

      k ->
        {{:type, k, nil}, 1, rest}
    end
  end

  def decode(8, bin, _) do
    {n, rest} = Lib0.read_var_uint(bin)
    {l, rest} = Lib0.read_n(rest, n, &Lib0.read_any/1)
    {{:any, l}, n, rest}
  end

  def decode(9, bin, _) do
    {guid, rest} = Lib0.read_text(bin)
    {opts, rest} = Lib0.read_any(rest)
    {{:doc, guid, opts}, 1, rest}
  end

  def decode(ref, _bin, _), do: throw({:unsupported_content, ref})

  # yrs weak link source: flags byte, start id, optional end id. Kept as raw bytes.
  def read_weak_source_raw(bin), do: read_weak_source(bin)

  defp read_weak_source(bin) do
    {_src, rest} = Yex.Pure.Weak.decode(bin)
    {binary_part(bin, 0, byte_size(bin) - byte_size(rest)), rest}
  end

  # ---- JSON for ContentJSON/Embed/Format ----
  defp embed_json(:undefined), do: "null"
  defp embed_json(v), do: json_encode(v)

  def json_encode(:undefined), do: "undefined"
  def json_encode(v), do: Yex.Pure.Json.encode!(to_json_term(v))

  defp to_json_term({:buffer, b}), do: :binary.bin_to_list(b)
  # (JSON has none of these)
  defp to_json_term(v) when v in [:undefined, :NaN, :inf, :"-inf"], do: nil
  defp to_json_term(l) when is_list(l), do: Enum.map(l, &to_json_term/1)

  defp to_json_term(m) when is_map(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), to_json_term(v)} end)

  defp to_json_term(v), do: v

  def json_decode(s) do
    v = parse_json(s)

    # n nested values take at least 2n bytes, so short strings need no check
    if byte_size(s) > 2 * Lib0.max_depth() and too_deep?(v, Lib0.max_depth()),
      do: throw(:unexpected_value),
      else: v
  end

  defp parse_json(s) do
    case Yex.Pure.Json.parse(s) do
      {:ok, v} -> v
      :error -> throw(:invalid_json)
    end
  end

  defp too_deep?(v, 0), do: is_list(v) or is_map(v)
  defp too_deep?(v, left) when is_list(v), do: Enum.any?(v, &too_deep?(&1, left - 1))

  defp too_deep?(v, left) when is_map(v),
    do: Enum.any?(v, fn {_, x} -> too_deep?(x, left - 1) end)

  defp too_deep?(_, _), do: false
end
