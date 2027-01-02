defmodule Yex.Pure.Lib0 do
  @moduledoc false
  # lib0 binary encoding primitives used by the Yjs update format.
  import Bitwise

  # ---- encoding ----

  def var_uint(n) when n >= 0 and n < 128, do: <<n>>
  def var_uint(n) when n < 0x4000, do: <<1::1, n &&& 0x7F::7, n >>> 7>>

  def var_uint(n) when n < 0x200000,
    do: <<1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, n >>> 14>>

  def var_uint(n) when n < 0x10000000,
    do: <<1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, 1::1, n >>> 14 &&& 0x7F::7, n >>> 21>>

  def var_uint(n) when n < 0x800000000,
    do:
      <<1::1, n &&& 0x7F::7, 1::1, n >>> 7 &&& 0x7F::7, 1::1, n >>> 14 &&& 0x7F::7, 1::1,
        n >>> 21 &&& 0x7F::7, n >>> 28>>

  def var_uint(n) when n >= 128, do: <<1::1, n &&& 0x7F::7, var_uint(n >>> 7)::binary>>

  def var_int(n) do
    {sign, abs} = if n < 0, do: {1, -n}, else: {0, n}

    if abs < 64 do
      <<0::1, sign::1, abs::6>>
    else
      <<1::1, sign::1, abs &&& 0x3F::6, var_uint_rest(abs >>> 6)::binary>>
    end
  end

  defp var_uint_rest(n), do: var_uint(n)

  def var_string(s) when is_binary(s), do: [var_uint(byte_size(s)), s]
  def var_buf(b) when is_binary(b), do: [var_uint(byte_size(b)), b]

  def any(nil), do: <<126>>
  def any(:undefined), do: <<127>>
  def any(true), do: <<120>>
  def any(false), do: <<121>>

  def any(n) when is_integer(n) do
    cond do
      n >= -0x7FFFFFFF and n <= 0x7FFFFFFF -> [<<125>>, var_int(n)]
      float_exact?(n) and f32_exact?(n * 1.0) -> <<124, n * 1.0::float-32>>
      float_exact?(n) -> <<123, n * 1.0::float-64>>
      true -> <<122, n::signed-64>>
    end
  end

  def any(f) when is_float(f) do
    if f32_exact?(f), do: <<124, f::float-32>>, else: <<123, f::float-64>>
  end

  # numbers of JavaScript that no float of Erlang holds, written as lib0 does
  def any(:NaN), do: <<123, 0x7FF8000000000000::64>>
  def any(:inf), do: <<124, 0x7F800000::32>>
  def any(:"-inf"), do: <<124, 0xFF800000::32>>

  def any(s) when is_binary(s) do
    if String.valid?(s), do: [<<119>>, var_string(s)], else: [<<116>>, var_buf(s)]
  end

  def any({:buffer, b}), do: [<<116>>, var_buf(b)]
  def any(%Yex.Buffer{data: b}), do: [<<116>>, var_buf(b)]

  def any(l) when is_list(l), do: [<<117>>, var_uint(length(l)), Enum.map(l, &any/1)]

  def any(m) when is_map(m) do
    [
      <<118>>,
      var_uint(map_size(m)),
      Enum.map(m, fn {k, v} -> [var_string(to_string(k)), any(v)] end)
    ]
  end

  defp float_exact?(n) when abs(n) < 9_007_199_254_740_992, do: true
  defp float_exact?(n), do: trunc(n * 1.0) == n

  defp f32_exact?(f) do
    try do
      <<g::float-32>> = <<f::float-32>>
      g == f
    rescue
      _ -> false
    end
  end

  # ---- decoding ----  (all decoders take a binary and return {value, rest})

  # Limits on untrusted input, the same ones yrs applies.
  #
  # Clocks are u32 in yrs: a struct or delete range must not reach past this.
  @max_clock 0xFFFFFFFF
  # Client ids, and integers in an `Any`: the largest that JavaScript counts exactly.
  @max_safe_integer 9_007_199_254_740_991
  # Arrays and maps may nest this deep in an `Any` (or JSON) value.
  @max_depth 512

  def max_depth, do: @max_depth

  @doc "The clock after `len` units from `clock`. Throws when it leaves the u32 range."
  def clock_end(clock, len) when clock + len <= @max_clock, do: clock + len
  def clock_end(_clock, _len), do: throw(:unexpected_value)

  def read_var_uint(<<0::1, v::7, rest::binary>>), do: {v, rest}
  def read_var_uint(<<1::1, a::7, 0::1, b::7, rest::binary>>), do: {a ||| b <<< 7, rest}

  def read_var_uint(<<1::1, a::7, 1::1, b::7, 0::1, c::7, rest::binary>>),
    do: {a ||| b <<< 7 ||| c <<< 14, rest}

  # client ids are random 32 bit numbers: four and five bytes are common too
  def read_var_uint(<<1::1, a::7, 1::1, b::7, 1::1, c::7, 0::1, d::7, rest::binary>>),
    do: {a ||| b <<< 7 ||| c <<< 14 ||| d <<< 21, rest}

  def read_var_uint(<<1::1, a::7, 1::1, b::7, 1::1, c::7, 1::1, d::7, 0::1, e::7, rest::binary>>),
    do: {a ||| b <<< 7 ||| c <<< 14 ||| d <<< 21 ||| e <<< 28, rest}

  def read_var_uint(bin), do: read_var_uint(bin, 0, 0)

  # 10 bytes hold any 64 bit integer; without a limit a long run of continuation bytes
  # would build an ever growing integer
  defp read_var_uint(_, _, shift) when shift >= 70, do: throw(:invalid_var_int)

  defp read_var_uint(<<1::1, v::7, rest::binary>>, acc, shift),
    do: read_var_uint(rest, acc ||| v <<< shift, shift + 7)

  defp read_var_uint(<<0::1, v::7, rest::binary>>, acc, shift), do: {acc ||| v <<< shift, rest}
  defp read_var_uint(<<>>, _, _), do: throw(:invalid_var_int)

  @doc "A client id. Yjs cannot read an update that names one past the limit anywhere."
  def read_client(bin) do
    {client, _rest} = read = read_var_uint(bin)
    check_client!(client)
    read
  end

  def check_client!(client) when client <= @max_safe_integer, do: client
  def check_client!(_client), do: throw(:unexpected_value)

  def read_var_int(<<cont::1, sign::1, v::6, rest::binary>>) do
    {n, rest} =
      if cont == 1 do
        {more, rest} = read_var_uint(rest)
        {v ||| more <<< 6, rest}
      else
        {v, rest}
      end

    {if(sign == 1, do: -n, else: n), rest}
  end

  def read_var_int(<<>>), do: throw(:invalid_var_int)

  # a length below 128 takes one byte
  def read_var_string(<<0::1, len::7, s::binary-size(len), rest::binary>>), do: {s, rest}

  def read_var_string(bin) do
    {len, rest} = read_var_uint(bin)

    if len <= byte_size(rest),
      do: :erlang.split_binary(rest, len),
      else: throw({:end_of_buffer, len})
  end

  def read_var_buf(bin), do: read_var_string(bin)

  @doc """
  `bin` for the document to keep. What is cut out of a binary refers to all of it: the
  smallest text would hold on to the whole update that it came with. So it is copied, unless
  it is at least three quarters of what it is cut out of. (When a text is cut in two and one
  part goes on referring to all of it, the other part is a small one: little is held twice.
  And a text that is cut again and again is not copied each time.)
  """
  # (OTP 27 gives the size of a binary on the heap in bits: those are copied for nothing)
  def own(bin) do
    if 3 * :binary.referenced_byte_size(bin) > 4 * byte_size(bin),
      do: :binary.copy(bin),
      else: bin
  end

  @doc "`String.valid?/1`, with ASCII seven bytes at a time (what fits in a small integer)."
  def valid_utf8?(<<x::56, rest::binary>>) when (x &&& 0x80808080808080) == 0,
    do: valid_utf8?(rest)

  def valid_utf8?(<<c, rest::binary>>) when c < 0x80, do: valid_utf8?(rest)
  def valid_utf8?(<<>>), do: true
  def valid_utf8?(rest), do: String.valid?(rest)

  @doc "Like read_var_string/1 for what must be UTF-8, as text is for Yjs, which cannot read it otherwise."
  def read_text(bin) do
    {s, rest} = read_var_string(bin)
    if valid_utf8?(s), do: {own(s), rest}, else: throw(:invalid_utf8)
  end

  def read_any(bin), do: read_any(bin, 0)

  defp read_any(<<127, rest::binary>>, _), do: {:undefined, rest}
  defp read_any(<<126, rest::binary>>, _), do: {nil, rest}

  # past what JavaScript counts exactly, as in lib0 (larger ones are written with tag 122)
  defp read_any(<<125, rest::binary>>, _) do
    {n, _rest} = read = read_var_int(rest)
    if abs(n) <= @max_safe_integer, do: read, else: throw(:invalid_var_int)
  end

  defp read_any(<<124, f::float-32, rest::binary>>, _), do: {f, rest}
  defp read_any(<<123, f::float-64, rest::binary>>, _), do: {f, rest}
  defp read_any(<<124, sign::1, 0xFF::8, m::23, rest::binary>>, _), do: {no_float(sign, m), rest}
  defp read_any(<<123, sign::1, 0x7FF::11, m::52, r::binary>>, _), do: {no_float(sign, m), r}
  defp read_any(<<122, n::signed-64, rest::binary>>, _), do: {n, rest}
  defp read_any(<<121, rest::binary>>, _), do: {false, rest}
  defp read_any(<<120, rest::binary>>, _), do: {true, rest}
  defp read_any(<<119, rest::binary>>, _), do: read_text(rest)

  defp read_any(<<tag, _::binary>>, depth) when tag in 117..118 and depth >= @max_depth,
    do: throw(:unexpected_value)

  defp read_any(<<118, rest::binary>>, depth) do
    {len, rest} = read_var_uint(rest)

    {pairs, rest} =
      read_n(rest, len, fn r ->
        {k, r} = read_text(r)
        {v, r} = read_any(r, depth + 1)
        {{k, v}, r}
      end)

    {pairs |> Enum.reverse() |> Map.new(), rest}
  end

  defp read_any(<<117, rest::binary>>, depth) do
    {len, rest} = read_var_uint(rest)
    read_n(rest, len, &read_any(&1, depth + 1))
  end

  defp read_any(<<116, rest::binary>>, _) do
    {b, rest} = read_var_buf(rest)
    {{:buffer, own(b)}, rest}
  end

  defp read_any(<<>>, _), do: throw({:end_of_buffer, 1})
  defp read_any(_, _), do: throw(:unexpected_value)

  defp no_float(0, 0), do: :inf
  defp no_float(1, 0), do: :"-inf"
  defp no_float(_sign, _mantissa), do: :NaN

  def read_n(bin, n, fun), do: read_n(bin, n, fun, [])
  defp read_n(bin, 0, _fun, acc), do: {Enum.reverse(acc), bin}

  defp read_n(bin, n, fun, acc) do
    {v, rest} = fun.(bin)
    read_n(rest, n - 1, fun, [v | acc])
  end
end
