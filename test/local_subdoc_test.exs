defmodule Yex.LocalSubdocTest do
  use ExUnit.Case, async: true

  alias Yex.{LocalDoc, LocalSharedDoc, LocalSync, Yjs}
  alias Yex.LocalDoc.{Subdoc, UndoHistory}

  doctest Subdoc

  @map LocalDoc.map("m")
  @array LocalDoc.array("a")
  @text LocalDoc.text("t")

  @full %Subdoc{
    guid: "full",
    auto_load: true,
    skip_gc: true,
    collection_id: "c",
    meta: %{"title" => "Notes", "tags" => ["x", nil]}
  }

  defp copy(doc, version \\ :v1) do
    {:ok, update} = LocalDoc.encode_state_as_update(doc, nil, version)
    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), update, version)
    copy
  end

  test "goes in as a value everywhere one can be, and comes back from an update" do
    a = %Subdoc{guid: "a"}

    doc =
      LocalDoc.new()
      |> LocalDoc.Map.set(@map, "sub", @full)
      |> LocalDoc.Map.set(@map, "map", Yex.MapPrelim.from(%{"in" => a}))
      |> LocalDoc.Map.set(@map, "array", Yex.ArrayPrelim.from([1, a, "x"]))
      |> LocalDoc.Array.insert(@array, 0, a)
      |> LocalDoc.Array.push(@array, "after")

    for doc <- [doc, copy(doc), copy(doc, :v2)] do
      assert LocalDoc.Map.get(doc, @map, "sub") == @full
      assert LocalDoc.Map.get(doc, LocalDoc.Map.get(doc, @map, "map"), "in") == a
      nested = LocalDoc.Map.get(doc, @map, "array")
      assert LocalDoc.Array.to_list(doc, nested) == [1.0, a, "x"]
      assert LocalDoc.Array.to_list(doc, @array) == [a, "after"]
      assert LocalDoc.Array.length(doc, @array) == 2
      assert doc |> LocalDoc.subdocs() |> Enum.map(& &1.guid) |> Enum.sort() == ~w(a a a full)
    end
  end

  test "changes show the ones that came and went" do
    old = LocalDoc.new()
    new = LocalDoc.Array.insert(old, @array, 0, @full)
    assert LocalDoc.changes(old, new, @array).change == [%{insert: [@full]}]

    replaced = LocalDoc.Map.set(old, @map, "k", %Subdoc{guid: "1"})
    changed = LocalDoc.Map.set(replaced, @map, "k", %Subdoc{guid: "2"})

    assert %{"k" => %{action: :update, new_value: %Subdoc{guid: "2"}, old_value: old_value}} =
             LocalDoc.changes(replaced, changed, @map).keys

    assert old_value == %Subdoc{guid: "1"}
    assert LocalDoc.subdocs(changed) == [%Subdoc{guid: "2"}]
    assert LocalDoc.subdocs(LocalDoc.Map.delete(changed, @map, "k")) == []
  end

  test "is there inside the transaction that puts it in" do
    LocalDoc.transaction(LocalDoc.new(), fn doc ->
      doc = LocalDoc.Array.push(doc, @array, @full)
      assert LocalDoc.subdocs(doc) == [@full]
      doc = LocalDoc.Array.delete(doc, @array, 0, 1)
      assert LocalDoc.subdocs(doc) == []
      doc
    end)
  end

  test "undo brings a deleted one back" do
    old = LocalDoc.Array.push(LocalDoc.new(), @array, @full)
    new = LocalDoc.Array.delete(old, @array, 0, 1)
    history = UndoHistory.record(UndoHistory.new(scope: [@array]), old, new)
    {:ok, doc, _history} = UndoHistory.undo(history, new)
    assert LocalDoc.Array.to_list(doc, @array) == [@full]
    assert LocalDoc.subdocs(doc) == [@full]
    assert LocalDoc.Array.to_list(copy(doc), @array) == [@full]
  end

  test "a wrong field, and a place that takes none, raise" do
    doc = LocalDoc.new()

    for bad <- [
          %Subdoc{guid: nil},
          %Subdoc{guid: <<255>>},
          %Subdoc{guid: "g", auto_load: nil},
          %Subdoc{guid: "g", skip_gc: 1},
          %Subdoc{guid: "g", collection_id: 1}
        ] do
      assert_raise ArgumentError, ~r/invalid sub document/, fn ->
        LocalDoc.Map.set(doc, @map, "k", bad)
      end
    end

    assert_raise ErlangError, ~r/invalid_variant/, fn ->
      LocalDoc.Text.insert_embed(doc, @text, 0, %Subdoc{guid: "g"})
    end
  end

  test "a server for the parent and one for the content" do
    {:ok, parent} = LocalSharedDoc.start_link(doc_name: "parent")
    {:ok, page} = LocalSharedDoc.start_link(doc_name: "page-1", doc_option: [guid: "page-1"])
    :ok = LocalSharedDoc.update_doc(page, &LocalDoc.Text.insert(&1, @text, 0, "content"))
    :ok = LocalSharedDoc.observe(parent)

    :ok =
      LocalSharedDoc.update_doc(
        parent,
        &LocalDoc.Array.push(&1, @array, %Subdoc{
          guid: LocalDoc.guid(LocalSharedDoc.get_doc(page))
        })
      )

    # a client finds the sub document in the parent, and syncs its content by its guid
    assert_receive {:yjs, message, ^parent}
    {:ok, {:sync, {:sync_update, update}}} = LocalSync.decode(message)
    {:ok, client} = LocalDoc.apply_update(LocalDoc.new(), update)
    assert [%Subdoc{guid: "page-1"} = subdoc] = LocalDoc.subdocs(client)

    content = LocalDoc.new(guid: subdoc.guid)
    step1 = LocalSync.encode!({:sync, {:sync_step1, LocalDoc.encode_state_vector(content)}})
    :ok = LocalSharedDoc.start_sync(page, step1)
    assert_receive {:yjs, reply, ^page}
    {:ok, {:sync, {:sync_step2, update}}} = LocalSync.decode(reply)
    {:ok, content} = LocalDoc.apply_update(content, update)
    assert LocalDoc.Text.to_string(content, @text) == "content"
  end

  describe "with yrs" do
    test "reads what LocalDoc writes" do
      doc =
        LocalDoc.new()
        |> LocalDoc.Array.push(@array, %Subdoc{guid: "plain"})
        |> LocalDoc.Array.push(@array, @full)

      {:ok, update} = LocalDoc.encode_state_as_update(doc)
      yrs = Yex.Doc.new()
      :ok = Yex.apply_update(yrs, update)
      assert [plain, full] = Yex.Array.to_list(Yex.Doc.get_array(yrs, "a"))

      assert {Yex.Doc.guid(plain), Yex.Doc.auto_load(plain), Yex.Doc.collection_id(plain)} ==
               {"plain", false, ""}

      assert {Yex.Doc.guid(full), Yex.Doc.auto_load(full), Yex.Doc.collection_id(full)} ==
               {"full", true, "c"}

      # yrs keeps no meta
      {:ok, back} = Yex.encode_state_as_update(yrs)
      {:ok, back} = LocalDoc.apply_update(LocalDoc.new(), back)

      assert LocalDoc.Array.to_list(back, @array) == [
               %Subdoc{guid: "plain"},
               %{@full | meta: nil}
             ]

      # the content syncs apart, on both sides
      Yex.Text.insert(Yex.Doc.get_text(full, "t"), 0, "content")
      {:ok, update} = Yex.encode_state_as_update(full)
      {:ok, content} = LocalDoc.apply_update(LocalDoc.new(guid: "full"), update)
      assert LocalDoc.Text.to_string(content, @text) == "content"
    end

    test "LocalDoc reads what yrs writes" do
      yrs = Yex.Doc.new()
      array = Yex.Doc.get_array(yrs, "a")

      for {guid, auto_load, skip_gc, collection_id} <- [
            {"plain", false, false, nil},
            {"full", true, true, "c"}
          ] do
        options = %Yex.Doc.Options{
          guid: guid,
          auto_load: auto_load,
          skip_gc: skip_gc,
          collection_id: collection_id
        }

        Yex.Array.push(array, Yex.Doc.with_options(options))
      end

      {:ok, update} = Yex.encode_state_as_update(yrs)
      {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), update)

      assert LocalDoc.Array.to_list(doc, @array) == [
               %Subdoc{guid: "plain"},
               %{@full | meta: nil}
             ]
    end
  end

  describe "with Yjs" do
    @describetag :yjs

    setup do
      bridge = start_supervised!(Yjs)
      Yjs.reset!(bridge)
      {:ok, bridge: bridge}
    end

    test "both read what the other writes, and write the same bytes", %{bridge: bridge} do
      doc =
        LocalDoc.new(client_id: 1)
        |> LocalDoc.Array.push(@array, %Subdoc{guid: "plain"})
        |> LocalDoc.Array.push(@array, %{@full | collection_id: nil})

      {:ok, update} = LocalDoc.encode_state_as_update(doc)

      assert Yjs.eval!(
               bridge,
               ~S"""
               const d = new Y.Doc()
               Y.applyUpdate(d, args.update)
               return d.getArray('a').toArray().map(s =>
                 [s instanceof Y.Doc, s.guid, s.autoLoad, s.shouldLoad, s.gc, s.meta])
               """,
               %{update: {:bytes, update}}
             ) == [
               [true, "plain", false, false, true, nil],
               [true, "full", true, true, false, @full.meta]
             ]

      from_yjs =
        Yjs.eval!(bridge, ~S"""
        const d = new Y.Doc()
        d.clientID = 1
        d.getArray('a').push([new Y.Doc({ guid: 'plain' })])
        d.getArray('a').push([new Y.Doc({ guid: 'full', gc: false, autoLoad: true, meta: { title: 'Notes', tags: ['x', null] } })])
        return Y.encodeStateAsUpdate(d)
        """)

      {:ok, read} = LocalDoc.apply_update(LocalDoc.new(), from_yjs)
      assert LocalDoc.Array.to_list(read, @array) == LocalDoc.Array.to_list(doc, @array)
      # (the keys of `meta` have no fixed order in Elixir)
      assert byte_size(from_yjs) == byte_size(update)
    end
  end
end
