defmodule Fuzz.Update do
  # An update from anyone: it is refused with an error, or gives a document that can be
  # read and that survives being encoded. The first byte holds the options.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Bitwise
  import Fuzz.Support
  import Yex.Pure.Item
  alias Fuzz.Support.Mismatch
  alias Yex.LocalDoc
  alias Yex.Pure.Store

  @impl true
  def fuzz(<<flags, update::binary>>) do
    version = if (flags &&& 1) == 0, do: :v1, else: :v2
    offset_kind = if (flags &&& 4) == 0, do: :bytes, else: :utf16
    skip_gc = (flags &&& 8) != 0
    doc = LocalDoc.new(client_id: 9, offset_kind: offset_kind, skip_gc: skip_gc)
    doc = if (flags &&& 2) == 0, do: doc, else: fill(doc)

    utils = utils(update, version)

    case LocalDoc.apply_update(doc, update, version) do
      {:ok, new} ->
        if one_meaning?(doc, update, version) and neighbours?(new) and
             not large_integer?(update, version) do
          check_doc(new)
          check_utils(doc, new, utils, version)
        else
          only_read(new)
        end

      {:error, {:encoding_exception, message}} when is_binary(message) ->
        :ok
    end
  end

  def fuzz(<<>>), do: :ok

  # Yjs writes the structs of a client in one run, and no two clients have the same id. What
  # a clock means that is there twice is not defined: parts of the one struct can end up
  # beside those of the other, in a type that does not count them. So what the document has
  # already must be sent as the document itself sends it.
  defp one_meaning?(doc, update, version) do
    known = state_vector(doc)
    own = doc |> LocalDoc.encode_state_as_update!(nil, version) |> structs(version)

    Enum.all?(structs(update, version), fn {client, list} ->
      state = Map.get(known, client, 0)

      Enum.all?(list, &(clock(&1) >= state or &1 in Map.get(own, client, []))) and
        Enum.zip(list, Enum.drop(list, 1))
        |> Enum.all?(fn {%{len: len} = struct, next} -> clock(struct) + len == clock(next) end)
    end)
  end

  defp structs(update, version) do
    decoder = if version == :v1, do: Yex.Pure.Update, else: Yex.Pure.UpdateV2
    {structs, _ds, _rest} = decoder.decode(update)
    structs
  end

  defp clock(%{id: {_, clock}}), do: clock

  # An integer past 2^53 can come back as an equal float, but XML shows them differently
  # (as Yjs does).
  defp large_integer?(update, version) do
    for {_client, list} <- structs(update, version), %{content: content} <- list, reduce: false do
      found? -> found? or large?(content)
    end
  end

  defp large?(i) when is_integer(i), do: abs(i) > 0x20000000000000
  defp large?(l) when is_list(l), do: Enum.any?(l, &large?/1)
  defp large?(t) when is_tuple(t), do: t |> Tuple.to_list() |> large?()
  defp large?(m) when is_map(m) and not is_struct(m), do: m |> Map.values() |> large?()
  defp large?(_value), do: false

  # A client writes a struct between its two neighbours, in the same list. An update can name
  # any others, and then a copy of the document can have another order, or drop the struct
  # when a neighbour is collected (as in Yjs).
  defp neighbours?(%{store: s}) do
    places =
      for {id, itm(left: nil)} <- s.items,
          {member, i} <- id |> chain(s) |> Enum.with_index(),
          into: %{},
          do: {member, {id, i}}

    place = fn {_, clock} = id ->
      {_, start} = struct = Store.find_start(s, id)
      {list, i} = Map.fetch!(places, struct)
      {list, {i, clock - start}}
    end

    Enum.all?(s.items, fn {id, itm(origin: left, right_origin: right)} ->
      {list, here} = place.(id)

      beside? = fn neighbour, order ->
        {other, there} = place.(neighbour)
        other == list and order.(there, here)
      end

      (left == nil or beside?.(left, &(&1 < &2))) and
        (right == nil or beside?.(right, &(&1 > &2)))
    end)
  end

  defp chain(nil, _s), do: []
  defp chain(id, s), do: [id | s |> Store.item(id) |> itm(:right) |> chain(s)]

  # it must not crash, whatever it holds
  defp only_read(doc) do
    contents(doc)
  rescue
    Mismatch -> :ok
  end

  defp fill(doc) do
    doc
    |> LocalDoc.Text.insert(LocalDoc.text("t"), 0, "abc")
    |> LocalDoc.Text.delete(LocalDoc.text("t"), 1, 1)
    |> LocalDoc.Array.insert(LocalDoc.array("a"), 0, 1)
    |> LocalDoc.Map.set(LocalDoc.map("m"), "k", Yex.TextPrelim.from("x"))
  end

  defp check_doc(doc) do
    # (a copy does not know the kinds of the roots)
    types = readable(doc)
    before = contents(doc, types)
    offset_kind = doc.store.offset_kind
    sv = state_vector(doc)

    for version <- [:v1, :v2] do
      copy =
        apply!(
          LocalDoc.new(client_id: 8, offset_kind: offset_kind),
          LocalDoc.encode_state_as_update!(doc, nil, version),
          version
        )

      same!(before, contents(copy, types), "contents of the copy (#{version})")
      same!(sv, state_vector(copy), "state vector of the copy (#{version})")
    end

    snapshot = LocalDoc.snapshot(doc)

    for version <- [:v1, :v2] do
      bytes = LocalDoc.Snapshot.encode(snapshot, version)
      same!({:ok, snapshot}, LocalDoc.Snapshot.decode(bytes, version), "snapshot #{version}")
    end

    _ = LocalDoc.pending_update(doc)
    _ = LocalDoc.pending_delete_set(doc)
    _ = LocalDoc.subdocs(doc)
    same!(before, contents(LocalDoc.force_gc(doc), types), "contents after force_gc")
  end

  defp utils(update, version) do
    convert =
      if version == :v1, do: &LocalDoc.Update.to_v2/1, else: &LocalDoc.Update.to_v1/1

    results = [
      convert: convert.(update),
      merge: LocalDoc.Update.merge([update, update], version),
      diff: LocalDoc.Update.diff(update, <<0>>, version),
      meta: LocalDoc.Update.meta(update, version),
      state_vector: LocalDoc.Update.state_vector(update, version),
      debug: LocalDoc.Update.debug(update, version)
    ]

    for {name, result} <- results,
        do: check!(match?({ok, _} when ok in [:ok, :error], result), name, result)

    results
  end

  # what the functions on updates made of it does what the update itself does
  defp check_utils(doc, new, utils, version) do
    other = if version == :v1, do: :v2, else: :v1

    for {name, version} <- [convert: other, merge: version, diff: version],
        {:ok, update} <- [utils[name]] do
      again = apply!(doc, update, version)
      same!(contents(new), contents(again), "contents after #{name}")
      same!(state_vector(new), state_vector(again), "state vector after #{name}")
    end
  end
end
