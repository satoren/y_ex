defmodule Yex.Pure.Content do
  @moduledoc false
  # Item contents. Strings are kept as UTF-16BE binaries so that clocks (UTF-16 code units,
  # as in Yjs) map directly to byte offsets.
  #
  #   {:gc}                      GC struct (no parent)
  #   {:deleted}                 ContentDeleted (length in the item)
  #   {:json, [term]}            ContentJSON
  #   {:binary, bin}             ContentBinary
  #   {:string, utf16}           ContentString
  #   {:embed, term}             ContentEmbed
  #   {:format, key, term}       ContentFormat
  #   {:type, kind, tag}         ContentType (branch lives in state.branches)
  #   {:any, [term]}             ContentAny
  #   {:doc, guid, opts}         ContentDoc
  #   {:move, bin}               ContentMove (opaque)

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
  def ref({:doc, _, _}), do: 9
  def ref({:move, _}), do: 11

  def countable?({:deleted}), do: false
  def countable?({:format, _, _}), do: false
  def countable?({:gc}), do: false
  def countable?(_), do: true

  def len({:string, s}), do: div(byte_size(s), 2)
  def len({:any, l}), do: length(l)
  def len({:json, l}), do: length(l)
  def len(_), do: 1

  # Splits at `offset` (offset in clock units). Deleted/gc length lives in the item.
  def split({:string, s}, offset) do
    at = offset * 2
    <<a::binary-size(at), b::binary>> = s
    <<_::binary-size(at - 2), last::16>> = a

    if last >= 0xD800 and last <= 0xDBFF do
      <<a0::binary-size(at - 2), _::16>> = a
      <<_::16, b0::binary>> = b
      {{:string, a0 <> <<0xFFFD::16>>}, {:string, <<0xFFFD::16>> <> b0}}
    else
      {{:string, a}, {:string, b}}
    end
  end

  def split({:any, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:any, a}, {:any, b}}
  end

  def split({:json, l}, offset) do
    {a, b} = Enum.split(l, offset)
    {{:json, a}, {:json, b}}
  end

  def split({:deleted} = c, _), do: {c, c}
  def split({:gc} = c, _), do: {c, c}

  def mergeable?({:string, _}, {:string, _}), do: true
  def mergeable?({:any, _}, {:any, _}), do: true
  def mergeable?({:json, _}, {:json, _}), do: true
  def mergeable?({:deleted}, {:deleted}), do: true
  def mergeable?({:gc}, {:gc}), do: true
  def mergeable?(_, _), do: false

  def merge({:string, a}, {:string, b}), do: {:string, a <> b}
  def merge({:any, a}, {:any, b}), do: {:any, a ++ b}
  def merge({:json, a}, {:json, b}), do: {:json, a ++ b}
  def merge({:deleted}, {:deleted}), do: {:deleted}
  def merge({:gc}, {:gc}), do: {:gc}

  # values exposed to list readers (one per clock unit)
  def values({:any, l}), do: l
  def values({:json, l}), do: l
  def values({:binary, b}), do: [{:buffer, b}]
  def values({:embed, e}), do: [e]
  def values({:string, s}), do: for(<<c::16 <- s>>, do: c) |> utf16_chars()
  def values(_), do: []

  defp utf16_chars(units), do: Enum.map(units, fn u -> :unicode.characters_to_binary(<<u::16>>, {:utf16, :big}) end)

  # ---- utf16 helpers ----
  # Binary comprehensions are much faster than :unicode for the short strings of
  # an update; :unicode stays as the fallback for invalid input.
  def to_utf16(s) when byte_size(s) > 64, do: to_utf16_slow(s)

  def to_utf16(s) when is_binary(s) do
    case u8to16(s, <<>>) do
      :error -> to_utf16_slow(s)
      u -> u
    end
  end

  defp u8to16(<<cp::utf8, rest::binary>>, acc), do: u8to16(rest, <<acc::binary, cp::utf16>>)
  defp u8to16(<<>>, acc), do: acc
  defp u8to16(_, _), do: :error

  defp u16to8(<<cp::utf16, rest::binary>>, acc), do: u16to8(rest, <<acc::binary, cp::utf8>>)
  defp u16to8(<<>>, acc), do: acc
  defp u16to8(_, _), do: :error

  defp to_utf16_slow(s) do
    case :unicode.characters_to_binary(s, :utf8, {:utf16, :big}) do
      b when is_binary(b) -> b
      _ -> :unicode.characters_to_binary(String.replace_invalid(s), :utf8, {:utf16, :big})
    end
  end

  def to_utf8(u) when byte_size(u) > 128, do: to_utf8_slow(u)

  def to_utf8(u) when is_binary(u) do
    case u16to8(u, <<>>) do
      :error -> to_utf8_slow(u)
      b -> b
    end
  end

  defp to_utf8_slow(u) do
    case :unicode.characters_to_binary(u, {:utf16, :big}, :utf8) do
      b when is_binary(b) -> b
      _ -> repair_utf16(u)
    end
  end

  # replaces lone surrogates with U+FFFD
  defp repair_utf16(u) do
    fix(u, []) |> IO.iodata_to_binary() |> :unicode.characters_to_binary({:utf16, :big}, :utf8)
  end

  defp fix(<<>>, acc), do: Enum.reverse(acc)

  defp fix(<<h::16, l::16, rest::binary>>, acc) when h in 0xD800..0xDBFF and l in 0xDC00..0xDFFF,
    do: fix(rest, [<<h::16, l::16>> | acc])

  defp fix(<<c::16, rest::binary>>, acc) when c in 0xD800..0xDFFF, do: fix(rest, [<<0xFFFD::16>> | acc])
  defp fix(<<c::16, rest::binary>>, acc), do: fix(rest, [<<c::16>> | acc])

  # utf16 units of the first `n` bytes of the utf8 version / conversions for offset kinds
  # byte length of the UTF-8 form, counted without converting (lone surrogates
  # become U+FFFD, 3 bytes, as in to_utf8/1)
  def utf8_len_of_utf16(u), do: u8len(u, 0)

  def ulen({:string, u}), do: u8len(u, 0)
  def ulen(_), do: nil

  defp u8len(<<h::16, l::16, rest::binary>>, n) when h in 0xD800..0xDBFF and l in 0xDC00..0xDFFF,
    do: u8len(rest, n + 4)

  defp u8len(<<c::16, rest::binary>>, n) when c < 0x80, do: u8len(rest, n + 1)
  defp u8len(<<c::16, rest::binary>>, n) when c < 0x800, do: u8len(rest, n + 2)
  defp u8len(<<_::16, rest::binary>>, n), do: u8len(rest, n + 3)
  defp u8len(_, n), do: n

  # Given utf16 binary and a utf8 byte offset, return utf16 unit offset
  def utf16_offset_for_bytes(u, byte_off) do
    s = to_utf8(u)
    prefix = binary_part(s, 0, min(byte_off, byte_size(s)))
    prefix = trim_to_valid(prefix)
    div(byte_size(to_utf16(prefix)), 2)
  end

  defp trim_to_valid(b) do
    if String.valid?(b), do: b, else: trim_to_valid(binary_part(b, 0, byte_size(b) - 1))
  end

  # ---- encoding (v1) ----
  def encode({:gc}), do: []
  def encode({:deleted}), do: raise("deleted content is encoded with its length")
  def encode({:json, l}), do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.var_string(json_encode(&1)))]
  def encode({:binary, b}), do: Lib0.var_buf(b)
  def encode({:string, s}), do: Lib0.var_string(to_utf8(s))
  def encode({:embed, e}), do: Lib0.var_string(json_encode(e))
  def encode({:format, k, v}), do: [Lib0.var_string(k), Lib0.var_string(json_encode(v))]
  def encode({:type, kind, tag}), do: encode_type_ref(kind, tag)
  def encode({:any, l}), do: [Lib0.var_uint(length(l)), Enum.map(l, &Lib0.any/1)]
  def encode({:doc, guid, opts}), do: [Lib0.var_string(guid), Lib0.any(opts)]
  def encode({:move, bin}), do: bin

  @type_refs %{array: 0, map: 1, text: 2, xml_element: 3, xml_fragment: 4, xml_hook: 5, xml_text: 6, weak_link: 7, undefined: 15}
  @type_refs_rev Map.new(@type_refs, fn {k, v} -> {v, k} end)

  def encode_type_ref(:xml_hook, nil), do: Lib0.var_uint(5)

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
    u = to_utf16(s)
    {{:string, u}, div(byte_size(u), 2), rest}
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
      :xml_element ->
        {tag, rest} = Lib0.read_var_string(rest)
        {{:type, :xml_element, tag}, 1, rest}

      :xml_hook ->
        # yrs writes an XmlHook without its hook name (a yjs one does not decode)
        {{:type, :xml_hook, nil}, 1, rest}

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
  def json_encode(v), do: JSON.encode!(to_json_term(v))

  defp to_json_term({:buffer, b}), do: :binary.bin_to_list(b)
  defp to_json_term(:undefined), do: nil
  defp to_json_term(l) when is_list(l), do: Enum.map(l, &to_json_term/1)
  defp to_json_term(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), to_json_term(v)} end)
  defp to_json_term(v), do: v

  def json_decode(s) do
    JSON.decode!(s)
  rescue
    _ -> nil
  end
end
