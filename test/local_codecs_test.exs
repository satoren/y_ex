defmodule Yex.LocalCodecsTest do
  # Yex.LocalDoc.Update, StickyIndex and Snapshot, and Yex.LocalSync, against the functions
  # on yrs, which test/update_utils_test.exs and others compare with bytes of Yjs.
  # (test/yjs_scenario_test.exs compares the functions on updates with Yjs itself.)
  use ExUnit.Case, async: true

  alias Yex.{Doc, LocalDoc, LocalSync, Scenario, Sync}
  alias Yex.LocalDoc.{Snapshot, StickyIndex, Update}

  doctest Snapshot
  doctest StickyIndex
  doctest Update
  doctest LocalSync

  @config %{
    client_ids: [10, 4_294_967_290],
    offset_kind: :utf16,
    skip_gc: false,
    undo: [],
    steps: 80,
    check_every: 80
  }

  # the updates one document of a random scenario sent out
  defp updates(seed) do
    {_ops, obs} = Scenario.generate(@config, seed)
    for o <- obs, %{updates: updates} <- Tuple.to_list(o), {0, {u, _origin}} <- updates, do: u
  end

  defp content(update) do
    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update)
    LocalDoc.encode_state_as_update!(doc)
  end

  # (yrs writes the clients of a delete set in no particular order)
  defp decoded(update, :v1), do: Yex.Pure.Update.decode(update)
  defp decoded(update, :v2), do: Yex.Pure.UpdateV2.decode(update)

  test "updates: the same results as on yrs" do
    for seed <- 1..15, updates = updates(seed), updates != [] do
      {:ok, merged} = Update.merge(updates)
      {:ok, theirs} = Yex.merge_updates(updates)
      assert content(merged) == content(theirs)

      half = updates |> Enum.take(div(length(updates), 2)) |> Update.merge() |> elem(1)
      {:ok, sv} = Update.state_vector(half)
      assert {:ok, sv} == Yex.encode_state_vector_from_update(half)
      assert Update.decode_state_vector(sv) == Yex.decode_state_vector(sv)

      for {update, version, v} <- [
            {merged, :v1, "v1"},
            {elem(Update.to_v2(merged), 1), :v2, "v2"}
          ] do
        yrs = fn name, args -> apply(Yex, String.to_existing_atom(name <> "_" <> v), args) end
        {:ok, theirs} = yrs.("diff_update", [update, sv])
        {:ok, diff} = Update.diff(update, sv, version)
        assert decoded(diff, version) == decoded(theirs, version)

        assert Update.state_vector(update, version) ==
                 yrs.("encode_state_vector_from_update", [update])

        assert Update.meta(update, version) == yrs.("parse_update_meta", [update])
        assert {:ok, ^update} = Update.merge([update], version)
      end

      {:ok, v2} = Update.to_v2(merged)
      {:ok, theirs} = Yex.convert_update_format_v1_to_v2(merged)
      assert decoded(v2, :v2) == decoded(theirs, :v2)
      {:ok, theirs} = Yex.convert_update_format_v2_to_v1(v2)
      assert decoded(elem(Update.to_v1(v2), 1), :v1) == decoded(theirs, :v1)
    end
  end

  test "updates: merging v2 ones gives what merging v1 ones does" do
    updates = updates(3)
    v2 = for u <- updates, {:ok, v2} = Update.to_v2(u), do: v2
    {:ok, merged} = Update.merge(updates)
    assert Update.merge(v2, :v2) == Update.to_v2(merged)
    assert Update.merge([]) == Yex.merge_updates([])
  end

  test "malformed bytes are errors" do
    {:ok, update} =
      LocalDoc.new()
      |> LocalDoc.Map.set(LocalDoc.map("m"), "k", 1)
      |> LocalDoc.encode_state_as_update()

    for bad <- [<<>>, <<255>>, binary_part(update, 0, 5), update <> "x"] do
      for {name, call} <- [
            merge: fn -> Update.merge([update, bad]) end,
            diff: fn -> Update.diff(bad, <<0>>) end,
            diff_sv: fn -> Update.diff(update, <<1, 2>> <> bad) end,
            state_vector: fn -> Update.state_vector(bad) end,
            meta: fn -> Update.meta(bad) end,
            to_v2: fn -> Update.to_v2(bad) end
          ] do
        assert match?({:error, {:encoding_exception, _}}, call.()), inspect({name, bad})
      end
    end

    assert {:error, _} = Update.to_v1(<<1, 2, 3>>)
    assert {:error, _} = Update.decode_state_vector(<<0, 0>>)
    assert {:error, _} = StickyIndex.decode(<<9>>)
    assert {:error, _} = StickyIndex.decode(<<0, 1>>, :v2)
    assert {:error, :invalid_json} = StickyIndex.from_json("{}")
    assert {:error, _} = Snapshot.decode(<<1>>)
    assert {:error, _} = Snapshot.decode(<<1>>, :v2)
    assert {:error, _} = LocalSync.decode(<<>>)
    assert {:error, _} = LocalSync.decode(<<0, 0, 5, 1>>)
  end

  # the same content in both, in roots "t" and "a", and in a text nested in "a"
  defp both do
    doc = Doc.with_options(%Doc.Options{client_id: 7, offset_kind: :utf16, skip_gc: true})
    text = Doc.get_text(doc, "t")
    array = Doc.get_array(doc, "a")
    Yex.Text.insert(text, 0, "héllo😀")
    Yex.Text.delete(text, 1, 1)
    Yex.Array.push(array, Yex.TextPrelim.from("nested"))
    Yex.Array.push(array, Yex.TextPrelim.from(""))
    update = Yex.encode_state_as_update!(doc)
    {:ok, local} = LocalDoc.apply_update(LocalDoc.new(offset_kind: :utf16, skip_gc: true), update)
    {doc, [text, Yex.Array.fetch!(array, 0), Yex.Array.fetch!(array, 1), array], local}
  end

  test "sticky indexes are the ones of yrs, in every format" do
    {doc, types, local} = both()
    a = LocalDoc.array("a")
    {:ok, nested} = LocalDoc.Array.fetch(local, a, 0)
    {:ok, empty} = LocalDoc.Array.fetch(local, a, 1)

    for {type, local_type} <- Enum.zip(types, [LocalDoc.text("t"), nested, empty, a]),
        length = if(local_type == a, do: 2, else: LocalDoc.Text.length(local, local_type)),
        index <- 0..length,
        assoc <- [:before, :after] do
      theirs = Yex.StickyIndex.new(type, index, assoc)
      ours = LocalDoc.sticky_index(local, local_type, index, assoc)

      assert StickyIndex.encode(ours) == elem(Yex.StickyIndex.encode_v1(theirs), 1)
      assert StickyIndex.encode(ours, :v2) == elem(Yex.StickyIndex.encode_v2(theirs), 1)

      assert Yex.Pure.Json.decode!(StickyIndex.to_json(ours)) ==
               Yex.Pure.Json.decode!(Yex.StickyIndex.to_json(theirs))

      assert {:ok, ^ours} = StickyIndex.decode(StickyIndex.encode(ours))
      assert {:ok, ^ours} = StickyIndex.decode(StickyIndex.encode(ours, :v2), :v2)
      assert {:ok, ^ours} = StickyIndex.from_json(StickyIndex.to_json(ours))

      %Yex.StickyIndex{} = theirs = Yex.StickyIndex.decode_v1(doc, StickyIndex.encode(ours))
      assert LocalDoc.sticky_index_offset(local, ours) == Yex.StickyIndex.get_offset(theirs)
    end
  end

  test "snapshots are the ones of yrs, in both formats" do
    {doc, _types, local} = both()
    {:ok, theirs} = Yex.snapshot(doc)
    ours = LocalDoc.snapshot(local)
    {:ok, v1} = Yex.Snapshot.encode_v1(theirs)
    {:ok, v2} = Yex.Snapshot.encode_v2(theirs)

    assert Snapshot.encode(ours) == v1
    assert Snapshot.encode(ours, :v2) == v2
    assert Snapshot.decode(v1) == {:ok, ours}
    assert Snapshot.decode(v2, :v2) == {:ok, ours}

    changed = LocalDoc.Text.delete(local, LocalDoc.text("t"), 0, 2)
    assert LocalDoc.snapshot(changed) != ours
    {:ok, restored} = LocalDoc.encode_state_from_snapshot(changed, ours)
    assert content(restored) == content(LocalDoc.encode_state_as_update!(local))
  end

  test "sync messages are the ones of yrs, in both formats" do
    for message <- [
          {:sync, {:sync_step1, <<0>>}},
          {:sync, {:sync_step2, <<0, 0>>}},
          {:sync, {:sync_update, String.duplicate("x", 300)}},
          {:awareness, <<1, 2, 3>>},
          {:auth, nil},
          {:auth, "nö"},
          :query_awareness,
          {:custom, 100, <<1, 2>>}
        ],
        {version, encode, decode} <- [
          {:v1, &Sync.message_encode_v1/1, &Sync.message_decode_v1/1},
          {:v2, &Sync.message_encode_v2/1, &Sync.message_decode_v2/1}
        ] do
      assert {:ok, bytes} = LocalSync.encode(message, version)
      assert {:ok, bytes} == encode.(message)
      assert LocalSync.decode(bytes, version) == decode.(bytes)
      assert LocalSync.decode(bytes, version) == {:ok, message}
    end

    assert LocalSync.encode(:hello) == Sync.message_encode(:hello)
    assert LocalSync.decode(<<0, 9, 0>>) == Sync.message_decode(<<0, 9, 0>>)
    assert_raise ArgumentError, fn -> LocalSync.encode!({:sync, nil}) end
  end

  test "a sticky index in a root that nothing was written to is at its start" do
    text = Yex.LocalDoc.text("new")
    doc = Yex.LocalDoc.new()

    for assoc <- [:before, :after] do
      sticky = Yex.LocalDoc.sticky_index(doc, text, 0, assoc)
      assert Yex.LocalDoc.sticky_index_offset(doc, sticky) == {:ok, %{index: 0, assoc: assoc}}
    end
  end
end
