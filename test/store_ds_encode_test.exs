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
end
