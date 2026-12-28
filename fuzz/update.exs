Code.require_file("support/fuzz_support.ex", __DIR__)

defmodule Fuzz.Update do
  # An update from anyone: it is refused with an error, or gives a document that can be
  # read and that survives being encoded. The first byte holds the options.
  use Kabeam.Target, instrument: Fuzz.Support.modules()

  import Bitwise
  import Fuzz.Support
  alias Yex.LocalDoc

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
        if one_run_each?(update, version) do
          check_doc(new)
          check_utils(doc, new, utils, version)
        else
          contents(new)
        end

      {:error, {:encoding_exception, message}} when is_binary(message) ->
        :ok
    end
  end

  def fuzz(<<>>), do: :ok

  # Yjs writes the structs of a client in one run. What a client's second run means, and so
  # what is left of it when it is written again, is not defined.
  defp one_run_each?(update, version) do
    decoder = if version == :v1, do: Yex.Pure.Update, else: Yex.Pure.UpdateV2
    {structs, _ds, _rest} = decoder.decode(update)

    Enum.all?(structs, fn {_client, list} ->
      Enum.zip(list, Enum.drop(list, 1))
      |> Enum.all?(fn {%{id: {_, k}, len: len}, %{id: {_, next}}} -> k + len == next end)
    end)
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
