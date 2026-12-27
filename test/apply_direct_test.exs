defmodule Yex.ApplyDirectTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Map, Text}
  alias Yex.Pure.{Ops, Update, Weak}

  # Update.apply_direct/2 integrates a v1 update as it reads it; the general path decodes
  # it first. Both must leave the same document, whatever the delivery order.

  defp general(doc, update) do
    {structs, ds, _} = Weak.check_update!(Update.decode(update))
    Ops.write(doc, fn s -> Update.apply(%{s | txn: %{s.txn | local: false}}, structs, ds) end)
  end

  defp edit(d, t, a, m, n, l, strings) do
    case :rand.uniform(6) do
      1 -> Text.insert(d, t, :rand.uniform(n + 1) - 1, Enum.random(strings))
      2 when n > 1 -> Text.delete(d, t, :rand.uniform(n - 1) - 1, 1)
      3 -> Array.insert(d, a, :rand.uniform(l + 1) - 1, :rand.uniform(9))
      4 when l > 0 -> Array.delete(d, a, :rand.uniform(l) - 1, 1)
      5 -> Map.set(d, m, "k#{:rand.uniform(4)}", :rand.uniform(9))
      _ -> Text.insert(d, t, 0, "q")
    end
  end

  defp some_edits(d, t, a, m, strings),
    do: Enum.reduce(1..:rand.uniform(3), d, fn _, d -> try_edit(d, t, a, m, strings) end)

  # an index inside a multi-byte character is refused: skip that edit
  defp try_edit(d, t, a, m, strings) do
    edit(d, t, a, m, Text.length(d, t), Array.length(d, a), strings)
  rescue
    ArgumentError -> d
  end

  defp updates(seed) do
    :rand.seed(:exsss, {seed, 17, 29})
    t = LocalDoc.text("t")
    a = LocalDoc.array("a")
    m = LocalDoc.map("m")
    strings = ["ab", "é", "日本", "😀x", "z"]

    docs = for c <- [3_000_000_001, 7, 4_100_000_000], do: LocalDoc.new(client_id: c)

    {_docs, ups} =
      Enum.reduce(1..150, {docs, []}, fn _, {docs, ups} ->
        k = :rand.uniform(3) - 1
        d = Enum.at(docs, k)

        {d, u} =
          LocalDoc.transaction_with_update(d, &some_edits(&1, t, a, m, strings))

        # every doc hears about it at some point: share it now with a random other one
        other = rem(k + :rand.uniform(2), 3)

        {:ok, o} =
          if u,
            do: LocalDoc.apply_update(Enum.at(docs, other), u),
            else: {:ok, Enum.at(docs, other)}

        docs = docs |> List.replace_at(k, d) |> List.replace_at(other, o)
        {docs, if(u, do: [u | ups], else: ups)}
      end)

    Enum.reverse(ups)
  end

  defp state(doc) do
    {:ok, u} = LocalDoc.encode_state_as_update(doc)

    {u, Text.to_string(doc, LocalDoc.text("t")), Array.to_list(doc, LocalDoc.array("a")),
     Map.to_map(doc, LocalDoc.map("m")), doc.store.pending, doc.store.pending_ds}
  end

  for {order, label} <- [
        {:in_order, "in order"},
        {:shuffled, "shuffled"},
        {:reversed, "reversed"}
      ] do
    test "same document as the general path, updates #{label}" do
      for seed <- 1..6 do
        ups = updates(seed)

        ups =
          case unquote(order) do
            :in_order -> ups
            :shuffled -> Enum.shuffle(ups)
            :reversed -> Enum.reverse(ups)
          end

        {direct, gen} =
          Enum.reduce(ups, {LocalDoc.new(client_id: 1), LocalDoc.new(client_id: 1)}, fn u,
                                                                                        {d, g} ->
            {:ok, d} = LocalDoc.apply_update(d, u)
            g = general(g, u)
            assert state(d) == state(g)
            {d, g}
          end)

        assert state(direct) == state(gen)
      end
    end
  end

  test "a string with invalid UTF-8 is an error, and changes nothing" do
    doc = Text.insert(LocalDoc.new(client_id: 5), LocalDoc.text("t"), 0, "ab")
    {:ok, base} = LocalDoc.encode_state_as_update(doc)
    sv = LocalDoc.encode_state_vector(doc)
    doc2 = Text.insert(doc, LocalDoc.text("t"), 2, "c")
    {:ok, u} = LocalDoc.encode_state_as_update(doc2, sv)
    # swap the inserted "c" for a lone continuation byte
    bad = :binary.replace(u, <<1, "c">>, <<1, 0x80>>)
    assert bad != u

    {:ok, d0} = LocalDoc.apply_update(LocalDoc.new(), base)
    assert {:error, {:encoding_exception, reason}} = LocalDoc.apply_update(d0, bad)
    assert reason =~ "invalid UTF-8"
  end
end
