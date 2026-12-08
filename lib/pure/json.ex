defmodule Yex.Pure.Json do
  @moduledoc false
  # Elixir's JSON module arrived in 1.18. On older versions a small encoder/decoder with
  # the same output stands in, so the pure backend still needs no dependencies.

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
          acc = Map.put(acc, k, v)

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
      case Integer.parse(h, 16) do
        {cp, ""} when cp not in 0xD800..0xDFFF -> string(r, [<<cp::utf8>> | acc])
        _ -> throw({:json, :invalid_escape})
      end
    end

    defp string(<<?\\, _::binary>>, _acc), do: throw({:json, :invalid_escape})
    defp string(<<c, _::binary>>, _acc) when c < 0x20, do: throw({:json, {:invalid_byte, c}})
    defp string(<<c, r::binary>>, acc), do: string(r, [c | acc])
    defp string(<<>>, _acc), do: throw({:json, :unexpected_end})

    defp number(b) do
      {num, r} = take_number(b, [])

      if String.contains?(num, [".", "e", "E"]) do
        case Float.parse(num) do
          {f, ""} -> {f, r}
          _ -> throw({:json, :invalid_number})
        end
      else
        case Integer.parse(num) do
          {i, ""} -> {i, r}
          _ -> throw({:json, :invalid_number})
        end
      end
    end

    defp take_number(<<c, r::binary>>, acc) when c in ?0..?9 or c in [?-, ?+, ?., ?e, ?E],
      do: take_number(r, [c | acc])

    defp take_number(r, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), r}
  end
end
