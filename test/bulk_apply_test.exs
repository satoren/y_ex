defmodule Yex.BulkApplyTest do
  # Yex.Pure.Bulk takes in the plain structs of an update all at once. A document with a
  # subscription does not use it (what changed has to be noted for each): both have to end up
  # with the same store.
  use ExUnit.Case, async: true

  alias Yex.{LocalDoc, LocalDocEvents}
  alias Yex.LocalDoc.{Array, Map, Text, XmlFragment}
  alias Yex.Pure.{ClockIndex, Store, Update}

  defp r(n), do: :rand.uniform(n)
  defp text, do: LocalDoc.text("t")
  defp map, do: LocalDoc.map("m")
  defp array, do: LocalDoc.array("a")
  defp xml, do: LocalDoc.xml_fragment("x")

  defp edit(doc, 1), do: insert(doc, Enum.random(["a", "bcd", "é😀", String.duplicate("x", 30)]))
  defp edit(doc, 2), do: insert(doc, "typed")
  defp edit(doc, 3), do: Map.set(doc, map(), "k#{r(5)}", value())
  defp edit(doc, 4), do: Map.delete(doc, map(), "k#{r(5)}")

  defp edit(doc, 5) do
    at = r(Array.length(doc, array()) + 1) - 1
    doc |> Array.insert_list(array(), at, [1, "s", nil]) |> Array.insert(array(), at, value())
  end

  defp edit(doc, 6) do
    child = [Yex.XmlTextPrelim.from("in"), Yex.XmlElementPrelim.new("b", [])]
    XmlFragment.insert(doc, xml(), 0, Yex.XmlElementPrelim.new("p", child, %{"q" => "1"}))
  end

  defp edit(doc, 7), do: delete_one(doc, Array, array())
  defp edit(doc, 8), do: delete_one(doc, XmlFragment, xml())

  defp edit(doc, k) do
    case Text.length(doc, text()) do
      n when n < 8 -> insert(doc, "some more text")
      n when k == 9 -> Text.delete(doc, text(), r(n - 6) - 1, r(6))
      n -> Text.format(doc, text(), r(n - 6) - 1, r(6), %{"b" => Enum.random([true, nil])})
    end
  end

  defp insert(doc, string),
    do: Text.insert(doc, text(), r(Text.length(doc, text()) + 1) - 1, string)

  defp value do
    Enum.random([
      1,
      "s",
      %{"a" => [1.5, %{"b" => true}]},
      Yex.TextPrelim.from("nested"),
      Yex.ArrayPrelim.from([1, 2]),
      Yex.MapPrelim.from(%{"x" => Yex.ArrayPrelim.from(["y"])})
    ])
  end

  defp delete_one(doc, module, type) do
    case module.length(doc, type) do
      0 -> doc
      n -> module.delete(doc, type, r(n) - 1, 1)
    end
  end

  # what later results depend on
  defp view(%LocalDoc{store: s}) do
    index = Elixir.Map.new(s.index, fn {c, index} -> {c, ClockIndex.to_list(index)} end)
    # (:dsb keeps the encoded delete set, for the next update to compare with)
    extra = Elixir.Map.delete(s.extra, :dsb)
    {s.items, s.branches, s.sv, index, Store.ds_from_store(s), s.pending, s.pending_ds, extra}
  end

  defp apply_both({bulk, single}, update) do
    {:ok, bulk} = LocalDoc.apply_update(bulk, update)
    {:ok, single} = LocalDoc.apply_update(single, update)
    assert view(bulk) == view(single)
    {bulk, single}
  end

  defp pair(opts) do
    doc = LocalDoc.new([client_id: 77, guid: "g"] ++ opts)
    {single, _id} = LocalDocEvents.subscribe(doc, %{kind: :none})
    {doc, single}
  end

  for skip_gc <- [false, true], kind <- [:bytes, :utf16], seed <- 1..5 do
    test "the same as struct by struct (skip_gc: #{skip_gc}, #{kind}, seed #{seed})" do
      :rand.seed(:exsss, {unquote(seed), 5, 6})
      opts = [skip_gc: unquote(skip_gc), offset_kind: unquote(kind)]
      ids = [3, 4_000_000_000, 300]

      # several clients that hear of each other now and then, and what each one sent
      peers = for id <- ids, do: LocalDoc.new([client_id: id] ++ opts)

      {peers, sent} =
        Enum.reduce(1..30, {peers, []}, fn _, {[peer | peers], sent} ->
          changed = Enum.reduce(1..r(25), peer, fn _, doc -> edit(doc, r(10)) end)
          update = LocalDoc.diff(peer, changed)
          [other | others] = peers

          {:ok, other} =
            if r(2) == 1,
              do: LocalDoc.apply_update(other, LocalDoc.encode_state_as_update!(changed)),
              else: {:ok, other}

          {[other | others] ++ [changed], if(update, do: [update | sent], else: sent)}
        end)

      # everything at once, on top of a part, piece by piece, and in any order
      states = Enum.map(peers, &LocalDoc.encode_state_as_update!/1)
      states |> Enum.reduce(pair(opts), &apply_both(&2, &1))
      {:ok, all} = LocalDoc.Update.merge(states)

      sent
      |> Enum.take(-10)
      |> Enum.reverse()
      |> Enum.reduce(pair(opts), &apply_both(&2, &1))
      |> apply_both(all)

      sent |> Enum.reverse() |> Enum.reduce(pair(opts), &apply_both(&2, &1)) |> apply_both(all)
      sent |> Enum.shuffle() |> Enum.reduce(pair(opts), &apply_both(&2, &1)) |> apply_both(all)
    end
  end

  for skip_gc <- [false, true], seed <- 1..6 do
    test "one change per update, as typing sends them (skip_gc: #{skip_gc}, seed #{seed})" do
      :rand.seed(:exsss, {unquote(seed), 7, 8})
      opts = [skip_gc: unquote(skip_gc), offset_kind: :utf16]
      peers = for id <- [3, 4_000_000_000], do: LocalDoc.new([client_id: id] ++ opts)

      Enum.reduce(1..250, {peers, pair(opts), {3, 0}}, fn _, {[peer, other], pair, cursor} ->
        {changed, cursor} = type(peer, cursor)

        case LocalDoc.diff(peer, changed) do
          nil ->
            {[other, changed], pair, cursor}

          update ->
            {before, _} = pair
            pair = apply_both(pair, update)
            relayed(before, update)
            {:ok, other} = LocalDoc.apply_update(other, update)
            {if(r(4) == 1, do: [other, changed], else: [changed, other]), pair, cursor}
        end
      end)
    end
  end

  # goes on where it was most of the time
  defp type(doc, {_kind, at}) do
    n = Text.length(doc, text())

    case r(20) do
      k when k <= 14 and at <= n ->
        string = Enum.random(["a", "b", "é", "😀", "two"])
        size = string |> :unicode.characters_to_binary(:utf8, {:utf16, :big}) |> byte_size()
        {Text.insert(doc, text(), at, string), {k, at + div(size, 2)}}

      k when k in 15..16 and at in 1..n//1 ->
        {Text.delete(doc, text(), at - 1, 1), {k, at - 1}}

      17 ->
        {Array.insert(doc, array(), Array.length(doc, array()), r(9)), {17, at}}

      k ->
        {edit(doc, r(10)), {k, r(Text.length(doc, text()) + 1) - 1}}
    end
  end

  # the update that a server passes on is what the general encoder makes of the change
  defp relayed(doc, update) do
    {after_doc, relayed} =
      LocalDoc.transaction_with_update(doc, nil, &elem(LocalDoc.apply_update(&1, update), 1))

    assert_general(doc, after_doc, relayed)

    {after_doc, relayed} =
      LocalDoc.transaction_with_update(doc, nil, fn doc -> elem(type(doc, {1, 0}), 0) end)

    assert_general(doc, after_doc, relayed)
  end

  defp assert_general(_before, _after, nil), do: :ok

  defp assert_general(before, after_doc, update) do
    {_, ds, _} = Update.decode(update)
    assert Update.encode_txn_update(after_doc.store, before.store.sv, ds, nil) == update
  end

  test "a local edit by index after typing that arrived before it" do
    here = LocalDoc.new(client_id: 9) |> Text.insert(text(), 0, "two three four")
    {:ok, other} = LocalDoc.apply_update(LocalDoc.new(client_id: 3), encode(here))
    other = Text.insert(other, text(), 0, "one")
    {:ok, here} = LocalDoc.apply_update(here, encode(other))

    # (leaves search markers past the place where the other one types)
    here = Text.insert(here, text(), 9, "X")
    assert map_size(here.store.marks) == 1

    {:ok, here} =
      LocalDoc.apply_update(here, LocalDoc.diff(other, Text.insert(other, text(), 3, " and ")))

    assert Text.to_string(here, text()) == "one and two thXree four"

    assert here |> Text.insert(text(), 15, "!") |> Text.to_string(text()) ==
             "one and two thX!ree four"
  end

  defp encode(doc), do: LocalDoc.encode_state_as_update!(doc)

  test "of an update that costs too much and is malformed behind that, the cost is told" do
    doc = LocalDoc.new(client_id: 1) |> Text.insert(text(), 0, String.duplicate("é", 20_000))
    {:ok, other} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), encode(doc))
    changed = other |> Text.insert(text(), 10_000, "a") |> Text.insert(text(), 5000, "b")
    <<1, 2, _::binary>> = update = LocalDoc.diff(other, changed)
    # (ends within the second struct)
    cut = binary_part(update, 0, byte_size(update) - 3)

    assert {:error, {:encoding_exception, _}} = LocalDoc.apply_update(doc, cut)
    assert {:error, :too_many_steps} = LocalDoc.apply_update(doc, cut, :v1, max_steps: 10)
    assert {:error, :too_many_steps} = LocalDoc.apply_update(doc, update, :v1, max_steps: 10)
  end

  test "starts appended to a clock index at once" do
    for _ <- 1..200 do
      starts = 1..r(300) |> Enum.map(fn _ -> r(3000) end) |> Enum.uniq() |> Enum.sort()
      {before, added} = Enum.split(starts, r(length(starts)) - 1)
      index = Enum.reduce(before, ClockIndex.new(), &ClockIndex.insert(&2, &1))
      one_by_one = Enum.reduce(added, index, &ClockIndex.insert(&2, &1))
      at_once = ClockIndex.append(index, Enum.reverse(added))
      assert ClockIndex.to_list(at_once) == starts

      assert for(k <- 0..3000//7, do: ClockIndex.floor(at_once, k)) ==
               for(k <- 0..3000//7, do: ClockIndex.floor(one_by_one, k))
    end
  end

  test "starts taken out of a clock index at once" do
    for _ <- 1..200 do
      starts = 1..r(300) |> Enum.map(fn _ -> r(3000) end) |> Enum.uniq() |> Enum.sort()
      index = Enum.reduce(starts, ClockIndex.new(), &ClockIndex.insert(&2, &1))
      gone = Enum.filter(starts, fn _ -> r(3) == 1 end)
      left = ClockIndex.delete_all(index, Enum.reverse(gone))
      assert ClockIndex.to_list(left) == starts -- gone
      by_one = Enum.reduce(gone, index, &ClockIndex.delete(&2, &1))
      for k <- 0..3000//7, do: assert(ClockIndex.floor(left, k) == ClockIndex.floor(by_one, k))
    end
  end

  defp min_heap_size do
    {:garbage_collection, info} = Process.info(self(), :garbage_collection)
    info[:min_heap_size]
  end

  test "the heap settings of the process are what they were" do
    doc = LocalDoc.new(client_id: 1) |> Text.insert(text(), 0, String.duplicate("a", 40_000))
    update = LocalDoc.encode_state_as_update!(doc)
    before = min_heap_size()
    assert {:ok, _} = LocalDoc.apply_update(LocalDoc.new(), update)
    assert {:error, _} = LocalDoc.apply_update(LocalDoc.new(), binary_part(update, 0, 39_000))
    assert min_heap_size() == before
  end
end
