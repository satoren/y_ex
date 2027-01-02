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

  test "what is left of a long text does not keep all of it" do
    doc =
      L.new()
      |> L.Text.insert(@text, 0, String.duplicate("0123456789", 10_000))
      |> L.Text.delete(@text, 100, 99_800)

    assert L.Text.to_string(doc, @text) == String.duplicate("0123456789", 20)
    for s <- strings(doc), do: assert(:binary.referenced_byte_size(s) <= 200)
  end

  test "a word typed letter by letter takes no more than its bytes" do
    doc = for i <- 0..19, reduce: L.new(), do: (d -> L.Text.insert(d, @text, i, "a"))
    assert [word] = strings(doc)
    assert :binary.referenced_byte_size(word) == 20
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
    map = L.map("m")
    long = String.duplicate("long", 100)
    doc = for i <- 1..1_000, reduce: L.new(), do: (d -> L.Map.set(d, map, "k#{i}", i))
    doc = L.Map.set(doc, map, long, 1)
    {:ok, update} = L.encode_state_as_update(doc)
    {:ok, loaded} = L.apply_update(L.new(), update)

    for d <- [doc, loaded] do
      assert map_size(d.store.names) == 256
      refute is_map_key(d.store.names, long)
      assert map_size(L.Map.to_map(d, map)) == 1_001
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
end
