defmodule Yex.LocalJsonPathTest do
  # Yex.LocalDoc.json_path/2 finds what Yex.Doc.json_path/2 (yrs) finds.
  use ExUnit.Case, async: true
  alias Yex.{Doc, LocalDoc}

  setup do
    doc = Doc.with_options(%Doc.Options{client_id: 1})

    Yex.Array.insert_list(Doc.get_array(doc, "users"), 0, [
      %{"name" => "Alice", "age" => 30, "tags" => ["a", "b"]},
      %{"name" => "Bob", "age" => 25},
      "x",
      4,
      nil
    ])

    map = Doc.get_map(doc, "m")
    Yex.Map.set(map, "k", "v")
    list = Yex.ArrayPrelim.from([1, 2, 3])
    Yex.Map.set(map, "n", Yex.MapPrelim.from(%{"deep" => list}))
    Yex.Map.set(map, "o", %{"p" => %{"q" => 1}})

    children = [Yex.XmlTextPrelim.from("t1"), Yex.XmlElementPrelim.empty("b")]
    element = Yex.XmlElementPrelim.new("p", children, %{"id" => "p1"})
    Yex.XmlFragment.push(Doc.get_xml_fragment(doc, "x"), element)
    Yex.Text.insert(Doc.get_text(doc, "t"), 0, "txt")

    {:ok, local} =
      LocalDoc.apply_update(LocalDoc.new(client_id: 2), Yex.encode_state_as_update!(doc))

    # a write that changes nothing tells what the roots are, as get_array/2 etc. do above
    local =
      local
      |> LocalDoc.Array.insert_list(LocalDoc.array("users"), 0, [])
      |> LocalDoc.Map.delete(LocalDoc.map("m"), "not there")
      |> LocalDoc.XmlFragment.delete(LocalDoc.xml_fragment("x"), 0, 0)
      |> LocalDoc.Text.insert(LocalDoc.text("t"), 0, "")

    %{doc: doc, local: local}
  end

  # the matches in a form both interfaces share; the order of map entries is not defined
  defp query(%Doc{} = doc, path), do: doc |> Doc.json_path(path) |> plain(&read/1)
  defp query(local, path), do: local |> LocalDoc.json_path(path) |> plain(&read(local, &1))

  defp plain({:ok, values}, read), do: {:ok, values |> Enum.map(read) |> Enum.sort()}
  defp plain(error, _read), do: error

  defp read(%mod{} = t) when mod in [Yex.Text, Yex.XmlFragment, Yex.XmlElement, Yex.XmlText],
    do: {kind(mod), mod.to_string(t)}

  defp read(%mod{} = t), do: {kind(mod), mod.to_json(t)}
  defp read(value), do: value

  defp read(local, %mod{} = t)
       when mod in [LocalDoc.Text, LocalDoc.XmlFragment, LocalDoc.XmlElement, LocalDoc.XmlText],
       do: {kind(mod), mod.to_string(local, t)}

  defp read(local, %mod{} = t), do: {kind(mod), LocalDoc.to_json(local, t)}
  defp read(_local, value), do: value

  defp kind(mod), do: mod |> Module.split() |> List.last()

  # the paths that match something, so that two empty results do not pass for agreement
  matching = ~w"""
  $.users users users[0].name $.users[-1] $.users[+1] $.users[*].name $.users.*.name
  $.users[1:3] $.users[:2] $.users[1:] $.users[::2] $.users[0:4:2] $.users[-2:]
  $.users[1:9] $.users[a:b] $.users[0,2] $.users[0]['name','age'] $.users[0]['name','zz']
  $['users'][0]['name'] $['m','t'] $['m']['k','n'] $..name $..q $.m..deep[1]
  $.m.n.deep[0,1] $.m.o.p.q $.m.o.* $.m.* $.x[0] $.x[0].id $.x[0][0] $.x[0][*] $.x[*]
  $.x..id $.x[0][0:2] $.x[0][-1] $.t $.* * $..* $.users[0 $..[0] $..[0:1] $..[0,1]
  $..['name','q']
  """

  for path <- matching do
    test "#{path} matches the same", %{doc: doc, local: local} do
      assert {:ok, [_ | _]} = expected = query(doc, unquote(path))
      assert query(local, unquote(path)) == expected
    end
  end

  test "matches at some known places", %{local: local} do
    assert LocalDoc.json_path(local, "$.users[*].name") == {:ok, ["Alice", "Bob"]}
    assert LocalDoc.json_path(local, "$.users[2,-2]") == {:ok, ["x", 4]}
    assert LocalDoc.json_path(local, "$.m..deep[1]") == {:ok, [2]}
  end

  test "what is not there matches nothing", %{doc: doc, local: local} do
    # "$" is the document, which is no value
    paths =
      ["", "$", "@"] ++
        ~w"""
        $.none $.none[0] $.users[9] $.users[-9] $.users.name $.users['a','b'] $.m[0] $.m[0:1]
        $.m[0,1] $.m.k.z $.m.k.* $.m.k['a','b'] $.t[0] $.t.* $.é $.a_b $['']
        """

    for path <- paths do
      assert {path, query(doc, path)} == {path, {:ok, []}}
      assert {path, query(local, path)} == {path, {:ok, []}}
    end
  end

  test "a slice that ends before it starts is empty, and a step of 0 is one", %{local: local} do
    # (yrs wraps around on the one and panics on the other)
    assert LocalDoc.json_path(local, "$.users[3:1]") == {:ok, []}
    assert {:ok, [_, _, _, _, _]} = LocalDoc.json_path(local, "$.users[::0]")
  end

  test "a malformed path has the same error", %{doc: doc, local: local} do
    paths = ["$.", "$.1", "$#", "$.a#", "$._a", "$.@", "$[", "$[]", "$[foo]", "$[?(@.x)]"]
    paths = paths ++ ["$['a',b]", "$[a,b]", "$[1,b]", "$.m['k", " $", "$[ 1 ]"]

    for path <- paths do
      assert {:error, {:invalid_json_path, _}} = expected = Doc.json_path(doc, path)
      assert {path, LocalDoc.json_path(local, path)} == {path, expected}
    end
  end

  test "a path that starts again at the root matches once", %{doc: doc, local: local} do
    # (yrs matches once for each way to the "$")
    assert {:ok, ["v", "v" | _]} = query(doc, "$.*$.m.k")

    for path <- ["$.*$.m.k", "$..*$.m.k", "$.m$.m.k", "$@$.m.k"] do
      assert {path, LocalDoc.json_path(local, path)} == {path, {:ok, ["v"]}}
    end

    for path <- ["$.none$.m.k", "$.*$.none$.m.k", "$.*$", "$..none$.m.k"] do
      assert {path, query(doc, path)} == {path, {:ok, []}}
      assert {path, query(local, path)} == {path, {:ok, []}}
    end

    # still inside the ".." after it
    assert {:ok, [q, q | _]} = query(doc, "$..$q")
    assert LocalDoc.json_path(local, "$..$q") == {:ok, [q]}
  end

  test "a path that starts again many times does not take forever", %{local: local} do
    paths = [
      {".." <> String.duplicate("$k", 200), ["v"]},
      {String.duplicate("$..*", 200) <> "$.m.k", ["v"]},
      {"..*$*$*$" <> String.duplicate("$k", 23) <> "$", []},
      {"$.nested" <> String.duplicate("['z','z']", 30) <> "$.m.k", ["v"]},
      {"$.nested" <> String.duplicate("['z','z']", 30) <> ".none$.m.k", []}
    ]

    nested = Enum.reduce(1..30, 1, fn _, inner -> %{"z" => inner} end)
    local = LocalDoc.Map.set(local, LocalDoc.map("nested"), "z", nested)

    task =
      Task.async(fn ->
        Process.flag(:max_heap_size, %{size: 30_000_000, kill: true, error_logger: false})
        for {path, _} <- paths, do: LocalDoc.json_path(local, path)
      end)

    Process.unlink(task.pid)
    result = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    assert {:ok, results} = result
    assert results == for({_, expected} <- paths, do: {:ok, expected})
  end
end
