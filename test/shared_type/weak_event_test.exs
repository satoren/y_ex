defmodule Yex.WeakEventTest do
  # Events of weak links: a change to what a link refers to is one of the link.
  use ExUnit.Case, async: true
  alias Yex.{LocalApi, LocalDoc}
  alias Yex.LocalApi.{Array, Doc, Map, Text, WeakLink}
  alias Yex.LocalDoc.WeakLinkEvent

  # [1, 2, 3, 4, 5, 6] or "abcdef" with a link to three from the second on
  defp quoted(kind) do
    doc = Doc.new()
    links = Doc.get_array(doc, "links")

    {source, quotation} =
      case kind do
        :text ->
          text = Doc.get_text(doc, "source")
          Text.insert(text, 0, "abcdef")
          {text, Text.quote_range(text, 1, 3)}

        :array ->
          array = Doc.get_array(doc, "source")
          Array.insert_list(array, 0, [1, 2, 3, 4, 5, 6])
          {array, Array.quote_range(array, 1, 3)}
      end

    %{doc: doc, links: links, source: source, link: Array.insert_and_get(links, 0, quotation)}
  end

  defp insert(%Text{} = text, index), do: Text.insert(text, index, "X")
  defp insert(%Array{} = array, index), do: Array.insert(array, index, "X")
  defp delete(%Text{} = text, index, n), do: Text.delete(text, index, n)
  defp delete(%Array{} = array, index, n), do: Array.delete(array, index, n)

  defp set_and_get(map, key, value) do
    Map.set(map, key, value)
    Map.get(map, key)
  end

  defp sync(from, to),
    do: :ok = LocalApi.apply_update(to, LocalApi.encode_state_as_update!(from))

  for kind <- [:text, :array] do
    describe "a quotation (#{kind})" do
      setup do
        quoted(unquote(kind))
      end

      test "tells of insertions between its ends", %{source: source, link: link} do
        ref = LocalApi.observe(link)
        insert(source, 1)
        insert(source, 6)
        refute_received {:observe_event, ^ref, _, _, _}

        # the range is at 2..4 now
        insert(source, 5)
        assert_received {:observe_event, ^ref, %WeakLinkEvent{path: [], target: ^link}, nil, nil}
        insert(source, 3)
        assert_received {:observe_event, ^ref, %WeakLinkEvent{}, nil, nil}
        refute_received {:observe_event, ^ref, _, _, _}
      end

      test "tells of each deletion in it", %{source: source, link: link} do
        ref = LocalApi.observe(link)
        delete(source, 5, 1)
        delete(source, 0, 1)
        refute_received {:observe_event, ^ref, _, _, _}

        for _ <- 1..3 do
          delete(source, 0, 1)
          assert_received {:observe_event, ^ref, %WeakLinkEvent{}, _, _}
        end

        delete(source, 0, 1)
        refute_received {:observe_event, ^ref, _, _, _}
      end

      test "tells once for a transaction, with its origin", %{doc: doc} = context do
        ref = LocalApi.observe(context.link)

        Doc.transaction(doc, "origin", fn ->
          insert(context.source, 2)
          delete(context.source, 3, 1)
        end)

        assert_received {:observe_event, ^ref, %WeakLinkEvent{}, "origin", _}
        refute_received {:observe_event, ^ref, _, _, _}
      end

      test "tells observe_deep of what holds the link", %{source: source, links: links} do
        Array.insert(links, 0, "first")
        ref = LocalApi.observe_deep(links, metadata: :meta)
        insert(source, 2)
        assert_received {:observe_deep_event, ^ref, [%WeakLinkEvent{path: [1]}], nil, :meta}
        insert(source, 0)
        refute_received {:observe_deep_event, ^ref, _, _, _}
      end

      test "tells of changes of a peer, and in a copy of it", context do
        %{doc: doc, link: link} = context
        peer = Doc.new()
        sync(doc, peer)

        peer_source =
          if unquote(kind) == :text,
            do: Doc.get_text(peer, "source"),
            else: Doc.get_array(peer, "source")

        peer_ref = LocalApi.observe(Array.get(Doc.get_array(peer, "links"), 0))
        ref = LocalApi.observe(link)
        insert(peer_source, 2)
        assert_received {:observe_event, ^peer_ref, %WeakLinkEvent{}, _, _}
        sync(peer, doc)
        assert_received {:observe_event, ^ref, %WeakLinkEvent{target: ^link}, _, _}
      end

      test "says nothing once the link is deleted", %{source: source, link: link, links: links} do
        ref = LocalApi.observe(link)
        Array.delete(links, 0, 1)
        insert(source, 2)
        refute_received {:observe_event, ^ref, _, _, _}
      end
    end
  end

  test "a quotation tells of formats in it" do
    %{source: text, link: link} = quoted(:text)
    ref = LocalApi.observe(link)
    Text.format(text, 1, 2, %{"b" => true})
    assert_received {:observe_event, ^ref, %WeakLinkEvent{}, _, _}
  end

  describe "a link to a map entry" do
    setup do
      doc = Doc.new()
      map = Doc.get_map(doc, "map")
      Map.set(map, "a", 1)
      links = Doc.get_map(doc, "links")
      %{map: map, links: links, link: set_and_get(links, "l", Map.link(map, "a"))}
    end

    test "tells when the entry is set or deleted, not of others", context do
      %{map: map, links: links, link: link} = context
      ref = LocalApi.observe(link)
      deep = LocalApi.observe_deep(links)

      for {change, value} <- [
            {fn -> Map.set(map, "a", 2) end, 2.0},
            {fn -> Map.delete(map, "a") end, nil},
            {fn -> Map.set(map, "a", 3) end, 3.0}
          ] do
        change.()
        assert_received {:observe_event, ^ref, %WeakLinkEvent{path: [], target: ^link}, _, _}
        assert_received {:observe_deep_event, ^deep, [%WeakLinkEvent{path: ["l"]}], _, _}
        assert WeakLink.deref(link) == value
      end

      Map.set(map, "b", 1)
      refute_received {:observe_event, ^ref, _, _, _}
      refute_received {:observe_deep_event, ^deep, _, _, _}
    end

    test "passes events in a linked type on to observe_deep", %{
      map: map,
      links: links,
      link: link
    } do
      nested = set_and_get(map, "a", Yex.MapPrelim.from(%{"x" => 1}))
      ref = LocalApi.observe(link)
      deep = LocalApi.observe_deep(link)
      holder = LocalApi.observe_deep(links)
      Map.set(nested, "x", 2)

      assert_received {:observe_deep_event, ^deep, [%Yex.MapEvent{target: ^nested}], _, _}
      assert_received {:observe_deep_event, ^holder, [%Yex.MapEvent{target: ^nested}], _, _}
      refute_received {:observe_event, ^ref, _, _, _}
    end

    test "that is in what it refers to does not go round for ever", %{map: map} do
      nested = set_and_get(map, "n", Yex.MapPrelim.from(%{}))
      Map.set(nested, "self", Map.link(map, "n"))
      ref = LocalApi.observe_deep(map)
      Map.set(nested, "x", 2)
      assert_received {:observe_deep_event, ^ref, [%Yex.MapEvent{path: ["n"]}], _, _}
    end
  end

  test "an undone deletion of a link brings its events back" do
    %{doc: doc, links: links, source: source} = quoted(:text)
    manager = LocalApi.undo_manager(links, %Yex.UndoManager.Options{})
    Array.delete(links, 0, 1)
    LocalApi.undo(doc, :undo, manager)
    ref = LocalApi.observe_deep(links)
    insert(source, 2)
    assert_received {:observe_deep_event, ^ref, [%WeakLinkEvent{path: [0]}], _, _}
  end

  test "LocalDoc.changes/3 tells of them too" do
    {text, links} = {LocalDoc.text("t"), LocalDoc.array("links")}
    doc = LocalDoc.Text.insert(LocalDoc.new(), text, 0, "abcd")
    doc = LocalDoc.Array.insert(doc, links, 0, LocalDoc.Text.quote_range(doc, text, 1, 2))
    {:ok, link} = LocalDoc.Array.fetch(doc, links, 0)

    new = LocalDoc.Text.insert(doc, text, 2, "X")
    assert %WeakLinkEvent{target: ^link} = LocalDoc.changes(doc, new, link)
    assert LocalDoc.changes(doc, LocalDoc.Text.insert(doc, text, 0, "X"), link) == nil
  end
end
