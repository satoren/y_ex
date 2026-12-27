defmodule Yex.Pure.Subdocs do
  @moduledoc false
  # Subdocuments (ContentDoc). A subdocument is its own document process; the parent keeps
  # `extra.subdocs = %{item_id => %{pid, guard, tag, guid, should_load}}`. A subdocument
  # handed out by its parent is a wrapper `%Yex.Doc{reference: {:yex_subdoc, pid, tag, guard}}`:
  # the same insertion keeps its tag, a new insertion or a destroy gets a new one (as the NIF
  # cache handed out a new resource). With the guard the parent keeps its subdocuments alive.
  #
  # Rule against deadlocks: a document process may call its subdocuments, never its parent.
  # Ancestry is kept in a public ETS table (`Yex.Pure.EventBuffer` owns it).

  import Yex.Pure.Item
  alias Yex.Pure.{DocProc, Store, Txn}

  @parents :yex_pure_doc_parents

  # ------------------------------------------------------------------ registry

  def parent_pid(pid) do
    Yex.Pure.EventBuffer.ensure_started()

    case :ets.lookup(@parents, pid) do
      [{^pid, parent}] -> parent
      [] -> nil
    end
  end

  def set_parent(pid, parent) do
    Yex.Pure.EventBuffer.ensure_started()
    :ets.insert(@parents, {pid, parent})
  end

  def clear_parent(pid) do
    Yex.Pure.EventBuffer.ensure_started()
    :ets.delete(@parents, pid)
  end

  defp ancestors(pid, acc \\ []) do
    case parent_pid(pid) do
      nil -> acc
      p -> if p in acc, do: acc, else: ancestors(p, [p | acc])
    end
  end

  def subdocs(s), do: Map.get(s.extra, :subdocs, %{})
  def put_subdocs(s, m), do: %{s | extra: Map.put(s.extra, :subdocs, m)}

  # a plain value (Yex.LocalDoc) runs no processes: it only knows the guid
  def wrapper(%{pid: nil, guid: guid}, _worker_pid), do: %Yex.LocalDoc.Subdoc{guid: guid}

  def wrapper(%{pid: pid, tag: tag, guard: guard}, worker_pid),
    do: %Yex.Doc{reference: {:yex_subdoc, pid, tag, guard}, worker_pid: worker_pid}

  # ------------------------------------------------------------------ local insertion

  @doc "Content for inserting `d` as a subdocument (runs in the parent document process)."
  def content(%{host: nil}, _doc),
    do: raise(ArgumentError, "a Yex.Doc can only be inserted into another Yex.Doc")

  def content(s, %Yex.Doc{reference: ref}) do
    pid = DocProc.proc(ref)

    if pid == self(), do: raise(ArgumentError, "cannot insert a document into itself")

    if pid in ancestors(self()),
      do: raise(ArgumentError, "cannot insert a document into one of its own subdocuments")

    id = {s.client_id, Store.get_state(s, s.client_id)}
    parent = self()

    info =
      DocProc.raw(pid, fn cs ->
        if cs.txn != nil,
          do:
            raise(
              Yex.TransactionAcqError,
              "Failed to acquire transaction: another transaction is in progress"
            )

        if Map.get(cs.extra, :parent) != nil,
          do: raise(ArgumentError, "the document is already a subdocument")

        Process.monitor(parent)
        {opts_of(cs), %{cs | extra: Map.put(cs.extra, :parent, {parent, id})}}
      end)

    set_parent(pid, parent)
    Process.put({:yex_local_subdoc, id}, {pid, guard(ref), info.should_load})
    {{:doc, info.guid, info.opts}, nil}
  end

  defp guard({:yex_doc, _pid, guard}), do: guard
  defp guard({:yex_subdoc, _pid, _tag, guard}), do: guard

  @doc "Drops what an insertion that failed left behind."
  def forget_insertions do
    for {{:yex_local_subdoc, _} = key, _} <- Process.get(), do: Process.delete(key)
  end

  defp opts_of(cs) do
    opts =
      %{
        "gc" => not cs.skip_gc,
        "encoding" => if(cs.offset_kind == :utf16, do: 0, else: 1),
        "autoLoad" => cs.auto_load,
        "shouldLoad" => cs.should_load
      }
      |> then(fn m ->
        if cs.collection_id, do: Map.put(m, "collectionId", cs.collection_id), else: m
      end)

    %{guid: cs.guid, opts: opts, should_load: cs.should_load}
  end

  # ------------------------------------------------------------------ integration

  def integrate(s, id, guid, opts) do
    {pid, guard, should_load} =
      case Process.delete({:yex_local_subdoc, id}) do
        nil when s.host == nil -> {nil, nil, auto_load?(opts)}
        nil -> start_remote(id, guid, opts)
        local -> local
      end

    entry = %{pid: pid, guard: guard, tag: make_ref(), guid: guid, should_load: should_load}
    s = put_subdocs(s, Map.put(subdocs(s), id, entry))

    case s.txn do
      nil ->
        s

      t ->
        t = %{t | subdocs_added: t.subdocs_added ++ [id]}
        t = if should_load, do: %{t | subdocs_loaded: t.subdocs_loaded ++ [id]}, else: t
        %{s | txn: t}
    end
  end

  defp auto_load?(opts), do: is_map(opts) and Map.get(opts, "autoLoad") == true

  defp start_remote(id, guid, opts) do
    opts = if is_map(opts), do: opts, else: %{}
    auto_load = auto_load?(opts)

    store_opts = %{
      client_id: :rand.uniform(4_294_967_295),
      guid: guid,
      collection_id:
        case Map.get(opts, "collectionId") do
          c when is_binary(c) -> c
          _ -> nil
        end,
      offset_kind: if(Map.get(opts, "encoding") in [1, 1.0], do: :bytes, else: :utf16),
      skip_gc: Map.get(opts, "gc") == false,
      auto_load: auto_load,
      should_load: auto_load,
      extra: %{parent: {self(), id}}
    }

    {pid, guard} = start(store_opts)
    {pid, guard, auto_load}
  end

  # a subdocument process of this document
  defp start(store_opts) do
    {:yex_doc, pid, guard} = DocProc.start(struct(Store, store_opts))
    set_parent(pid, self())
    {pid, guard}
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

  def after_commit(s, t) do
    added = t.subdocs_added
    removed = t.subdocs_removed
    loaded = t.subdocs_loaded

    if added == [] and removed == [] and loaded == [] do
      s
    else
      subs = subdocs(s)

      # added subdocuments take the parent's client id and collection id (yrs)
      Enum.each(added, &adopt(subs[&1], s.client_id, s.collection_id))

      removed_entries =
        for id <- removed, not match?({:entry, _}, id), e = subs[id], do: {id, e}

      removed_docs =
        Enum.flat_map(removed, fn
          {:entry, e} -> [e]
          id -> List.wrap(subs[id])
        end)

      s =
        notify_subdocs(
          s,
          %{
            added: Enum.flat_map(added, &List.wrap(subs[&1])),
            removed: removed_docs,
            loaded: Enum.flat_map(loaded, &List.wrap(subs[&1]))
          },
          t.origin
        )

      # destroying a subdocument sends its own events: this document's go out first
      s = if s.host, do: DocProc.flush(s), else: s

      # removed subdocuments are destroyed: replaced in the parent by an unloaded copy
      Enum.reduce(removed_entries, s, fn {id, e}, s -> replace_destroyed(s, id, e) end)
    end
  end

  defp adopt(%{pid: pid}, client_id, collection_id) when pid != nil do
    DocProc.raw(pid, fn cs ->
      {:ok, %{cs | client_id: client_id, collection_id: collection_id || cs.collection_id}}
    end)
  end

  defp adopt(_entry, _client_id, _collection_id), do: :ok

  defp notify_subdocs(s, ev, origin) do
    Txn.subs_of(s, &(&1.kind == :subdocs))
    |> Enum.reduce(s, fn sub, s ->
      worker =
        case Map.get(sub, :doc) do
          %Yex.Doc{worker_pid: w} -> w
          _ -> nil
        end

      event = %{
        __struct__: Yex.SubdocsEvent,
        added: Enum.map(ev.added, &wrapper(&1, worker)),
        removed: Enum.map(ev.removed, &wrapper(&1, worker)),
        loaded: Enum.map(ev.loaded, &wrapper(&1, worker))
      }

      Txn.post(s, sub, event, origin)
    end)
  end

  @doc "Destroys the subdocument of item `id` and puts an unloaded copy in its place."
  def replace_destroyed(s, id, %{pid: nil} = e),
    do: put_subdocs(s, Map.put(subdocs(s), id, %{e | should_load: false}))

  def replace_destroyed(s, id, %{pid: pid} = e) do
    info =
      try do
        destroy_local(pid)
      catch
        _, _ -> nil
      end

    case info do
      nil ->
        s

      info ->
        new_opts =
          Map.merge(info.store_opts, %{should_load: false, extra: %{parent: {self(), id}}})

        case Store.get_item(s, id) do
          itm(content: {:doc, _, _}) ->
            {pid, guard} = start(new_opts)
            e = %{e | pid: pid, guard: guard, tag: make_ref(), should_load: false}
            put_subdocs(s, Map.put(subdocs(s), id, e))

          # removed and collected: nothing leads to it any more
          _ ->
            put_subdocs(s, Map.delete(subdocs(s), id))
        end
    end
  end

  @doc "Runs the destroy of a document process: events fire, observers are dropped, the parent link is cut."
  def destroy_local(pid) do
    clear_parent(pid)

    DocProc.raw(pid, fn cs ->
      cs = cs |> Txn.notify(:destroy, fn -> nil end, nil) |> DocProc.flush()

      store_opts = %{
        client_id: cs.client_id,
        guid: cs.guid,
        collection_id: cs.collection_id,
        offset_kind: cs.offset_kind,
        skip_gc: cs.skip_gc,
        auto_load: cs.auto_load,
        should_load: cs.should_load
      }

      undo =
        Map.new(Map.get(cs.extra, :undo, %{}), fn {k, um} -> {k, %{um | undo: [], redo: []}} end)

      extra = cs.extra |> Map.delete(:parent) |> Map.put(:undo, undo)
      # document-level subscriptions are dropped; shared type observers stay
      subs =
        Map.reject(cs.subs, fn {_, sub} ->
          # Enum.member?/2 rather than `in`: `in` outside a guard trips cover on OTP 27
          Enum.member?(
            [:update_v1, :update_v2, :transaction_cleanup, :destroy, :subdocs],
            sub.kind
          )
        end)

      {%{store_opts: store_opts}, %{cs | subs: subs, extra: extra}}
    end)
  end

  # ------------------------------------------------------------------ output

  def out(s, doc, it) do
    case subdocs(s)[itm(it, :id)] do
      nil -> nil
      e -> wrapper(e, doc && doc.worker_pid)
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
