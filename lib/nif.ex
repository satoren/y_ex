defmodule Yex.Nif do
  @moduledoc false
  # Pure Elixir replacement of the former Rust NIF. Same function names and arities, so
  # the public modules keep calling `Yex.Nif.*`. Functions that are not implemented yet
  # raise `Yex.Pure.NotImplementedError` (see the bottom of the module).
  #
  # What works on a document is in `Yex.LocalDoc` and `Yex.Pure.Ops`; the functions here
  # run it inside the document's process and give nested types out as handles of the calling `%Yex.Doc{}`.

  import Yex.Pure.Item
  alias Yex.LocalDoc
  alias Yex.Pure.{Decode, DocProc, Lib0, Ops, Ref, Store, Types, Update}

  def dirty_cutoff(), do: 16_384
  def dirty_encode_items(), do: 16_384
  def dirty_json_items(), do: 1_024
  def dirty_xml_children(), do: 2_048
  def dirty_clear_items(), do: 256

  @max_client_id 9_007_199_254_740_991

  # ------------------------------------------------------------------ helpers

  # In these, `fun` gets the LocalDoc. A shared type handle can stand for the doc.

  # fun.(doc) -> value
  defp read(%Yex.Doc{reference: pid} = doc, txn, fun),
    do: DocProc.read(pid, txn, fn local -> fun.(%{local | handle: doc}) end)

  defp read(%{doc: doc}, txn, fun), do: read(doc, txn, fun)

  # fun.(doc) -> {value, doc}, of which only the caches and search markers are kept
  defp read_cached(%Yex.Doc{reference: pid} = doc, txn, fun),
    do: DocProc.read_cached(pid, txn, fn local -> fun.(%{local | handle: doc}) end)

  defp read_cached(%{doc: doc}, txn, fun), do: read_cached(doc, txn, fun)

  # an element of a list, leaving a search marker there
  defp fetch(%{doc: %{reference: pid} = doc} = type, txn, index, fun) do
    DocProc.read_cached(pid, txn, fn local ->
      Ops.fetch_marked(%{local | handle: doc}, type, index, fun)
    end)
  end

  # fun.(doc) -> {doc, value}
  defp write(%Yex.Doc{reference: pid} = doc, txn, fun) do
    DocProc.write(pid, txn, fn local ->
      {local, value} = fun.(%{local | handle: doc})
      {value, local}
    end)
  end

  defp write(%{doc: doc}, txn, fun), do: write(doc, txn, fun)

  # fun.(doc) -> doc
  defp edit(t, txn, fun), do: write(t, txn, &{fun.(&1), :ok})

  # Work above a limit is left to the `_dirty` twin of the function, as in the NIF (where
  # that one ran on a dirty scheduler): these answer `:dirty` instead of calling `fun`.
  defp read_within(t, txn, limit, fun),
    do: read(t, txn, &if(LocalDoc.clock_sum(&1) > limit, do: :dirty, else: fun.(&1)))

  defp bid(%{reference: ref}), do: Ref.decode(ref)

  # ------------------------------------------------------------------ doc

  # `worker` is the process that will operate the document: it lives as long as that one
  def doc_new(worker \\ nil), do: new_doc([], worker)

  def doc_with_options(%Yex.Doc.Options{} = o, worker \\ nil) do
    o
    |> Map.take([
      :client_id,
      :guid,
      :collection_id,
      :offset_kind,
      :skip_gc,
      :auto_load,
      :should_load
    ])
    |> Enum.reject(fn {_, v} -> v == nil end)
    |> new_doc(worker)
  end

  defp new_doc(opts, worker),
    do: %Yex.Doc{reference: DocProc.start(LocalDoc.new(opts), worker || self()), worker_pid: nil}

  def doc_get_or_insert_text(doc, txn, name), do: write(doc, txn, &Ops.root(&1, name, :text))

  def doc_get_or_insert_array(doc, txn, name),
    do: write(doc, txn, &Ops.root(&1, name, :array))

  def doc_get_or_insert_map(doc, txn, name), do: write(doc, txn, &Ops.root(&1, name, :map))

  def doc_get_or_insert_xml_fragment(doc, txn, name),
    do: write(doc, txn, &Ops.root(&1, name, :xml_fragment))

  def doc_root_refs(doc, txn), do: read(doc, txn, &LocalDoc.roots/1)

  def doc_client_id(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.client_id, s} end)
  def doc_guid(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.guid, s} end)

  def doc_collection_id(%Yex.Doc{reference: pid}),
    do: DocProc.raw(pid, fn s -> {s.collection_id || "", s} end)

  def doc_skip_gc(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.skip_gc, s} end)
  def doc_auto_load(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.auto_load, s} end)

  def doc_should_load(%Yex.Doc{reference: pid}),
    do: DocProc.raw(pid, fn s -> {s.should_load, s} end)

  def doc_offset_kind(%Yex.Doc{reference: pid}),
    do: DocProc.raw(pid, fn s -> {s.offset_kind, s} end)

  def doc_force_gc(doc, txn), do: edit(doc, txn, &LocalDoc.force_gc/1)

  def doc_begin_transaction(%Yex.Doc{reference: pid}, origin),
    do: DocProc.call(pid, {:begin, origin})

  def commit_transaction({:yex_txn, pid, ref}, _origin) do
    DocProc.call(pid, {:commit, ref})
    :ok
  end

  def commit_transaction(_, _), do: :ok

  # ------------------------------------------------------------------ subscriptions

  # Unlike in a LocalDoc, a subscription names the process (or its event buffer) to send to.
  defp subscribe(doc, txn, kind, pid, metadata, buffer, extra \\ %{}) do
    Yex.Pure.EventBuffer.validate!(buffer, pid)
    sub = Map.merge(%{kind: kind, pid: pid, metadata: metadata, buffer: buffer}, extra)
    id = write(doc, txn, &LocalDoc.subscribe(&1, sub))
    {:ok, %Yex.Subscription{reference: id, doc: doc}}
  end

  defp subscribe_type(%{doc: doc} = t, txn, kind, pid, ref, metadata) do
    sub = %{kind: kind, pid: pid, metadata: metadata, buffer: nil, ref: ref, doc: doc}
    id = write(doc, txn, &Ops.subscribe(&1, t, sub))
    %Yex.Subscription{reference: id, doc: doc}
  end

  def doc_monitor_update_v1(doc, txn, pid, metadata, buffer),
    do: subscribe(doc, txn, :update_v1, pid, metadata, buffer)

  def doc_monitor_update_v2(doc, txn, pid, metadata, buffer),
    do: subscribe(doc, txn, :update_v2, pid, metadata, buffer)

  def doc_monitor_subdocs(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :subdocs, pid, metadata, nil, %{doc: doc})

  # ------------------------------------------------------------------ subdocuments

  alias Yex.Pure.Subdocs

  def doc_subdocs(doc, txn), do: read(doc, txn, &LocalDoc.subdocs/1)

  defp no_txn!(store) do
    LocalDoc.check_no_transaction!(%LocalDoc{store: store})
    store
  end

  def doc_load(%Yex.Doc{reference: ref}) do
    case DocProc.raw(ref, fn cs -> {{cs.should_load, Map.get(cs.extra, :parent)}, no_txn!(cs)} end) do
      {_, nil} ->
        DocProc.raw(ref, fn cs -> {:ok, %{cs | should_load: true}} end)

      {true, {ppid, _id}} ->
        DocProc.raw(ppid, fn ps -> {:ok, no_txn!(ps)} end)

      {false, {ppid, id}} ->
        child = DocProc.proc(ref)

        DocProc.raw(ppid, fn ps ->
          ps = no_txn!(ps)
          DocProc.raw(child, fn cs -> {:ok, %{cs | should_load: true}} end)
          ps = Yex.Pure.Txn.begin(ps, nil, make_ref())
          ps = %{ps | txn: %{ps.txn | subdocs_loaded: ps.txn.subdocs_loaded ++ [id]}}
          {:ok, Yex.Pure.Txn.commit(ps)}
        end)
    end
  end

  def doc_destroy(%Yex.Doc{reference: ref}) do
    destroy_tree(DocProc.proc(ref))
    :ok
  end

  defp destroy_tree(pid) do
    {parent, children} =
      DocProc.raw(pid, fn cs ->
        cs = no_txn!(cs)
        {{Map.get(cs.extra, :parent), Subdocs.subdocs(cs)}, cs}
      end)

    # subdocuments first, each replaced in this document
    Enum.each(children, fn {_id, %{pid: cpid}} -> destroy_tree(cpid) end)

    case parent do
      nil ->
        Subdocs.destroy_local(pid)

      {ppid, id} ->
        DocProc.raw(ppid, fn ps ->
          ps = no_txn!(ps)

          case Subdocs.subdocs(ps)[id] do
            %{pid: ^pid} = e ->
              deleted = match?(itm(deleted: true), Store.get_item(ps, id))
              ps = Yex.Pure.Txn.begin(ps, nil, make_ref())
              ps = Subdocs.replace_destroyed(ps, id, e)
              t = ps.txn
              t = %{t | subdocs_removed: t.subdocs_removed ++ [{:entry, e}]}
              t = if deleted, do: t, else: %{t | subdocs_added: t.subdocs_added ++ [id]}
              {:ok, Yex.Pure.Txn.commit(%{ps | txn: t})}

            _ ->
              Subdocs.destroy_local(pid)
              {:ok, ps}
          end
        end)
    end
  end

  def doc_monitor_transaction_cleanup(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :transaction_cleanup, pid, metadata, nil)

  def doc_monitor_destroy(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :destroy, pid, metadata, nil)

  def sub_unsubscribe(%Yex.Subscription{reference: {:awareness, pid, id}}, _txn) do
    Yex.Pure.Awareness.call(pid, fn st -> {:ok, %{st | subs: Map.delete(st.subs, id)}} end)
  end

  def sub_unsubscribe(%Yex.Subscription{reference: id, doc: doc}, _txn) do
    DocProc.raw(doc.reference, fn s -> {:ok, %{s | subs: Map.delete(s.subs, id)}} end)
  end

  def shared_type_observe(t, txn, pid, ref, metadata),
    do: subscribe_type(t, txn, :observe, pid, ref, metadata)

  def shared_type_observe_deep(t, txn, pid, ref, metadata),
    do: subscribe_type(t, txn, :observe_deep, pid, ref, metadata)

  # ------------------------------------------------------------------ text

  for kind <- [:text, :xml_text] do
    def unquote(:"#{kind}_insert")(t, txn, index, content),
      do: edit(t, txn, &Ops.text_insert(&1, t, index, content))

    def unquote(:"#{kind}_insert_with_attributes")(t, txn, index, content, attr),
      do: edit(t, txn, &Ops.text_insert(&1, t, index, content, attr))

    def unquote(:"#{kind}_insert_embed")(t, txn, index, embed),
      do: edit(t, txn, &Ops.text_insert_embed(&1, t, index, embed))

    def unquote(:"#{kind}_insert_embed_with_attributes")(t, txn, index, embed, attr),
      do: edit(t, txn, &Ops.text_insert_embed(&1, t, index, embed, attr))

    def unquote(:"#{kind}_delete")(t, txn, index, len),
      do: edit(t, txn, &Ops.text_delete(&1, t, index, len))

    def unquote(:"#{kind}_format")(t, txn, index, len, attr),
      do: edit(t, txn, &Ops.text_format(&1, t, index, len, attr))

    def unquote(:"#{kind}_apply_delta")(t, txn, delta),
      do: edit(t, txn, &Ops.text_apply_delta(&1, t, delta))

    def unquote(:"#{kind}_to_delta")(t, txn), do: read(t, txn, &Ops.text_to_delta(&1, t))

    def unquote(:"#{kind}_to_delta_with_snapshots")(t, txn, hi, lo),
      do: read(t, txn, &Ops.text_to_delta(&1, t, hi, lo))

    def unquote(:"#{kind}_length")(t, txn), do: read(t, txn, &Ops.text_length(&1, t))

    def unquote(:"#{kind}_quote")(t, txn, index, length),
      do: read(t, txn, &Ops.text_quote(&1, t, index, length))
  end

  # the string is kept in the document's process until the next change
  def text_to_string(t, txn), do: read_cached(t, txn, &Ops.text_to_string_cached(&1, t))

  # ------------------------------------------------------------------ array

  def array_insert(a, txn, index, value),
    do: edit(a, txn, &Ops.array_insert(&1, a, index, value))

  def array_insert_list(a, txn, index, values),
    do: edit(a, txn, &Ops.array_insert_list(&1, a, index, values))

  def array_insert_and_get(a, txn, index, value),
    do: write(a, txn, &Ops.array_insert_and_get(&1, a, index, value))

  def array_length(a, txn), do: read(a, txn, &Ops.array_length(&1, a))
  def array_to_list(a, txn), do: read(a, txn, &Ops.array_to_list(&1, a))

  def array_slice(a, txn, start, amount, step) do
    read(a, txn, fn doc ->
      doc
      |> Ops.array_to_list(a)
      |> Enum.drop(start)
      |> Enum.take(amount)
      |> Enum.take_every(step)
    end)
  end

  def array_get(a, txn, index), do: fetch(a, txn, index, &Ops.array_fetch/3)

  def array_delete_range(a, txn, index, length),
    do: edit(a, txn, &Ops.array_delete(&1, a, index, length))

  def array_to_json(a, txn, limit),
    do: read_within(a, txn, limit, &Ops.to_json(&1, a))

  def array_to_json_dirty(a, txn), do: read(a, txn, &Ops.to_json(&1, a))

  def array_quote(a, txn, index, length),
    do: read(a, txn, &Ops.array_quote(&1, a, index, length))

  # ------------------------------------------------------------------ map

  def map_set(m, txn, key, value), do: edit(m, txn, &Ops.map_set(&1, m, key, value))
  def map_size(m, txn), do: read(m, txn, &Ops.map_size(&1, m))
  def map_get(m, txn, key), do: read(m, txn, &Ops.map_fetch(&1, m, key))
  def map_contains_key(m, txn, key), do: read(m, txn, &Ops.map_has_key?(&1, m, key))
  def map_delete(m, txn, key), do: edit(m, txn, &Ops.map_delete(&1, m, key))

  def map_clear(m, txn, limit) do
    write(m, txn, fn doc ->
      if LocalDoc.clock_sum(doc) > limit,
        do: {doc, :dirty},
        else: {Ops.map_clear(doc, m), :ok}
    end)
  end

  def map_clear_dirty(m, txn), do: edit(m, txn, &Ops.map_clear(&1, m))
  def map_to_map(m, txn), do: read(m, txn, &Ops.map_to_map(&1, m))
  def map_keys(m, txn), do: read(m, txn, &Ops.map_keys(&1, m))
  def map_values(m, txn), do: m |> map_to_map(txn) |> Map.values()

  def map_to_json(m, txn, limit), do: read_within(m, txn, limit, &Ops.to_json(&1, m))
  def map_to_json_dirty(m, txn), do: read(m, txn, &Ops.to_json(&1, m))
  def map_link(m, txn, key), do: read(m, txn, &Ops.map_link(&1, m, key))

  # ------------------------------------------------------------------ shared types

  def shared_type_branch_id(t), do: Ref.to_branch_id(bid(t))
  def shared_type_alive(t, txn), do: read(t, txn, &Ops.alive?(&1, t))
  def shared_type_resolve(doc, txn, id), do: read(doc, txn, &Ops.resolve(&1, id))

  # ------------------------------------------------------------------ xml

  for kind <- [:fragment, :element] do
    def unquote(:"xml_#{kind}_insert")(x, txn, index, value),
      do: edit(x, txn, &Ops.xml_insert(&1, x, index, value))

    def unquote(:"xml_#{kind}_insert_and_get")(x, txn, index, value),
      do: write(x, txn, &Ops.xml_insert_and_get(&1, x, index, value))

    def unquote(:"xml_#{kind}_length")(x, txn), do: read(x, txn, &Ops.xml_length(&1, x))

    def unquote(:"xml_#{kind}_get")(x, txn, index),
      do: fetch(x, txn, index, &Ops.xml_fetch/3)

    def unquote(:"xml_#{kind}_delete_range")(x, txn, index, length),
      do: edit(x, txn, &Ops.xml_delete(&1, x, index, length))

    def unquote(:"xml_#{kind}_to_string")(x, txn),
      do: read(x, txn, &Ops.xml_to_string(&1, x))

    def unquote(:"xml_#{kind}_parent")(x, txn), do: read(x, txn, &Ops.xml_parent(&1, x))

    def unquote(:"xml_#{kind}_children")(x, txn, limit) do
      read(x, txn, fn doc ->
        if Ops.xml_length(doc, x) > limit, do: :dirty, else: Ops.xml_children(doc, x)
      end)
    end

    def unquote(:"xml_#{kind}_children_dirty")(x, txn),
      do: read(x, txn, &Ops.xml_children(&1, x))

    def unquote(:"xml_#{kind}_tree_walker")(x, txn),
      do: read(x, txn, &Ops.xml_descendants(&1, x))

    def unquote(:"xml_#{kind}_child_index")(x, txn, node) do
      # nil for anything but a node of the same document
      with %{doc: %Yex.Doc{reference: ref}, reference: node_ref} <- node,
           true <- ref == x.doc.reference and Ref.valid?(node_ref) do
        read(x, txn, &Ops.xml_child_index(&1, x, node))
      else
        _ -> nil
      end
    end

    def unquote(:"xml_#{kind}_query_selector")(x, txn, tag, first_only) do
      limit = if first_only, do: 1, else: :all
      read(x, txn, &Ops.xml_query(&1, x, tag, limit))
    end
  end

  for kind <- [:element, :text] do
    def unquote(:"xml_#{kind}_insert_attribute")(x, txn, key, value),
      do: edit(x, txn, &Ops.xml_set_attribute(&1, x, key, value))

    def unquote(:"xml_#{kind}_remove_attribute")(x, txn, key),
      do: edit(x, txn, &Ops.xml_delete_attribute(&1, x, key))

    def unquote(:"xml_#{kind}_get_attribute")(x, txn, key),
      do: read(x, txn, &Ops.xml_attribute(&1, x, key))

    def unquote(:"xml_#{kind}_get_attributes")(x, txn),
      do: read(x, txn, &Ops.xml_attributes(&1, x))

    def unquote(:"xml_#{kind}_next_sibling")(x, txn),
      do: read(x, txn, &Ops.xml_sibling(&1, x, :next))

    def unquote(:"xml_#{kind}_prev_sibling")(x, txn),
      do: read(x, txn, &Ops.xml_sibling(&1, x, :previous))
  end

  def xml_element_get_tag(x, txn), do: read(x, txn, &Ops.xml_tag(&1, x))
  def xml_text_parent(x, txn), do: read(x, txn, &Ops.xml_parent(&1, x))
  def xml_text_to_string(x, txn), do: read(x, txn, &Ops.xml_to_string(&1, x))

  # ------------------------------------------------------------------ event buffers

  alias Yex.Pure.EventBuffer, as: EB

  def event_buffer_new(), do: EB.new()
  def event_buffer_take(buffer), do: EB.take(buffer)
  def event_buffer_size(buffer), do: EB.size(buffer)
  def event_buffer_clear(buffer), do: EB.clear(buffer)

  # ------------------------------------------------------------------ awareness

  alias Yex.Pure.Awareness, as: Aw

  def awareness_new(doc) do
    pid = Aw.start({doc_client_id(doc), doc})
    %Yex.Awareness{reference: pid}
  end

  defp aw(%Yex.Awareness{reference: pid}, fun), do: Aw.call(pid, fun)

  def awareness_client_id(a), do: aw(a, fn st -> {st.client_id, st} end)

  def awareness_get_client_ids(a),
    do: aw(a, fn st -> {for({id, {_, _, d}} <- st.states, d != nil, do: id), st} end)

  def awareness_get_states(a), do: aw(a, fn st -> {Aw.states(st), st} end)

  def awareness_get_local_state(a) do
    aw(a, fn st ->
      case Map.get(st.states, st.client_id) do
        {_, _, d} when d != nil -> {d |> Aw.decode_json() |> Types.out_any(), st}
        _ -> {nil, st}
      end
    end)
  end

  def awareness_set_local_state(a, map) do
    json = Aw.encode_json(Types.to_any!(map))
    aw(a, fn st -> {:ok, Aw.set_local(st, json)} end)
  end

  def awareness_clean_local_state(a),
    do: aw(a, fn st -> {:ok, Aw.remove_state(st, st.client_id)} end)

  def awareness_monitor_update(a, pid, metadata, buffer),
    do: aw_subscribe(a, :awareness_update, pid, metadata, buffer)

  def awareness_monitor_change(a, pid, metadata, buffer),
    do: aw_subscribe(a, :awareness_change, pid, metadata, buffer)

  defp aw_subscribe(a, kind, pid, metadata, buffer) do
    EB.validate!(buffer, pid)

    id =
      aw(a, fn st ->
        id = st.next
        sub = %{kind: kind, pid: pid, metadata: metadata, buffer: buffer}
        {id, %{st | subs: Map.put(st.subs, id, sub), next: id + 1}}
      end)

    doc = aw(a, fn st -> {st.doc, st} end)
    %Yex.Subscription{reference: {:awareness, a.reference, id}, doc: doc}
  end

  def awareness_encode_update_v1(a, clients) do
    check_clients!(clients)

    aw(a, fn st ->
      try do
        {{:ok, Aw.encode_update(st, clients)}, st}
      catch
        :throw, {:client_not_found, id} -> raise ArgumentError, "client ID `#{id}` not found"
      end
    end)
  end

  def awareness_apply_update_v1(a, update, origin) do
    case Decode.guard(fn -> {:ok, Aw.decode_update(update)} end) do
      {:ok, entries} -> aw(a, fn st -> {:ok, Aw.apply_update(st, entries, origin)} end)
      err -> err
    end
  end

  defp check_clients!(clients) when not is_list(clients), do: :ok

  defp check_clients!(clients) do
    Enum.each(clients, fn c ->
      if is_integer(c) and (c < 0 or c > @max_client_id),
        do: raise(ArgumentError, "client id must be in 0..9007199254740991")
    end)
  end

  def awareness_remove_states(a, clients) do
    check_clients!(clients)
    aw(a, fn st -> {:ok, Enum.reduce(clients, st, &Aw.remove_state(&2, &1))} end)
  end

  # ------------------------------------------------------------------ sync protocol (y-protocols)

  def sync_message_decode_v1(msg) do
    Decode.guard(fn ->
      {tag, rest} = Lib0.read_var_uint(msg)

      case tag do
        0 ->
          {sub, rest} = Lib0.read_var_uint(rest)

          if not Enum.member?([0, 1, 2], sub),
            do: throw({:plain, "Unexpected tag value: #{sub}"})

          {data, _} = Lib0.read_var_buf(rest)

          case sub do
            0 -> {:ok, {:sync, {:sync_step1, data}}}
            1 -> {:ok, {:sync, {:sync_step2, data}}}
            2 -> {:ok, {:sync, {:sync_update, data}}}
          end

        1 ->
          {data, _} = Lib0.read_var_buf(rest)
          {:ok, {:awareness, data}}

        2 ->
          {perm, rest} = Lib0.read_var_uint(rest)

          if perm == 0 do
            {reason, _} = Lib0.read_var_string(rest)
            {:ok, {:auth, reason}}
          else
            {:ok, {:auth, nil}}
          end

        3 ->
          {:ok, :query_awareness}

        t ->
          {data, _} = Lib0.read_var_buf(rest)
          {:ok, {:custom, t, data}}
      end
    end)
  end

  def sync_message_encode_v1(msg) do
    {:ok, encode_msg!(msg)}
  rescue
    ErlangError -> {:error, "Unexpected structure"}
  end

  defp encode_msg!({:sync, {:sync_step1, b}}) when is_binary(b),
    do: IO.iodata_to_binary([0, 0, Lib0.var_buf(b)])

  defp encode_msg!({:sync, {:sync_step2, b}}) when is_binary(b),
    do: IO.iodata_to_binary([0, 1, Lib0.var_buf(b)])

  defp encode_msg!({:sync, {:sync_update, b}}) when is_binary(b),
    do: IO.iodata_to_binary([0, 2, Lib0.var_buf(b)])

  defp encode_msg!({:awareness, b}) when is_binary(b),
    do: IO.iodata_to_binary([1, Lib0.var_buf(b)])

  defp encode_msg!({:auth, nil}), do: <<2, 1>>

  defp encode_msg!({:auth, reason}) when is_binary(reason),
    do: IO.iodata_to_binary([2, 0, Lib0.var_string(reason)])

  defp encode_msg!(:query_awareness), do: <<3>>

  defp encode_msg!({:custom, tag, b}) when is_integer(tag) and is_binary(b),
    do: IO.iodata_to_binary([Lib0.var_uint(tag), Lib0.var_buf(b)])

  defp encode_msg!(_), do: raise(ErlangError, original: "Unexpected structure")

  def sync_messages_encode_v1(msgs), do: {:ok, Enum.map(msgs, &encode_msg!/1)}

  def sync_step1_replies_encode_v1(diff, sv, aw_update) do
    bins = [encode_msg!({:sync, {:sync_step2, diff}}), encode_msg!({:sync, {:sync_step1, sv}})]
    bins = if aw_update, do: bins ++ [encode_msg!({:awareness, aw_update})], else: bins
    {:ok, bins}
  end

  def awareness_message_encode_v1(update), do: {:ok, encode_msg!({:awareness, update})}

  def encode_awareness_reply_v1(a) do
    {:ok, update} = awareness_encode_update_v1(a, nil)
    {:ok, [encode_msg!({:awareness, update})]}
  end

  def encode_sync_step1_response_v1(doc, txn, sv_payload, awareness, limit),
    do:
      step1_response(sv_payload, awareness, &encode_diff_and_state_vector_v1(doc, txn, &1, limit))

  def encode_sync_step1_response_v1_dirty(doc, txn, sv_payload, awareness),
    do:
      step1_response(sv_payload, awareness, &encode_diff_and_state_vector_v1_dirty(doc, txn, &1))

  defp step1_response(sv_payload, awareness, encode) do
    with {:ok, sv} <- Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(sv_payload), 0)} end),
         {:ok, diff, local_sv} <- encode.(sv) do
      aw_update =
        if awareness do
          {:ok, u} = awareness_encode_update_v1(awareness, nil)
          u
        end

      sync_step1_replies_encode_v1(diff, local_sv, aw_update)
    end
  end

  def apply_sync_update_payload_v1(doc, txn, payload) do
    case Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end) do
      {:ok, update} -> apply_update_v1(doc, txn, update)
      err -> err
    end
  end

  @doc false
  # The update of a sync message applied in a transaction of its own with `origin`: one
  # call to the document's process instead of the three of Yex.Doc.transaction/3 around
  # apply_sync_update_payload_v1/3.
  def apply_sync_update_payload_v1_in_transaction(doc, payload, origin) do
    case Decode.guard(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end) do
      {:ok, update} ->
        write(doc, nil, fn local ->
          local = LocalDoc.begin_transaction(local, origin)

          case LocalDoc.apply_update(local, update) do
            {:ok, local} -> {LocalDoc.commit_transaction(local), :ok}
            error -> {LocalDoc.commit_transaction(local), error}
          end
        end)

      err ->
        err
    end
  end

  def apply_sync_update_payload_v1_dirty(doc, txn, payload),
    do: apply_sync_update_payload_v1(doc, txn, payload)

  # ------------------------------------------------------------------ encoding / updates

  for v <- [:v1, :v2] do
    def unquote(:"encode_state_vector_#{v}")(doc, txn),
      do: read(doc, txn, &LocalDoc.encode_state_vector(&1, unquote(v)))

    def unquote(:"encode_state_as_update_#{v}")(doc, txn, sv, limit) do
      read_cached(doc, txn, fn local ->
        if LocalDoc.clock_sum(local) > limit,
          do: {:dirty, local},
          else: encode_update(local, sv, unquote(v))
      end)
    end

    def unquote(:"encode_state_as_update_#{v}_dirty")(doc, txn, sv),
      do: read_cached(doc, txn, &encode_update(&1, sv, unquote(v)))

    def unquote(:"apply_update_#{v}")(doc, txn, update) do
      write(doc, txn, fn local ->
        case LocalDoc.apply_update(local, update, unquote(v)) do
          {:ok, local} -> {local, :ok}
          error -> {local, error}
        end
      end)
    end

    def unquote(:"apply_update_#{v}_dirty")(doc, txn, update),
      do: unquote(:"apply_update_#{v}")(doc, txn, update)
  end

  defp encode_update(local, sv, version) do
    local = LocalDoc.cache_delete_set(local, version)
    {LocalDoc.encode_state_as_update(local, sv, version), local}
  end

  def encode_diff_and_state_vector_v1(doc, txn, sv, limit) do
    read_cached(doc, txn, fn local ->
      if LocalDoc.clock_sum(local) > limit,
        do: {:dirty, local},
        else: diff_and_state_vector(local, sv)
    end)
  end

  def encode_diff_and_state_vector_v1_dirty(doc, txn, sv),
    do: read_cached(doc, txn, &diff_and_state_vector(&1, sv))

  defp diff_and_state_vector(local, sv) do
    {diff, local} = encode_update(local, sv, :v1)

    reply =
      with {:ok, diff} <- diff,
           {:ok, local_sv} <- LocalDoc.encode_state_vector(local),
           do: {:ok, diff, local_sv}

    {reply, local}
  end

  def merge_updates_v1(updates) do
    Decode.guard(fn -> {:ok, Update.merge_updates(updates)} end)
  end

  def merge_updates_v1_dirty(updates), do: merge_updates_v1(updates)

  def diff_update_v1(update, sv) do
    Decode.guard(fn ->
      {sv, rest} = Update.decode_sv(sv)
      if rest != <<>>, do: throw("malformed state vector: trailing bytes")
      Update.decode_exact(update)
      {:ok, Update.diff_update(update, sv)}
    end)
  end

  def diff_update_v1_dirty(update, sv), do: diff_update_v1(update, sv)

  def encode_state_vector_from_update_v1(update) do
    Decode.guard(fn ->
      {structs, _, _} = Update.decode_exact(update)
      {:ok, Update.encode_sv(Update.state_vector_of_decoded(structs))}
    end)
  end

  def encode_state_vector_from_update_v1_dirty(update),
    do: encode_state_vector_from_update_v1(update)

  def parse_update_meta_v1(update) do
    Decode.guard(fn ->
      {structs, _, rest} = Update.decode(update)
      if rest != <<>>, do: throw(:trailing_bytes)

      from =
        structs
        |> Enum.flat_map(fn {c, l} ->
          case Enum.reject(l, &(&1.kind == :skip)) do
            [] -> []
            l -> [{c, l |> Enum.map(fn %{id: {_, k}} -> k end) |> Enum.min()}]
          end
        end)
        |> Map.new()

      to =
        structs
        |> Enum.flat_map(fn {c, l} ->
          case Enum.reject(l, &(&1.kind == :skip)) do
            [] -> []
            l -> [{c, l |> Enum.map(fn %{id: {_, k}, len: len} -> k + len end) |> Enum.max()}]
          end
        end)
        |> Map.new()

      {:ok, %{from: from, to: to}}
    end)
  end

  def parse_update_meta_v1_dirty(update), do: parse_update_meta_v1(update)

  def decode_state_vector(sv) do
    Decode.guard(fn ->
      {map, rest} = Update.decode_sv(sv)
      if rest != <<>>, do: throw(:trailing_bytes)
      {:ok, map}
    end)
  end

  def decode_state_vector_dirty(sv), do: decode_state_vector(sv)

  def get_pending_update_v1(doc, txn), do: read(doc, txn, &{:ok, LocalDoc.pending_update(&1)})
  def get_pending_ds_v1(doc, txn), do: read(doc, txn, &{:ok, LocalDoc.pending_delete_set(&1)})
  def prune_pending_v1(doc, txn), do: {:ok, write(doc, txn, &LocalDoc.prune_pending/1)}

  def normalize_number(n)
      when is_integer(n) and n >= -9_007_199_254_740_991 and n <= 9_007_199_254_740_991,
      do: n * 1.0

  def normalize_number(n), do: n

  # ------------------------------------------------------------------ update v2

  alias Yex.Pure.UpdateV2

  defp v2_to_v1!(update), do: UpdateV2.to_v1(update)

  defp with_v1(update, fun) do
    case Decode.guard(fn -> {:ok, v2_to_v1!(update)} end) do
      {:ok, v1} -> fun.(v1)
      err -> err
    end
  end

  defp to_v2_result({:ok, v1}), do: {:ok, UpdateV2.from_v1(v1)}
  defp to_v2_result(other), do: other

  def merge_updates_v2(updates) do
    Decode.guard(fn ->
      v1s = Enum.map(updates, &v2_to_v1!/1)
      {:ok, UpdateV2.from_v1(Update.merge_updates(v1s))}
    end)
  end

  def merge_updates_v2_dirty(updates), do: merge_updates_v2(updates)

  def diff_update_v2(update, sv), do: with_v1(update, &to_v2_result(diff_update_v1(&1, sv)))
  def diff_update_v2_dirty(update, sv), do: diff_update_v2(update, sv)

  def encode_state_vector_from_update_v2(update),
    do: with_v1(update, &encode_state_vector_from_update_v1/1)

  def encode_state_vector_from_update_v2_dirty(update),
    do: encode_state_vector_from_update_v2(update)

  def convert_update_format_v1_to_v2(update),
    do: Decode.guard(fn -> {:ok, UpdateV2.from_v1(update)} end)

  def convert_update_format_v1_to_v2_dirty(update), do: convert_update_format_v1_to_v2(update)

  def convert_update_format_v2_to_v1(update), do: Decode.guard(fn -> {:ok, v2_to_v1!(update)} end)
  def convert_update_format_v2_to_v1_dirty(update), do: convert_update_format_v2_to_v1(update)

  def parse_update_meta_v2(update), do: with_v1(update, &parse_update_meta_v1/1)
  def parse_update_meta_v2_dirty(update), do: parse_update_meta_v2(update)

  def sync_message_encode_v2({:auth, reason}) when is_binary(reason),
    do: {:ok, UpdateV2.frame([2, 0], [reason])}

  def sync_message_encode_v2(msg) do
    {:ok, UpdateV2.frame(encode_msg!(msg))}
  rescue
    ErlangError -> {:error, "Unexpected structure"}
  end

  def sync_message_decode_v2(msg) do
    Decode.guard(fn ->
      {rest, d} = UpdateV2.unframe(msg)

      case rest do
        <<2, rest2::binary>> ->
          {perm, _} = Lib0.read_var_uint(rest2)

          if perm == 0 do
            {reason, _} = UpdateV2.next_string(d)
            {:ok, {:auth, reason}}
          else
            {:ok, {:auth, nil}}
          end

        _ ->
          sync_message_decode_v1(rest)
      end
    end)
  end

  def update_debug_v1(update) do
    Decode.guard(fn ->
      {structs, ds, _} = Update.decode(update)
      {:ok, debug_string(structs, ds)}
    end)
  end

  def update_debug_v2(update) do
    Decode.guard(fn ->
      {structs, ds, _} = UpdateV2.decode(update)
      {:ok, debug_string(structs, ds)}
    end)
  end

  defp debug_string(structs, ds) do
    blocks =
      structs
      |> Enum.sort_by(fn {c, _} -> -c end)
      |> Enum.map(fn {c, l} ->
        items =
          Enum.map(l, fn
            %{kind: :gc, id: {c, k}, len: len} ->
              "    gc(#{c}##{k}..#{k + len})"

            %{kind: :skip, id: {c, k}, len: len} ->
              "    skip(#{c}##{k}..#{k + len})"

            %{id: {c, k}, len: len} = st ->
              "    item(#{c}##{k}, len: #{len}, content: #{inspect(st.content)})"
          end)

        "  client #{c}:\n" <> Enum.join(items, "\n")
      end)

    "Update {\n blocks: [\n" <> Enum.join(blocks, "\n") <> "\n ],\n delete_set: #{inspect(ds)}\n}"
  end

  # ------------------------------------------------------------------ sticky index

  alias Yex.Pure.Sticky

  def sticky_index_new(%mod{} = t, txn, index, assoc)
      when assoc in [:before, :after] and is_integer(index) and
             mod in [Yex.Text, Yex.Array, Yex.XmlText, Yex.XmlFragment, Yex.XmlElement],
      do: read(t, txn, &Ops.sticky_index(&1, t, index, assoc))

  def sticky_index_new(_, _, _, _), do: raise(ArgumentError, "argument error")

  def sticky_index_get_offset(%Yex.StickyIndex{doc: doc} = si, txn),
    do: read(doc, txn, &Ops.sticky_index_offset(&1, si))

  def sticky_index_encode(si), do: sticky_index_encode_v1(si)
  def sticky_index_decode(doc, bin), do: sticky_index_decode_v1(doc, bin)

  def sticky_index_encode_v1(si), do: {:ok, Sticky.encode_v1(Sticky.from_struct!(si))}
  def sticky_index_encode_v2(si), do: {:ok, Sticky.encode_v2(Sticky.from_struct!(si))}

  def sticky_index_decode_v1(doc, bin) do
    case Decode.guard(fn -> {:ok, Sticky.decode_v1(bin)} end) do
      {:ok, sticky} -> sticky_struct(doc, sticky)
      err -> err
    end
  end

  def sticky_index_decode_v2(doc, bin) do
    case Decode.guard(fn -> {:ok, Sticky.decode_v2(bin)} end) do
      {:ok, sticky} -> sticky_struct(doc, sticky)
      err -> err
    end
  end

  def sticky_index_to_json(si), do: Sticky.to_json(Sticky.from_struct!(si))

  def sticky_index_from_json(json, doc) do
    case Sticky.from_json(json) do
      {:ok, sticky} -> {:ok, sticky_struct(doc, sticky)}
      :error -> {:error, :invalid_json}
    end
  end

  defp sticky_struct(doc, {_scope, assoc} = sticky),
    do: %Yex.StickyIndex{doc: doc, reference: Sticky.encode_v1(sticky), assoc: assoc}

  def sticky_index_assoc(%Yex.StickyIndex{assoc: :before}), do: -1
  def sticky_index_assoc(%Yex.StickyIndex{assoc: :after}), do: 0

  # ------------------------------------------------------------------ snapshots

  alias Yex.Pure.Snapshot, as: Snap

  def transaction_snapshot(doc, txn),
    do: {:ok, read(doc, txn, &LocalDoc.snapshot/1)}

  def snapshot_decode_v1(bytes), do: snapshot_decode(bytes, false)
  def snapshot_decode_v2(bytes), do: snapshot_decode(bytes, true)

  defp snapshot_decode(bytes, v2) do
    Decode.guard(fn ->
      snap = Snap.decode(bytes, v2)
      {:ok, %Yex.Snapshot{doc: nil, reference: Snap.encode(snap)}}
    end)
  end

  def snapshot_encode_v1(ref), do: {:ok, Snap.encode(Snap.from_ref(ref))}
  def snapshot_encode_v2(ref), do: {:ok, Snap.encode(Snap.from_ref(ref), true)}

  def transaction_encode_state_from_snapshot_v1(doc, txn, ref),
    do: read(doc, txn, &LocalDoc.encode_state_from_snapshot(&1, %Yex.Snapshot{reference: ref}))

  def transaction_encode_state_from_snapshot_v2(doc, txn, ref),
    do:
      read(doc, txn, &LocalDoc.encode_state_from_snapshot(&1, %Yex.Snapshot{reference: ref}, :v2))

  # ------------------------------------------------------------------ undo manager

  defp same_doc!(%Yex.Doc{reference: a}, %{doc: %Yex.Doc{reference: b}}) do
    if DocProc.proc(a) != DocProc.proc(b),
      do: raise(ArgumentError, "scope belongs to a different document")

    :ok
  end

  # Undo functions run whoever holds a transaction (those that need one of their own then
  # raise). A manager whose maker exited comes back to life when it is used.
  # fun.(doc) -> {doc, value}
  defp um(%Yex.UndoManager{doc: doc, reference: ref}, fun) do
    DocProc.any(doc.reference, fn local ->
      store = Yex.Pure.Undo.adopt(local.store, ref)
      {local, value} = fun.(%{local | store: store, handle: doc})
      {value, local}
    end)
  end

  def undo_manager_new(doc, scope),
    do: undo_manager_new_with_options(doc, scope, %Yex.UndoManager.Options{})

  def undo_manager_new_with_options(%Yex.Doc{} = doc, scope, options) do
    same_doc!(doc, scope)

    if Enum.any?(options.tracked_origins || [], &is_nil/1) do
      {:error, "Invalid origin term"}
    else
      DocProc.any(doc.reference, fn local ->
        {local, um} = Ops.undo_manager(%{local | handle: doc}, scope, options)
        {{:ok, um}, local}
      end)
    end
  end

  def undo_manager_include_origin(_um, nil), do: {:error, "Invalid origin term"}

  def undo_manager_include_origin(um, origin),
    do: um(um, &{LocalDoc.undo_include_origin(&1, um, origin), :ok})

  def undo_manager_exclude_origin(_um, nil), do: {:error, "Invalid origin term"}

  def undo_manager_exclude_origin(um, origin),
    do: um(um, &{LocalDoc.undo_exclude_origin(&1, um, origin), :ok})

  def undo_manager_undo(um), do: {:ok, um(um, &LocalDoc.undo(&1, um))}
  def undo_manager_redo(um), do: {:ok, um(um, &LocalDoc.redo(&1, um))}
  def undo_manager_can_undo(um), do: undo_manager_undo_stack_size(um) > 0
  def undo_manager_can_redo(um), do: undo_manager_redo_stack_size(um) > 0

  def undo_manager_undo_stack_size(um),
    do: um(um, &{&1, LocalDoc.undo_stack_sizes(&1, um).undo})

  def undo_manager_redo_stack_size(um),
    do: um(um, &{&1, LocalDoc.undo_stack_sizes(&1, um).redo})

  def undo_manager_expand_scope(%Yex.UndoManager{doc: doc} = um, scope) do
    same_doc!(doc, scope)
    um(um, &{Ops.undo_expand_scope(&1, um, scope), :ok})
  end

  def undo_manager_stop_capturing(um), do: um(um, &{LocalDoc.undo_stop_capturing(&1, um), :ok})
  def undo_manager_clear(um), do: um(um, &{LocalDoc.undo_clear(&1, um), :ok})

  def undo_manager_observe(%Yex.UndoManager{doc: doc} = um, pid, ref, metadata) do
    sub = %{
      kind: :undo_manager,
      um: um.reference,
      pid: pid,
      ref: ref,
      metadata: metadata,
      buffer: nil
    }

    %Yex.Subscription{reference: um(um, &LocalDoc.subscribe(&1, sub)), doc: doc}
  end

  def undo_manager_get_meta(um, id), do: um(um, &{&1, LocalDoc.undo_get_meta(&1, um, id)})

  def undo_manager_put_meta(um, id, value) do
    um(um, fn local ->
      case LocalDoc.undo_put_meta(local, um, id, value) do
        {:ok, local} -> {local, :ok}
        error -> {local, error}
      end
    end)
  end

  # ------------------------------------------------------------------ weak links

  def weak_string(w, txn), do: read(w, txn, &Ops.weak_to_string(&1, w))
  def weak_unquote(w, txn), do: read(w, txn, &Ops.weak_unquote(&1, w))
  def weak_deref(w, txn), do: read(w, txn, &Ops.weak_deref(&1, w))
  def weak_as_prelim(w, txn), do: read(w, txn, &Ops.weak_as_prelim(&1, w))

  # ------------------------------------------------------------------ json path

  def transaction_json_path_all(doc, txn, path),
    do: read(doc, txn, &LocalDoc.json_path(&1, path))

  # ------------------------------------------------------------------ not implemented yet

  @all_nifs File.read!(Path.join(__DIR__, "pure/nif_defs.txt"))
            |> String.split(["\r\n", "\n"], trim: true)
            |> Enum.map(fn line ->
              [name, arity] = String.split(line, "/")
              {String.to_atom(name), String.to_integer(arity)}
            end)

  @external_resource Path.join(__DIR__, "pure/nif_defs.txt")

  for {name, arity} <- @all_nifs, not Module.defines?(__MODULE__, {name, arity}, :def) do
    args = Macro.generate_arguments(arity, __MODULE__)

    def unquote(name)(unquote_splicing(args)) do
      _ = {unquote_splicing(args)}
      Yex.Pure.NotImplementedError.raise!(unquote("#{name}/#{arity}"))
    end
  end
end

defmodule Yex.Pure.NotImplementedError do
  defexception [:function]

  @impl true
  def message(%{function: f}),
    do: "Yex.Nif.#{f} is not implemented in the pure Elixir backend yet"

  @spec raise!(String.t()) :: term()
  def raise!(f), do: raise(__MODULE__, function: f)
end
