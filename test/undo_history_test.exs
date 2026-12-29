defmodule Yex.UndoHistoryTest do
  # An UndoHistory fed the edits an undo manager tracks must undo and redo as it does,
  # with other users' edits coming in between.
  use ExUnit.Case, async: true
  alias Yex.{LocalDoc, LocalDocUndo}
  alias Yex.LocalDoc.UndoHistory
  doctest UndoHistory

  @t LocalDoc.text("t")
  @a LocalDoc.array("a")
  @m LocalDoc.map("m")

  defp op(doc, {:text, f, op}) do
    len = LocalDoc.Text.length(doc, @t)
    i = round(f * len)

    case op do
      {:insert, str} -> LocalDoc.Text.insert(doc, @t, i, str)
      {:insert, str, attrs} -> LocalDoc.Text.insert(doc, @t, i, str, attrs)
      {:delete, n} when i < len -> LocalDoc.Text.delete(doc, @t, i, min(n, len - i))
      {:format, n, a} when i < len -> LocalDoc.Text.format(doc, @t, i, min(n, len - i), a)
      _ -> doc
    end
  end

  defp op(doc, {:array, f, op}) do
    len = LocalDoc.Array.length(doc, @a)
    i = round(f * len)

    case op do
      {:insert, vals} when is_list(vals) ->
        LocalDoc.Array.insert_list(doc, @a, i, vals)

      {:insert, value} ->
        LocalDoc.Array.insert(doc, @a, i, value)

      {:delete, n} when i < len ->
        LocalDoc.Array.delete(doc, @a, i, min(n, len - i))

      {:nested, v} when i < len ->
        case LocalDoc.Array.fetch(doc, @a, i) do
          {:ok, %LocalDoc.Map{} = m} -> LocalDoc.Map.set(doc, m, "k", v)
          {:ok, %LocalDoc.Array{} = l} -> LocalDoc.Array.insert(doc, l, 0, v)
          _ -> doc
        end

      _ ->
        doc
    end
  end

  defp op(doc, {:map, key, :delete}), do: LocalDoc.Map.delete(doc, @m, key)
  defp op(doc, {:map, key, value}), do: LocalDoc.Map.set(doc, @m, key, value)

  defp random_op do
    f = :rand.uniform()
    n = :rand.uniform(6)

    case :rand.uniform(15) do
      k when k <= 7 -> {:text, f, random_text_op(k, n)}
      8 -> {:array, f, {:insert, Enum.take(["s", "x", true], n)}}
      9 -> {:array, f, {:insert, nested()}}
      10 -> {:array, f, {:delete, n}}
      11 -> {:array, f, {:nested, "v#{n}"}}
      12 -> {:map, random_key(), :delete}
      13 -> {:map, random_key(), nested()}
      _ -> {:map, random_key(), "v#{n}"}
    end
  end

  defp random_key, do: Enum.random(["x", "y", "z"])

  defp random_text_op(k, _n) when k <= 3,
    do: {:insert, Enum.random(["ab", "x", "é", "😀z", "hello "])}

  defp random_text_op(4, _n), do: {:insert, "B", random_attrs()}
  defp random_text_op(7, n), do: {:format, n, random_attrs()}
  defp random_text_op(_k, n), do: {:delete, n}

  defp random_attrs,
    do: Enum.random([%{"b" => true}, %{"b" => nil}, %{"i" => 1}, %{"b" => true, "i" => 2}])

  defp nested,
    do: Enum.random([%Yex.MapPrelim{map: %{"k" => "0"}}, %Yex.ArrayPrelim{list: ["1"]}])

  defp edit(doc, ops, origin) do
    LocalDoc.transaction(doc, origin, fn doc -> Enum.reduce(ops, doc, &op(&2, &1)) end)
  rescue
    # an offset that fell inside a character
    ArgumentError -> nil
  end

  defp sync(to, from) do
    {:ok, u} = LocalDoc.encode_state_as_update(from, LocalDoc.encode_state_vector(to))
    {:ok, to} = LocalDoc.apply_update(to, u)
    to
  end

  # what the document holds, and which structs it has and has deleted: two documents that
  # agree on these merge others' updates alike
  defp state(doc) do
    {LocalDoc.Text.to_delta(doc, @t), LocalDoc.to_json(doc, @a), LocalDoc.to_json(doc, @m),
     doc.store.sv, Yex.Pure.Store.ds_from_store(doc.store)}
  end

  defp random_ops, do: for(_ <- 1..:rand.uniform(3), do: random_op())

  defp step(:edit, {{a, um}, {b, h}, other}) do
    ops = random_ops()

    case {edit(a, ops, :me), edit(b, ops, nil)} do
      {nil, nil} -> {{a, um}, {b, h}, other}
      {a2, b2} -> {{a2, um}, {b2, UndoHistory.record(h, b, b2)}, other}
    end
  end

  defp step(:remote, {{a, um}, {b, h}, other}) do
    # another user edits on what it has of us, and we get it
    other = other |> sync(b) |> then(&(edit(&1, random_ops(), :other) || &1))
    {{sync(a, other), um}, {sync(b, other), h}, other}
  end

  defp step(:undo, {{a, um}, {b, h}, other}) do
    {a, did} = LocalDocUndo.undo(a, um)

    case UndoHistory.undo(h, b) do
      {:ok, b, h} -> {{a, um}, {b, h}, other, did}
      {:empty, h} -> {{a, um}, {b, h}, other, not did}
    end
  end

  defp step(:redo, {{a, um}, {b, h}, other}) do
    {a, did} = LocalDocUndo.redo(a, um)

    case UndoHistory.redo(h, b) do
      {:ok, b, h} -> {{a, um}, {b, h}, other, did}
      {:empty, h} -> {{a, um}, {b, h}, other, not did}
    end
  end

  defp step(:stop, {{a, um}, {b, h}, other}),
    do: {{LocalDocUndo.stop_capturing(a, um), um}, {b, UndoHistory.stop_capturing(h)}, other}

  test "a deleted nested type comes back with its content after the garbage collection" do
    doc = LocalDoc.Array.insert(LocalDoc.new(), @a, 0, %Yex.MapPrelim{map: %{"k" => "v"}})
    {:ok, m} = LocalDoc.Array.fetch(doc, @a, 0)
    doc = LocalDoc.Map.set(doc, m, "n", %Yex.ArrayPrelim{list: ["x", "y"]})
    deleted = LocalDoc.Array.delete(doc, @a, 0, 1)
    h = UndoHistory.record(UndoHistory.new(), doc, deleted)

    # others go on editing meanwhile
    current = LocalDoc.Array.insert(deleted, @a, 0, "other")
    {:ok, back, h} = UndoHistory.undo(h, current)
    # like Yjs, "other" went in before the deleted map
    assert LocalDoc.to_json(back, @a) == ["other", %{"k" => "v", "n" => ["x", "y"]}]

    {:ok, again, _} = UndoHistory.redo(h, back)
    assert LocalDoc.to_json(again, @a) == ["other"]
  end

  # (the update of the other document raised)
  test "a change from elsewhere beside an element deleted before its type, after an undo" do
    a = LocalDoc.array("a")
    prelim = %Yex.ArrayPrelim{list: [%Yex.MapPrelim{map: %{"k" => 1}}, 2]}
    doc = LocalDoc.new(client_id: 1) |> LocalDoc.Array.push(a, prelim)
    [inner] = LocalDoc.Array.to_list(doc, a)
    state = LocalDoc.encode_state_as_update!(doc)
    {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), state)
    update = LocalDoc.diff(peer, LocalDoc.Array.push(peer, inner, "x"))

    history = UndoHistory.new(capture_timeout: 0)
    less = LocalDoc.Array.delete(doc, inner, 0, 1)
    history = UndoHistory.record(history, doc, less)
    gone = LocalDoc.Array.delete(less, a, 0, 1)
    history = UndoHistory.record(history, less, gone)

    assert {:ok, doc, _} = UndoHistory.undo(history, gone)
    assert LocalDoc.to_json(doc, a) == [[2.0]]
    assert {:ok, doc} = LocalDoc.apply_update(doc, update)
    assert LocalDoc.to_json(doc, a) == [[2.0]]
  end

  # (the second undo raised)
  test "a nested type that lost an element, deleted again outside the history" do
    a = LocalDoc.array("a")
    doc = LocalDoc.new(client_id: 1)
    history = UndoHistory.new(capture_timeout: 0)

    step = fn {doc, history}, fun ->
      new = fun.(doc)
      {new, UndoHistory.record(history, doc, new)}
    end

    prelim = %Yex.ArrayPrelim{list: [%Yex.MapPrelim{map: %{"k" => 1}}, 2]}

    {doc, history} =
      {doc, history}
      |> step.(&LocalDoc.Array.push(&1, a, prelim))
      |> step.(&LocalDoc.Array.delete(&1, hd(LocalDoc.Array.to_list(&1, a)), 1, 1))
      |> step.(&LocalDoc.Array.delete(&1, a, 0, 1))

    assert {:ok, doc, history} = UndoHistory.undo(history, doc)
    assert LocalDoc.to_json(doc, a) == [[%{"k" => 1.0}]]
    doc = LocalDoc.Array.delete(doc, a, 0, 1)
    assert {:empty, _} = UndoHistory.undo(history, doc)
  end

  test "scope, capturing, sizes and metadata" do
    h = UndoHistory.new(scope: [@t], capture_timeout: 60_000)
    d0 = LocalDoc.new()

    # outside the scope: nothing recorded
    d1 = LocalDoc.Map.set(d0, @m, "k", "v")
    assert UndoHistory.record(h, d0, d1) == h

    # two records within the timeout make one item, until stop_capturing
    d2 = LocalDoc.Text.insert(d1, @t, 0, "a")
    d3 = LocalDoc.Text.insert(d2, @t, 1, "b")
    d4 = LocalDoc.Text.insert(d3, @t, 2, "c")
    h = h |> UndoHistory.record(d1, d2) |> UndoHistory.record(d2, d3)
    h = h |> UndoHistory.stop_capturing() |> UndoHistory.record(d3, d4)
    assert UndoHistory.sizes(h) == %{undo: 2, redo: 0}

    {:ok, h} = UndoHistory.put_meta(h, :undo, :cursor_at_3)
    assert UndoHistory.get_meta(h, :undo) == :cursor_at_3
    {:ok, d, h} = UndoHistory.undo(h, d4)
    assert LocalDoc.Text.to_string(d, @t) == "ab"
    # the metadata moved with the item
    assert UndoHistory.get_meta(h, :redo) == :cursor_at_3
    {:ok, d, h} = UndoHistory.undo(h, d)
    assert LocalDoc.Text.to_string(d, @t) == ""
    assert LocalDoc.Map.get(d, @m, "k") == "v"
    assert {:empty, h} = UndoHistory.undo(h, d)
    assert UndoHistory.sizes(h) == %{undo: 0, redo: 2}

    # a new record clears what could be redone
    d5 = LocalDoc.Text.insert(d, @t, 0, "z")
    assert UndoHistory.sizes(UndoHistory.record(h, d, d5)) == %{undo: 1, redo: 0}
    assert UndoHistory.clear(h) |> UndoHistory.sizes() == %{undo: 0, redo: 0}
    assert UndoHistory.put_meta(UndoHistory.new(), :undo, 1) == :empty
  end

  for kind <- [:bytes, :utf16], gc <- [true, false], timeout <- [0, 1_000_000] do
    test "undoes and redoes as an undo manager (#{kind}, gc #{gc}, capture #{timeout})" do
      for seed <- 1..String.to_integer(System.get_env("SEEDS", "20")) do
        :rand.seed(:exsss, {seed, 9, 4})

        [d1, d2] =
          for c <- [1, 2] do
            d = LocalDoc.new(client_id: c, offset_kind: unquote(kind))
            # a history does not know in what order the clients' structs were deleted
            d = put_in(d.store.extra[:redo_order], fn _s, ids -> Enum.sort(ids) end)
            if unquote(gc), do: d, else: %{d | store: %{d.store | skip_gc: true}}
          end

        opts = %Yex.UndoManager.Options{tracked_origins: [:me], capture_timeout: unquote(timeout)}
        {a, um} = LocalDocUndo.new(d1, @t, opts)
        a = a |> LocalDocUndo.expand_scope(um, @a) |> LocalDocUndo.expand_scope(um, @m)
        h = UndoHistory.new(scope: [@t, @a, @m], capture_timeout: unquote(timeout))

        Enum.reduce(1..40, {{a, um}, {d1, h}, d2}, fn i, world ->
          action =
            Enum.random([:edit, :edit, :edit, :remote, :remote, :undo, :undo, :redo, :stop])

          case step(action, world) do
            {{a, _}, {b, _}, _, same?} = w ->
              assert same?, "seed #{seed} step #{i} #{action}: one did, one did not"

              assert state(a) == state(b), "seed #{seed} step #{i} #{action}"
              Tuple.delete_at(w, 3)

            {{a, _}, {b, _}, _} = w ->
              assert state(a) == state(b), "seed #{seed} step #{i} #{action}"
              w
          end
        end)
      end
    end
  end
end
