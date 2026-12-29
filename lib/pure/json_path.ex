defmodule Yex.Pure.JsonPath do
  @moduledoc false
  # Port of yrs json_path: the parser (json_path/parse.rs) and the evaluator
  # over a read transaction (json_path/iter_txn.rs). Values are walked in their
  # Elixir output form: shared types as Yex structs, plain values as maps/lists.

  alias Yex.LocalDoc
  alias Yex.Pure.{Ops, Store, Types, Xml}

  # ------------------------------------------------------------------ parsing

  def parse(path) do
    if String.valid?(path),
      do: parse(path, path, []),
      else: {:error, "Path is not valid UTF-8"}
  end

  defp parse(<<>>, _path, acc), do: {:ok, Enum.reverse(acc)}
  defp parse("$" <> rest, path, acc), do: parse(rest, path, [:root | acc])
  defp parse("@" <> rest, path, acc), do: parse(rest, path, [:current | acc])
  defp parse(".." <> rest, path, acc), do: parse(rest, path, [:descend | acc])
  defp parse(".*" <> rest, path, acc), do: parse(rest, path, [:wildcard | acc])
  defp parse("*" <> rest, path, acc), do: parse(rest, path, [:wildcard | acc])

  defp parse("." <> rest, path, acc) do
    case String.next_codepoint(rest) do
      nil ->
        {:error, "Path cannot end with '.': `#{path}`"}

      {c, _} ->
        if alpha?(c) do
          {name, rest} = take_name(rest, "")
          parse(rest, path, [{:member, name} | acc])
        else
          {:error, invalid_char(c, path)}
        end
    end
  end

  defp parse("[" <> rest, path, acc) do
    {slice, rest} = take_bracket(rest, 1, false, "")

    case bracket_token(slice, path) do
      {:error, _} = e -> e
      tok -> parse(rest, path, [tok | acc])
    end
  end

  defp parse(bin, path, acc) do
    {c, _} = String.next_codepoint(bin)

    if alpha?(c) do
      {name, rest} = take_name(bin, "")
      parse(rest, path, [{:member, name} | acc])
    else
      {:error, invalid_char(c, path)}
    end
  end

  defp alpha?(c), do: String.match?(c, ~r/^\p{L}$/u)
  defp name_char?(c), do: c == "_" or String.match?(c, ~r/^[\p{L}\p{N}]$/u)

  defp take_name(bin, acc) do
    case String.next_codepoint(bin) do
      {c, rest} -> if name_char?(c), do: take_name(rest, acc <> c), else: {acc, bin}
      nil -> {acc, bin}
    end
  end

  # yrs keeps the slice open when the closing brace is missing
  defp take_bracket(<<>>, _n, _q, acc), do: {acc, <<>>}

  defp take_bracket(<<c::utf8, rest::binary>>, n, q, acc) do
    n = if c == ?[, do: n + 1, else: n

    if c == ?] and n - 1 == 0 and not q do
      {acc, rest}
    else
      take_bracket(
        rest,
        if(c == ?], do: n - 1, else: n),
        if(c == ?', do: not q, else: q),
        acc <> <<c::utf8>>
      )
    end
  end

  defp bracket_token("*", _path), do: :wildcard

  defp bracket_token(slice, path) do
    cond do
      int?(slice) ->
        {:index, String.to_integer(slice)}

      String.starts_with?(slice, "?") ->
        {:error, "JSON Path predicate expressions are not supported yet: `#{slice}`"}

      String.contains?(slice, ":") ->
        parts = String.split(slice, ":")

        {:slice, slice_part(parts, 0, 0), slice_part(parts, 1, :infinity),
         slice_part(parts, 2, 1)}

      String.contains?(slice, ",") ->
        union(slice)

      String.length(slice) >= 2 and String.starts_with?(slice, "'") and
          String.ends_with?(slice, "'") ->
        {:member, String.slice(slice, 1..-2//1)}

      true ->
        {:error, "substring `#{slice}` is not supported: `#{path}`"}
    end
  end

  defp slice_part(parts, i, default) do
    with p when is_binary(p) <- Enum.at(parts, i),
         {n, ""} when n >= 0 <- Integer.parse(p) do
      n
    else
      _ -> default
    end
  end

  defp found({:ok, v}), do: [v]
  defp found(_), do: []

  defp int?(s), do: match?({_, ""}, Integer.parse(s))

  defp union(slice) do
    [first | _] = parts = slice |> String.split(",") |> Enum.map(&String.trim/1)

    if quoted?(first) do
      case Enum.find(parts, &(not quoted?(&1))) do
        nil -> {:member_union, Enum.map(parts, &String.slice(&1, 1..-2//1))}
        bad -> {:error, "substring `#{bad}` is missing pairing `'` symbol"}
      end
    else
      if Enum.all?(parts, &int?/1),
        do: {:index_union, Enum.map(parts, &String.to_integer/1)},
        else:
          {:error,
           "substring `#{slice}` doesn't contain valid union of keys or indices: invalid digit found in string"}
    end
  end

  defp quoted?(n),
    do: String.length(n) >= 2 and String.starts_with?(n, "'") and String.ends_with?(n, "'")

  defp invalid_char(c, path), do: "Invalid character `#{c}` in path: `#{path}`"

  # ------------------------------------------------------------------ evaluation

  def eval(_s, []), do: []

  # What follows a "$" matches the same, whatever led there. So each part is evaluated once,
  # and matches once, if there is any way through those before it. (yrs matches once for each
  # way, and their number can grow exponentially with the length of the path.)
  def eval(s, tokens), do: eval(s, tokens, false)

  defp eval(s, tokens, desc) do
    {part, rest} = Enum.split_while(tokens, &(&1 != :root))
    toks = List.to_tuple(part)

    case rest do
      # (the document itself is no value, so a path that ends there has no match, as in yrs)
      [] ->
        s |> run(toks, 0, :root, desc) |> Enum.reject(&(&1 == :root))

      [:root | rest] ->
        # a '..' also counts for the parts after it
        if reaches_end?(s, toks, 0, :root, desc),
          do: eval(s, rest, desc or :descend in part),
          else: []
    end
  end

  # Whether `run/5` has any match. A union can name the same value twice, which leads to
  # nothing new.
  defp reaches_end?(_s, toks, i, _cur, _desc) when i == tuple_size(toks), do: true

  defp reaches_end?(s, toks, i, cur, desc) do
    tok = elem(toks, i)

    case step(s, tok, cur) do
      {:one, v} ->
        reaches_end?(s, toks, i + 1, v, desc)

      {:many, vs} ->
        vs = if match?({_, _}, tok), do: Enum.uniq(vs), else: vs
        Enum.any?(vs, &reaches_end?(s, toks, i + 1, &1, desc or tok == :descend))

      :none ->
        desc and Enum.any?(children(s, cur) || [], &reaches_end?(s, toks, i, &1, desc))
    end
  end

  defp run(_s, toks, i, cur, _desc) when i == tuple_size(toks), do: [cur]

  defp run(s, toks, i, cur, desc) do
    case step(s, elem(toks, i), cur) do
      {:one, v} ->
        run(s, toks, i + 1, v, desc)

      {:many, vs} ->
        desc = desc or elem(toks, i) == :descend
        Enum.flat_map(vs, &run(s, toks, i + 1, &1, desc))

      :none when desc ->
        # inside '..' a segment that does not match is retried on every child
        vs = children(s, cur) || []
        Enum.flat_map(vs, &run(s, toks, i, &1, desc))

      :none ->
        []
    end
  end

  defp step(_s, :current, cur), do: {:one, cur}

  defp step(s, {:member, k}, cur) do
    case member(s, cur, k) do
      :error -> :none
      {:ok, v} -> {:one, v}
    end
  end

  defp step(s, {:index, i}, cur) do
    case index(s, cur, i) do
      :error -> :none
      {:ok, v} -> {:one, v}
    end
  end

  defp step(s, tok, cur) when tok in [:wildcard, :descend] do
    case children(s, cur) do
      nil -> :none
      vs -> {:many, vs}
    end
  end

  defp step(s, {:slice, from, to, by}, cur) do
    case list(s, cur) do
      nil ->
        :none

      vs ->
        n = if to == :infinity, do: length(vs), else: max(to - from, 0)
        {:many, vs |> Enum.drop(from) |> Enum.take(n) |> Enum.take_every(max(by, 1))}
    end
  end

  defp step(s, {:member_union, keys}, cur) do
    if cur == :root or is_struct(cur, LocalDoc.Map) or (is_map(cur) and not is_struct(cur)) do
      {:many, Enum.flat_map(keys, &found(member(s, cur, &1)))}
    else
      :none
    end
  end

  defp step(s, {:index_union, idx}, cur) do
    case list(s, cur) do
      nil -> :none
      _ -> {:many, Enum.flat_map(idx, &found(index(s, cur, &1)))}
    end
  end

  defp member(s, :root, k) do
    case Store.branch(s, {:root, k}) do
      nil -> :error
      _ -> {:ok, Types.out_type(s, {:root, k})}
    end
  end

  defp member(s, %mod{} = t, k)
       when mod in [LocalDoc.Map, LocalDoc.XmlElement, LocalDoc.XmlText, LocalDoc.UnknownType] do
    case Types.map_get_item(s, Ops.id_of(t), k) do
      nil -> :error
      it -> {:ok, Types.item_value(s, it)}
    end
  end

  defp member(_s, m, k) when is_map(m) and not is_struct(m), do: Map.fetch(m, k)
  defp member(_s, _cur, _k), do: :error

  defp index(s, cur, i) do
    case list(s, cur) do
      nil ->
        :error

      vs ->
        i = if i < 0, do: length(vs) + i, else: i
        if i >= 0 and i < length(vs), do: {:ok, Enum.at(vs, i)}, else: :error
    end
  end

  # ordered children for index / slice operators
  defp list(_s, l) when is_list(l), do: l
  defp list(s, %LocalDoc.Array{} = a), do: Types.list_values(s, Ops.id_of(a))

  defp list(s, %mod{} = x) when mod in [LocalDoc.XmlElement, LocalDoc.XmlFragment],
    do: Xml.children(s, Ops.id_of(x))

  defp list(_s, _), do: nil

  # children for wildcard / recursive descent
  defp children(s, :root) do
    for {{:root, name}, _} <- s.branches, do: Types.out_type(s, {:root, name})
  end

  defp children(s, %LocalDoc.Map{} = m),
    do: for({_k, it} <- Types.map_entries(s, Ops.id_of(m)), do: Types.item_value(s, it))

  # a type nobody has named yet
  defp children(_s, %LocalDoc.UnknownType{}), do: nil

  defp children(_s, m) when is_map(m) and not is_struct(m), do: Map.values(m)
  defp children(s, cur), do: list(s, cur)
end
