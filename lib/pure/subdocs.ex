defmodule Yex.Pure.Subdocs do
  @moduledoc false
  # Subdocuments (ContentDoc). A document is a value here and runs nothing: of a
  # subdocument it keeps `extra.subdocs = %{item_id => {guid, opts}}`, the content of the
  # item, which is gone when a deleted item is reported.

  import Yex.Pure.Item
  alias Yex.LocalDoc.Subdoc
  alias Yex.Pure.{Store, Txn, Types}

  def subdocs(s), do: Map.get(s.extra, :subdocs, %{})
  def put_subdocs(s, m), do: %{s | extra: Map.put(s.extra, :subdocs, m)}

  # ------------------------------------------------------------------ content

  @doc "The content of an item for a subdocument. The options are written as Yjs does."
  def content(%Subdoc{} = d) do
    if not (text?(d.guid) and is_boolean(d.auto_load) and is_boolean(d.skip_gc) and
              (d.collection_id == nil or text?(d.collection_id))),
       do: raise(ArgumentError, "invalid sub document: #{inspect(d)}")

    opts =
      for {key, value, true} <- [
            {"gc", false, d.skip_gc},
            {"autoLoad", true, d.auto_load},
            {"collectionId", d.collection_id, d.collection_id != nil},
            {"meta", Types.to_any!(d.meta), d.meta != nil}
          ],
          into: %{},
          do: {key, value}

    {:doc, d.guid, opts}
  end

  defp text?(b), do: is_binary(b) and String.valid?(b)

  def value(guid, opts) when is_map(opts) do
    collection_id = opts["collectionId"]

    %Subdoc{
      guid: guid,
      auto_load: auto_load?(opts),
      skip_gc: opts["gc"] == false,
      collection_id: if(is_binary(collection_id), do: collection_id),
      meta: Types.out_any(opts["meta"])
    }
  end

  def value(guid, _opts), do: %Subdoc{guid: guid}

  defp auto_load?(opts), do: is_map(opts) and opts["autoLoad"] == true

  # ------------------------------------------------------------------ integration

  def integrate(s, id, guid, opts) do
    s = put_subdocs(s, Map.put(subdocs(s), id, {guid, opts}))

    case s.txn do
      nil -> s
      # (newest first)
      t -> %{s | txn: %{t | subdocs_added: [id | t.subdocs_added]}}
    end
  end

  def delete(%{txn: nil} = s, _id), do: s

  def delete(%{txn: t} = s, id) do
    if id in t.subdocs_added do
      s = put_subdocs(s, Map.delete(subdocs(s), id))
      %{s | txn: %{t | subdocs_added: List.delete(t.subdocs_added, id)}}
    else
      %{s | txn: %{t | subdocs_removed: [id | t.subdocs_removed]}}
    end
  end

  # ------------------------------------------------------------------ commit

  def after_commit(s, %{subdocs_added: [], subdocs_removed: []}), do: s

  def after_commit(s, t) do
    subs = subdocs(s)
    s = Txn.notify(s, :subdocs, fn -> event(subs, t) end, t.origin)
    put_subdocs(s, Map.drop(subs, t.subdocs_removed))
  end

  defp event(subs, t) do
    added = for id <- Enum.reverse(t.subdocs_added), e = subs[id], do: e

    removed =
      for id <- Enum.reverse(t.subdocs_removed), {guid, opts} <- [subs[id]], do: value(guid, opts)

    %{
      __struct__: Yex.SubdocsEvent,
      added: for({guid, opts} <- added, do: value(guid, opts)),
      removed: removed,
      loaded: for({guid, opts} <- added, auto_load?(opts), do: value(guid, opts))
    }
  end

  # ------------------------------------------------------------------ output

  @doc "The subdocuments in the document, `[{item_id, {guid, opts}}]`."
  def active(s) do
    subdocs(s)
    |> Enum.filter(fn {id, _} ->
      case Store.get_item(s, id) do
        itm(deleted: false) -> true
        _ -> false
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end
end
