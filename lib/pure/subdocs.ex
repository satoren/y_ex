defmodule Yex.Pure.Subdocs do
  @moduledoc false
  # Subdocuments (ContentDoc). A document is a value here and runs nothing: of a
  # subdocument it keeps `extra.subdocs = %{item_id => %{guid, should_load}}`, for the
  # events, and hands it out as a `%Yex.LocalDoc.Subdoc{}`.

  import Yex.Pure.Item
  alias Yex.Pure.{Store, Txn}

  def subdocs(s), do: Map.get(s.extra, :subdocs, %{})
  def put_subdocs(s, m), do: %{s | extra: Map.put(s.extra, :subdocs, m)}

  def wrapper(%{guid: guid}), do: %Yex.LocalDoc.Subdoc{guid: guid}

  # ------------------------------------------------------------------ integration

  def integrate(s, id, guid, opts) do
    should_load = is_map(opts) and Map.get(opts, "autoLoad") == true
    s = put_subdocs(s, Map.put(subdocs(s), id, %{guid: guid, should_load: should_load}))

    case s.txn do
      nil ->
        s

      t ->
        t = %{t | subdocs_added: t.subdocs_added ++ [id]}
        t = if should_load, do: %{t | subdocs_loaded: t.subdocs_loaded ++ [id]}, else: t
        %{s | txn: t}
    end
  end

  def delete(%{txn: nil} = s, _id), do: s

  def delete(%{txn: t} = s, id) do
    if id in t.subdocs_added do
      %{s | txn: %{t | subdocs_added: List.delete(t.subdocs_added, id)}}
    else
      %{s | txn: %{t | subdocs_removed: t.subdocs_removed ++ [id]}}
    end
  end

  # ------------------------------------------------------------------ commit

  def after_commit(s, %{subdocs_added: [], subdocs_removed: [], subdocs_loaded: []}), do: s

  def after_commit(s, t) do
    subs = subdocs(s)
    docs = fn ids -> for id <- ids, e = subs[id], do: wrapper(e) end

    event = %{
      __struct__: Yex.SubdocsEvent,
      added: docs.(t.subdocs_added),
      removed: docs.(t.subdocs_removed),
      loaded: docs.(t.subdocs_loaded)
    }

    s = Txn.notify(s, :subdocs, fn -> event end, t.origin)
    put_subdocs(s, Enum.reduce(t.subdocs_removed, subs, &unload/2))
  end

  defp unload(id, subs) do
    case subs do
      %{^id => e} -> %{subs | id => %{e | should_load: false}}
      _ -> subs
    end
  end

  # ------------------------------------------------------------------ output

  def out(s, it) do
    case subdocs(s)[itm(it, :id)] do
      nil -> nil
      e -> wrapper(e)
    end
  end

  def active(s) do
    pending = if s.txn, do: s.txn.subdocs_added, else: []

    subdocs(s)
    |> Enum.reject(fn {id, _} -> id in pending end)
    |> Enum.filter(fn {id, _} ->
      case Store.get_item(s, id) do
        itm(deleted: false) -> true
        _ -> false
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end
end
