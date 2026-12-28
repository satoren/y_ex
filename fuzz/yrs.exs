defmodule Fuzz.Yrs do
  # What a `Yex.LocalDoc` and a `Yex.Doc` (yrs) with the same content say about it: the
  # matches of a JSONPath, and XML as a string. The first byte picks which.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Fuzz.Support
  import Kabeam.Data
  alias Yex.{Doc, LocalDoc}
  alias Yex.Pure.JsonPath
  require LocalDoc

  @x LocalDoc.xml_fragment("x")

  @impl true
  def setup do
    {:ok, _} = Application.ensure_all_started(:y_ex)
    :ok
  end

  @impl true
  def fuzz(<<pick, data::binary>>) do
    case rem(pick, 3) do
      0 -> data |> content() |> json_path()
      1 -> json_path({path_doc(1), data})
      2 -> xml(data)
    end
  end

  def fuzz(<<>>), do: :ok

  ## JSONPath

  defp content(data) do
    {value, data} = value(data, 3)
    {path_doc(value), path(data, 8)}
  end

  @names ["m", "a", "x", "t", "k", "n", "é"]
  @brackets ["[*]", "[0:2]", "[1:]", "[:1]", "[::2]", "[0,1]", "[1,-1]", "['m','a']", "['k','n']"]

  defp path(data, n) when data == <<>> or n == 0, do: ""

  defp path(data, n) do
    {what, data} = integer(data, 0..9)

    {part, data} =
      case what do
        0 -> member(data, ["$", "@"])
        1 -> {"..", data}
        2 -> member(data, [".*", "*"])
        what when what in 3..5 -> name(data, ".", "")
        6 -> name(data, "['", "']")
        what when what in 7..8 -> index(data)
        9 -> member(data, @brackets)
      end

    part <> path(data, n - 1)
  end

  defp name(data, before, behind) do
    {name, data} = member(data, @names)
    {before <> name <> behind, data}
  end

  defp index(data) do
    {i, data} = integer(data, -3..3)
    {"[#{i}]", data}
  end

  defp path_doc(value) do
    element = Yex.XmlElementPrelim.new("p", [Yex.XmlTextPrelim.from("in")], %{"k" => "v"})

    LocalDoc.new(client_id: 1)
    |> LocalDoc.Array.insert_list(LocalDoc.array("a"), 0, [value, 1, %{"k" => [value, nil]}])
    |> LocalDoc.Map.set(LocalDoc.map("m"), "k", value)
    |> LocalDoc.Map.set(LocalDoc.map("m"), "n", Yex.ArrayPrelim.from([1, "s", 3]))
    |> LocalDoc.Map.set(LocalDoc.map("m"), "é", Yex.MapPrelim.from(%{"k" => value}))
    |> LocalDoc.XmlFragment.insert(@x, 0, element)
    |> LocalDoc.Text.insert(LocalDoc.text("t"), 0, "txt")
  end

  defp json_path({doc, path}) do
    if comparable?(path) do
      case remote_matches(doc, path) do
        :panic ->
          :ok

        theirs ->
          ours = doc |> LocalDoc.json_path(path) |> matches(&local(doc, &1))
          order = if any_order?(doc, path), do: &sort/1, else: & &1
          same!(order.(theirs), order.(ours), "matches of #{inspect(path)}")
      end
    end
  end

  # (yrs panics on some malformed paths, such as "[',")
  defp remote_matches(doc, path) do
    doc |> yrs() |> Doc.json_path(path) |> matches(&remote/1)
  rescue
    e in ErlangError ->
      if e.original == :nif_panicked, do: :panic, else: reraise(e, __STACKTRACE__)
  end

  defp comparable?(path) do
    case JsonPath.parse(path) do
      # (Rust takes some marks and symbols for letters)
      {:error, _} -> String.valid?(path) and not String.match?(path, ~r/[\p{M}\p{Nl}\p{S}]/u)
      {:ok, tokens} -> few_matches?(tokens) and not Enum.any?(tokens, &odd?/1)
    end
  end

  # yrs calls itself again for every value that does not match, so many of them overflow the
  # stack, which kills the VM. Each of these tokens multiplies them, most of all when a "$"
  # after it starts again from the top.
  defp few_matches?(tokens) do
    {_, rest} = Enum.split_while(tokens, &(not many?(&1)))
    many = Enum.filter(rest, &many?/1)
    length(many) <= 3 and Enum.all?(many, &(entries(&1) <= 4)) and :root not in rest
  end

  defp entries({union, list}) when union in [:member_union, :index_union], do: length(list)
  defp entries(_token), do: 1

  defp many?(token) when token in [:wildcard, :descend], do: true
  defp many?(token) when is_tuple(token), do: elem(token, 0) not in [:member, :index]
  defp many?(_token), do: false

  # For a slice that ends before it starts and for a step of 0, yrs wraps around or panics.
  # It refuses numbers of more than 32 bits.
  defp odd?({:slice, from, to, by}), do: by == 0 or to < from or large?([from, to, by])
  defp odd?({:index, i}), do: large?([i])
  defp odd?({:index_union, list}), do: large?(list)
  defp odd?(_token), do: false

  defp large?(list), do: Enum.any?(list, &(is_integer(&1) and &1 not in -0x80000000..0x7FFFFFFF))

  # The order of the entries of a map, and of the roots, is not defined. That of an array is.
  # So the order of the matches counts, unless the path goes through all entries of a map.
  defp any_order?(doc, path) do
    case JsonPath.parse(path) do
      {:ok, tokens} -> Enum.any?(0..length(tokens), &any_order?(doc, Enum.split(tokens, &1), []))
      {:error, _} -> false
    end
  end

  defp any_order?(doc, {before, [token | _]} = split, deeper)
       when token in [:wildcard, :descend] do
    # (a path that stops at the document has no match, and "$" goes back there)
    at_root? = before |> Enum.reject(&(&1 == :current)) |> List.last(:root) == :root
    values = JsonPath.eval(doc.store, before ++ deeper)

    # what comes after a ".." is looked for at any depth
    at_root? or Enum.any?(values, &(entries_of(doc, &1) > 1)) or
      (token == :descend and values != [] and any_order?(doc, split, [:wildcard | deeper]))
  end

  defp any_order?(_doc, _split, _deeper), do: false

  defp entries_of(doc, %LocalDoc.Map{} = m), do: LocalDoc.Map.size(doc, m)
  defp entries_of(_doc, m) when is_map(m) and not is_struct(m), do: map_size(m)
  defp entries_of(_doc, _value), do: 0

  defp sort({:ok, values}), do: {:ok, Enum.sort(values)}
  defp sort(:error), do: :error

  defp matches({:ok, values}, read), do: {:ok, Enum.map(values, read)}

  # (the messages quote those of Rust, which are not all the same here)
  defp matches({:error, {:invalid_json_path, _}}, _read), do: :error

  defp local(doc, %mod{} = t) when LocalDoc.is_shared_type(t) do
    if mod in [LocalDoc.Array, LocalDoc.Map],
      do: {kind(mod), LocalDoc.to_json(doc, t)},
      else: {kind(mod), mod.to_string(doc, t)}
  end

  defp local(_doc, value), do: value

  defp remote(%mod{} = t) when mod in [Yex.Array, Yex.Map], do: {kind(mod), mod.to_json(t)}

  defp remote(%mod{} = t) when mod in [Yex.Text, Yex.XmlFragment, Yex.XmlElement, Yex.XmlText],
    do: {kind(mod), mod.to_string(t)}

  defp remote(value), do: value

  defp kind(mod), do: mod |> Module.split() |> List.last()

  ## XML

  defp xml(data) do
    doc = xml_steps(LocalDoc.new(client_id: 1), data, 12)
    yrs = Doc.get_xml_fragment(yrs(doc), "x")
    ours = LocalDoc.XmlFragment.to_string(doc, @x)
    same!(Yex.XmlFragment.to_string(yrs), ours, "XML string")
  end

  defp xml_steps(doc, data, n) when data == <<>> or n == 0, do: doc

  defp xml_steps(doc, data, n) do
    {node, data} = member(data, [@x | LocalDoc.XmlFragment.descendants(doc, @x)])
    {doc, data} = xml_step(doc, node, data)
    xml_steps(doc, data, n - 1)
  end

  defp xml_step(doc, %LocalDoc.XmlText{} = t, data) do
    {i, data} = integer(data, 0..LocalDoc.XmlText.length(doc, t))
    {op, data} = integer(data, 0..3)

    case op do
      0 ->
        {LocalDoc.XmlText.insert(doc, t, i, "<é&"), data}

      1 ->
        # (bytes in an embed or a format become a list for others: they are JSON there)
        {value, data} = value(data, 2, [])
        {LocalDoc.XmlText.insert_embed(doc, t, i, value), data}

      2 ->
        {value, data} = value(data, 2, [])
        n = LocalDoc.XmlText.length(doc, t) - i
        {LocalDoc.XmlText.format(doc, t, i, n, %{"b" => value}), data}

      3 ->
        n = LocalDoc.XmlText.length(doc, t) - i
        {LocalDoc.XmlText.delete(doc, t, i, min(n, 1)), data}
    end
  end

  defp xml_step(doc, %mod{} = t, data) do
    {i, data} = integer(data, 0..mod.length(doc, t))
    {op, data} = integer(data, 0..4)

    case op do
      0 ->
        {mod.insert(doc, t, i, Yex.XmlTextPrelim.from("hey")), data}

      1 ->
        {value, data} = value(data, 2)
        {mod.insert(doc, t, i, Yex.XmlElementPrelim.new("p", [], %{"at" => value})), data}

      2 when mod == LocalDoc.XmlElement ->
        # (one key only: the order of attributes is not defined in yrs)
        {value, data} = value(data, 2)
        {mod.set_attribute(doc, t, "at", value), data}

      3 when mod == LocalDoc.XmlElement ->
        {mod.delete_attribute(doc, t, "at"), data}

      _ ->
        {mod.delete(doc, t, i, min(mod.length(doc, t) - i, 1)), data}
    end
  end

  ## Both

  @buffers [Yex.Buffer.from(<<1, 200>>), Yex.Buffer.from("RIFF"), Yex.Buffer.from("")]

  # (a map has one key at most: the order of more in a string is not defined)
  defp value(data, depth, buffers \\ @buffers) do
    simple = [nil, true, false, 0, -7, 1.5, 2.0, 1.0e21, 1.5e-7, "", "s", "é\"<"] ++ buffers
    nested = if depth > 0, do: [:list, :map], else: []
    {value, data} = member(data, simple ++ nested)

    case value do
      :list ->
        list(data, 3, &value(&1, depth - 1, buffers))

      :map ->
        {value, data} = value(data, depth - 1, buffers)
        {%{"k" => value}, data}

      value ->
        {value, data}
    end
  end

  defp yrs(doc) do
    yrs = Doc.new()
    :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))
    # what the roots are is not in an update
    _ = Doc.get_array(yrs, "a")
    _ = Doc.get_map(yrs, "m")
    _ = Doc.get_text(yrs, "t")
    _ = Doc.get_xml_fragment(yrs, "x")
    yrs
  end
end
