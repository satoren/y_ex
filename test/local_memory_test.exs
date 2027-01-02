defmodule Yex.LocalMemoryTest do
  use ExUnit.Case, async: true

  # What a document keeps in memory beside its content.

  import Yex.Pure.Item
  alias Yex.LocalDoc, as: L

  @text L.text("t")

  # a long update, of which `short` is a small part
  defp big_update(short) do
    L.new()
    |> L.Map.set(L.map("m"), "short", short)
    |> L.Map.set(L.map("m"), "buffer", Yex.Buffer.from(short))
    |> L.Text.insert(@text, 0, short)
    |> L.Array.push(L.array("gone"), String.duplicate("x", 100_000))
  end

  defp strings(doc) do
    for {_, itm(content: content)} <- doc.store.items, s <- strings_in(content), do: s
  end

  defp strings_in(s) when is_binary(s), do: [s]
  defp strings_in({:any, l}), do: Enum.flat_map(l, &any_strings/1)
  defp strings_in(_), do: []

  defp any_strings({:buffer, b}), do: [b]
  defp any_strings(s) when is_binary(s), do: [s]
  defp any_strings(_), do: []

  for version <- [:v1, :v2] do
    test "what is read from a #{version} update does not keep the update" do
      short = String.duplicate("é", 100)
      {:ok, update} = L.encode_state_as_update(big_update(short), nil, unquote(version))
      {:ok, doc} = L.apply_update(L.new(), update, unquote(version))

      short_ones = doc |> strings() |> Enum.filter(&(&1 == short))
      assert length(short_ones) == 3
      for s <- short_ones, do: assert(:binary.referenced_byte_size(s) <= 2 * byte_size(s))
    end
  end

  test "a part of a v2 update does not keep the column or the update that it was in" do
    short = String.duplicate("s", 100)

    long =
      L.new()
      |> L.Text.insert(@text, 0, String.duplicate("x", 100_000))
      |> L.Text.insert(L.text("short"), 0, short)
      |> L.Text.insert_embed(L.text("embed"), 0, Yex.Buffer.from(short))

    {:ok, update} = L.encode_state_as_update(long, nil, :v2)
    {:ok, doc} = L.apply_update(L.new(), update, :v2)
    assert kept(L.Text.delete(doc, @text, 0, 100_000)) <= 1_000
  end

  test "a new value of a key has the key of the one before" do
    map = L.map("m")
    key = fn -> String.duplicate("k", 9) end
    doc = for i <- 1..3, reduce: L.new(), do: (d -> L.Map.set(d, map, key.(), i))
    assert [first | rest] = keys(doc)
    for other <- rest, do: assert(:erts_debug.same(first, other))
  end

  test "what is left of a long text does not keep all of it" do
    doc =
      L.new()
      |> L.Text.insert(@text, 0, String.duplicate("0123456789", 10_000))
      |> L.Text.delete(@text, 100, 99_800)

    assert L.Text.to_string(doc, @text) == String.duplicate("0123456789", 20)
    for s <- strings(doc), do: assert(:binary.referenced_byte_size(s) <= 200)
  end

  test "a word typed letter by letter is no binary outside of the heap" do
    doc = for i <- 0..19, reduce: L.new(), do: (d -> L.Text.insert(d, @text, i, "a"))
    assert [word] = strings(doc)
    assert byte_size(word) == 20
    assert kept(word) == 0
  end

  test "structs share the ids of their neighbours" do
    :rand.seed(:exsss, {1, 2, 3})

    local =
      for i <- 0..499, reduce: L.new() do
        d -> L.Text.insert(d, @text, :rand.uniform(3 * i + 1) - 1, "abc")
      end

    {:ok, update} = L.encode_state_as_update(local)
    {:ok, loaded} = L.apply_update(L.new(), update)

    for %{store: %{items: items}} <- [local, loaded],
        {key, itm(id: id, left: left, right: right, right_origin: right_origin)} <- items do
      assert :erts_debug.same(key, id)

      for other <- [left, right, right_origin], other != nil do
        itm(id: own) = Map.fetch!(items, other)
        assert :erts_debug.same(other, own)
      end
    end
  end

  defp keys(doc), do: for({_, itm(parent_sub: key)} <- doc.store.items, key != nil, do: key)

  test "names that occur often are one term" do
    local =
      for i <- 1..20, reduce: L.new() do
        d -> L.Array.push(d, L.array("a"), Yex.MapPrelim.from(%{String.duplicate("k", 9) => i}))
      end

    for version <- [:v1, :v2] do
      {:ok, update} = L.encode_state_as_update(local, nil, version)
      {:ok, loaded} = L.apply_update(L.new(), update, version)

      for doc <- [local, loaded] do
        assert [first | rest] = keys(doc)
        assert length(rest) == 19
        for key <- rest, do: assert(:erts_debug.same(first, key))
      end
    end
  end

  test "the table of names does not grow without end" do
    long = String.duplicate("long", 100)
    map = for i <- 1..1_000, into: %{long => 1}, do: {"k#{i}", i}
    doc = L.Array.push(L.new(), L.array("a"), Yex.MapPrelim.from(map))
    {:ok, update} = L.encode_state_as_update(doc)
    {:ok, loaded} = L.apply_update(L.new(), update)

    for d <- [doc, loaded] do
      assert map_size(d.store.names) == 256
      refute is_map_key(d.store.names, long)
      assert length(keys(d)) == 1_001
    end
  end

  test "types that have held formats have their keys in common" do
    doc =
      for i <- 1..2, reduce: L.new() do
        d ->
          text = L.text("t#{i}")
          d |> L.Text.insert(text, 0, "abc") |> L.Text.format(text, 0, 2, %{"bold" => true})
      end

    assert [one, two] = for({_, %{fmt: true} = b} <- doc.store.branches, do: b)
    # (the keys of a small map are a tuple that it refers to; the pair itself takes 3 words)
    alone = :erts_debug.size(one) + :erts_debug.size(two)
    assert alone - :erts_debug.size({one, two}) >= 1 + 8 - 3
    assert one |> Map.keys() |> length() == 8
  end

  # the bytes of the binaries outside of the heap that `term` refers to
  defp kept(term) do
    Task.await(
      Task.async(fn -> receive(do: ({:term, term} -> kept_here(term))) end)
      |> tap(&send(&1.pid, {:term, term}))
    )
  end

  defp kept_here(term) do
    :erlang.garbage_collect()
    {:binary, list} = Process.info(self(), :binary)
    # (used after the collection, so that it is still there)
    :erlang.phash2(term)
    list |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  test "a long text that is cut in two is not held twice" do
    doc = L.Text.insert(L.new(), @text, 0, String.duplicate("0123456789", 10_000))

    for at <- [1_000, 24_000, 25_000, 50_000, 75_000, 99_000] do
      assert kept(L.Text.delete(doc, @text, at, 100)) <= 135_000
    end
  end

  test "the undo history of a long text keeps what was deleted, not the text" do
    doc = L.Text.insert(L.new(), @text, 0, String.duplicate("0123456789", 10_000))

    {_, history} =
      for i <- 1..50, reduce: {doc, L.UndoHistory.new(capture_timeout: 0)} do
        {doc, history} ->
          new = L.Text.delete(doc, @text, 1_500 * i, 100)
          {new, L.UndoHistory.record(history, doc, new)}
      end

    assert L.UndoHistory.sizes(history).undo == 50
    assert kept(history) <= 2 * 50 * 100
  end

  test "the table of names keeps no larger binary" do
    json = String.duplicate("x", 100_000) <> "title"
    key = binary_part(json, 100_000, 5)
    doc = L.Array.push(L.new(), L.array("a"), Yex.MapPrelim.from(%{key => 1}))
    assert Map.keys(doc.store.names) |> Enum.filter(&is_binary/1) == ["title"]

    assert kept(doc.store.names) == 0
  end
end
