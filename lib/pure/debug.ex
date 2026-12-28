defmodule Yex.Pure.Debug do
  @moduledoc false
  # Decoded updates as text for people, see `Yex.LocalDoc.Update.debug/2`.
  alias Yex.Pure.{Content, Weak}

  def update({clients, ds}) do
    structs = for {_, structs} <- Enum.sort(clients), st <- structs, do: struct_line(st)

    deleted =
      for {client, ranges} <- Enum.sort(ds),
          {clock, len} <- Enum.sort(ranges),
          do: ["delete ", range({client, clock}, len)]

    IO.iodata_to_binary(for line <- structs ++ deleted, do: [line, ?\n])
  end

  defp struct_line(%{kind: kind, id: id, len: len}) when kind in [:gc, :skip],
    do: [range(id, len), ?\s, to_string(kind)]

  defp struct_line(%{id: id, len: len} = st) do
    [range(id, len), ?\s, content(st.content), place(st)]
  end

  defp place(st) do
    [
      after: st.origin && id(st.origin),
      before: st.right_origin && id(st.right_origin),
      in: parent(st.parent),
      key: st.parent_sub && inspect(st.parent_sub, printable_limit: :infinity)
    ]
    |> Enum.map(fn {name, text} -> if text, do: [?\s, to_string(name), ?\s, text], else: [] end)
  end

  defp parent({:root, name}), do: inspect(name, printable_limit: :infinity)
  defp parent({:id, id}), do: id(id)
  defp parent(nil), do: nil

  defp content({:deleted}), do: "deleted"
  defp content({:string, s}), do: ["string ", value(s)]
  defp content({:binary, b}), do: ["binary ", value({:buffer, b})]
  defp content({:embed, v}), do: ["embed ", value(v)]
  defp content({:format, k, v}), do: ["format ", value(k), ?\s, value(v)]
  defp content({:json, l}), do: ["json ", value(l)]
  defp content({:json_chunks, _, _} = c), do: content({:json, Content.values(c)})
  defp content({:doc, guid, opts}), do: ["doc ", value(guid), ?\s, value(opts)]
  defp content({:move, bytes}), do: ["move ", value({:buffer, bytes})]

  defp content({:type, :weak_link, source}) do
    {{from, to}, _rest} = Weak.decode(source)
    ["weak_link from ", border(from), " to ", border(to)]
  end

  defp content({:type, kind, nil}), do: to_string(kind)
  defp content({:type, kind, tag}), do: [to_string(kind), ?\s, value(tag)]
  defp content(any), do: ["any ", any |> Content.values() |> value()]

  defp border({scope, assoc}), do: [to_string(assoc), ?\s, scope(scope)]

  defp scope({:root, name}), do: value(name)
  defp scope({_, id}), do: id(id)

  # (numbers as they are written: an integer and a float are not the same bytes)
  defp value(v), do: v |> plain() |> inspect(limit: :infinity, printable_limit: :infinity)

  defp plain({:buffer, b}), do: %Yex.Buffer{data: b}
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, plain(v)} end)
  defp plain(v), do: v

  defp id({client, clock}), do: "#{client}:#{clock}"
  defp range(id, 1), do: id(id)
  defp range({_, clock} = id, len), do: "#{id(id)}-#{clock + len - 1}"
end
