defmodule Yex.Nif do
  @moduledoc false
  # Pure Elixir replacement of the former Rust NIF. Same function names and arities, so
  # the public modules keep calling `Yex.Nif.*`. Functions that are not implemented yet
  # raise `Yex.Pure.NotImplementedError` (see the bottom of the module).

  alias Yex.Pure.{DocProc, Store, Types, Text, Update, Lib0}
  import Yex.Pure.Item

  def dirty_cutoff(), do: 16_384
  def dirty_encode_items(), do: 16_384
  def dirty_json_items(), do: 1_024
  def dirty_xml_children(), do: 2_048
  def dirty_clear_items(), do: 256

  @max_client_id 9_007_199_254_740_991

  # ------------------------------------------------------------------ helpers

  defp w(%Yex.Doc{reference: pid}, txn, fun), do: DocProc.write(pid, txn, fun)
  defp r(%Yex.Doc{reference: pid}, txn, fun), do: DocProc.read(pid, txn, fun)

  defp deleted_msg(%Yex.Text{}), do: "Text has been deleted"
  defp deleted_msg(%Yex.Array{}), do: "Array has been deleted"
  defp deleted_msg(%Yex.Map{}), do: "Map has been deleted"
  defp deleted_msg(%Yex.XmlFragment{}), do: "XmlFragment has been deleted"
  defp deleted_msg(%Yex.XmlElement{}), do: "XmlElement has been deleted"
  defp deleted_msg(%Yex.XmlText{}), do: "XmlText has been deleted"
  defp deleted_msg(%Yex.WeakLink{}), do: "WeakLink has been deleted"
  defp deleted_msg(_), do: "Shared type has been deleted"

  @doc false
  def ensure_alive(s, t) do
    bid = bid(t)

    case bid do
      {:root, name} ->
        case Store.branch(s, bid) do
          nil -> elem(Store.get_or_create_root(s, name, kind_of(t)), 0)
          _ -> s
        end

      {:item, id} ->
        case {Store.branch(s, bid), Store.get_item(s, id)} do
          {nil, _} -> raise Yex.DeletedSharedTypeError, deleted_msg(t)
          {_, itm(deleted: true)} -> raise Yex.DeletedSharedTypeError, deleted_msg(t)
          {_, nil} -> raise Yex.DeletedSharedTypeError, deleted_msg(t)
          _ -> s
        end
    end
  end

  @doc false
  def bid(%{reference: ref}), do: Yex.Pure.Ref.decode(ref)

  defp kind_of(%Yex.Text{}), do: :text
  defp kind_of(%Yex.Array{}), do: :array
  defp kind_of(%Yex.Map{}), do: :map
  defp kind_of(%Yex.XmlFragment{}), do: :xml_fragment
  defp kind_of(%Yex.XmlElement{}), do: :xml_element
  defp kind_of(%Yex.XmlText{}), do: :xml_text
  defp kind_of(_), do: :undefined

  # write on a shared type: fun.(s) -> {reply, s}
  defp tw(%{doc: doc} = t, txn, fun) do
    w(doc, txn, fn s ->
      s = ensure_alive(s, t)
      fun.(s)
    end)
  end

  defp tr(%{doc: doc} = t, txn, fun) do
    r(doc, txn, fn s ->
      s = ensure_alive(s, t)
      {fun.(s), s}
    end)
  end

  defp norm_insert_index(len, index) when index < 0, do: max(0, min(len, len + index + 1))
  defp norm_insert_index(len, index), do: max(0, min(len, index))

  defp norm_index(len, index) when index < 0, do: len + index
  defp norm_index(_len, index), do: index

  defp capped(len, index, length) do
    index = norm_index(len, index)
    remaining = max(len - max(index, 0), 0)
    actual = min(length, remaining)
    if actual <= 0 or index < 0, do: nil, else: {index, actual}
  end

  defp exceeds?(_s, nil), do: false
  defp exceeds?(s, limit), do: Enum.reduce(s.sv, 0, fn {_, k}, acc -> acc + k end) > limit

  defp encoding_error(msg), do: {:error, {:encoding_exception, msg}}

  defp guard_decode(fun) do
    fun.()
  rescue
    e in [MatchError, FunctionClauseError, CaseClauseError, ArgumentError] ->
      encoding_error(Exception.message(e))
  catch
    :throw, {:plain, msg} -> {:error, msg}
    :throw, reason -> encoding_error(decode_message(reason))
  end

  @doc false
  def decode_message(:invalid_var_int), do: "failed to decode variable length integer"

  def decode_message({:end_of_buffer, n}),
    do:
      "while trying to read more data (expected: #{n} bytes), an unexpected end of buffer was reached"

  def decode_message(r) when r in [:unexpected_end, :unexpected_end_of_buffer],
    do: decode_message({:end_of_buffer, 1})

  def decode_message(:unexpected_value), do: "while reading, an unexpected value was found"
  def decode_message(msg) when is_binary(msg), do: msg
  def decode_message(other), do: inspect(other)

  # ------------------------------------------------------------------ doc

  def doc_new() do
    new_doc(%{client_id: :rand.uniform(4_294_967_295), guid: uuid()})
  end

  def doc_with_options(%Yex.Doc.Options{} = o) do
    client_id =
      case o.client_id do
        nil -> :rand.uniform(4_294_967_295)
        c when is_integer(c) and c >= 0 and c <= @max_client_id -> c
        _ -> raise ArgumentError, "client id must be in 0..9007199254740991"
      end

    new_doc(%{
      client_id: client_id,
      guid: o.guid || uuid(),
      collection_id: o.collection_id,
      offset_kind: o.offset_kind || :bytes,
      skip_gc: o.skip_gc || false,
      auto_load: o.auto_load || false,
      should_load: if(o.should_load == nil, do: true, else: o.should_load)
    })
  end

  defp new_doc(opts) do
    pid = DocProc.start(opts)
    %Yex.Doc{reference: pid, worker_pid: nil}
  end

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    :io_lib.format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b", [
      a,
      b,
      Bitwise.band(c, 0x0FFF),
      Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000),
      e
    ])
    |> IO.iodata_to_binary()
  end

  defp get_root(doc, txn, name, kind, mod) do
    w(doc, txn, fn s ->
      {s, bid} = Store.get_or_create_root(s, name, kind)
      {struct(mod, doc: doc, reference: Yex.Pure.Ref.encode(bid)), s}
    end)
  end

  def doc_get_or_insert_text(doc, txn, name), do: get_root(doc, txn, name, :text, Yex.Text)
  def doc_get_or_insert_array(doc, txn, name), do: get_root(doc, txn, name, :array, Yex.Array)
  def doc_get_or_insert_map(doc, txn, name), do: get_root(doc, txn, name, :map, Yex.Map)

  def doc_get_or_insert_xml_fragment(doc, txn, name),
    do: get_root(doc, txn, name, :xml_fragment, Yex.XmlFragment)

  def doc_root_refs(doc, txn) do
    r(doc, txn, fn s ->
      refs =
        s.branches
        |> Enum.flat_map(fn
          {{:root, name}, b} ->
            kind = if b.kind == :undefined, do: :untyped, else: b.kind
            [{name, kind}]

          _ ->
            []
        end)

      {refs, s}
    end)
  end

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

  def doc_force_gc(doc, txn) do
    w(doc, txn, fn s ->
      ds = Store.ds_from_store(s)
      ds = if s.txn, do: subtract_ds(ds, s.txn.ds), else: ds
      {:ok, Store.gc_ds(s, ds)}
    end)
  end

  defp subtract_ds(ds, txn_ds) do
    # keep it simple: skip clients touched by the current transaction
    Map.drop(ds, Map.keys(txn_ds))
  end

  def doc_begin_transaction(%Yex.Doc{reference: pid}, origin),
    do: DocProc.call(pid, {:begin, origin})

  def commit_transaction({:yex_txn, pid, ref}, _origin) do
    DocProc.call(pid, {:commit, ref})
    :ok
  end

  def commit_transaction(_, _), do: :ok

  # ------------------------------------------------------------------ subscriptions

  defp subscribe(doc, txn, kind, pid, metadata, buffer, extra \\ %{}) do
    Yex.Pure.EventBuffer.validate!(buffer, pid)

    {:ok, sub_id} =
      w(doc, txn, fn s ->
        id = s.next_sub
        sub = Map.merge(%{kind: kind, pid: pid, metadata: metadata, buffer: buffer}, extra)
        {{:ok, id}, %{s | subs: Map.put(s.subs, id, sub), next_sub: id + 1}}
      end)

    {:ok, %Yex.Subscription{reference: sub_id, doc: doc}}
  end

  # observers register under a read transaction (they raise while another process
  # holds a transaction), like the NIF did.
  defp subscribe_read(doc, txn, t, kind, pid, metadata, extra) do
    r(doc, txn, fn s -> {ensure_alive(s, t), s} end)

    {:ok, sub_id} =
      DocProc.raw(doc.reference, fn s ->
        id = s.next_sub
        sub = Map.merge(%{kind: kind, pid: pid, metadata: metadata, buffer: nil}, extra)
        {{:ok, id}, %{s | subs: Map.put(s.subs, id, sub), next_sub: id + 1}}
      end)

    {:ok, %Yex.Subscription{reference: sub_id, doc: doc}}
  end

  def doc_monitor_update_v1(doc, txn, pid, metadata, buffer),
    do: subscribe(doc, txn, :update_v1, pid, metadata, buffer)

  def doc_monitor_update_v2(doc, txn, pid, metadata, buffer),
    do: subscribe(doc, txn, :update_v2, pid, metadata, buffer)

  def doc_monitor_subdocs(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :subdocs, pid, metadata, nil, %{doc: doc})

  # ------------------------------------------------------------------ subdocuments

  alias Yex.Pure.Subdocs

  def doc_subdocs(doc, txn) do
    r(doc, txn, fn s ->
      {Enum.map(Subdocs.active(s), fn {_, e} -> Subdocs.wrapper(e, doc.worker_pid) end), s}
    end)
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

  def shared_type_observe(%{doc: doc} = t, txn, pid, ref, metadata) do
    {:ok, sub} =
      subscribe_read(doc, txn, t, :observe, pid, metadata, %{target: bid(t), ref: ref, doc: doc})

    sub
  end

  def shared_type_observe_deep(%{doc: doc} = t, txn, pid, ref, metadata) do
    {:ok, sub} =
      subscribe_read(doc, txn, t, :observe_deep, pid, metadata, %{
        target: bid(t),
        ref: ref,
        doc: doc
      })

    sub
  end

  # ------------------------------------------------------------------ text

  def text_insert(t, txn, index, content) do
    tw(t, txn, fn s ->
      idx = norm_insert_index(Text.length(s, bid(t)), index)
      {:ok, Text.insert(s, bid(t), idx, content)}
    end)
  end

  def text_insert_with_attributes(t, txn, index, content, attr) do
    tw(t, txn, fn s ->
      idx = norm_insert_index(Text.length(s, bid(t)), index)
      {:ok, Text.insert(s, bid(t), idx, content, Text.to_attrs(attr))}
    end)
  end

  def text_insert_embed(t, txn, index, embed),
    do: text_insert_embed_with_attributes(t, txn, index, embed, %{})

  def text_insert_embed_with_attributes(t, txn, index, embed, attr) do
    tw(t, txn, fn s ->
      idx = norm_insert_index(Text.length(s, bid(t)), index)
      ops = if idx > 0, do: [{:retain, idx, %{}}], else: []
      ops = ops ++ [{:insert, Text.embed_input(embed), Text.to_attrs(attr)}]
      {:ok, Text.apply_ops(s, bid(t), ops)}
    end)
  end

  def text_delete(t, txn, index, len) do
    tw(t, txn, fn s ->
      case capped(Text.length(s, bid(t)), index, len) do
        nil -> {:ok, s}
        {i, l} -> {:ok, Text.delete(s, bid(t), i, l)}
      end
    end)
  end

  def text_format(t, txn, index, len, attr) do
    tw(t, txn, fn s ->
      case capped(Text.length(s, bid(t)), index, len) do
        nil -> {:ok, s}
        {i, l} -> {:ok, Text.format(s, bid(t), i, l, Text.to_attrs(attr))}
      end
    end)
  end

  def text_apply_delta(t, txn, delta) do
    tw(t, txn, fn s -> {:ok, Text.apply_delta(s, bid(t), delta)} end)
  end

  def text_to_delta(t, txn), do: tr(t, txn, fn s -> Text.to_delta(s, t.doc, bid(t)) end)
  # the computed string is kept in the document process (dropped on the next change)
  def text_to_string(%{doc: doc} = t, txn) do
    r(doc, txn, fn s -> Text.to_string_cached(ensure_alive(s, t), bid(t)) end)
  end

  def text_length(t, txn), do: tr(t, txn, fn s -> Text.length(s, bid(t)) end)

  # ------------------------------------------------------------------ array

  def array_insert(a, txn, index, value) do
    input = Types.to_input(value)

    tw(a, txn, fn s ->
      idx = norm_insert_index(Types.list_length(s, bid(a)), index)
      {:ok, Types.list_insert(s, bid(a), idx, [input])}
    end)
  end

  def array_insert_list(a, txn, index, values) do
    inputs = Enum.map(values, &{:any, Types.to_any!(&1)})

    tw(a, txn, fn s ->
      idx = norm_insert_index(Types.list_length(s, bid(a)), index)
      {:ok, Types.list_insert(s, bid(a), idx, inputs)}
    end)
  end

  def array_insert_and_get(a, txn, index, value) do
    input = Types.to_input(value)

    tw(a, txn, fn s ->
      idx = norm_insert_index(Types.list_length(s, bid(a)), index)
      s = Types.list_insert(s, bid(a), idx, [input])
      {it, off} = Types.list_get(s, bid(a), idx)
      {Types.out_value(s, a.doc, it, off), s}
    end)
  end

  def array_length(a, txn), do: tr(a, txn, fn s -> Types.list_length(s, bid(a)) end)
  def array_to_list(a, txn), do: tr(a, txn, fn s -> Types.list_values(s, a.doc, bid(a)) end)

  def array_slice(a, txn, start, amount, step) do
    tr(a, txn, fn s ->
      Types.list_values(s, a.doc, bid(a))
      |> Enum.drop(start)
      |> Enum.take(amount)
      |> Enum.take_every(step)
    end)
  end

  def array_get(a, txn, index) do
    tr(a, txn, fn s ->
      idx = norm_index(Types.list_length(s, bid(a)), index)

      case Types.list_get(s, bid(a), idx) do
        nil -> :error
        {it, off} -> {:ok, Types.out_value(s, a.doc, it, off)}
      end
    end)
  end

  def array_delete_range(a, txn, index, length) do
    tw(a, txn, fn s ->
      case capped(Types.list_length(s, bid(a)), index, length) do
        nil -> {:ok, s}
        {i, l} -> {:ok, Types.list_delete(s, bid(a), i, l)}
      end
    end)
  end

  def array_to_json(a, txn, limit),
    do: tr(a, txn, fn s -> if exceeds?(s, limit), do: :dirty, else: Types.to_json(s, bid(a)) end)

  def array_to_json_dirty(a, txn), do: array_to_json(a, txn, nil)

  # ------------------------------------------------------------------ map

  def map_set(m, txn, key, value) do
    input = Types.to_input(value)
    tw(m, txn, fn s -> {:ok, Types.map_set(s, bid(m), key, input)} end)
  end

  def map_size(m, txn), do: tr(m, txn, fn s -> length(Types.map_entries(s, bid(m))) end)

  def map_get(m, txn, key) do
    tr(m, txn, fn s ->
      case Types.map_get_item(s, bid(m), key) do
        nil -> :error
        it -> {:ok, Types.item_value(s, m.doc, it)}
      end
    end)
  end

  def map_contains_key(m, txn, key),
    do: tr(m, txn, fn s -> Types.map_get_item(s, bid(m), key) != nil end)

  def map_delete(m, txn, key), do: tw(m, txn, fn s -> {:ok, Types.map_delete(s, bid(m), key)} end)

  def map_clear(m, txn, limit) do
    if tr(m, txn, fn s -> exceeds?(s, limit) end) do
      :dirty
    else
      tw(m, txn, fn s ->
        s =
          Types.map_entries(s, bid(m))
          |> Enum.reduce(s, fn {_k, it}, s -> Store.delete(s, itm(it, :id)) end)

        {:ok, s}
      end)
    end
  end

  def map_clear_dirty(m, txn), do: map_clear(m, txn, nil)

  def map_to_map(m, txn) do
    tr(m, txn, fn s ->
      Types.map_entries(s, bid(m))
      |> Map.new(fn {k, it} -> {k, Types.item_value(s, m.doc, it)} end)
    end)
  end

  def map_keys(m, txn),
    do: tr(m, txn, fn s -> Types.map_entries(s, bid(m)) |> Enum.map(&elem(&1, 0)) end)

  def map_values(m, txn) do
    tr(m, txn, fn s ->
      Types.map_entries(s, bid(m)) |> Enum.map(fn {_, it} -> Types.item_value(s, m.doc, it) end)
    end)
  end

  def map_to_json(m, txn, limit),
    do: tr(m, txn, fn s -> if exceeds?(s, limit), do: :dirty, else: Types.to_json(s, bid(m)) end)

  def map_to_json_dirty(m, txn), do: map_to_json(m, txn, nil)

  # ------------------------------------------------------------------ shared types

  def shared_type_branch_id(t) do
    case bid(t) do
      {:root, name} -> {:root, name}
      {:item, {c, k}} -> {:nested, c, k}
    end
  end

  def shared_type_alive(%{doc: doc} = t, txn) do
    bid = bid(t)

    r(doc, txn, fn s ->
      alive =
        case bid do
          {:root, _} ->
            true

          {:item, id} ->
            Store.branch(s, bid) != nil and match?(itm(deleted: false), Store.get_item(s, id))
        end

      {alive, s}
    end)
  end

  def shared_type_resolve(doc, txn, branch_id) do
    r(doc, txn, fn s ->
      bid =
        case branch_id do
          {:root, name} when is_binary(name) ->
            if String.valid?(name),
              do: {:root, name},
              else: raise(ArgumentError, "invalid root name")

          {:nested, c, k}
          when is_integer(c) and c >= 0 and c <= 9_007_199_254_740_991 and is_integer(k) and
                 k >= 0 and
                 k < 4_294_967_296 ->
            {:item, {c, k}}

          _ ->
            raise ArgumentError, "malformed branch id"
        end

      res =
        case {Store.branch(s, bid), bid} do
          {nil, {:item, {c, k}}} ->
            # a clock inside a hole counts as unknown, as in yrs' state vector
            if Map.get(Store.public_sv(s), c, 0) > k,
              do: {:error, :deleted},
              else: {:error, :not_found}

          {nil, _} ->
            {:error, :not_found}

          {%{kind: :undefined}, {:root, _}} ->
            {:error, :untyped}

          {%{item: iid} = b, _} ->
            cond do
              iid != nil and itm(Store.get_item(s, iid), :deleted) -> {:error, :deleted}
              b.kind in [:undefined, :xml_hook] -> {:error, :unsupported}
              true -> {:ok, Types.out_type(s, doc, bid)}
            end
        end

      {res, s}
    end)
  end

  # ------------------------------------------------------------------ xml

  alias Yex.Pure.Xml

  for kind <- [:fragment, :element] do
    def unquote(:"xml_#{kind}_insert")(x, txn, index, value) do
      input = Xml.xml_input(value)

      tw(x, txn, fn s ->
        idx = norm_insert_index(Types.list_length(s, bid(x)), index)
        {:ok, Types.list_insert(s, bid(x), idx, [input])}
      end)
    end

    def unquote(:"xml_#{kind}_insert_and_get")(x, txn, index, value) do
      input = Xml.xml_input(value)

      tw(x, txn, fn s ->
        idx = norm_insert_index(Types.list_length(s, bid(x)), index)
        s = Types.list_insert(s, bid(x), idx, [input])
        {it, off} = Types.list_get(s, bid(x), idx)
        {Types.out_value(s, x.doc, it, off), s}
      end)
    end

    def unquote(:"xml_#{kind}_length")(x, txn),
      do: tr(x, txn, fn s -> Types.list_length(s, bid(x)) end)

    def unquote(:"xml_#{kind}_get")(x, txn, index) do
      tr(x, txn, fn s ->
        idx = norm_index(Types.list_length(s, bid(x)), index)

        case Types.list_get(s, bid(x), idx) do
          {itm(content: {:type, _, _}) = it, off} -> {:ok, Types.out_value(s, x.doc, it, off)}
          _ -> :error
        end
      end)
    end

    def unquote(:"xml_#{kind}_delete_range")(x, txn, index, length) do
      tw(x, txn, fn s ->
        case capped(Types.list_length(s, bid(x)), index, length) do
          nil -> {:ok, s}
          {i, l} -> {:ok, Types.list_delete(s, bid(x), i, l)}
        end
      end)
    end

    def unquote(:"xml_#{kind}_to_string")(x, txn),
      do: tr(x, txn, fn s -> Xml.to_string(s, bid(x)) end)

    def unquote(:"xml_#{kind}_parent")(x, txn),
      do: tr(x, txn, fn s -> Xml.parent(s, x.doc, bid(x)) end)

    def unquote(:"xml_#{kind}_children")(x, txn, limit) do
      tr(x, txn, fn s ->
        if limit != nil and Types.list_length(s, bid(x)) > limit,
          do: :dirty,
          else: Xml.children(s, x.doc, bid(x))
      end)
    end

    def unquote(:"xml_#{kind}_children_dirty")(x, txn),
      do: tr(x, txn, fn s -> Xml.children(s, x.doc, bid(x)) end)

    def unquote(:"xml_#{kind}_tree_walker")(x, txn) do
      tr(x, txn, fn s -> Xml.tree_walk(s, bid(x)) |> Enum.map(&Types.out_value(s, x.doc, &1)) end)
    end

    def unquote(:"xml_#{kind}_child_index")(x, txn, node) do
      tr(x, txn, fn s ->
        with %{doc: %Yex.Doc{reference: ref}, reference: nref} when is_binary(nref) <- node,
             true <- ref == x.doc.reference,
             {:item, nid} <-
               (try do
                  Yex.Pure.Ref.decode(nref)
                rescue
                  _ -> nil
                end) do
          Xml.child_items(s, bid(x)) |> Enum.find_index(&(itm(&1, :id) == nid))
        else
          _ -> nil
        end
      end)
    end

    def unquote(:"xml_#{kind}_query_selector")(x, txn, tag, first_only) do
      tr(x, txn, fn s ->
        up = String.upcase(tag)

        matches =
          Xml.tree_walk(s, bid(x))
          |> Enum.filter(fn it ->
            match?({:type, :xml_element, t} when is_binary(t), itm(it, :content)) and
              String.upcase(elem(itm(it, :content), 2)) == up
          end)

        matches = if first_only, do: Enum.take(matches, 1), else: matches
        Enum.map(matches, &Types.out_value(s, x.doc, &1))
      end)
    end
  end

  for kind <- [:element, :text] do
    def unquote(:"xml_#{kind}_insert_attribute")(x, txn, key, value) do
      input = Types.to_input(value)
      tw(x, txn, fn s -> {:ok, Types.map_set(s, bid(x), key, input)} end)
    end

    def unquote(:"xml_#{kind}_remove_attribute")(x, txn, key),
      do: tw(x, txn, fn s -> {:ok, Types.map_delete(s, bid(x), key)} end)

    def unquote(:"xml_#{kind}_get_attribute")(x, txn, key) do
      tr(x, txn, fn s ->
        case Types.map_get_item(s, bid(x), key) do
          nil -> nil
          it -> Types.item_value(s, x.doc, it)
        end
      end)
    end

    def unquote(:"xml_#{kind}_get_attributes")(x, txn) do
      tr(x, txn, fn s ->
        Types.map_entries(s, bid(x))
        |> Map.new(fn {k, it} -> {k, Types.item_value(s, x.doc, it)} end)
      end)
    end

    def unquote(:"xml_#{kind}_next_sibling")(x, txn),
      do: tr(x, txn, fn s -> Xml.sibling(s, x.doc, bid(x), :right) end)

    def unquote(:"xml_#{kind}_prev_sibling")(x, txn),
      do: tr(x, txn, fn s -> Xml.sibling(s, x.doc, bid(x), :left) end)
  end

  def xml_element_get_tag(x, txn), do: tr(x, txn, fn s -> Store.branch(s, bid(x)).tag end)
  def xml_text_parent(x, txn), do: tr(x, txn, fn s -> Xml.parent(s, x.doc, bid(x)) end)
  def xml_text_to_string(x, txn), do: tr(x, txn, fn s -> Xml.to_string(s, bid(x)) end)
  def xml_text_insert(x, txn, i, c), do: text_insert(x, txn, i, c)

  def xml_text_insert_with_attributes(x, txn, i, c, a),
    do: text_insert_with_attributes(x, txn, i, c, a)

  def xml_text_insert_embed(x, txn, i, e), do: text_insert_embed(x, txn, i, e)

  def xml_text_insert_embed_with_attributes(x, txn, i, e, a),
    do: text_insert_embed_with_attributes(x, txn, i, e, a)

  def xml_text_delete(x, txn, i, l), do: text_delete(x, txn, i, l)
  def xml_text_format(x, txn, i, l, a), do: text_format(x, txn, i, l, a)
  def xml_text_apply_delta(x, txn, d), do: text_apply_delta(x, txn, d)
  def xml_text_length(x, txn), do: text_length(x, txn)
  def xml_text_to_delta(x, txn), do: text_to_delta(x, txn)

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
    case guard_decode(fn -> {:ok, Aw.decode_update(update)} end) do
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
    guard_decode(fn ->
      {tag, rest} = Lib0.read_var_uint(msg)

      case tag do
        0 ->
          {sub, rest} = Lib0.read_var_uint(rest)
          if sub not in [0, 1, 2], do: throw({:plain, "Unexpected tag value: #{sub}"})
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

  def encode_sync_step1_response_v1(doc, txn, sv_payload, awareness, limit) do
    with {:ok, sv_bin} <- guard_decode(fn -> {:ok, elem(Lib0.read_var_buf(sv_payload), 0)} end),
         {:ok, remote} <- decode_sv_arg(sv_bin) do
      res =
        r(doc, txn, fn s ->
          if exceeds?(s, limit),
            do: {:dirty, s},
            else:
              {{Update.encode_state_as_update(s, remote), Update.encode_sv(Store.public_sv(s))},
               s}
        end)

      case res do
        :dirty ->
          :dirty

        {diff, local_sv} ->
          aw_update =
            if awareness do
              {:ok, u} = awareness_encode_update_v1(awareness, nil)
              u
            end

          sync_step1_replies_encode_v1(diff, local_sv, aw_update)
      end
    end
  end

  def encode_sync_step1_response_v1_dirty(doc, txn, sv_payload, awareness),
    do: encode_sync_step1_response_v1(doc, txn, sv_payload, awareness, nil)

  def apply_sync_update_payload_v1(doc, txn, payload) do
    case guard_decode(fn -> {:ok, elem(Lib0.read_var_buf(payload), 0)} end) do
      {:ok, update} -> apply_update_v1(doc, txn, update)
      err -> err
    end
  end

  def apply_sync_update_payload_v1_dirty(doc, txn, payload),
    do: apply_sync_update_payload_v1(doc, txn, payload)

  # ------------------------------------------------------------------ encoding / updates

  def encode_state_vector_v1(doc, txn) do
    r(doc, txn, fn s -> {{:ok, Update.encode_sv(Store.public_sv(s))}, s} end)
  end

  def encode_state_as_update_v1(doc, txn, sv, limit) do
    with {:ok, remote} <- decode_sv_arg(sv) do
      r(doc, txn, fn s ->
        if exceeds?(s, limit) do
          {:dirty, s}
        else
          {_, s} = Update.ds_bin(s)
          {{:ok, Update.encode_state_as_update(s, remote)}, s}
        end
      end)
    end
  end

  def encode_state_as_update_v1_dirty(doc, txn, sv),
    do: encode_state_as_update_v1(doc, txn, sv, nil)

  defp decode_sv_arg(nil), do: {:ok, %{}}

  defp decode_sv_arg(bin) do
    guard_decode(fn ->
      {sv, _} = Update.decode_sv(bin)
      {:ok, sv}
    end)
  end

  def encode_diff_and_state_vector_v1(doc, txn, sv, limit) do
    with {:ok, remote} <- decode_sv_arg(sv) do
      r(doc, txn, fn s ->
        if exceeds?(s, limit),
          do: {:dirty, s},
          else:
            {{:ok, Update.encode_state_as_update(s, remote),
              Update.encode_sv(Store.public_sv(s))}, s}
      end)
    end
  end

  def encode_diff_and_state_vector_v1_dirty(doc, txn, sv),
    do: encode_diff_and_state_vector_v1(doc, txn, sv, nil)

  def apply_update_v1(%Yex.Doc{reference: ref} = doc, nil, update) do
    # One call: loading into an empty doc takes the native one-pass path; otherwise the
    # update is decoded here, against the doc's own delete set (an equal one is skipped)
    # and without copying the decoded terms into a message.
    result =
      DocProc.raw(ref, fn s ->
        case Update.load_into_empty(s, update) do
          {:ok, s} -> {:ok, s}
          :fallback when s.txn != nil -> {:slow, s}
          :fallback -> apply_v1_in_doc(s, update)
        end
      end)

    case result do
      :slow -> apply_update_v1_slow(doc, nil, update)
      other -> other
    end
  end

  def apply_update_v1(doc, txn, update), do: apply_update_v1_slow(doc, txn, update)

  # what apply_update_v1_slow/3 does for a doc with no open transaction
  defp apply_v1_in_doc(s, update) do
    {known, s} = Update.ds_bin(s)

    case guard_decode(fn -> {:ok, Yex.Pure.Weak.check_update!(Update.decode(update, known))} end) do
      {:ok, {structs, ds, _rest}} ->
        s = Yex.Pure.Txn.begin(s, nil, make_ref())
        s = %{s | txn: %{s.txn | local: false}}
        {:ok, s |> Update.apply(structs, ds) |> Yex.Pure.Txn.commit()}

      err ->
        {err, s}
    end
  end

  defp apply_update_v1_slow(doc, txn, update) do
    case guard_decode(fn -> {:ok, Yex.Pure.Weak.check_update!(Update.decode(update))} end) do
      {:ok, {structs, ds, _rest}} ->
        w(doc, txn, fn s ->
          s = if s.txn, do: %{s | txn: %{s.txn | local: false}}, else: s
          {:ok, Update.apply(s, structs, ds)}
        end)

      err ->
        err
    end
  end

  def apply_update_v1_dirty(doc, txn, update), do: apply_update_v1(doc, txn, update)

  def merge_updates_v1(updates) do
    guard_decode(fn -> {:ok, Update.merge_updates(updates)} end)
  end

  def merge_updates_v1_dirty(updates), do: merge_updates_v1(updates)

  def diff_update_v1(update, sv) do
    guard_decode(fn ->
      {sv, rest} = Update.decode_sv(sv)
      if rest != <<>>, do: throw("malformed state vector: trailing bytes")
      Update.decode_exact(update)
      {:ok, Update.diff_update(update, sv)}
    end)
  end

  def diff_update_v1_dirty(update, sv), do: diff_update_v1(update, sv)

  def encode_state_vector_from_update_v1(update) do
    guard_decode(fn ->
      {structs, _, _} = Update.decode_exact(update)
      {:ok, Update.encode_sv(Update.state_vector_of_decoded(structs))}
    end)
  end

  def encode_state_vector_from_update_v1_dirty(update),
    do: encode_state_vector_from_update_v1(update)

  def parse_update_meta_v1(update) do
    guard_decode(fn ->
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
    guard_decode(fn ->
      {map, rest} = Update.decode_sv(sv)
      if rest != <<>>, do: throw(:trailing_bytes)
      {:ok, map}
    end)
  end

  def decode_state_vector_dirty(sv), do: decode_state_vector(sv)

  def get_pending_update_v1(doc, txn) do
    r(doc, txn, fn s ->
      res =
        case s.pending do
          nil -> nil
          p -> Update.encode_decoded(p, %{})
        end

      {{:ok, res}, s}
    end)
  end

  def get_pending_ds_v1(doc, txn) do
    r(doc, txn, fn s ->
      res =
        case s.pending_ds do
          nil -> nil
          ds -> IO.iodata_to_binary([Lib0.var_uint(0), Update.encode_ds(ds)])
        end

      {{:ok, res}, s}
    end)
  end

  def prune_pending_v1(doc, txn) do
    w(doc, txn, fn s ->
      res =
        case {s.pending, s.pending_ds} do
          {nil, nil} -> nil
          {p, ds} -> Update.encode_decoded(p || %{}, ds || %{})
        end

      {{:ok, res}, %{s | pending: nil, pending_ds: nil}}
    end)
  end

  def normalize_number(n)
      when is_integer(n) and n >= -9_007_199_254_740_991 and n <= 9_007_199_254_740_991,
      do: n * 1.0

  def normalize_number(n), do: n

  # ------------------------------------------------------------------ update v2

  alias Yex.Pure.UpdateV2

  defp v2_to_v1!(update), do: UpdateV2.to_v1(update)

  defp with_v1(update, fun) do
    case guard_decode(fn -> {:ok, v2_to_v1!(update)} end) do
      {:ok, v1} -> fun.(v1)
      err -> err
    end
  end

  defp to_v2_result({:ok, v1}), do: {:ok, UpdateV2.from_v1(v1)}
  defp to_v2_result(other), do: other

  def encode_state_vector_v2(doc, txn) do
    r(doc, txn, fn s -> {{:ok, UpdateV2.encode_sv_framed(Store.public_sv(s))}, s} end)
  end

  defp decode_sv_v2_arg(nil), do: {:ok, %{}}

  defp decode_sv_v2_arg(bin) do
    guard_decode(fn -> {:ok, UpdateV2.decode_sv_framed(bin)} end)
  end

  def encode_state_as_update_v2(doc, txn, sv, limit) do
    with {:ok, remote} <- decode_sv_v2_arg(sv) do
      r(doc, txn, fn s ->
        if exceeds?(s, limit) do
          {:dirty, s}
        else
          {_, s} = Update.ds_bin(s, true)
          {{:ok, UpdateV2.encode_state_as_update(s, remote)}, s}
        end
      end)
    end
  end

  def encode_state_as_update_v2_dirty(doc, txn, sv),
    do: encode_state_as_update_v2(doc, txn, sv, nil)

  def apply_update_v2(%Yex.Doc{reference: ref} = doc, nil, update) do
    # one call, as apply_update_v1/3
    result =
      DocProc.raw(ref, fn s ->
        case Update.load_into_empty(s, update, :v2) do
          {:ok, s} -> {:ok, s}
          :fallback when s.txn != nil -> {:slow, s}
          :fallback -> apply_v2_in_doc(s, update)
        end
      end)

    case result do
      :slow -> apply_update_v2_slow(doc, nil, update)
      other -> other
    end
  end

  def apply_update_v2(doc, txn, update), do: apply_update_v2_slow(doc, txn, update)

  defp apply_v2_in_doc(s, update) do
    {known, s} = Update.ds_bin(s, true)

    case guard_decode(fn ->
           {:ok, Yex.Pure.Weak.check_update!(UpdateV2.decode(update, known))}
         end) do
      {:ok, {structs, ds, _rest}} ->
        s = Yex.Pure.Txn.begin(s, nil, make_ref())
        s = %{s | txn: %{s.txn | local: false}}
        {:ok, s |> Update.apply(structs, ds) |> Yex.Pure.Txn.commit()}

      err ->
        {err, s}
    end
  end

  defp apply_update_v2_slow(doc, txn, update) do
    case guard_decode(fn -> {:ok, Yex.Pure.Weak.check_update!(UpdateV2.decode(update))} end) do
      {:ok, {structs, ds, _rest}} ->
        w(doc, txn, fn s ->
          s = if s.txn, do: %{s | txn: %{s.txn | local: false}}, else: s
          {:ok, Update.apply(s, structs, ds)}
        end)

      err ->
        err
    end
  end

  def apply_update_v2_dirty(doc, txn, update), do: apply_update_v2(doc, txn, update)

  def merge_updates_v2(updates) do
    guard_decode(fn ->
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
    do: guard_decode(fn -> {:ok, UpdateV2.from_v1(update)} end)

  def convert_update_format_v1_to_v2_dirty(update), do: convert_update_format_v1_to_v2(update)

  def convert_update_format_v2_to_v1(update), do: guard_decode(fn -> {:ok, v2_to_v1!(update)} end)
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
    guard_decode(fn ->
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
    guard_decode(fn ->
      {structs, ds, _} = Update.decode(update)
      {:ok, debug_string(structs, ds)}
    end)
  end

  def update_debug_v2(update) do
    guard_decode(fn ->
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

  defp sticky_ref!(%Yex.StickyIndex{reference: ref}) when is_binary(ref) do
    Sticky.decode_v1(ref)
  catch
    _, _ -> raise ArgumentError, "argument error"
  end

  defp sticky_ref!(_), do: :erlang.error({:invalid_struct, Yex.StickyIndex})

  def sticky_index_new(%{doc: doc} = t, txn, index, assoc)
      when assoc in [:before, :after] and is_integer(index) do
    if not match?(%Yex.Text{}, t) and not match?(%Yex.Array{}, t) and
         not match?(%Yex.XmlText{}, t) and
         not match?(%Yex.XmlFragment{}, t) and not match?(%Yex.XmlElement{}, t),
       do: raise(ArgumentError, "argument error")

    sticky =
      tr(t, txn, fn s ->
        b = bid(t)
        len = Yex.Pure.Text.length(s, b)
        index = if index < 0, do: len + index, else: index
        if index < 0, do: nil, else: Sticky.at(s, b, index, assoc)
      end)

    case sticky do
      nil -> raise ArgumentError, "argument error"
      st -> %Yex.StickyIndex{doc: doc, reference: Sticky.encode_v1(st), assoc: assoc}
    end
  end

  def sticky_index_new(_, _, _, _), do: raise(ArgumentError, "argument error")

  def sticky_index_get_offset(%Yex.StickyIndex{doc: doc} = si, txn) do
    st = sticky_ref!(si)
    r(doc, txn, fn s -> {Sticky.get_offset(s, st), s} end)
  end

  def sticky_index_encode(si), do: sticky_index_encode_v1(si)
  def sticky_index_decode(doc, bin), do: sticky_index_decode_v1(doc, bin)

  def sticky_index_encode_v1(si), do: {:ok, Sticky.encode_v1(sticky_ref!(si))}
  def sticky_index_encode_v2(si), do: {:ok, Sticky.encode_v2(sticky_ref!(si))}

  def sticky_index_decode_v1(doc, bin) do
    case guard_decode(fn -> {:ok, Sticky.decode_v1(bin)} end) do
      {:ok, st} -> %Yex.StickyIndex{doc: doc, reference: Sticky.encode_v1(st), assoc: :after}
      err -> err
    end
  end

  def sticky_index_decode_v2(doc, bin) do
    case guard_decode(fn -> {:ok, Sticky.decode_v2(bin)} end) do
      {:ok, st} -> %Yex.StickyIndex{doc: doc, reference: Sticky.encode_v1(st), assoc: :after}
      err -> err
    end
  end

  def sticky_index_to_json(si), do: Sticky.to_json(sticky_ref!(si))

  def sticky_index_from_json(json, doc) do
    case Sticky.from_json(json) do
      {:ok, {_, assoc} = st} ->
        {:ok, %Yex.StickyIndex{doc: doc, reference: Sticky.encode_v1(st), assoc: assoc}}

      :error ->
        {:error, :invalid_json}
    end
  end

  def sticky_index_assoc(%Yex.StickyIndex{assoc: :before}), do: -1
  def sticky_index_assoc(%Yex.StickyIndex{assoc: :after}), do: 0

  # ------------------------------------------------------------------ snapshots

  alias Yex.Pure.Snapshot, as: Snap

  def transaction_snapshot(doc, txn) do
    bytes = r(doc, txn, fn s -> {Snap.encode(Snap.take(s)), s} end)
    {:ok, %Yex.Snapshot{doc: doc, reference: bytes}}
  end

  def snapshot_decode_v1(bytes), do: snapshot_decode(bytes, false)
  def snapshot_decode_v2(bytes), do: snapshot_decode(bytes, true)

  defp snapshot_decode(bytes, v2) do
    guard_decode(fn ->
      snap = Snap.decode(bytes, v2)
      {:ok, %Yex.Snapshot{doc: nil, reference: Snap.encode(snap)}}
    end)
  end

  def snapshot_encode_v1(ref), do: {:ok, Snap.encode(Snap.from_ref(ref))}
  def snapshot_encode_v2(ref), do: {:ok, Snap.encode(Snap.from_ref(ref), true)}

  def transaction_encode_state_from_snapshot_v1(doc, txn, ref) do
    snap = Snap.from_ref(ref)

    r(doc, txn, fn s ->
      if s.skip_gc,
        do: {{:ok, Snap.encode_state_v1(s, snap)}, s},
        else:
          {encoding_error(
             "Cannot execute this operation when document garbage collection is set"
           ), s}
    end)
  end

  def transaction_encode_state_from_snapshot_v2(doc, txn, ref) do
    case transaction_encode_state_from_snapshot_v1(doc, txn, ref) do
      {:ok, v1} -> {:ok, Yex.Pure.UpdateV2.from_v1(v1)}
      other -> other
    end
  end

  def text_to_delta_with_snapshots(t, txn, hi, lo), do: delta_with_snapshots(t, txn, hi, lo)
  def xml_text_to_delta_with_snapshots(t, txn, hi, lo), do: delta_with_snapshots(t, txn, hi, lo)

  defp delta_with_snapshots(%{doc: doc} = t, txn, hi, lo) do
    hi = hi && Snap.from_ref(hi)
    lo = lo && Snap.from_ref(lo)

    tr(t, txn, fn s ->
      unless s.skip_gc do
        raise ArgumentError,
              "garbage collection must be disabled (skip_gc: true) to read a document through a snapshot"
      end

      Yex.Pure.Text.diff_range(s, doc, bid(t), hi || Snap.take(s), lo)
    end)
  end

  # ------------------------------------------------------------------ undo manager

  alias Yex.Pure.Undo

  defp no_txn!(s) do
    if s.txn != nil,
      do:
        raise(
          Yex.TransactionAcqError,
          "Failed to acquire transaction: another transaction is in progress"
        )

    s
  end

  defp same_doc!(%Yex.Doc{reference: a}, %{doc: %Yex.Doc{reference: b}}) do
    if DocProc.proc(a) != DocProc.proc(b),
      do: raise(ArgumentError, "scope belongs to a different document")

    :ok
  end

  defp um_raw(%Yex.UndoManager{doc: doc, reference: ref}, fun),
    do: DocProc.raw(doc.reference, fn s -> fun.(Yex.Pure.Undo.adopt(s, ref), ref) end)

  def undo_manager_new(doc, scope),
    do: undo_manager_new_with_options(doc, scope, %Yex.UndoManager.Options{})

  def undo_manager_new_with_options(%Yex.Doc{} = doc, scope, options) do
    same_doc!(doc, scope)
    tracked = options.tracked_origins || []

    if Enum.any?(tracked, &is_nil/1) do
      {:error, "Invalid origin term"}
    else
      um = %Yex.UndoManager{reference: make_ref(), doc: doc}

      DocProc.raw(doc.reference, fn s ->
        s = no_txn!(s) |> ensure_alive(scope)
        s = Undo.new(s, um, bid(scope), options.capture_timeout, tracked)
        {{:ok, um}, s}
      end)
    end
  end

  def undo_manager_include_origin(um, origin) do
    if origin == nil,
      do: {:error, "Invalid origin term"},
      else: um_raw(um, fn s, ref -> {:ok, Undo.include_origin(s, ref, origin)} end)
  end

  def undo_manager_exclude_origin(um, origin) do
    if origin == nil,
      do: {:error, "Invalid origin term"},
      else: um_raw(um, fn s, ref -> {:ok, Undo.exclude_origin(s, ref, origin)} end)
  end

  def undo_manager_undo(um),
    do:
      um_raw(um, fn s, ref ->
        {changed, s} = Undo.pop(no_txn!(s), ref, true)
        {{:ok, changed}, s}
      end)

  def undo_manager_redo(um),
    do:
      um_raw(um, fn s, ref ->
        {changed, s} = Undo.pop(no_txn!(s), ref, false)
        {{:ok, changed}, s}
      end)

  def undo_manager_can_undo(um), do: um_raw(um, fn s, ref -> {Undo.get(s, ref).undo != [], s} end)
  def undo_manager_can_redo(um), do: um_raw(um, fn s, ref -> {Undo.get(s, ref).redo != [], s} end)

  def undo_manager_undo_stack_size(um),
    do: um_raw(um, fn s, ref -> {length(Undo.get(s, ref).undo), s} end)

  def undo_manager_redo_stack_size(um),
    do: um_raw(um, fn s, ref -> {length(Undo.get(s, ref).redo), s} end)

  def undo_manager_expand_scope(%Yex.UndoManager{doc: doc} = um, scope) do
    same_doc!(doc, scope)

    um_raw(um, fn s, ref ->
      s = no_txn!(s) |> ensure_alive(scope)
      {:ok, Undo.expand_scope(s, ref, bid(scope))}
    end)
  end

  def undo_manager_stop_capturing(um),
    do: um_raw(um, fn s, ref -> {:ok, Undo.stop_capturing(s, ref)} end)

  def undo_manager_clear(um), do: um_raw(um, fn s, ref -> {:ok, Undo.clear(no_txn!(s), ref)} end)

  def undo_manager_observe(%Yex.UndoManager{doc: doc} = um, pid, ref_term, metadata) do
    um_raw(um, fn s, ref ->
      id = s.next_sub

      sub = %{
        kind: :undo_manager,
        um: ref,
        pid: pid,
        ref: ref_term,
        metadata: metadata,
        buffer: nil
      }

      {%Yex.Subscription{reference: id, doc: doc},
       %{s | subs: Map.put(s.subs, id, sub), next_sub: id + 1}}
    end)
  end

  def undo_manager_get_meta(um, id) do
    um_raw(um, fn s, ref ->
      case Undo.find_item(s, ref, id) do
        nil -> {{:error, :not_found}, s}
        item -> {{:ok, item.meta}, s}
      end
    end)
  end

  def undo_manager_put_meta(um, id, value) do
    um_raw(um, fn s, ref ->
      case Undo.find_item(s, ref, id) do
        nil -> {{:error, :not_found}, s}
        _ -> {:ok, Undo.put_meta(s, ref, id, value)}
      end
    end)
  end

  # ------------------------------------------------------------------ weak links

  defp quote_range(t, txn, len_fun, index, length) do
    tr(t, txn, fn s ->
      with {i, n} <- capped(len_fun.(s), index, length),
           {:ok, prelim} <- Yex.Pure.Weak.quote(s, bid(t), i, n) do
        prelim
      else
        _ -> {:error, :out_of_bounds}
      end
    end)
  end

  def text_quote(t, txn, index, length),
    do: quote_range(t, txn, &Text.length(&1, bid(t)), index, length)

  def xml_text_quote(t, txn, index, length),
    do: quote_range(t, txn, &Text.length(&1, bid(t)), index, length)

  def array_quote(a, txn, index, length),
    do: quote_range(a, txn, &Types.list_length(&1, bid(a)), index, length)

  def map_link(m, txn, key), do: tr(m, txn, fn s -> Yex.Pure.Weak.link(s, bid(m), key) end)

  def weak_string(w, txn), do: tr(w, txn, fn s -> Yex.Pure.Weak.to_string(s, bid(w)) end)
  def weak_unquote(w, txn), do: tr(w, txn, fn s -> Yex.Pure.Weak.unquote(s, w.doc, bid(w)) end)
  def weak_deref(w, txn), do: tr(w, txn, fn s -> Yex.Pure.Weak.deref(s, w.doc, bid(w)) end)
  def weak_as_prelim(w, txn), do: tr(w, txn, fn s -> Yex.Pure.Weak.as_prelim(s, bid(w)) end)

  # ------------------------------------------------------------------ json path

  def transaction_json_path_all(doc, txn, path) do
    case Yex.Pure.JsonPath.parse(path) do
      {:ok, tokens} -> r(doc, txn, fn s -> {{:ok, Yex.Pure.JsonPath.eval(s, doc, tokens)}, s} end)
      {:error, msg} -> {:error, {:invalid_json_path, msg}}
    end
  end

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
