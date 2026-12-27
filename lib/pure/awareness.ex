defmodule Yex.Pure.Awareness do
  @moduledoc false
  # Port of yrs sync::Awareness. One process per awareness instance; like a document's (see
  # `Yex.Pure.DocProc`) it stops when its last handle is garbage collected.
  use GenServer
  alias Yex.Pure.{DocProc, Guard, Json, Lib0, Types}

  @doc "Starts the process; returns the reference of its handles."
  def start(client_id, doc) do
    ref = make_ref()
    {:ok, pid} = GenServer.start(__MODULE__, {client_id, doc, self(), ref})
    receive do: ({^ref, guard} -> {:yex_awareness, pid, guard})
  end

  def call({:yex_awareness, pid, _guard} = ref, fun) do
    case GenServer.call(pid, {:run, ref, fun}, :infinity) do
      {:ok, r} -> r
      {:raise, kind, reason, st} -> :erlang.raise(kind, reason, st)
    end
  end

  @impl true
  def init({client_id, doc, starter, ref}) do
    send(starter, {ref, Guard.new(self(), {:released, :awareness})})
    {:ok, %{new_state(client_id) | doc: doc}, DocProc.pause()}
  end

  @doc false
  # The state of an awareness held as a value, outside a process (Yex.LocalDocServer).
  def new_state(client_id),
    do: %{client_id: client_id, doc: nil, states: %{}, subs: %{}, next: 1}

  @impl true
  def handle_info({:released, :awareness}, st), do: {:stop, :normal, st}

  def handle_info({:released, {:sub, id}}, st),
    do: {:noreply, %{st | subs: Map.delete(st.subs, id)}, :hibernate}

  def handle_info(:timeout, st), do: {:noreply, st, DocProc.paused()}
  def handle_info(_, st), do: {:noreply, st, DocProc.pause()}

  @impl true
  def handle_call({:run, _ref, fun}, {pid, _}, st) do
    Process.put(:yex_pure_caller, pid)

    try do
      {r, st2} = fun.(st)
      {:reply, {:ok, r}, st2, DocProc.pause()}
    rescue
      e -> {:reply, {:raise, :error, e, __STACKTRACE__}, st, DocProc.pause()}
    catch
      k, r -> {:reply, {:raise, k, r, __STACKTRACE__}, st, DocProc.pause()}
    end
  end

  defp now, do: System.system_time(:millisecond)

  # ---- operations on the state map

  def set_local(st, json) do
    id = st.client_id

    {prev, states} =
      case st.states do
        %{^id => {clock, _ts, data}} -> {data, Map.put(st.states, id, {clock + 1, now(), json})}
        _ -> {nil, Map.put(st.states, id, {1, now(), json})}
      end

    st = %{st | states: states}

    {added, updated, changed} =
      case prev do
        nil -> {[id], [], []}
        p -> {[], [id], if(p != json, do: [id], else: [])}
      end

    notify(st, added, changed, updated, [], nil)
  end

  def remove_state(st, id) do
    {removed?, states} =
      case st.states do
        %{^id => {clock, ts, _}} -> {true, Map.put(st.states, id, {clock + 1, ts, nil})}
        _ -> {false, Map.put(st.states, id, {1, now(), nil})}
      end

    st = %{st | states: states}

    if removed? or has_subs?(st, :awareness_change) do
      deliver_all(st, :awareness_change, %{added: [], updated: [], removed: [id]}, nil)

      if removed? or has_subs?(st, :awareness_update),
        do: deliver_all(st, :awareness_update, %{added: [], updated: [], removed: [id]}, nil)
    end

    st
  end

  defp has_subs?(st, kind), do: Enum.any?(st.subs, fn {_, s} -> s.kind == kind end)

  defp notify(st, added, changed, updated, removed, origin) do
    if added != [] or changed != [] or removed != [] do
      deliver_all(
        st,
        :awareness_change,
        %{added: added, updated: changed, removed: removed},
        origin
      )
    end

    if added != [] or updated != [] or removed != [] do
      deliver_all(
        st,
        :awareness_update,
        %{added: added, updated: updated, removed: removed},
        origin
      )
    end

    st
  end

  defp deliver_all(st, kind, summary, origin) do
    st.subs
    |> Enum.filter(fn {_, s} -> s.kind == kind end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.each(fn {_, s} -> DocProc.deliver(s, {kind, summary, origin, s.metadata}) end)
  end

  def encode_update(st, clients) do
    clients = clients || for {id, {_, _, d}} <- st.states, d != nil, do: id

    entries =
      Enum.map(clients, fn id ->
        case Map.get(st.states, id) do
          nil -> throw({:client_not_found, id})
          {clock, _, data} -> {id, clock, data || "null"}
        end
      end)

    IO.iodata_to_binary([
      Lib0.var_uint(length(entries)),
      Enum.map(entries, fn {id, clock, json} ->
        [Lib0.var_uint(id), Lib0.var_uint(clock), Lib0.var_string(json)]
      end)
    ])
  end

  def decode_update(bin) do
    {n, rest} = Lib0.read_var_uint(bin)

    {entries, _rest} = Lib0.read_n(rest, n, &decode_entry/1)
    entries
  end

  # a state that is no JSON is refused, as by Yjs: other clients could not read it either
  defp decode_entry(bin) do
    {id, rest} = Lib0.read_var_uint(bin)
    if id > 9_007_199_254_740_991, do: throw(:invalid_client_id)
    {clock, rest} = Lib0.read_var_uint(rest)
    {json, rest} = Lib0.read_var_string(rest)

    unless Json.valid?(json),
      do: throw(if String.valid?(json), do: :invalid_json, else: :invalid_utf8)

    {{id, clock, json}, rest}
  end

  def apply_update(st, entries, origin) do
    {st, change, update} = apply_entries(st, entries)
    if change, do: deliver_all(st, :awareness_change, change, origin)
    if update, do: deliver_all(st, :awareness_update, update, origin)
    st
  end

  @doc false
  # The state after `entries`, with the summaries of the change and of the update, each nil
  # when there is none to report.
  def apply_entries(st, entries) do
    t = now()

    {kinds, st} = Enum.map_reduce(entries, st, &apply_entry(&1, &2, t))
    added = clients(kinds, [:added])
    removed = clients(kinds, [:removed])
    changed = clients(kinds, [:changed])
    updated = clients(kinds, [:changed, :updated])
    {st, summary(added, changed, removed), summary(added, updated, removed)}
  end

  defp clients(kinds, wanted), do: for({kind, id} <- kinds, kind in wanted, do: id)

  defp summary([], [], []), do: nil
  defp summary(added, updated, removed), do: %{added: added, updated: updated, removed: removed}

  # `{{what it did to the client, client}, state}`
  defp apply_entry({id, clock, json}, st, t) do
    new = if json == "null", do: nil, else: json

    case st.states do
      %{^id => old} ->
        if newer?(clock, new, old),
          do: replace_entry(st, id, clock, new, old, t),
          else: {{:ignored, id}, st}

      _ ->
        kind = if new == nil, do: :ignored, else: :added
        {{kind, id}, put_entry(st, id, {clock, t, new})}
    end
  end

  # (a removal counts at the clock of the state it removes)
  defp newer?(clock, nil, {clock, _ts, data}), do: data != nil
  defp newer?(clock, _new, {old_clock, _ts, _data}), do: clock > old_clock

  # our own state is not for others to remove
  defp replace_entry(%{client_id: id} = st, id, clock, nil, {_, _, data}, t) when data != nil,
    do: {{:ignored, id}, put_entry(st, id, {clock + 1, t, data})}

  defp replace_entry(st, id, clock, nil, _old, t),
    do: {{:removed, id}, put_entry(st, id, {clock, t, nil})}

  defp replace_entry(st, id, clock, new, {_, _, data}, t) do
    kind = if data != nil and data != new, do: :changed, else: :updated
    {{kind, id}, put_entry(st, id, {clock, t, new})}
  end

  defp put_entry(st, id, entry), do: %{st | states: Map.put(st.states, id, entry)}

  def states(st) do
    for {id, {_, _, d}} <- st.states, d != nil, into: %{} do
      {id, d |> decode_json() |> Types.out_any()}
    end
  end

  def decode_json(s) do
    {:ok, value} = Json.parse(s)
    value
  end

  def encode_json(v), do: Json.encode!(to_json(v))
  defp to_json({:buffer, b}), do: :binary.bin_to_list(b)
  defp to_json(:undefined), do: nil
  defp to_json(l) when is_list(l), do: Enum.map(l, &to_json/1)
  defp to_json(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, to_json(v)} end)
  defp to_json(v), do: v
end
