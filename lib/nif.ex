defmodule Yex.Nif do
  @moduledoc false
  # Pure Elixir replacement of the former Rust NIF. Same function names and arities, so
  # the public modules keep calling `Yex.Nif.*`. Functions that are not implemented yet
  # raise `Yex.Pure.NotImplementedError` (see the bottom of the module).

  alias Yex.Pure.{DocProc, Store, Types, Text, Update, Lib0}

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
          {_, %{deleted: true}} -> raise Yex.DeletedSharedTypeError, deleted_msg(t)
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

  defp encoding_error(msg), do: {:error, {:encoding_exception, msg}}

  defp guard_decode(fun) do
    fun.()
  rescue
    e in [MatchError, FunctionClauseError, CaseClauseError, ArgumentError] ->
      encoding_error(Exception.message(e))
  catch
    :throw, reason -> encoding_error(inspect(reason))
  end

  # ------------------------------------------------------------------ doc

  def doc_new() do
    new_doc(%{client_id: :rand.uniform(4_294_967_295), guid: uuid()})
  end

  def doc_with_options(%Yex.Doc.Options{} = o) do
    client_id =
      case o.client_id do
        nil -> :rand.uniform(4_294_967_295)
        c when is_integer(c) and c >= 0 and c <= @max_client_id -> c
        _ -> raise ArgumentError, "client_id must be in 0..9007199254740991"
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
  def doc_should_load(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.should_load, s} end)
  def doc_offset_kind(%Yex.Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s.offset_kind, s} end)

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
    do: subscribe(doc, txn, :subdocs, pid, metadata, nil)

  def doc_monitor_transaction_cleanup(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :transaction_cleanup, pid, metadata, nil)

  def doc_monitor_destroy(doc, txn, pid, metadata),
    do: subscribe(doc, txn, :destroy, pid, metadata, nil)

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
      subscribe_read(doc, txn, t, :observe_deep, pid, metadata, %{target: bid(t), ref: ref, doc: doc})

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

  def text_insert_embed(t, txn, index, embed), do: text_insert_embed_with_attributes(t, txn, index, embed, %{})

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
  def text_to_string(t, txn), do: tr(t, txn, fn s -> Text.to_string(s, bid(t)) end)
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

  def array_to_json(a, txn, _limit), do: tr(a, txn, fn s -> Types.to_json(s, bid(a)) end)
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

  def map_clear(m, txn, _limit) do
    tw(m, txn, fn s ->
      s =
        Types.map_entries(s, bid(m))
        |> Enum.reduce(s, fn {_k, it}, s -> Store.delete(s, it.id) end)

      {:ok, s}
    end)
  end

  def map_clear_dirty(m, txn), do: map_clear(m, txn, nil)

  def map_to_map(m, txn) do
    tr(m, txn, fn s ->
      Types.map_entries(s, bid(m)) |> Map.new(fn {k, it} -> {k, Types.item_value(s, m.doc, it)} end)
    end)
  end

  def map_keys(m, txn), do: tr(m, txn, fn s -> Types.map_entries(s, bid(m)) |> Enum.map(&elem(&1, 0)) end)

  def map_values(m, txn) do
    tr(m, txn, fn s -> Types.map_entries(s, bid(m)) |> Enum.map(fn {_, it} -> Types.item_value(s, m.doc, it) end) end)
  end

  def map_to_json(m, txn, _limit), do: tr(m, txn, fn s -> Types.to_json(s, bid(m)) end)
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
            Store.branch(s, bid) != nil and match?(%{deleted: false}, Store.get_item(s, id))
        end

      {alive, s}
    end)
  end

  def shared_type_resolve(doc, txn, branch_id) do
    r(doc, txn, fn s ->
      bid =
        case branch_id do
          {:root, name} -> {:root, name}
          {:nested, c, k} -> {:item, {c, k}}
        end

      res =
        case {Store.branch(s, bid), bid} do
          {nil, {:item, {c, k}}} ->
            if Store.get_state(s, c) > k, do: {:error, :deleted}, else: {:error, :not_found}

          {nil, _} ->
            {:error, :not_found}

          {%{kind: :undefined}, {:root, _}} ->
            {:error, :untyped}

          {%{item: iid} = b, _} ->
            cond do
              iid != nil and Store.get_item(s, iid).deleted -> {:error, :deleted}
              b.kind in [:undefined, :xml_hook] -> {:error, :unsupported}
              true -> {:ok, Types.out_type(s, doc, bid)}
            end
        end

      {res, s}
    end)
  end

  # ------------------------------------------------------------------ encoding / updates

  def encode_state_vector_v1(doc, txn) do
    r(doc, txn, fn s -> {{:ok, Update.encode_sv(s.sv)}, s} end)
  end

  def encode_state_as_update_v1(doc, txn, sv, _limit) do
    with {:ok, remote} <- decode_sv_arg(sv) do
      r(doc, txn, fn s -> {{:ok, Update.encode_state_as_update(s, remote)}, s} end)
    end
  end

  def encode_state_as_update_v1_dirty(doc, txn, sv), do: encode_state_as_update_v1(doc, txn, sv, nil)

  defp decode_sv_arg(nil), do: {:ok, %{}}

  defp decode_sv_arg(bin) do
    guard_decode(fn ->
      {sv, _} = Update.decode_sv(bin)
      {:ok, sv}
    end)
  end

  def encode_diff_and_state_vector_v1(doc, txn, sv, _limit) do
    with {:ok, remote} <- decode_sv_arg(sv) do
      r(doc, txn, fn s ->
        {{:ok, Update.encode_state_as_update(s, remote), Update.encode_sv(s.sv)}, s}
      end)
    end
  end

  def encode_diff_and_state_vector_v1_dirty(doc, txn, sv),
    do: encode_diff_and_state_vector_v1(doc, txn, sv, nil)

  def apply_update_v1(doc, txn, update) do
    case guard_decode(fn -> {:ok, Update.decode(update)} end) do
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
      {sv, _} = Update.decode_sv(sv)
      {:ok, Update.diff_update(update, sv)}
    end)
  end

  def diff_update_v1_dirty(update, sv), do: diff_update_v1(update, sv)

  def encode_state_vector_from_update_v1(update) do
    guard_decode(fn ->
      {structs, _, _} = Update.decode(update)
      {:ok, Update.encode_sv(Update.state_vector_of_decoded(structs))}
    end)
  end

  def encode_state_vector_from_update_v1_dirty(update), do: encode_state_vector_from_update_v1(update)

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

  def normalize_number(n) when is_integer(n) and n >= -9_007_199_254_740_991 and n <= 9_007_199_254_740_991,
    do: n * 1.0

  def normalize_number(n), do: n

  # ------------------------------------------------------------------ not implemented yet

  @all_nifs File.read!(Path.join(__DIR__, "pure/nif_defs.txt"))
            |> String.split("\n", trim: true)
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
  def message(%{function: f}), do: "Yex.Nif.#{f} is not implemented in the pure Elixir backend yet"

  @spec raise!(String.t()) :: term()
  def raise!(f), do: raise(__MODULE__, function: f)
end
