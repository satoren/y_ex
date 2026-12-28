defmodule Fuzz.Edits do
  # The bytes are edits of several documents that exchange updates, late and in any order.
  # In the end all hold the same.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Kabeam.Data
  import Fuzz.Support
  alias Yex.LocalDoc
  require LocalDoc
  alias Yex.LocalDoc.UndoHistory

  @impl true
  def fuzz(data) do
    {offset_kind, data} = member(data, [:bytes, :utf16])
    {skip_gc, data} = boolean(data)

    docs =
      for i <- 0..2, into: %{} do
        doc = LocalDoc.new(client_id: i + 1, offset_kind: offset_kind, skip_gc: skip_gc)
        {i, %{doc: doc, history: UndoHistory.new(capture_timeout: 0), snapshots: []}}
      end

    st = steps(%{docs: docs, sent: [], kind: offset_kind, skip_gc: skip_gc}, data, 60)
    check_converged(st)
    for {_, d} <- st.docs, do: check_snapshots(st, d)
    :ok
  end

  defp new(client_id, offset_kind),
    do: LocalDoc.new(client_id: client_id, offset_kind: offset_kind)

  defp roots,
    do: [
      LocalDoc.text("t"),
      LocalDoc.array("a"),
      LocalDoc.map("m"),
      LocalDoc.xml_fragment("x")
    ]

  defp steps(st, data, n) when data == <<>> or n == 0, do: st

  defp steps(st, data, n) do
    {i, data} = integer(data, 0..2)
    {what, data} = integer(data, 0..15)
    {st, data} = step(what, st, i, data)
    steps(st, data, n - 1)
  end

  # an update sent before arrives
  defp step(what, %{sent: [_ | _] = sent} = st, i, data) when what in [0, 1] do
    {update, data} = member(data, sent)
    {receive_as(st, i, apply!(st.docs[i].doc, update)), data}
  end

  defp step(2, st, i, data) do
    {from, data} = integer(data, 0..2)
    {version, data} = member(data, [:v1, :v2])
    {receive_as(st, i, sync(st.docs[i].doc, st.docs[from].doc, version)), data}
  end

  defp step(what, st, i, data) when what in [3, 4] do
    %{doc: old, history: history} = st.docs[i]
    pop = if what == 3, do: &UndoHistory.undo/2, else: &UndoHistory.redo/2

    case pop.(history, old) do
      {:ok, doc, history} ->
        check_undone(st, doc, history)
        {st |> put(i, doc) |> put_in([:docs, i, :history], history) |> send_diff(old, doc), data}

      _ ->
        {st, data}
    end
  end

  defp step(5, %{skip_gc: true} = st, i, data) do
    %{doc: doc} = st.docs[i]
    saved = {LocalDoc.snapshot(doc), contents(doc, roots())}
    {update_in(st, [:docs, i, :snapshots], &[saved | &1]), data}
  end

  defp step(_, st, i, data) do
    %{doc: old, history: history} = st.docs[i]
    {doc, data} = edit(old, st.kind, data)
    check_indexes(doc)
    check_revert(old, doc)
    st = st |> put(i, doc) |> put_in([:docs, i, :history], UndoHistory.record(history, old, doc))
    {send_diff(st, old, doc), data}
  end

  # An undo can leave a document that reads well, but that a later change trips over. Such
  # changes are tried on copies: the updates sent so far, and undoing the rest after someone
  # else has deleted everything.
  defp check_undone(st, doc, history) do
    for update <- st.sent, do: apply!(doc, update)
    peer = sync(new(94, st.kind), doc, :v1)
    undo_all(sync(doc, delete_all(peer), :v1), history, 20)
  end

  defp delete_all(doc) do
    for type <- roots(), reduce: doc do
      doc ->
        case type do
          %LocalDoc.Map{} -> LocalDoc.Map.clear(doc, type)
          %mod{} -> mod.delete(doc, type, 0, mod.length(doc, type))
        end
    end
  end

  defp undo_all(_doc, _history, 0), do: :ok

  defp undo_all(doc, history, n) do
    case UndoHistory.undo(history, doc) do
      {:ok, doc, history} -> undo_all(doc, history, n - 1)
      _ -> :ok
    end
  end

  # Taking in an update can delete formats that have become useless: the others get that too,
  # as from a Yjs client.
  defp receive_as(st, i, doc), do: st |> put(i, doc) |> send_diff(st.docs[i].doc, doc)

  defp put(st, i, doc), do: put_in(st, [:docs, i, :doc], doc)

  defp send_diff(st, old, new) do
    case LocalDoc.diff(old, new) do
      nil ->
        same!(contents(old, roots()), contents(new, roots()), "no diff")
        st

      update ->
        # (what waits for other updates is not in the state of a document that has it)
        if LocalDoc.pending_update(old) == nil and LocalDoc.pending_delete_set(old) == nil do
          copy = apply!(new(99, st.kind), LocalDoc.encode_state_as_update!(old))
          same!(contents(new, roots()), contents(apply!(copy, update), roots()), "diff")
        end

        %{st | sent: [update | st.sent]}
    end
  end

  defp sync(to, from, version) do
    sv = LocalDoc.encode_state_vector(to, version)
    apply!(to, LocalDoc.encode_state_as_update!(from, sv, version), version)
  end

  ## Edits

  defp edit(doc, kind, data) do
    {type, data} = member(data, types(doc))
    edit_type(doc, type, kind, data)
  end

  defp types(doc), do: Enum.flat_map(roots(), &walk(doc, &1, 0))

  defp walk(doc, type, depth) do
    children =
      case type do
        _ when depth > 5 ->
          []

        %LocalDoc.Array{} ->
          LocalDoc.Array.to_list(doc, type)

        %LocalDoc.Map{} ->
          doc |> LocalDoc.Map.to_map(type) |> Enum.sort() |> Enum.map(&elem(&1, 1))

        %LocalDoc.XmlFragment{} ->
          LocalDoc.XmlFragment.children(doc, type)

        %LocalDoc.XmlElement{} ->
          LocalDoc.XmlElement.children(doc, type)

        _ ->
          []
      end

    [
      type
      | for(
          c <- children,
          LocalDoc.is_shared_type(c),
          not is_struct(c, LocalDoc.WeakLink),
          t <- walk(doc, c, depth + 1),
          do: t
        )
    ]
  end

  defp edit_type(doc, %mod{} = t, kind, data) when mod in [LocalDoc.Text, LocalDoc.XmlText] do
    {i, n, data} = range(data, mod.length(doc, t))
    {op, data} = integer(data, 0..6)
    {string, data} = member(data, strings(kind))
    {attrs, data} = member(data, attrs())

    doc =
      try do
        case op do
          0 -> mod.insert(doc, t, i, string)
          1 -> mod.insert(doc, t, i, string, attrs)
          2 -> mod.insert_embed(doc, t, i, %{"e" => 1})
          3 -> mod.format(doc, t, i, n, attrs)
          4 -> mod.apply_delta(doc, t, delta(i, n, string, attrs))
          _ -> mod.delete(doc, t, i, n)
        end
      rescue
        # a byte offset inside of a character
        e in ArgumentError -> if kind == :bytes, do: doc, else: reraise(e, __STACKTRACE__)
      end

    {doc, data}
  end

  defp edit_type(doc, %LocalDoc.Array{} = t, _kind, data) do
    {i, n, data} = range(data, LocalDoc.Array.length(doc, t))
    {op, data} = integer(data, 0..4)
    {value, data} = value(data)

    case op do
      0 -> {LocalDoc.Array.insert(doc, t, i, value), data}
      1 -> {LocalDoc.Array.insert_list(doc, t, i, [1, nil, "s"]), data}
      2 -> {LocalDoc.Array.push(doc, t, value), data}
      _ -> {LocalDoc.Array.delete(doc, t, i, n), data}
    end
  end

  defp edit_type(doc, %LocalDoc.Map{} = t, _kind, data) do
    {key, data} = member(data, ["k", "l", "é"])
    {op, data} = integer(data, 0..7)
    {value, data} = value(data)

    case op do
      0 -> {LocalDoc.Map.delete(doc, t, key), data}
      1 -> {LocalDoc.Map.clear(doc, t), data}
      _ -> {LocalDoc.Map.set(doc, t, key, value), data}
    end
  end

  defp edit_type(doc, %mod{} = t, _kind, data) do
    {i, n, data} = range(data, mod.length(doc, t))
    {op, data} = integer(data, 0..6)
    {key, data} = member(data, ["id", "class"])

    node =
      if rem(op, 2) == 0,
        do: Yex.XmlTextPrelim.from("hey"),
        else: Yex.XmlElementPrelim.new("p", [Yex.XmlTextPrelim.from("in")])

    case {op, mod} do
      {op, _} when op <= 2 -> {mod.insert(doc, t, i, node), data}
      {3, LocalDoc.XmlElement} -> {mod.set_attribute(doc, t, key, "v#{n}"), data}
      {4, LocalDoc.XmlElement} -> {mod.delete_attribute(doc, t, key), data}
      _ -> {mod.delete(doc, t, i, n), data}
    end
  end

  defp range(data, length) do
    {i, data} = integer(data, 0..length)
    {n, data} = integer(data, 0..(length - i))
    {i, n, data}
  end

  # (a utf16 offset inside of an emoji breaks it, in the document that is edited only)
  defp strings(:utf16), do: ["a", "bcd", "é", "日本語", "\n"]
  defp strings(:bytes), do: ["a", "bcd", "é", "日本語", "x😀y"]

  defp attrs, do: [%{"b" => true}, %{"b" => nil}, %{"i" => 1}, %{"b" => true, "i" => 2}, %{}]

  defp delta(i, n, string, attrs) do
    retain = if i > 0, do: [%{retain: i}], else: []
    format = if n > 1, do: [%{retain: 1, attributes: attrs}, %{delete: n - 1}], else: []
    retain ++ [%{insert: string, attributes: attrs}] ++ format
  end

  defp value(data) do
    member(data, [
      1,
      "s",
      nil,
      1.5,
      %{"j" => [true]},
      Yex.TextPrelim.from("né"),
      Yex.ArrayPrelim.from([1, Yex.MapPrelim.from(%{"k" => 2}), "z"]),
      Yex.MapPrelim.from(%{"k" => Yex.TextPrelim.from("u"), "l" => 3})
    ])
  end

  ## Checks

  defp check_indexes(doc) do
    for type <- types(doc) do
      case type do
        %LocalDoc.Text{} ->
          index = LocalDoc.Text.index(doc, type)
          length = LocalDoc.Text.length(doc, type)
          same!(length, LocalDoc.Text.Index.length(index), "length of the text index")

          for i <- Enum.uniq([0, div(length, 2), length]), assoc <- [:before, :after] do
            same!(
              outcome(fn -> LocalDoc.sticky_index(doc, type, i, assoc) end),
              outcome(fn -> LocalDoc.Text.sticky_index(index, i, assoc) end),
              "sticky index #{i} #{assoc}"
            )
          end

        %LocalDoc.Array{} ->
          list = LocalDoc.Array.to_list(doc, type)
          index = LocalDoc.Array.index(doc, type)

          for {value, i} <- Enum.with_index(list) do
            same!({:ok, value}, LocalDoc.Array.fetch(doc, type, i), "fetch #{i}")
            same!({:ok, value}, LocalDoc.Array.fetch(index, i), "fetch #{i} from the index")
          end

          for i <- 0..length(list) do
            sticky = LocalDoc.sticky_index(doc, type, i, :after)

            same!(
              {:ok, %{index: i, assoc: :after}},
              LocalDoc.sticky_index_offset(doc, sticky),
              "sticky"
            )
          end

        _ ->
          :ok
      end
    end
  end

  defp outcome(fun) do
    fun.()
  rescue
    ArgumentError -> :argument_error
  end

  defp check_revert(old, new) do
    {doc, changed} = LocalDoc.revert(new, old, new)
    if not changed, do: same!(contents(old, roots()), contents(new, roots()), "nothing to revert")
    same!(contents(old, roots()), contents(doc, roots()), "reverted")
  end

  defp check_snapshots(st, %{doc: doc, snapshots: snapshots}) do
    for {snapshot, contents} <- snapshots, version <- [:v1, :v2] do
      {:ok, update} = LocalDoc.encode_state_from_snapshot(doc, snapshot, version)
      old = apply!(new(99, st.kind), update, version)
      same!(contents, contents(old, roots()), "contents at the snapshot (#{version})")
    end
  end

  defp check_converged(st) do
    # what is lost on the way is asked for with the state vector
    all = for {_, d} <- Enum.sort(st.docs), do: d.doc
    hub = Enum.reduce(all, new(98, st.kind), &sync(&2, &1, :v1))
    back = Enum.reduce(Enum.reverse(all), new(97, st.kind), &sync(&2, &1, :v2))
    same!(converged(hub), converged(back), "order of the documents")

    for doc <- all do
      doc = sync(doc, hub, :v1)
      same!(converged(hub), converged(doc), "synced")
      same!(state_vector(hub), state_vector(doc), "state vectors")
      same!(nil, LocalDoc.pending_update(doc), "pending update")
      same!(nil, LocalDoc.pending_delete_set(doc), "pending deletions")
    end

    updates = st.sent
    {:ok, merged} = LocalDoc.Update.merge(updates)
    one = apply!(new(96, st.kind), merged)
    many = Enum.reduce(updates, new(95, st.kind), &apply!(&2, &1))
    same!(converged(hub), converged(one), "merged updates")
    same!(converged(hub), converged(many), "all updates, the last first")
  end

  # Formats are left out: what Yjs cleans up of them after an update depends on the order of
  # the updates, so its documents can end up with different ones (and ours with the same).
  defp converged(doc), do: doc |> contents(roots()) |> unformatted()
end
