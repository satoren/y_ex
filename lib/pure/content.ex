defmodule Yex.Pure.Content do
  @moduledoc false
  # Item contents. Strings are kept as UTF-16BE binaries so that clocks (UTF-16 code units,
  # as in Yjs) map directly to byte offsets.
  #
  #   {:gc}                      GC struct (no parent)
  #   {:deleted}                 ContentDeleted (length in the item)
  #   {:json, [term]}            ContentJSON
  #   {:binary, bin}             ContentBinary
  #   {:string, utf8}            ContentString (valid UTF-8; clock length = UTF-16 units)
  #   {:embed, term}             ContentEmbed
  #   {:format, key, term}       ContentFormat
  #   {:type, kind, tag}         ContentType (branch lives in state.branches)
  #   {:any, [term]}             ContentAny
  #   {:any_chunks, [[term]], n} ContentAny built by merges: its value lists newest
  #                              first (appending to a list copies it, so merges
  #                              collect chunks instead), n values in all
  #   {:doc, guid, opts}         ContentDoc
  #   {:move, bin}               ContentMove (opaque)

  import Bitwise
  alias Yex.Pure.Lib0

  def ref({:gc}), do: 0
  def ref({:deleted}), do: 1
  def ref({:json, _}), do: 2
  def ref({:binary, _}), do: 3
  def ref({:string, _}), do: 4
  def ref({:embed, _}), do: 5
  def ref({:format, _, _}), do: 6
  def ref({:type, _, _}), do: 7
  def ref({:any, _}), do: 8
  def ref({:any_chunks, _, _}), do: 8
  def ref({:doc, _, _}), do: 9
  def ref({:move, _}), do: 11

  def countable?({:deleted}), do: false
  def countable?({:format, _, _}), do: false
  def countable?({:gc}), do: false
  def countable?(_), do: true

  def len({:string, s}), do: len16(s)
  def len({:any, l}), do: length(l)
  def len({:any_chunks, _, n}), do: n
  def len({:json, l}), do: length(l)
  def len(_), do: 1

  # Splits at `offset` (offset in clock units). Deleted/gc length lives in the item.
  def split({:string, s}, offset) do
    case byte_at16(s, offset) do
      {:ok, b} ->
        <<a::binary-size(b), rest::binary>> = s
        {{:string, a}, {:string, rest}}

      {:mid, b} ->
        # the offset falls inside a surrogate pair: both halves become U+FFFD (as yrs does)
        <<a::binary-size(b), _::binary-size(4), rest::binary>> = s
        {{:string, a <> "\uFFFD"}, {:string, "\uFFFD" <> rest}}
    end
  end

  def split({:any, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:any, a}, {:any, b}}
  end

  def split({:any_chunks, _, _} = c, offset), do: split({:any, values(c)}, offset)

  def split({:json, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:json, a}, {:json, b}}
  end

  def split({:deleted} = c, _), do: {c, c}
  def split({:gc} = c, _), do: {c, c}

  @doc """
  What `split/2` has on the right, for content of `len` units, found from the end: a
  keystroke goes out as the last unit of all the text it was merged into.
  """
  def tail({:string, s}, offset, len) when byte_size(s) == len,
    do: {:string, binary_part(s, offset, len - offset)}

  def tail({:string, s} = c, offset, len) do
    case byte_from_end(s, len - offset, byte_size(s)) do
      {:ok, b} -> {:string, binary_part(s, b, byte_size(s) - b)}
      # inside a surrogate pair
      :mid -> elem(split(c, offset), 1)
    end
  end

  def tail({:any_chunks, chunks, _}, offset, len),
    do: {:any, last_values(chunks, len - offset, [])}

  def tail(c, offset, _len), do: elem(split(c, offset), 1)

  # byte offset of the last `n` UTF-16 units of what ends at byte `b`
  defp byte_from_end(_s, 0, b), do: {:ok, b}
  defp byte_from_end(_s, n, _b) when n < 0, do: :mid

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

  # (the newest chunk comes first)
  defp last_values([chunk | older], n, acc) do
    case length(chunk) do
      l when l < n -> last_values(older, n - l, chunk ++ acc)
      l -> Enum.drop(chunk, l - n) ++ acc
    end
  end

  def mergeable?({:string, _}, {:string, _}), do: true
  def mergeable?({:any, _}, {:any, _}), do: true
  def mergeable?({:any_chunks, _, _}, {:any, _}), do: true
  def mergeable?({:any, _}, {:any_chunks, _, _}), do: true
  def mergeable?({:any_chunks, _, _}, {:any_chunks, _, _}), do: true
  def mergeable?({:json, _}, {:json, _}), do: true
  def mergeable?({:deleted}, {:deleted}), do: true
  def mergeable?({:gc}, {:gc}), do: true
  def mergeable?(_, _), do: false

  def merge({:string, a}, {:string, b}), do: {:string, a <> b}
  def merge({:any, a}, {:any, b}), do: {:any_chunks, [b, a], length(a) + length(b)}
  def merge({:any_chunks, cs, n}, {:any, b}), do: {:any_chunks, [b | cs], n + length(b)}
  def merge({:any, a}, {:any_chunks, cs, n}), do: {:any_chunks, cs ++ [a], n + length(a)}

  def merge({:any_chunks, cs1, n1}, {:any_chunks, cs2, n2}),
    do: {:any_chunks, cs2 ++ cs1, n1 + n2}

  def merge({:json, a}, {:json, b}), do: {:json, a ++ b}
  def merge({:deleted}, {:deleted}), do: {:deleted}
  def merge({:gc}, {:gc}), do: {:gc}

  # values exposed to list readers (one per clock unit)
  def values({:any, l}), do: l
  def values({:any_chunks, cs, _}), do: cs |> :lists.reverse() |> :lists.append()
  def values({:json, l}), do: l
  def values({:binary, b}), do: [{:buffer, b}]
  def values({:embed, e}), do: [e]

  def values({:string, s}),
    do:
      s |> String.codepoints() |> Enum.flat_map(&if(byte_size(&1) == 4, do: [&1, ""], else: [&1]))

  def values(_), do: []

  # ---- string helpers ----
  # Strings are kept as UTF-8. Yjs counts clocks and (by default) indexes in UTF-16
  # code units, so these walk the UTF-8 bytes by their lead byte: 1-3 byte
  # sequences are one unit, 4 byte sequences (astral characters) are two.

  @doc "Internal form of a string from outside: valid UTF-8."
  def internal(s) when is_binary(s),
    do: if(String.valid?(s), do: s, else: String.replace_invalid(s))

  @doc "UTF-16 length of a UTF-8 string."
  def len16(s), do: len16(s, 0)

  defp len16(<<c, rest::binary>>, n) when c < 0x80, do: len16(rest, n + 1)
  defp len16(<<c, _, rest::binary>>, n) when c < 0xE0, do: len16(rest, n + 1)
  defp len16(<<c, _, _, rest::binary>>, n) when c < 0xF0, do: len16(rest, n + 1)
  defp len16(<<_, _, _, _, rest::binary>>, n), do: len16(rest, n + 2)
  defp len16(_, n), do: n

  @doc "A decoded string content and its length: `{content, len}` (invalid UTF-8 repaired)."
  def string_content(s) do
    case valid_len16(s, 0) do
      :invalid ->
        s = internal(s)
        {{:string, s}, len16(s)}

      n ->
        {{:string, s}, n}
    end
  end

  # UTF-16 length of a valid UTF-8 string, :invalid otherwise (same rules as String.valid?/1)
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
  defp valid_len16(_, _n), do: :invalid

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
    {_, rest} = split16(s, from)
    {taken, _} = split16(rest, n)
    taken
  end

  defp split16(s, n) do
    {{:string, a}, {:string, b}} = split({:string, s}, n)
    {a, b}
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

  defp ufb(<<c, rest::binary>>, nb, u) when c < 0x80 and nb >= 1, do: ufb(rest, nb - 1, u + 1)
  defp ufb(<<c, _, rest::binary>>, nb, u) when c < 0xE0 and nb >= 2, do: ufb(rest, nb - 2, u + 1)

  defp ufb(<<c, _, _, rest::binary>>, nb, u) when c < 0xF0 and nb >= 3,
    do: ufb(rest, nb - 3, u + 1)

  defp ufb(<<c, _, _, _, rest::binary>>, nb, u) when c >= 0xF0 and nb >= 4,
    do: ufb(rest, nb - 4, u + 2)

  # an offset inside a character rounds up to the end of that character
  defp ufb(<<c, _::binary>>, nb, u) when nb > 0 and c >= 0xF0, do: u + 2
  defp ufb(<<_, _::binary>>, nb, u) when nb > 0, do: u + 1
  defp ufb(_, _, u), do: u

  @doc "UTF-8 byte length of string content (nil for other content)."
  def ulen({:string, s}), do: byte_size(s)
  def ulen(_), do: nil

  def utf16_offset_for_bytes(s, byte_off), do: units_for_bytes(s, byte_off)

  # ---- encoding (v1) ----
  def encode({:gc}), do: []
  def encode({:deleted}), do: raise("deleted content is encoded with its length")

  def encode({:json, l}),
    do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.var_string(json_encode(&1)))]

  def encode({:binary, b}), do: Lib0.var_buf(b)
  def encode({:string, s}), do: Lib0.var_string(s)
  def encode({:embed, e}), do: Lib0.var_string(json_encode(e))
  def encode({:format, k, v}), do: [Lib0.var_string(k), Lib0.var_string(json_encode(v))]
  def encode({:type, kind, tag}), do: encode_type_ref(kind, tag)
  def encode({:any, l}), do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.any/1)]
  def encode({:any_chunks, _, n} = c), do: [Lib0.var_uint(n), Enum.map(values(c), &Lib0.any/1)]
  def encode({:doc, guid, opts}), do: [Lib0.var_string(guid), Lib0.any(opts)]
  def encode({:move, bin}), do: bin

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
        {s, r} = Lib0.read_var_string(b)
        {if(s == "undefined", do: :undefined, else: json_decode(s)), r}
      end)

    {{:json, l}, n, rest}
  end

  def decode(3, bin, _) do
    {b, rest} = Lib0.read_var_buf(bin)
    {{:binary, b}, 1, rest}
  end

  def decode(4, bin, _) do
    {s, rest} = Lib0.read_var_string(bin)

    # one pass checks the UTF-8 and counts UTF-16 units; invalid strings are repaired
    case valid_len16(s, 0) do
      :invalid ->
        s = internal(s)
        {{:string, s}, len16(s), rest}

      n ->
        {{:string, s}, n, rest}
    end
  end

  def decode(5, bin, _) do
    {s, rest} = Lib0.read_var_string(bin)
    {{:embed, json_decode(s)}, 1, rest}
  end

  def decode(6, bin, _) do
    {k, rest} = Lib0.read_var_string(bin)
    {v, rest} = Lib0.read_var_string(rest)
    {{:format, k, json_decode(v)}, 1, rest}
  end

  def decode(7, bin, _) do
    {r, rest} = Lib0.read_var_uint(bin)
    kind = Map.get(@type_refs_rev, r, :undefined)

    case kind do
      # with the tag or the hook's name
      k when k in [:xml_element, :xml_hook] ->
        {tag, rest} = Lib0.read_var_string(rest)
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
    {guid, rest} = Lib0.read_var_string(bin)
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
  def json_encode(:undefined), do: "undefined"
  def json_encode(v), do: Yex.Pure.Json.encode!(to_json_term(v))

  defp to_json_term({:buffer, b}), do: :binary.bin_to_list(b)
  defp to_json_term(:undefined), do: nil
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
    Yex.Pure.Json.decode!(s)
  rescue
    _ -> nil
  end

  defp too_deep?(v, 0), do: is_list(v) or is_map(v)
  defp too_deep?(v, left) when is_list(v), do: Enum.any?(v, &too_deep?(&1, left - 1))

  defp too_deep?(v, left) when is_map(v),
    do: Enum.any?(v, fn {_, x} -> too_deep?(x, left - 1) end)

  defp too_deep?(_, _), do: false
end
