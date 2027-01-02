defmodule Yex.Pure.Names do
  @moduledoc false
  # The keys of maps, tags of elements and formats of text are a few that come over and over.
  # Read from an update, each is a term of its own. The store has a table of them (`names`),
  # so that equal ones are one term.
  #
  # What an update can put there is limited: the table takes the first @most short ones and is
  # full then. Names that are not in it are kept as they came.

  alias Yex.Pure.Lib0

  @most 256
  @longest 64

  @doc "The decoded `structs` with the names in them shared: `{store, structs}`."
  def share_all(s, structs) do
    {structs, names} = Enum.map_reduce(structs, s.names, &share_struct/2)
    {put_names(s, names), structs}
  end

  defp share_struct(%{parent_sub: nil, content: content} = st, names)
       when is_binary(content) or elem(content, 0) not in [:type, :format],
       do: {st, names}

  defp share_struct(%{parent_sub: key, content: content} = st, names) do
    {key, names} = share_name(key, names)
    {content, names} = share_content(content, names)
    {%{st | parent_sub: key, content: content}, names}
  end

  # (collected, or to be skipped)
  defp share_struct(st, names), do: {st, names}

  @doc "The key and the content of a new item, shared: `{store, key, content}`."
  def share(s, key, content) do
    {key, names} = share_name(key, s.names)
    {content, names} = share_content(content, names)
    {put_names(s, names), key, content}
  end

  defp put_names(%{names: names} = s, new) when map_size(names) == map_size(new), do: s
  defp put_names(s, names), do: %{s | names: names}

  defp share_name(nil, names), do: {nil, names}
  defp share_name(name, names), do: if(short?(name), do: shared(name, names), else: {name, names})

  defp share_content({:type, kind, tag} = content, names) when kind != :weak_link,
    do: if(short?(tag), do: shared(content, names), else: {content, names})

  defp share_content({:format, key, value} = content, names),
    do: if(short?(key) and short?(value), do: shared(content, names), else: {content, names})

  defp share_content(content, names), do: {content, names}

  defp short?(term) when is_binary(term), do: byte_size(term) <= @longest
  defp short?(term), do: is_atom(term)

  defp shared(term, names) do
    case names do
      %{^term => own} -> {own, names}
      _ when map_size(names) < @most -> add(own(term), names)
      _ -> {term, names}
    end
  end

  defp add(term, names), do: {term, Map.put(names, term, term)}

  # (the table keeps them as long as the document is there)
  defp own({:type, kind, tag}), do: {:type, kind, own(tag)}
  defp own({:format, key, value}), do: {:format, own(key), own(value)}
  defp own(term) when is_binary(term), do: Lib0.own(term)
  defp own(term), do: term
end
