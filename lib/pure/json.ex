defmodule Yex.Pure.Json do
  @moduledoc false
  # Elixir's JSON module arrived in 1.18. On older versions a small encoder/decoder with
  # the same output stands in, so the pure Elixir code still needs no dependencies.

  @doc """
  Decodes JSON a peer wrote. JavaScript writes half of a surrogate pair as an escape, which is
  no UTF-8: it becomes U+FFFD, as where Yjs splits a string there. An integer that takes more
  than 64 bits, which an update cannot hold, becomes a float, as all numbers are there.
  """
  def parse(bin) do
    with :error <- try_decode(bin) do
      case replace_lone_surrogates(bin) do
        ^bin -> :error
        bin -> try_decode(bin)
      end
    end
  end

  @doc """
  Whether `parse/1` can read `bin`. Every awareness message is asked about: the plain JSON
  they are made of is checked without building the value, and anything else is parsed.
  """
  def valid?(bin), do: plain_value(bin, []) or parse(bin) != :error

  # `open` holds the arrays and objects around: what follows a value depends on the last one
  defp plain_value(<<?", r::binary>>, open), do: plain_string(r, open)
  defp plain_value(<<?{, ?", r::binary>>, open), do: plain_string(r, [:key | open])
  defp plain_value(<<"{}", r::binary>>, open), do: plain_next(r, open)
  defp plain_value(<<"[]", r::binary>>, open), do: plain_next(r, open)
  defp plain_value(<<?[, r::binary>>, open), do: plain_value(r, [:array | open])
  defp plain_value(<<?0, r::binary>>, open), do: plain_next(r, open)
  defp plain_value(<<c, r::binary>>, open) when c in ?1..?9, do: plain_integer(r, open, 17)
  defp plain_value(<<"null", r::binary>>, open), do: plain_next(r, open)
  defp plain_value(<<"true", r::binary>>, open), do: plain_next(r, open)
  defp plain_value(<<"false", r::binary>>, open), do: plain_next(r, open)
  defp plain_value(_, _open), do: false

  # `left`: more digits than that may be out of range
  defp plain_integer(<<c, r::binary>>, open, left) when c in ?0..?9 and left > 0,
    do: plain_integer(r, open, left - 1)

  defp plain_integer(r, open, _left), do: plain_next(r, open)

  # printable ASCII without escapes
  defp plain_string(<<?", ?:, r::binary>>, [:key | open]), do: plain_value(r, [:object | open])
  defp plain_string(<<?", _::binary>>, [:key | _]), do: false
  defp plain_string(<<?", r::binary>>, open), do: plain_next(r, open)

  defp plain_string(<<c, r::binary>>, open) when c in 0x20..0x7E and c != ?\\,
    do: plain_string(r, open)

  defp plain_string(_, _open), do: false

  # after a value
  defp plain_next(<<?,, ?", r::binary>>, [:object | open]), do: plain_string(r, [:key | open])
  defp plain_next(<<?}, r::binary>>, [:object | open]), do: plain_next(r, open)
  defp plain_next(<<?,, r::binary>>, [:array | _] = open), do: plain_value(r, open)
  defp plain_next(<<?], r::binary>>, [:array | open]), do: plain_next(r, open)
  defp plain_next(rest, open), do: rest == "" and open == []

  # (a number out of range raises)
  defp try_decode(bin) do
    case decode(bin) do
      {:ok, value} -> {:ok, floats(value)}
      {:error, _} -> :error
    end
  rescue
    _ -> :error
  end

  defp floats(n) when is_integer(n) and n not in -0x8000000000000000..0x7FFFFFFFFFFFFFFF,
    do: n * 1.0

  defp floats(l) when is_list(l), do: Enum.map(l, &floats/1)
  defp floats(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, floats(v)} end)
  defp floats(v), do: v

  defp replace_lone_surrogates(bin) do
    Regex.replace(
      ~r/\\(?:u[dD][89abAB][0-9a-fA-F]{2}\\u[dD][c-fC-F][0-9a-fA-F]{2}|(u[dD][89a-fA-F][0-9a-fA-F]{2})|.)/s,
      bin,
      fn
        escape, "" -> escape
        _lone, _ -> "\\ufffd"
      end
    )
  end

  if Code.ensure_loaded?(JSON) do
    def encode!(term), do: JSON.encode!(term)
    def decode(bin), do: JSON.decode(bin)
    def decode!(bin), do: JSON.decode!(bin)
  else
    def encode!(term), do: IO.iodata_to_binary(enc(term))

    def decode!(bin) do
      case decode(bin) do
        {:ok, v} -> v
        {:error, reason} -> raise ArgumentError, "invalid JSON: #{inspect(reason)}"
      end
    end

    def decode(bin) when is_binary(bin) do
      unless String.valid?(bin), do: throw({:json, :invalid_utf8})
      {v, rest} = value(ws(bin))

      case ws(rest) do
        "" -> {:ok, v}
        <<c, _::binary>> -> {:error, {:invalid_byte, c}}
      end
    catch
      {:json, reason} -> {:error, reason}
    end

    # ------------------------------------------------------------ encoding

    defp enc(nil), do: "null"
    defp enc(true), do: "true"
    defp enc(false), do: "false"
    defp enc(a) when is_atom(a), do: str(Atom.to_string(a))
    defp enc(b) when is_binary(b), do: str(b)
    defp enc(i) when is_integer(i), do: Integer.to_string(i)
    defp enc(f) when is_float(f), do: :erlang.float_to_binary(f, [:short])

    defp enc(l) when is_list(l),
      do: ["[", Enum.map_intersperse(l, ",", &enc/1), "]"]

    defp enc(m) when is_map(m) do
      pairs = Enum.map_intersperse(m, ",", fn {k, v} -> [str(key(k)), ":", enc(v)] end)
      ["{", pairs, "}"]
    end

    defp key(k) when is_binary(k), do: k
    defp key(k) when is_atom(k), do: Atom.to_string(k)
    defp key(k), do: to_string(k)

    defp str(s), do: [?", esc(s, []), ?"]

    defp esc(<<>>, acc), do: Enum.reverse(acc)
    defp esc(<<?", r::binary>>, acc), do: esc(r, ["\\\"" | acc])
    defp esc(<<?\\, r::binary>>, acc), do: esc(r, ["\\\\" | acc])
    defp esc(<<?\n, r::binary>>, acc), do: esc(r, ["\\n" | acc])
    defp esc(<<?\r, r::binary>>, acc), do: esc(r, ["\\r" | acc])
    defp esc(<<?\t, r::binary>>, acc), do: esc(r, ["\\t" | acc])
    defp esc(<<?\b, r::binary>>, acc), do: esc(r, ["\\b" | acc])
    defp esc(<<?\f, r::binary>>, acc), do: esc(r, ["\\f" | acc])

    defp esc(<<c, r::binary>>, acc) when c < 0x20,
      do: esc(r, ["\\u" <> String.pad_leading(Integer.to_string(c, 16), 4, "0") | acc])

    defp esc(<<c, r::binary>>, acc), do: esc(r, [c | acc])

    # ------------------------------------------------------------ decoding

    defp ws(<<c, r::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: ws(r)
    defp ws(b), do: b

    defp value("null" <> r), do: {nil, r}
    defp value("true" <> r), do: {true, r}
    defp value("false" <> r), do: {false, r}
    defp value(<<?", r::binary>>), do: string(r, [])
    defp value(<<?[, r::binary>>), do: array(ws(r), [])
    defp value(<<?{, r::binary>>), do: object(ws(r), %{})
    defp value(<<c, _::binary>> = b) when c == ?- or c in ?0..?9, do: number(b)
    defp value(<<c, _::binary>>), do: throw({:json, {:invalid_byte, c}})
    defp value(<<>>), do: throw({:json, :unexpected_end})

    defp array(<<?], r::binary>>, []), do: {[], r}

    defp array(b, acc) do
      {v, r} = value(b)

      case ws(r) do
        <<?,, r::binary>> -> array(ws(r), [v | acc])
        <<?], r::binary>> -> {Enum.reverse([v | acc]), r}
        _ -> throw({:json, :unexpected_end})
      end
    end

    defp object(<<?}, r::binary>>, acc) when acc == %{}, do: {acc, r}

    defp object(<<?", r::binary>>, acc) do
      {k, r} = string(r, [])

      case ws(r) do
        <<?:, r::binary>> ->
          {v, r} = value(ws(r))
          # (of a repeated key the first one stays, as in JSON)
          acc = Map.put_new(acc, k, v)

          case ws(r) do
            <<?,, r::binary>> -> object(ws(r), acc)
            <<?}, r::binary>> -> {acc, r}
            _ -> throw({:json, :unexpected_end})
          end

        _ ->
          throw({:json, :unexpected_end})
      end
    end

    defp object(_, _), do: throw({:json, :unexpected_end})

    defp string(<<?", r::binary>>, acc), do: {IO.iodata_to_binary(Enum.reverse(acc)), r}

    defp string(<<?\\, e, r::binary>>, acc) when e in [?", ?\\, ?/],
      do: string(r, [e | acc])

    defp string(<<?\\, ?n, r::binary>>, acc), do: string(r, [?\n | acc])
    defp string(<<?\\, ?r, r::binary>>, acc), do: string(r, [?\r | acc])
    defp string(<<?\\, ?t, r::binary>>, acc), do: string(r, [?\t | acc])
    defp string(<<?\\, ?b, r::binary>>, acc), do: string(r, [?\b | acc])
    defp string(<<?\\, ?f, r::binary>>, acc), do: string(r, [?\f | acc])

    defp string(<<?\\, ?u, h::binary-4, ?\\, ?u, l::binary-4, r::binary>>, acc)
         when binary_part(h, 0, 1) in ["d", "D"] do
      hi = String.to_integer(h, 16)
      lo = String.to_integer(l, 16)

      if hi in 0xD800..0xDBFF and lo in 0xDC00..0xDFFF do
        string(r, [<<0x10000 + (hi - 0xD800) * 0x400 + (lo - 0xDC00)::utf8>> | acc])
      else
        throw({:json, :invalid_escape})
      end
    end

    defp string(<<?\\, ?u, h::binary-4, r::binary>>, acc) do
      with true <- h =~ ~r/\A[0-9a-fA-F]{4}\z/,
           cp when cp not in 0xD800..0xDFFF <- String.to_integer(h, 16) do
        string(r, [<<cp::utf8>> | acc])
      else
        _ -> throw({:json, :invalid_escape})
      end
    end

    defp string(<<?\\, _::binary>>, _acc), do: throw({:json, :invalid_escape})
    defp string(<<c, _::binary>>, _acc) when c < 0x20, do: throw({:json, {:invalid_byte, c}})
    defp string(<<c, r::binary>>, acc), do: string(r, [c | acc])
    defp string(<<>>, _acc), do: throw({:json, :unexpected_end})

    defp number(b) do
      {num, r} = take_number(b, [])

      case Regex.run(~r/\A(-?(?:0|[1-9][0-9]*))(\.[0-9]+)?([eE][+-]?[0-9]+)?\z/, num) do
        nil -> throw({:json, :invalid_number})
        [_, _] -> {String.to_integer(num), r}
        # (`1e5` is no float to Elixir)
        [_, int, "", exponent] -> {String.to_float(int <> ".0" <> exponent), r}
        _ -> {String.to_float(num), r}
      end
    end

    defp take_number(<<c, r::binary>>, acc) when c in ?0..?9 or c in [?-, ?+, ?., ?e, ?E],
      do: take_number(r, [c | acc])

    defp take_number(r, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), r}
  end
end
