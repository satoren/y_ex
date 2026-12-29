defmodule Yex.StoreDsEncodeTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.Text
  alias Yex.Pure.{Store, Update, UpdateV2}

  # The delete set is written in one pass with the pending deletions merged in on the
  # fly; it must give the same bytes as folding it first and encoding the result.
  defp folded_v1(s),
    do:
      IO.iodata_to_binary([
        Update.encode_structs(s, %{}),
        Update.encode_ds(Store.ds_from_store(s))
      ])

  defp folded_v2(s) do
    {:ok, v2} = LocalDoc.encode_state_as_update(%LocalDoc{store: s}, nil, :v2)
    {clients, _ds, _} = UpdateV2.decode(v2)
    UpdateV2.encode_decoded(clients, Store.ds_from_store(s))
  end

  defp check(doc) do
    s = doc.store
    assert {:ok, folded_v1(s)} == LocalDoc.encode_state_as_update(doc)
    assert {:ok, folded_v2(s)} == LocalDoc.encode_state_as_update(doc, nil, :v2)
  end

  test "random deletions from several clients, with and without pending ones" do
    t = LocalDoc.text("t")

    for seed <- 1..12 do
      :rand.seed(:exsss, {seed, 7, 11})
      a = Text.insert(LocalDoc.new(client_id: 1), t, 0, String.duplicate("abcdefghij", 30))
      {:ok, base} = LocalDoc.encode_state_as_update(a)
      {:ok, b} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), base)
      b = Text.insert(b, t, 0, String.duplicate("xyz", 40))

      # every count of pending deletions, below and past the folding threshold
      Enum.reduce(1..150, {a, b}, fn _, {a, b} ->
        b = Text.delete(b, t, :rand.uniform(Text.length(b, t) - 3) - 1, :rand.uniform(3))
        check(b)

        a = Text.delete(a, t, :rand.uniform(Text.length(a, t) - 3) - 1, 1)
        {:ok, ua} = LocalDoc.encode_state_as_update(a)
        {:ok, b} = LocalDoc.apply_update(b, ua)
        check(b)
        {a, b}
      end)
    end
  end

  test "a delete set that is not normalized" do
    doc = LocalDoc.new()
    s = %{doc.store | dsx: {%{5 => [{10, 2}, {0, 3}, {2, 4}], 3 => []}, [{5, 20, 1}]}}

    assert IO.iodata_to_binary(Update.encode_ds(Store.ds_from_store(s))) ==
             Update.put_store_ds(<<>>, s)

    assert Update.put_store_ds(<<>>, s) ==
             IO.iodata_to_binary(Update.encode_ds(%{5 => [{0, 6}, {10, 2}, {20, 1}]}))
  end

  # A short delete set is looked up struct by struct, a long one compared with the whole
  # delete set of the store.
  test "a delete set gives the same store however many ranges it is written in" do
    text = LocalDoc.text("t")
    :rand.seed(:exsss, {7, 8, 9})

    doc =
      Enum.reduce(1..300, LocalDoc.new(client_id: 1), fn _, d ->
        len = LocalDoc.Text.length(d, text)

        if len > 20 and :rand.uniform() < 0.4,
          do: LocalDoc.Text.delete(d, text, :rand.uniform(len - 5), 4),
          else: LocalDoc.Text.insert(d, text, :rand.uniform(len + 1) - 1, "abcdef")
      end)

    state = doc.store.sv[1]
    update = &IO.iodata_to_binary([0, Update.encode_ds(&1)])

    for i <- 1..200 do
      # some reach past what the document knows and stay pending
      clock = if rem(i, 10) == 0, do: state - 10, else: :rand.uniform(state - 40)
      len = 16 + :rand.uniform(24)

      {:ok, short} = LocalDoc.apply_update(doc, update.(%{1 => [{clock, len}]}))

      {:ok, long} =
        LocalDoc.apply_update(doc, update.(%{1 => for(k <- 1..len, do: {clock + k - 1, 1})}))

      assert short.store.items == long.store.items
      assert short.store.pending_ds == long.store.pending_ds
      assert Store.ds_from_store(short.store) == Store.ds_from_store(long.store)
      assert Store.ds_from_store(short.store) == Store.ds_from_walk(short.store)
    end
  end

  # The second update names the struct {1, 2} as a neighbour that is another one here: its text
  # ends up in the map's entries, still there when the map is collected.
  test "a struct that is collected with a type it does not belong to counts as deleted" do
    updates = [
      <<1, 4, 1, 1, 7, 1, 1, 97, 1, 40, 0, 1, 0, 1, 113, 1, 125, 1, 4, 1, 1, 116, 6, 195, 169,
        240, 159, 152, 128, 68, 1, 2, 2, 98, 99, 0>>,
      <<1, 4, 1, 0, 7, 1, 1, 97, 1, 40, 0, 1, 0, 1, 113, 1, 125, 1, 4, 1, 1, 116, 6, 195, 169,
        240, 159, 152, 128, 68, 1, 2, 2, 98, 99, 0>>,
      <<0, 1, 1, 1, 0, 2>>
    ]

    doc =
      Enum.reduce(updates, LocalDoc.new(client_id: 9), fn update, doc ->
        {:ok, doc} = LocalDoc.apply_update(doc, update)
        doc
      end)

    assert Store.ds_from_store(doc.store) == Store.ds_from_walk(doc.store)
  end
end
