defmodule Yex.YjsScenario do
  @moduledoc false
  # Runs the random scenarios of Yex.YrsScenario on the real Yjs (test/support/yjs/replay.js)
  # and on this implementation, and compares what both did step by step: contents, events,
  # update messages, encoded updates, state vectors, pending updates, undo stack sizes,
  # sticky indexes and the update functions.
  alias Yex.Pure.{Update, UpdateV2}
  alias Yex.Yjs

  @script Path.expand("yjs/replay.js", __DIR__)
  @external_resource @script
  @code File.read!(@script)

  @doc "Returns :ok or {:mismatch, step, op, yjs, y_ex}."
  def compare(bridge, config, ops, have) do
    Process.put(:undo?, Enum.any?(config.undo, & &1))
    want = Yjs.eval!(bridge, @code, %{config: wire(config), ops: Enum.map(ops, &wire_op/1)})

    [ops, want, have]
    |> Enum.zip()
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {{op, want, have}, i} ->
      want = from_yjs(op, want)
      have = from_yex(op, have)
      if want != have, do: {:mismatch, i, op, want, have}
    end)
  end

  ## Operations for Yjs

  @types [:y_text, :y_array, :y_map, :y_xml_text, :y_xml_el]

  defp wire_op(v) when is_tuple(v) and elem(v, 0) in @types,
    do: ["$type" | v |> Tuple.to_list() |> Enum.map(&wire_op/1)]

  defp wire_op(v) when is_tuple(v), do: v |> Tuple.to_list() |> Enum.map(&wire_op/1)
  defp wire_op(v) when is_list(v), do: Enum.map(v, &wire_op/1)
  defp wire_op(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, wire_op(x)} end)
  defp wire_op(v), do: v

  ## One form for the observations of both: tuples as lists, atoms and keys as strings

  defp wire({:ok, v}), do: wire(v)
  defp wire(v) when is_tuple(v), do: v |> Tuple.to_list() |> wire()
  defp wire(v) when is_list(v), do: Enum.map(v, &wire/1)
  defp wire(v) when is_struct(v), do: inspect(v)
  defp wire(v) when is_map(v), do: Map.new(v, fn {k, x} -> {to_string(k), wire(x)} end)
  defp wire(v) when is_atom(v) and v not in [nil, true, false], do: atom(v)
  defp wire(v), do: v

  defp atom(v) do
    case Atom.to_string(v) do
      "Elixir.Yex." <> name -> name
      name -> name
    end
  end

  defp from_yjs(_op, %{"raised" => message}), do: %{"raised" => message}

  defp from_yjs(op, %{"docs" => docs, "checks" => checks}) do
    docs = docs |> Enum.with_index() |> Map.new(fn {d, i} -> {i, d} end)
    checks = checks |> Enum.with_index() |> Map.new(fn {c, i} -> {i, c} end)
    check(op, docs, checks)
  end

  defp from_yjs({:send, _, _, ver}, %{"held" => held, "up" => up}),
    do: %{"held" => held, "up" => canon(up, ver)}

  defp from_yjs(_op, %{"events" => events, "updates" => updates} = o),
    do: effects(events, updates, o["sizes"])

  defp from_yjs(_op, other), do: other

  defp from_yex(op, {:check, docs, checks}) do
    docs = Map.new(docs, fn {i, d} -> {i, wire(Map.delete(d, :xml))} end)
    check(op, docs, Map.new(checks, fn {i, c} -> {i, wire(c)} end))
  end

  defp from_yex({:send, _, _, ver}, {:send, held, up}),
    do: %{"held" => wire(held), "up" => canon(up, ver)}

  defp from_yex(_op, {:undo, _r, sizes, e}), do: from_effects(e, sizes)
  defp from_yex(_op, {kind, _r, e}) when kind in [:edit, :deliver], do: from_effects(e, nil)
  defp from_yex(_op, {:sticky_new, {:ok, s}}), do: %{"sticky" => s}
  defp from_yex(_op, {:sticky_new, s}), do: %{"sticky" => s}
  defp from_yex(_op, {:sticky_get, {:ok, %{index: i}}}), do: %{"index" => i}
  defp from_yex(_op, {:sticky_get, :error}), do: %{"index" => nil}
  defp from_yex(_op, other), do: wire(other)

  defp from_effects(%{events: events, updates: updates}, sizes) do
    updates = Enum.map(updates, fn {i, {u, o}} -> [i, u, wire(o)] end)
    effects(wire(events), updates, wire(sizes))
  end

  defp effects(events, updates, sizes) do
    %{
      # the changed types of a transaction come in no set order here
      "events" =>
        events |> Enum.map(fn [i, n, o, evs] -> [i, n, o, Enum.sort(evs)] end) |> Enum.sort(),
      "updates" => Enum.map(updates, fn [i, u, o] -> [i, canon(u, :v1), o] end),
      "sizes" => sizes
    }
  end

  defp check(_op, docs, checks) do
    docs =
      Map.new(docs, fn {i, d} ->
        {i,
         %{
           d
           | "v1" => canon(d["v1"], :v1),
             "v2" => canon(d["v2"], :v2),
             "pending" => canon(d["pending"], :v1)
         }}
      end)

    checks =
      Map.new(checks, fn
        {i, nil} ->
          {i, nil}

        {i, c} ->
          {i,
           %{
             c
             | "merged" => canon(c["merged"], :v1),
               "v2" => canon(c["v2"], :v2),
               "back" => canon(c["back"], :v1),
               "diff" => diff(canon(c["diff"], :v1))
           }}
      end)

    %{"docs" => docs, "checks" => checks}
  end

  # (cut from an update: its delete set no longer tells which structs it covered)
  defp diff({clients, ds}), do: {clients, if(Process.get(:undo?, false), do: nil, else: ds)}

  # What an update holds, with mergeable neighbours joined: where structs are cut depends
  # on when they were looked up. With an undo manager (`undo?`), Yjs keeps in the document
  # what the manager may bring back, and Yex.UndoManager in its own stack, letting the
  # document collect it: what an update's own delete set covers is compared as dead ranges.
  defp canon(update, ver) when is_binary(update) do
    undo? = Process.get(:undo?, false)

    {clients, ds, _} =
      case ver do
        :v1 -> Update.decode(update)
        :v2 -> UpdateV2.decode(update)
      end

    clients =
      Map.new(clients, fn {c, structs} ->
        structs = Enum.sort_by(structs, & &1.id)
        {c, structs |> Enum.map(&bury(&1, undo?, Map.get(ds, c, []))) |> joined(c)}
      end)

    {clients, ds} |> count_collected(undo?) |> numbers()
  end

  defp canon(other, _ver), do: other

  defp bury(%{id: id, len: len} = st, undo?, deleted),
    do: if(undo? and dead?(st, deleted), do: %{kind: :gc, id: id, len: len}, else: st)

  defp joined(structs, c) do
    structs
    |> Enum.reduce([], fn
      r, [l | acc] -> join(l, r, c, acc)
      r, [] -> [r]
    end)
    |> Enum.reverse()
  end

  # A struct that arrives inside a deleted type is deleted in turn when the type is still
  # there (kept for an undo manager), but collected without a mention when it is not
  defp count_collected({clients, ds}, true) do
    collected =
      for {c, structs} <- clients, %{kind: :gc, id: {_, k}, len: l} <- structs, do: {c, {k, l}}

    ds =
      Enum.reduce(collected, ds, fn {c, r}, ds -> Map.update(ds, c, [r], &[r | &1]) end)

    {clients, Yex.Pure.Store.normalize_ds(ds)}
  end

  defp count_collected(update, _undo?), do: update

  # Yjs writes an integer past 32 bits as a float, y_ex as a BigInt
  defp numbers(v) when is_float(v) and trunc(v) == v, do: trunc(v)
  defp numbers(v) when is_list(v), do: Enum.map(v, &numbers/1)
  defp numbers(v) when is_tuple(v), do: v |> Tuple.to_list() |> numbers() |> List.to_tuple()

  defp numbers(v) when is_map(v) and not is_struct(v),
    do: Map.new(v, fn {k, x} -> {k, numbers(x)} end)

  defp numbers(v), do: v

  defp dead?(%{kind: :gc}, _deleted), do: true
  defp dead?(%{kind: :skip}, _deleted), do: false

  defp dead?(%{id: {_, k}, len: l}, deleted),
    do: Enum.any?(deleted, fn {dk, dl} -> dk <= k and k + l <= dk + dl end)

  defp join(%{kind: :gc, id: {_, lk}, len: ll} = l, %{kind: :gc, id: {_, rk}, len: rl}, _c, acc)
       when lk + ll == rk,
       do: [%{l | len: ll + rl} | acc]

  defp join(%{kind: :item, id: {_, lk}, len: ll} = l, %{kind: :item, id: {_, rk}} = r, c, acc)
       when lk + ll == rk do
    if r.origin == {c, lk + ll - 1} and r.right_origin == l.right_origin do
      case {l.content, r.content} do
        {{:string, a}, {:string, b}} -> [%{l | len: ll + r.len, content: {:string, a <> b}} | acc]
        {{:any, a}, {:any, b}} -> [%{l | len: ll + r.len, content: {:any, a ++ b}} | acc]
        {{:deleted}, {:deleted}} -> [%{l | len: ll + r.len} | acc]
        _ -> [r, l | acc]
      end
    else
      [r, l | acc]
    end
  end

  defp join(l, r, _c, acc), do: [r, l | acc]
end
