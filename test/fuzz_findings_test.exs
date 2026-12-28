defmodule Yex.FuzzFindingsTest do
  # What the targets in fuzz/ found.
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.Pure.Lib0
  alias Yex.LocalDoc.{Snapshot, UndoHistory, Update}

  @t LocalDoc.text("t")
  @m LocalDoc.map("m")

  # m: %{"l" => [1, %{"k" => 2}, "z"]}, and the map in the array
  defp nested do
    list = Yex.ArrayPrelim.from([1, Yex.MapPrelim.from(%{"k" => 2}), "z"])
    doc = LocalDoc.Map.set(LocalDoc.new(client_id: 1), @m, "l", list)
    {:ok, array} = LocalDoc.Map.fetch(doc, @m, "l")
    {:ok, map} = LocalDoc.Array.fetch(doc, array, 1)
    {doc, map}
  end

  defp delete_and_revert(doc) do
    {reverted, true} = LocalDoc.revert(LocalDoc.Map.delete(doc, @m, "l"), doc, deleted(doc))
    LocalDoc.to_json(reverted, @m)
  end

  defp deleted(doc), do: LocalDoc.Map.delete(doc, @m, "l")

  @tag timeout: 10_000
  test "the deletion of a type with a cleared map in it can be undone" do
    {doc, map} = nested()
    doc = LocalDoc.Map.clear(doc, map)
    # (this did not end)
    assert delete_and_revert(doc) == %{"l" => [1.0, %{}, "z"]}
  end

  test "undoing the deletion of a type brings back what was redone in it" do
    {doc, map} = nested()
    doc = LocalDoc.Map.set(doc, @m, "e", Yex.TextPrelim.from("n"))
    edited = LocalDoc.Map.set(doc, map, "l", "v")
    history = UndoHistory.record(UndoHistory.new(capture_timeout: 0), doc, edited)
    {:ok, doc, history} = UndoHistory.undo(history, edited)
    {:ok, doc, _} = UndoHistory.redo(history, doc)

    # as in Yjs
    expected = %{"e" => "n", "l" => [1.0, %{"k" => 2.0, "l" => "v"}, "z"]}
    assert LocalDoc.to_json(doc, @m) == expected
    assert delete_and_revert(doc) == expected
  end

  test "a map can be read after an entry that an update put into another type is collected" do
    doc = LocalDoc.Map.set(LocalDoc.new(client_id: 9), @m, "k", Yex.TextPrelim.from("x"))

    # A deleted struct over the clocks 1 and 2, after the text (clock 0). The "x" has clock 1
    # already, so only the rest goes in: behind the "x", but as an entry of the map. Then
    # everything is deleted.
    update = <<1, 1, 9, 1, 0x81, 9, 0, 2, 1, 9, 1, 0, 3>>
    {:ok, doc} = LocalDoc.apply_update(doc, update)

    # as in Yjs (this raised a KeyError)
    assert LocalDoc.to_json(doc, @m) == %{}
    assert LocalDoc.Map.size(doc, @m) == 0
    assert LocalDoc.to_json(LocalDoc.Map.set(doc, @m, "k", "v"), @m) == %{"k" => "v"}
  end

  test "merging v2 updates with one missing in between keeps the clocks" do
    one = LocalDoc.Text.insert(LocalDoc.new(client_id: 1), @t, 0, "a")
    two = LocalDoc.Text.insert(one, @t, 1, "b")
    three = LocalDoc.Text.insert(two, @t, 2, "c")

    [u1, u2, u3] = [
      LocalDoc.diff(LocalDoc.new(), one),
      LocalDoc.diff(one, two),
      LocalDoc.diff(two, three)
    ]

    [v1, v3] = for u <- [u1, u3], do: elem(Update.to_v2(u), 1)

    {:ok, merged} = Update.merge([v1, v3], :v2)
    assert Update.meta(merged, :v2) == {:ok, %{from: %{1 => 0}, to: %{1 => 3}}}
    assert Update.to_v1(merged) == Update.merge([u1, u3])

    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), merged, :v2)
    assert LocalDoc.Text.to_string(doc, @t) == "a"
    {:ok, doc} = LocalDoc.apply_update(doc, u2)
    assert LocalDoc.Text.to_string(doc, @t) == "abc"
  end

  test "the length in bytes of a text in which a peer deleted half of an emoji" do
    for clock <- [1, 2], offset_kind <- [:bytes, :utf16] do
      doc = LocalDoc.new(client_id: 1, offset_kind: offset_kind)
      doc = LocalDoc.Text.insert(doc, @t, 0, "x😀y")
      {:ok, doc} = LocalDoc.apply_update(doc, <<0, 1, 1, 1, clock, 1>>)
      assert LocalDoc.Text.to_string(doc, @t) == "x\uFFFDy"

      length = LocalDoc.Text.length(doc, @t)
      assert length == if(offset_kind == :bytes, do: 5, else: 3)
      doc = LocalDoc.Text.insert(doc, @t, length, "!")
      assert LocalDoc.Text.to_string(doc, @t) == "x\uFFFDy!"
    end
  end

  test "numbers past what JavaScript counts exactly are refused, not changed" do
    max = 9_007_199_254_740_991
    # one struct of `client`, `m`: %{"k" => n}
    update = fn client, n ->
      IO.iodata_to_binary([
        [1, 1, Lib0.var_uint(client), 0, 0x28, 1, 1, "m", 1, "k", 1, 125, Lib0.var_int(n), 0]
      ])
    end

    for {client, n} <- [{max, 1}, {1, max}, {1, -max}] do
      assert {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update.(client, n))
      assert LocalDoc.to_json(doc, @m) == %{"k" => n * 1.0}
      assert {:ok, v2} = Update.to_v2(update.(client, n))
      assert {:ok, _} = LocalDoc.apply_update(LocalDoc.new(), v2, :v2)
      snapshot = LocalDoc.snapshot(doc)
      assert {:ok, ^snapshot} = snapshot |> Snapshot.encode() |> Snapshot.decode()
    end

    for {client, n} <- [{max + 1, 1}, {1, max + 1}, {1, -max - 1}, {1, 2 ** 70}] do
      assert {:error, _} = LocalDoc.apply_update(LocalDoc.new(), update.(client, n))
      assert {:error, _} = Update.to_v2(update.(client, n))
    end
  end

  test "a JSONPath that is not UTF-8 is an error" do
    for path <- [<<0xFF>>, <<"a", 0xFF>>, <<"$.", 0xFF>>, <<"$[", 0xFF>>, <<"$.😀", 0xFF>>] do
      assert {:error, {:invalid_json_path, _}} = LocalDoc.json_path(LocalDoc.new(), path)
    end
  end

  test "overlapping structs of a client are cut, not dropped, when an update is written" do
    # client 1 in two runs: "abc" at clock 0 and "cde" at clock 2, after clock 1
    update = <<2, 1, 1, 0, 4, 1, 1, ?t, 3, "abc", 1, 1, 2, 0x84, 1, 1, 3, "cde", 0>>
    {:ok, v2} = Update.to_v2(update)
    {:ok, v1} = Update.diff(update, <<0>>)

    for {update, version} <- [{update, :v1}, {v2, :v2}, {v1, :v1}] do
      {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update, version)
      assert LocalDoc.Text.to_string(doc, @t) == "abcde"
    end

    # the same among what waits for clocks 0 and 1
    waiting = [<<1, 1, 1, 2, 0x84, 1, 1, 1, "c", 0>>, <<1, 1, 1, 2, 0x84, 1, 1, 3, "cde", 0>>]

    doc =
      for update <- waiting, reduce: LocalDoc.new() do
        doc -> elem(LocalDoc.apply_update(doc, update), 1)
      end

    {_, pruned} = LocalDoc.prune_pending(doc)
    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), <<1, 1, 1, 0, 4, 1, 1, ?t, 2, "ab", 0>>)
    {:ok, doc} = LocalDoc.apply_update(doc, pruned)
    assert LocalDoc.Text.to_string(doc, @t) == "abcde"
  end

  test "a struct that waits does not replace what the document has when it is saved" do
    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), <<1, 1, 1, 0, 4, 1, 1, ?t, 3, "abc", 0>>)
    # clocks 0 to 4 of the same client as deleted, after a struct nobody has
    {:ok, doc} = LocalDoc.apply_update(doc, <<1, 1, 1, 0, 0x81, 99, 0, 5, 0>>)
    assert LocalDoc.pending_update(doc) != nil

    for version <- [:v1, :v2] do
      saved = LocalDoc.encode_state_as_update!(doc, nil, version)
      {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), saved, version)
      assert LocalDoc.Text.to_string(copy, @t) == "abc"
    end
  end

  test "client ids that JavaScript cannot count are refused wherever an update has them" do
    max = 9_007_199_254_740_991
    id = fn client -> [Lib0.var_uint(client), 0] end

    updates = [
      origin: &[1, 1, 1, 0, 0x84, id.(&1), 1, "a", 0],
      right_origin: &[1, 1, 1, 0, 0x44, id.(&1), 1, "a", 0],
      deleted_after: &[1, 1, 1, 0, 0x81, id.(&1), 1, 0],
      parent: &[1, 1, 1, 0, 4, 0, id.(&1), 1, "a", 0],
      deletions: &[0, 1, Lib0.var_uint(&1), 1, 0, 1]
    ]

    for {name, update} <- updates do
      good = IO.iodata_to_binary(update.(max))
      bad = IO.iodata_to_binary(update.(max + 1))
      assert {:ok, _} = LocalDoc.apply_update(LocalDoc.new(), good), "#{name}"
      assert {:error, _} = LocalDoc.apply_update(LocalDoc.new(), bad), "#{name}"
      {:ok, v2} = Update.to_v2(good)
      assert {:ok, _} = LocalDoc.apply_update(LocalDoc.new(), v2, :v2), "#{name}"
    end
  end

  test "the character after a dot in a JSONPath is a code point, as in yrs" do
    # (the name starts with "e" and a combining accent)
    name = "e\u0301"
    doc = LocalDoc.Map.set(LocalDoc.new(), LocalDoc.map("m"), "e", 1)
    yrs = Yex.Doc.new()
    :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))

    for path <- [".m." <> name, ".\r\n"] do
      assert {path, LocalDoc.json_path(doc, path)} == {path, Yex.Doc.json_path(yrs, path)}
    end
  end

  test "floats in an XML string are written without an exponent, as in yrs" do
    x = LocalDoc.xml_fragment("x")

    known = [
      {1.0e16, "10000000000000000"},
      {1.0e23, "100000000000000000000000"},
      {-1.234e20, "-123400000000000000000"},
      {1.5e-5, "0.000015"},
      {-1.0e-7, "-0.0000001"},
      {123_456.789, "123456.789"},
      {0.1, "0.1"},
      {2.0, "2"}
    ]

    :rand.seed(:exsss, 1)

    # (any bits but those of infinities and NaN)
    random =
      for _ <- 1..500, <<f::float>> <- [<<:rand.uniform(2 ** 64) - 1::64>>], do: {f, nil}

    exponents = for e <- -30..30, do: {:rand.uniform() * 10.0 ** e, nil}

    for {float, string} <- known ++ random ++ exponents do
      element = Yex.XmlElementPrelim.new("p", [], %{"at" => float})
      doc = LocalDoc.XmlFragment.insert(LocalDoc.new(), x, 0, element)
      ours = LocalDoc.XmlFragment.to_string(doc, x)
      if string, do: assert(ours == ~s(<p at="#{string}"></p>))

      yrs = Yex.Doc.new()
      :ok = Yex.apply_update(yrs, LocalDoc.encode_state_as_update!(doc))
      theirs = Yex.XmlFragment.to_string(Yex.Doc.get_xml_fragment(yrs, "x"))

      # Halfway between two shortest forms, such as 963004796436012.2 and .3, Rust takes the
      # other one than Erlang and JavaScript. Both read back as the same float.
      if ours != theirs do
        assert String.length(ours) == String.length(theirs)
        assert read_float(ours) == float
        assert read_float(theirs) == float
      end
    end
  end

  defp read_float(~s(<p at=") <> rest) do
    {float, ~s("></p>)} = Float.parse(rest)
    float
  end
end
