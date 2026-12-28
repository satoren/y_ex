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
end
