defmodule Fuzz.Support do
  @moduledoc false
  # What the targets in fuzz/*.exs have in common.
  alias Yex.LocalDoc
  require LocalDoc

  defmodule Mismatch do
    @moduledoc false
    # What `check!/3` and `same!/3` raise, to tell it from a crash of the code.
    defexception [:message]
  end

  @kinds [:text, :array, :map, :xml_fragment]

  @doc "The modules whose branches guide the fuzzer: the pure Elixir ones."
  def modules do
    Application.load(:y_ex)

    for module <- Application.spec(:y_ex, :modules),
        name = inspect(module),
        String.starts_with?(name, ["Yex.Pure.", "Yex.LocalDoc", "Yex.LocalSync", "Yex.LocalAw"]),
        do: module
  end

  def check!(true, _what, _info), do: :ok
  def check!(false, what, info), do: raise(Mismatch, "#{what}: #{inspect(info, limit: 200)}")

  # (a 64 bit integer that a float holds exactly is written as a float, as in yrs)
  def same!(a, b, what) do
    if a == b,
      do: :ok,
      else: raise(Mismatch, "#{what}\n  left: #{show(a)}\n right: #{show(b)}")
  end

  defp show(term), do: inspect(term, limit: 200, printable_limit: 2000)

  def root(kind, name), do: apply(LocalDoc, kind, [name])

  @doc "Every root as every kind that it can be read as, through all the readers."
  def contents(doc), do: contents(doc, readable(doc))

  @doc "The root types that `doc` can be read as."
  def readable(doc) do
    # (a root of a known kind cannot be read as another)
    kinds = Map.new(LocalDoc.roots(doc))
    types = for {name, _} <- Enum.sort(kinds), kind <- @kinds, do: root(kind, name)
    Enum.filter(types, &readable?(doc, &1))
  end

  @doc "What the root types `types` hold."
  def contents(doc, types) do
    # a root that holds nothing is the same as one that is not there
    for type <- types, content = read(doc, type), content != :empty, do: {type, content}
  end

  defp readable?(doc, type) do
    _ = LocalDoc.to_json(doc, type)
    true
  rescue
    ArgumentError -> false
  end

  defp read(doc, %LocalDoc.Text{} = t) do
    delta = doc |> LocalDoc.Text.to_delta(t) |> delta()

    {LocalDoc.Text.to_string(doc, t), LocalDoc.Text.length(doc, t), plain(doc, delta)}
    |> or_empty({"", 0, []})
  end

  defp read(doc, %LocalDoc.Array{} = a) do
    list = LocalDoc.Array.to_list(doc, a)
    same!(LocalDoc.Array.length(doc, a), length(list), "array length")
    or_empty({LocalDoc.to_json(doc, a), plain(doc, list)}, {[], []})
  end

  defp read(doc, %LocalDoc.Map{} = m) do
    map = LocalDoc.Map.to_map(doc, m)
    same!(LocalDoc.Map.size(doc, m), map_size(map), "map size")
    same!(Enum.sort(LocalDoc.Map.keys(doc, m)), Enum.sort(Map.keys(map)), "map keys")
    or_empty({LocalDoc.to_json(doc, m), plain(doc, map)}, {%{}, %{}})
  end

  defp read(doc, %LocalDoc.XmlFragment{} = x) do
    children = LocalDoc.XmlFragment.children(doc, x)
    # (the children leave out what is no shared type, which an update can put there)
    check!(LocalDoc.XmlFragment.length(doc, x) >= length(children), "xml length", children)
    or_empty({LocalDoc.XmlFragment.to_string(doc, x), plain(doc, children)}, {"", []})
  end

  defp delta(list), do: list |> Enum.map(&part/1) |> join()

  # (a format of null is none)
  defp part(%{attributes: formats} = part) do
    case for({k, v} <- formats, (v = json(v)) != nil, into: %{}, do: {k, v}) do
      formats when formats == %{} -> part |> Map.delete(:attributes) |> part()
      formats -> %{part | attributes: formats, insert: json(part.insert)}
    end
  end

  defp part(part), do: %{part | insert: json(part.insert)}

  # An update in v1 has formats and embeds as JSON, where bytes are a list of numbers, and
  # which has no NaN, infinity or undefined (as in yrs). One in v2 keeps them.
  defp json(v) when LocalDoc.is_shared_type(v), do: v
  defp json(%Yex.Buffer{data: data}), do: :binary.bin_to_list(data)
  defp json(v) when is_struct(v), do: v
  defp json(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, json(x)} end)
  defp json(v) when is_list(v), do: Enum.map(v, &json/1)
  defp json(v) when is_atom(v) and not is_boolean(v), do: nil
  defp json(v), do: v

  # A format that changes nothing can be left between two texts, and cuts the delta there
  # (as in Yjs). Which documents have one depends on the order of the updates.
  defp join([%{insert: a} = x, %{insert: b} = y | rest]) when is_binary(a) and is_binary(b) do
    if x[:attributes] == y[:attributes],
      do: join([%{x | insert: a <> b} | rest]),
      else: [x | join([y | rest])]
  end

  defp join([x | rest]), do: [x | join(rest)]
  defp join([]), do: []

  defp or_empty(empty, empty), do: :empty
  defp or_empty(content, _empty), do: content

  # shared types by what they hold
  defp plain(doc, v) when LocalDoc.is_shared_type(v) do
    {v.__struct__, LocalDoc.to_json(doc, v), nested(doc, v)}
  end

  defp plain(_doc, v) when is_struct(v), do: v
  defp plain(doc, v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, plain(doc, x)} end)
  defp plain(doc, v) when is_list(v), do: Enum.map(v, &plain(doc, &1))
  defp plain(_doc, v), do: v

  defp nested(doc, %LocalDoc.Text{} = t), do: plain(doc, delta(LocalDoc.Text.to_delta(doc, t)))
  defp nested(doc, %LocalDoc.Array{} = a), do: plain(doc, LocalDoc.Array.to_list(doc, a))
  defp nested(doc, %LocalDoc.Map{} = m), do: plain(doc, LocalDoc.Map.to_map(doc, m))

  defp nested(doc, %LocalDoc.XmlFragment{} = x),
    do: plain(doc, LocalDoc.XmlFragment.children(doc, x))

  defp nested(doc, %LocalDoc.XmlElement{} = x) do
    {LocalDoc.XmlElement.tag(doc, x), plain(doc, LocalDoc.XmlElement.attributes(doc, x)),
     plain(doc, LocalDoc.XmlElement.children(doc, x))}
  end

  defp nested(doc, %LocalDoc.XmlText{} = x) do
    {plain(doc, LocalDoc.XmlText.attributes(doc, x)),
     plain(doc, delta(LocalDoc.XmlText.to_delta(doc, x)))}
  end

  # (what a link points to can contain the link)
  defp nested(_doc, %LocalDoc.WeakLink{}), do: :link

  @doc "`contents/2` without the formats of texts, nor the strings that have them as tags."
  def unformatted(contents) do
    for {type, content} <- contents do
      case content do
        {string, length, delta} -> {type, string, length, unformat(delta)}
        {_json, plain} -> {type, unformat(plain)}
      end
    end
  end

  defp unformat({type, _json, nested}), do: {type, unformat(nested)}
  defp unformat({a, b}), do: {unformat(a), unformat(b)}

  defp unformat(list) when is_list(list),
    do: list |> Enum.map(&unformat/1) |> join()

  defp unformat(%{insert: value}), do: %{insert: unformat(value)}

  defp unformat(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, unformat(v)} end)

  defp unformat(value), do: value

  def apply!(doc, update, version \\ :v1) do
    case LocalDoc.apply_update(doc, update, version) do
      {:ok, doc} -> doc
      error -> raise "refused our own update: #{inspect({error, update}, limit: :infinity)}"
    end
  end

  def state_vector(doc) do
    {:ok, sv} = LocalDoc.Update.decode_state_vector(LocalDoc.encode_state_vector(doc))
    sv
  end
end
