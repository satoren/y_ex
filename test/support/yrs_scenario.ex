defmodule Yex.YrsScenario do
  @moduledoc false
  # Random scenarios that run through the public Yex API, recorded on the Rust (yrs) build
  # and replayed on this implementation (see test/yrs_compat_test.exs).
  #
  # Only the public API is used, so this file also compiles against the yrs build of y_ex.
  # A scenario is a list of operations made of plain data (no references). Running an
  # operation gives an observation, also plain data: what the call returned, the events
  # and update messages it caused, and every few steps the whole state of every document
  # (contents, encoded updates v1/v2, state vector, pending updates).
  #
  # `generate/2` picks each operation from the current documents, runs it and records it;
  # `replay/2` runs recorded operations. Both go through `exec/2`.

  alias Yex.{Doc, Text, Array, XmlFragment, XmlElement, XmlText, StickyIndex, UndoManager}

  @roots [{"t", :text}, {"a", :array}, {"m", :map}, {"x", :xml_frag}]
  @strings ["a", "bc", "def", "héllo", "日本語", "x😀y", "🎉", " ", "\n", "Q"]
  @keys ["k1", "k2", "k3", "k4", "αβ"]

  ## Running

  @doc "Sets up the documents of a scenario. `config` is plain data."
  def setup(config) do
    docs =
      for {id, i} <- Enum.with_index(config.client_ids), into: %{} do
        opts = %Doc.Options{
          client_id: id,
          offset_kind: config.offset_kind,
          skip_gc: config.skip_gc
        }

        doc = Doc.with_options(opts)

        for {name, kind} <- @roots, do: root(doc, name, kind)

        refs =
          for {name, kind} <- @roots do
            {name, Yex.SharedType.observe_deep(root(doc, name, kind))}
          end

        {:ok, _} = Doc.monitor_update_v1(doc, metadata: {:doc, i})

        um = undo_manager(doc, Enum.at(config.undo, i))

        {i, %{doc: doc, refs: Map.new(refs, fn {n, r} -> {r, n} end), um: um}}
      end

    %{
      docs: docs,
      queue: [],
      stickies: [],
      updates: Map.new(docs, fn {i, _} -> {i, []} end),
      step: 0,
      plan: nil
    }
  end

  # `plan` (this implementation only): step => the contents that undo step created, in
  # the order yrs created them (see compare/3)
  def replay(config, ops, plan \\ %{}) do
    st = Map.put(setup(config), :plan, plan)

    {_, obs} =
      ops
      |> Enum.with_index()
      |> Enum.reduce({st, []}, fn {op, i}, {st, acc} ->
        {st, o} = exec(%{st | step: i}, op)
        {st, [o | acc]}
      end)

    Enum.reverse(obs)
  end

  def generate(config, seed) do
    rand = :rand.seed_s(:exsss, {seed, seed * 7 + 1, seed * 13 + 2})
    st = setup(config)

    {_, _, ops, obs} =
      Enum.reduce(1..config.steps, {st, rand, [], []}, fn step, {st, rand, ops, obs} ->
        {op, rand} =
          if rem(step, config.check_every) == 0 or step == config.steps,
            do: {{:check}, rand},
            else: gen_op(st, config, rand)

        {st, o} = exec(st, op)
        {st, rand, [op | ops], [o | obs]}
      end)

    {Enum.reverse(ops), Enum.reverse(obs)}
  end

  ## Operations

  def exec(st, {:check}) do
    {st, {:check, Map.new(st.docs, fn {i, d} -> {i, snapshot(d.doc)} end), update_checks(st)}}
  end

  def exec(st, {:send, from, to, ver}) do
    {sv, up} =
      case ver do
        :v1 ->
          sv = ok(Yex.encode_state_vector_v1(st.docs[to].doc))
          {sv, ok(Yex.encode_state_as_update_v1(st.docs[from].doc, sv))}

        :v2 ->
          sv = ok(Yex.encode_state_vector_v2(st.docs[to].doc))
          {sv, ok(Yex.encode_state_as_update_v2(st.docs[from].doc, sv))}
      end

    # yrs writes a state vector in hash map order: compare what it holds
    _ = sv
    held = Yex.decode_state_vector(ok(Yex.encode_state_vector_v1(st.docs[to].doc)))
    {%{st | queue: st.queue ++ [{to, ver, up}]}, {:send, held, up}}
  end

  def exec(st, {:deliver, k}) do
    {{to, ver, up}, queue} = List.pop_at(st.queue, k)
    doc = st.docs[to].doc

    r =
      case ver do
        :v1 -> Yex.apply_update_v1(doc, up)
        :v2 -> Yex.apply_update_v2(doc, up)
      end

    st = %{st | queue: queue}
    {st, effects} = drain(st)
    {st, {:deliver, plain(r), effects}}
  end

  def exec(st, {:undo, i, what}) do
    um = st.docs[i].um

    r =
      with_redo_order(st, st.docs[i].doc, fn ->
        case what do
          :undo -> UndoManager.undo(um)
          :redo -> UndoManager.redo(um)
          :stop -> UndoManager.stop_capturing(um)
          :clear -> UndoManager.clear(um)
        end
      end)

    {st, effects} = drain(st)
    sizes = {UndoManager.undo_stack_size(um), UndoManager.redo_stack_size(um)}
    {st, {:undo, plain(r), sizes, effects}}
  end

  def exec(st, {:sticky_new, i, path, index, assoc}) do
    doc = st.docs[i].doc

    case StickyIndex.new(resolve(doc, path), index, assoc) do
      %StickyIndex{} = s ->
        {%{st | stickies: st.stickies ++ [{i, s}]}, {:sticky_new, plain(StickyIndex.encode(s))}}

      other ->
        {st, {:sticky_new, plain(other)}}
    end
  end

  def exec(st, {:sticky_get, k}) do
    {_i, s} = Enum.at(st.stickies, k)
    {st, {:sticky_get, plain(StickyIndex.get_offset(s))}}
  end

  def exec(st, {:edit, i, origin, edits}) do
    doc = st.docs[i].doc

    r =
      case {origin, edits} do
        {:none, [e]} ->
          [edit(doc, e)]

        {origin, edits} ->
          origin = if origin == :none, do: nil, else: origin

          Doc.transaction(doc, origin, fn ->
            Enum.map(edits, &edit(doc, &1))
          end)
      end

    {st, effects} = drain(st)
    {st, {:edit, plain(r), effects}}
  end

  defp edit(doc, e) do
    do_edit(doc, e)
  rescue
    err -> {:raised, err.__struct__}
  end

  defp undo_manager(_doc, nil), do: nil

  defp undo_manager(doc, mode) do
    [first | others] = for name <- ["t", "a", "m"], do: root(doc, name, kind_of(name))
    options = %UndoManager.Options{capture_timeout: 0}
    {:ok, um} = UndoManager.new_with_options(doc, first, options)
    for s <- others, do: UndoManager.expand_scope(um, s)
    if mode == :tracked, do: UndoManager.include_origin(um, :me)
    um
  end

  defp do_edit(doc, e) do
    [op, path | args] = Tuple.to_list(e)
    t = resolve(doc, path)

    case t do
      %Array{} -> edit_value(t, op, args)
      %Yex.Map{} -> edit_value(t, op, args)
      %type{} when type in [Text, XmlText] -> edit_text(type, t, op, args)
      %type{} -> edit_xml(type, t, op, args)
    end
  end

  defp edit_value(t, op, args) do
    case {op, args} do
      {:array_insert, [i, v]} -> Array.insert(t, i, value(v))
      {:array_insert_list, [i, vs]} -> Array.insert_list(t, i, Enum.map(vs, &value/1))
      {:array_delete, [i, l]} -> Array.delete_range(t, i, l)
      {:map_set, [k, v]} -> Yex.Map.set(t, k, value(v))
      {:map_delete, [k]} -> Yex.Map.delete(t, k)
    end
  end

  defp edit_text(mod, t, op, args) do
    case {op, args} do
      {:text_insert, [i, s, nil]} -> mod.insert(t, i, s)
      {:text_insert, [i, s, attrs]} -> mod.insert(t, i, s, attrs)
      {:text_embed, [i, e]} -> mod.insert_embed(t, i, e)
      {:text_delete, [i, l]} -> mod.delete(t, i, l)
      {:text_format, [i, l, attrs]} -> mod.format(t, i, l, attrs)
      {:text_delta, [delta]} -> mod.apply_delta(t, delta)
    end
  end

  defp edit_xml(mod, t, op, args) do
    case {op, args} do
      {:xml_insert, [i, v]} -> mod.insert(t, i, value(v))
      {:xml_delete, [i, l]} -> mod.delete(t, i, l)
      {:xml_attr, [k, nil]} -> mod.remove_attribute(t, k)
      {:xml_attr, [k, v]} -> mod.insert_attribute(t, k, v)
    end
  end

  defp text_mod(%Text{}), do: Text
  defp text_mod(%XmlText{}), do: XmlText

  # values are plain data; a tagged tuple asks for a new shared type
  defp value({:y_text, s}), do: Yex.TextPrelim.from(s)
  defp value({:y_array, vs}), do: Yex.ArrayPrelim.from(Enum.map(vs, &value/1))
  defp value({:y_map, m}), do: Yex.MapPrelim.from(Map.new(m, fn {k, v} -> {k, value(v)} end))
  defp value({:y_xml_text, s}), do: Yex.XmlTextPrelim.from(s)

  defp value({:y_xml_el, tag, children}),
    do: Yex.XmlElementPrelim.new(tag, Enum.map(children, &value/1))

  defp value(v), do: v

  defp ok({:ok, v}), do: v
  defp ok(v), do: v

  ## Paths to shared types: [root name | array indexes, map keys]

  defp kind_of(name), do: :proplists.get_value(name, @roots)

  defp root(doc, name, :text), do: Doc.get_text(doc, name)
  defp root(doc, name, :array), do: Doc.get_array(doc, name)
  defp root(doc, name, :map), do: Doc.get_map(doc, name)
  defp root(doc, name, :xml_frag), do: Doc.get_xml_fragment(doc, name)

  def resolve(doc, [name | steps]) do
    Enum.reduce(steps, root(doc, name, kind_of(name)), fn step, t ->
      {:ok, child} =
        case t do
          %Array{} -> Array.fetch(t, step)
          %Yex.Map{} -> Yex.Map.fetch(t, step)
          %XmlFragment{} -> XmlFragment.fetch(t, step)
          %XmlElement{} -> XmlElement.fetch(t, step)
        end

      child
    end)
  end

  # every shared type of a document with its path, for picking operations
  defp types(doc) do
    Enum.flat_map(@roots, fn {name, kind} -> walk(root(doc, name, kind), [name]) end)
  end

  defp walk(t, path) do
    children =
      case t do
        %Array{} ->
          t |> Array.to_list() |> Enum.with_index() |> Enum.map(fn {v, i} -> {i, v} end)

        %Yex.Map{} ->
          t |> Yex.Map.to_map() |> Enum.sort()

        %XmlFragment{} ->
          t |> XmlFragment.children() |> Enum.with_index() |> Enum.map(fn {v, i} -> {i, v} end)

        %XmlElement{} ->
          t |> XmlElement.children() |> Enum.with_index() |> Enum.map(fn {v, i} -> {i, v} end)

        _ ->
          []
      end

    [
      {path, t}
      | Enum.flat_map(children, fn {k, v} -> if shared?(v), do: walk(v, path ++ [k]), else: [] end)
    ]
  end

  defp shared?(v), do: is_struct(v) and match?(%{doc: %Doc{}}, v)

  ## Observations

  @doc """
  An observation without what yrs leaves to hash map order: which changed type's observers
  run first, the order of the events one deep observer gets, and the order of XML
  attributes in a string.
  """
  def normalize({:check, docs, checks}) do
    # yrs writes XML attributes in hash map order: `roots` has them as a map
    {:check, Map.new(docs, fn {i, snap} -> {i, Map.delete(snap, :xml)} end), checks}
  end

  def normalize(obs) when is_tuple(obs) do
    obs |> Tuple.to_list() |> Enum.map(&normalize/1) |> List.to_tuple()
  end

  def normalize(%{events: events, updates: updates}) do
    events = events |> Enum.map(fn {i, n, o, evs} -> {i, n, o, Enum.sort(evs)} end) |> Enum.sort()
    %{events: events, updates: updates}
  end

  def normalize(other), do: other

  defp drain(st) do
    {events, updates} = collect([], [])

    st =
      Enum.reduce(updates, st, fn {i, u}, st ->
        %{st | updates: Map.update!(st.updates, i, &[u | &1])}
      end)

    {st,
     %{
       events: events |> Enum.reverse() |> Enum.map(&name_events(st, &1)),
       updates: Enum.reverse(updates)
     }}
  end

  defp collect(events, updates) do
    receive do
      {:observe_deep_event, ref, evs, origin, _} ->
        collect([{ref, origin_name(origin), Enum.map(evs, &event/1)} | events], updates)

      {:update_v1, u, origin, {:doc, i}} ->
        collect(events, [{i, {u, origin_name(origin)}} | updates])
    after
      0 -> {events, updates}
    end
  end

  defp name_events(st, {ref, origin, evs}) do
    {i, name} =
      Enum.find_value(st.docs, fn {i, d} -> if n = d.refs[ref], do: {i, n} end)

    {i, name, origin, evs}
  end

  defp origin_name(%UndoManager{}), do: :undo_manager
  defp origin_name(o), do: o

  defp event(%Yex.TextEvent{path: p, delta: d}), do: {:text, p, ev_value(d)}
  defp event(%Yex.ArrayEvent{path: p, change: c}), do: {:array, p, ev_value(c)}
  defp event(%Yex.MapEvent{path: p, keys: k}), do: {:map, p, ev_value(k)}
  defp event(%Yex.XmlEvent{path: p, delta: d, keys: k}), do: {:xml, p, ev_value(d), ev_value(k)}
  defp event(%Yex.XmlTextEvent{path: p, delta: d}), do: {:xml_text, p, ev_value(d)}

  # shared types inside events may be gone already: name the kind only
  defp ev_value(v) when is_struct(v) do
    if shared?(v), do: {:type, v.__struct__}, else: v
  end

  defp ev_value(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, ev_value(x)} end)
  defp ev_value(v) when is_list(v), do: Enum.map(v, &ev_value/1)
  defp ev_value(v) when is_tuple(v), do: v |> Tuple.to_list() |> ev_value() |> List.to_tuple()
  defp ev_value(v), do: v

  # a value with every shared type read out
  def plain(%Text{} = t), do: {:y_text, plain(Text.to_delta(t))}

  def plain(%XmlText{} = t),
    do: {:y_xml_text, plain(XmlText.to_delta(t)), XmlText.get_attributes(t)}

  def plain(%Array{} = a), do: {:y_array, Enum.map(Array.to_list(a), &plain/1)}
  def plain(%Yex.Map{} = m), do: {:y_map, plain(Yex.Map.to_map(m))}

  def plain(%XmlElement{} = e) do
    {:y_xml_el, XmlElement.get_tag(e), XmlElement.get_attributes(e),
     Enum.map(XmlElement.children(e), &plain/1)}
  end

  def plain(%XmlFragment{} = f), do: {:y_xml_frag, Enum.map(XmlFragment.children(f), &plain/1)}
  def plain(%Doc{}), do: :doc
  def plain(%StickyIndex{} = s), do: {:sticky, StickyIndex.encode(s)}
  def plain(v) when is_struct(v), do: v
  def plain(v) when is_map(v), do: Map.new(v, fn {k, x} -> {k, plain(x)} end)
  def plain(v) when is_list(v), do: Enum.map(v, &plain/1)
  def plain(v) when is_tuple(v), do: v |> Tuple.to_list() |> plain() |> List.to_tuple()
  def plain(v), do: v

  # (this implementation only) takes the items of a planned undo step in the recorded
  # order, see compare/3 and Yex.Pure.Undo.redo_order/2
  defp with_redo_order(%{plan: plan, step: step}, doc, fun)
       when is_map_key(plan, step) and is_pid(doc.reference) do
    contents = Map.fetch!(plan, step)
    set_extra(doc, &Map.put(&1, :redo_order, fn s, ids -> follow_contents(s, ids, contents) end))
    r = fun.()
    set_extra(doc, &Map.delete(&1, :redo_order))
    r
  end

  defp with_redo_order(_st, _doc, fun), do: fun.()

  defp set_extra(doc, f) do
    apply(Yex.Pure.DocProc, :raw, [doc.reference, fn s -> {:ok, %{s | extra: f.(s.extra)}} end])
  end

  def snapshot(doc) do
    %{
      roots: Map.new(@roots, fn {name, kind} -> {name, plain(root(doc, name, kind))} end),
      xml: XmlFragment.to_string(Doc.get_xml_fragment(doc, "x")),
      text: Text.to_string(Doc.get_text(doc, "t")),
      v1: ok(Yex.encode_state_as_update_v1(doc)),
      v2: ok(Yex.encode_state_as_update_v2(doc)),
      sv: Yex.decode_state_vector(ok(Yex.encode_state_vector(doc))),
      pending: plain(Yex.get_pending_update(doc))
    }
  end

  # the update functions on the updates each document sent out
  defp update_checks(st) do
    Map.new(st.updates, fn {i, ups} ->
      ups = ups |> Enum.reverse() |> Enum.map(&elem(&1, 0))

      if ups == [] do
        {i, nil}
      else
        merged = ok(Yex.merge_updates_v1(ups))
        sv = ok(Yex.encode_state_vector_from_update_v1(merged))
        v2 = ok(Yex.convert_update_format_v1_to_v2(merged))
        other = st.docs |> Map.keys() |> Enum.find(&(&1 != i))
        osv = ok(Yex.encode_state_vector(st.docs[other].doc))

        {i,
         %{
           merged: merged,
           sv: Yex.decode_state_vector(sv),
           v2: v2,
           back: ok(Yex.convert_update_format_v2_to_v1(v2)),
           diff: ok(Yex.diff_update_v1(merged, osv)),
           meta: plain(Yex.parse_update_meta_v1(merged))
         }}
      end
    end)
  end

  ## Picking operations (yrs build only)
  #
  # yrs keeps maps of values, text attributes and new map types in hash maps, so with more
  # than one key the order they are written in changes from run to run. Values here have
  # at most one key per map, and text has one attribute ("b"), so that every update has a
  # single encoding.

  defp gen_undo(st, config, rand) do
    case for {i, %{um: um}} <- st.docs, um != nil, do: i do
      [] ->
        gen_edit(st, config, rand)

      ids ->
        {i, rand} = pick(ids, rand)
        {what, rand} = pick([:undo, :undo, :redo, :redo, :stop, :clear], rand)
        {{:undo, i, what}, rand}
    end
  end

  defp gen_op(st, config, rand) do
    {x, rand} = :rand.uniform_s(100, rand)
    n = map_size(st.docs)

    cond do
      x <= 12 and n > 1 ->
        {from, rand} = :rand.uniform_s(n, rand)
        {step, rand} = :rand.uniform_s(n - 1, rand)
        {ver, rand} = pick([:v1, :v2], rand)
        {{:send, from - 1, rem(from - 1 + step, n), ver}, rand}

      x <= 24 and st.queue != [] ->
        # mostly in order, sometimes out of order
        {k, rand} = :rand.uniform_s(length(st.queue), rand)
        {y, rand} = :rand.uniform_s(3, rand)
        {{:deliver, if(y == 1, do: k - 1, else: 0)}, rand}

      x <= 32 ->
        gen_undo(st, config, rand)

      x <= 36 ->
        gen_sticky(st, rand)

      true ->
        gen_edit(st, config, rand)
    end
  end

  defp gen_sticky(st, rand) do
    {y, rand} = :rand.uniform_s(2, rand)

    if y == 1 and st.stickies != [] do
      {k, rand} = :rand.uniform_s(length(st.stickies), rand)
      {{:sticky_get, k - 1}, rand}
    else
      {i, rand} = :rand.uniform_s(map_size(st.docs), rand)
      i = i - 1
      doc = st.docs[i].doc

      cands =
        for {path, t} <- types(doc), match?(%Text{}, t) or match?(%Array{}, t), do: {path, t}

      {{path, t}, rand} = pick(cands, rand)
      {index, rand} = pick(positions(doc, t), rand)
      {assoc, rand} = pick([:before, :after], rand)
      {{:sticky_new, i, path, index, assoc}, rand}
    end
  end

  defp gen_edit(st, config, rand) do
    {i, rand} = :rand.uniform_s(map_size(st.docs), rand)
    i = i - 1
    doc = st.docs[i].doc
    {k, rand} = pick([1, 1, 1, 1, 2, 3], rand)
    {origin, rand} = pick([:none, :none, :me, :me, :other], rand)

    {edits, rand} =
      Enum.reduce(1..k, {[], rand}, fn _, {acc, rand} ->
        {e, rand} = gen_one(doc, config, rand, acc)
        {acc ++ [e], rand}
      end)

    {{:edit, i, origin, Enum.reject(edits, &is_nil/1)}, rand}
    |> then(fn
      {{:edit, _, _, []}, rand} -> gen_edit(st, config, rand)
      x -> x
    end)
  end

  # one edit, picked on the document as it is before the group
  defp gen_one(doc, _config, rand, earlier) do
    first? = earlier == []
    # an earlier edit of the group may remove a nested type or shorten one: later edits
    # go to a root type, at its start
    cands = if first?, do: types(doc), else: Enum.filter(types(doc), &match?({[_], _}, &1))
    {{path, t}, rand} = pick(cands, rand)
    {y, rand} = :rand.uniform_s(100, rand)
    y = if first?, do: y, else: 0

    case t do
      %type{} when type in [Text, XmlText] ->
        gen_text(positions(doc, t), path, y, first?, rand)

      %Array{} ->
        gen_array(Array.length(t), path, y, first?, rand)

      %Yex.Map{} ->
        gen_map(path, y, rand)

      %type{} ->
        gen_xml(type, type.length(t), path, y, first?, rand)
    end
  end

  defp gen_text(pos, path, y, first?, rand) do
    range? = length(pos) > 1

    cond do
      y <= 45 ->
        {i, rand} = if first?, do: pick(pos, rand), else: {0, rand}
        {s, rand} = pick(@strings, rand)

        {attrs, rand} =
          pick([nil, nil, nil, %{"b" => true}, %{"b" => "red"}, %{"b" => nil}], rand)

        {{:text_insert, path, i, s, attrs}, rand}

      y <= 50 ->
        {i, rand} = pick(pos, rand)
        {{:text_embed, path, i, %{"img" => "p.png"}}, rand}

      not range? ->
        {nil, rand}

      y <= 75 ->
        {a, b, rand} = gen_range(pos, rand)
        {{:text_delete, path, a, b - a}, rand}

      y <= 90 ->
        {a, b, rand} = gen_range(pos, rand)
        {attrs, rand} = pick([%{"b" => true}, %{"b" => nil}, %{"b" => "blue"}], rand)
        {{:text_format, path, a, b - a, attrs}, rand}

      true ->
        {a, b, rand} = gen_range(pos, rand)
        {s, rand} = pick(@strings, rand)

        delta = [%{retain: a}, %{delete: b - a}, %{insert: s, attributes: %{"b" => 1}}]
        delta = if a == 0, do: tl(delta), else: delta
        {{:text_delta, path, delta}, rand}
    end
  end

  defp gen_range(pos, rand) do
    {a, rand} = pick(Enum.drop(pos, -1), rand)
    {b, rand} = pick(Enum.filter(pos, &(&1 > a)), rand)
    {a, b, rand}
  end

  defp gen_array(len, path, y, first?, rand) do
    cond do
      y <= 55 ->
        {i, rand} = if first?, do: :rand.uniform_s(len + 1, rand), else: {1, rand}
        {v, rand} = gen_value(rand, 2)
        {{:array_insert, path, i - 1, v}, rand}

      y <= 70 ->
        {i, rand} = :rand.uniform_s(len + 1, rand)

        {v3, rand} = gen_value(rand, 0)
        {v2, rand} = gen_value(rand, 0)
        {v1, rand} = gen_value(rand, 0)
        vs = [v1, v2, v3]

        {{:array_insert_list, path, i - 1, vs}, rand}

      len > 0 ->
        {i, rand} = :rand.uniform_s(len, rand)
        {l, rand} = :rand.uniform_s(min(3, len - i + 1), rand)
        {{:array_delete, path, i - 1, l}, rand}

      true ->
        {nil, rand}
    end
  end

  defp gen_map(path, y, rand) do
    {key, rand} = pick(@keys, rand)

    if y <= 75 do
      {v, rand} = gen_value(rand, 2)
      {{:map_set, path, key, v}, rand}
    else
      {{:map_delete, path, key}, rand}
    end
  end

  defp gen_xml(type, len, path, y, first?, rand) do
    cond do
      y <= 60 ->
        {i, rand} = if first?, do: :rand.uniform_s(len + 1, rand), else: {1, rand}
        {s, rand} = pick(@strings, rand)
        {tag, rand} = pick(["p", "div", "span"], rand)

        {v, rand} =
          pick(
            [{:y_xml_text, s}, {:y_xml_el, tag, []}, {:y_xml_el, tag, [{:y_xml_text, s}]}],
            rand
          )

        {{:xml_insert, path, i - 1, v}, rand}

      y <= 80 and type == XmlElement ->
        {k, rand} = pick(["id", "class"], rand)
        {v, rand} = pick(["a", "b", nil], rand)
        {{:xml_attr, path, k, v}, rand}

      len > 0 ->
        {i, rand} = :rand.uniform_s(len, rand)
        {{:xml_delete, path, i - 1, 1}, rand}

      true ->
        {nil, rand}
    end
  end

  defp gen_value(rand, depth) do
    {y, rand} = :rand.uniform_s(if(depth > 0, do: 14, else: 9), rand)
    if y <= 9, do: gen_plain(y, rand), else: gen_type(y, rand, depth)
  end

  defp gen_plain(6, rand), do: pick(@strings, rand)
  defp gen_plain(8, rand), do: pick([%{"l" => [false, %{}]}, %{}, %{"n" => %{"s" => "x"}}], rand)

  defp gen_plain(y, rand) do
    value =
      case y do
        1 -> 42
        2 -> -7
        3 -> 1.5
        4 -> true
        5 -> nil
        7 -> [1, "two", %{"three" => 3}]
        9 -> 12_345_678_901
      end

    {value, rand}
  end

  defp gen_type(10, rand, _depth), do: pick([{:y_text, "rich"}, {:y_text, ""}], rand)
  defp gen_type(11, rand, _depth), do: {{:y_array, [1, 2]}, rand}
  defp gen_type(12, rand, _depth), do: {{:y_map, %{"a" => 1}}, rand}

  defp gen_type(y, rand, depth) do
    {v, rand} = gen_value(rand, depth - 1)
    {if(y == 13, do: {:y_array, [v]}, else: {:y_map, %{"in" => v}}), rand}
  end

  # positions between characters in the document's offset unit, at code point bounds
  defp positions(_doc, %Array{} = a), do: Enum.to_list(0..Array.length(a))

  defp positions(doc, t) do
    unit =
      case Doc.offset_kind(doc) do
        :utf16 -> &div(byte_size(<<&1::utf16>>), 2)
        _ -> &byte_size(<<&1::utf8>>)
      end

    t
    |> text_mod(t).to_delta()
    |> Enum.flat_map(fn
      %{insert: s} when is_binary(s) -> s |> String.to_charlist() |> Enum.map(unit)
      # an embed counts one
      _ -> [1]
    end)
    |> Enum.reduce([0], fn w, [p | _] = acc -> [p + w | acc] end)
    |> Enum.reverse()
  end

  defp pick(list, rand) do
    {i, rand} = :rand.uniform_s(length(list), rand)
    {Enum.at(list, i - 1), rand}
  end

  # (this implementation only) Replays `ops` and compares each observation with the
  # recorded one. Returns :ok or {:mismatch, step, op, yrs, pure} (normalized as compared).
  #
  # yrs redoes the items of one undo step in the order of a HashSet of pointers, which
  # changes from run to run (yrs itself gives different updates for the same steps): the
  # order decides the clocks of what comes back and where it goes. The replay takes the
  # items in the order the recorded update created them (see redo_plan/2).
  def compare(config, ops, expected) do
    got = replay(config, ops, redo_plan(config, ops, expected))
    first_mismatch(config, ops, expected, got)
  end

  # step => the contents an undo step created, in clock order
  defp redo_plan(config, ops, expected) do
    for {{{:undo, d, what}, {:undo, _, _, %{updates: ups}}}, i} <-
          Enum.with_index(Enum.zip(ops, expected)),
        what in [:undo, :redo],
        {^d, {u, _}} <- ups,
        is_binary(u),
        into: %{} do
      {clients, _, _} = Yex.Pure.Update.decode(u)
      own = Map.get(clients, Enum.at(config.client_ids, d), [])

      {i,
       for(
         st <- Enum.sort_by(own, & &1.id),
         st.kind == :item,
         do: {st.id, num(st.content), st.parent_sub, st.parent, Map.get(st, :origin)}
       )}
    end
  end

  # (the item that came back as its parent, when that was one of them)
  defp in_parent?(item, {:id, pid}, got) when is_map_key(got, pid),
    do: elem(item, 2) == {:item, got[pid]}

  defp in_parent?(_item, _parent, _got), do: true

  # the ids to redo, in the order that creates `contents`; the rest after
  # (an update writes the key of a map entry only when it has no left origin; among items
  # alike, the one whose children come back in it is taken)
  defp follow_contents(s, ids, contents) do
    items = Map.new(ids, &{&1, content_of(s, &1)})
    {picked, _} = pick(contents, [], ids, items, %{})
    picked = Enum.reverse(picked)
    picked ++ (ids -- picked)
  end

  defp pick([], picked, left, _items, _got), do: {picked, left}
  defp pick(_needs, picked, [], _items, _got), do: {picked, []}

  defp pick([{nid, content, key, _, _} = need | rest], picked, left, items, got) do
    case alike(need, rest, left, items, got) do
      nil ->
        # a struct of the update may hold several items that came back one after another
        case Enum.find(left, &prefix?(elem(items[&1], 0), content)) do
          nil ->
            pick(rest, picked, left, items, got)

          id ->
            more = {nid, rest(content, elem(items[id], 0)), key, nil, nil}
            pick([more | rest], [id | picked], left -- [id], items, got)
        end

      id ->
        pick(rest, [id | picked], left -- [id], items, Map.put(got, nid, id))
    end
  end

  # the item that `need` most likely is
  defp alike({nid, content, key, parent, origin}, rest, left, items, got) do
    same =
      Enum.filter(left, &(elem(items[&1], 0) == content and in_parent?(items[&1], parent, got)))

    keyed = if key == nil, do: same, else: Enum.filter(same, &(elem(items[&1], 1) == key))
    # (a redone list item goes after its old left neighbour)
    keyed = Enum.filter(keyed, &covers?(elem(items[&1], 3), origin)) ++ keyed

    keyed = Enum.uniq(keyed)

    children = for {_, child, _, {:id, ^nid}, _} <- rest, do: child

    parents_ok =
      Enum.filter(keyed ++ (same -- keyed), fn c ->
        inside = for id <- left, elem(items[id], 2) == {:item, c}, do: elem(items[id], 0)
        Enum.all?(children, fn cn -> Enum.any?(inside, &same_start?(&1, cn)) end)
      end)

    List.first(parents_ok) || List.first(keyed) || List.first(same)
  end

  defp same_start?(a, b), do: a == b or prefix?(a, b)

  # (an update may write a big integer as a float)
  defp num({:any, l}), do: {:any, num(l)}
  defp num({:embed, v}), do: {:embed, num(v)}
  defp num(l) when is_list(l), do: Enum.map(l, &num/1)
  defp num(m) when is_map(m) and not is_struct(m), do: Map.new(m, fn {k, v} -> {k, num(v)} end)
  defp num(n) when is_integer(n), do: n * 1.0
  defp num(x), do: x

  # (structs may be cut in other places there: the old left neighbour holds the origin)
  defp covers?({c, k, len}, {c, o}), do: k <= o and o < k + len
  defp covers?(_left, _origin), do: false

  defp prefix?({:string, a}, {:string, b}), do: a != b and String.starts_with?(b, a)
  defp prefix?({:any, a}, {:any, b}), do: a != b and List.starts_with?(b, a)
  defp prefix?(_, _), do: false

  defp rest({:string, b}, {:string, a}),
    do: {:string, binary_part(b, byte_size(a), byte_size(b) - byte_size(a))}

  defp rest({:any, b}, {:any, a}), do: {:any, Enum.drop(b, length(a))}

  defp content_of(s, id) do
    it = apply(Yex.Pure.Store, :item, [s, id])

    content =
      case elem(it, 9) do
        {:any_chunks, chunks, _} -> {:any, chunks |> Enum.reverse() |> Enum.concat()}
        c -> c
      end
      |> num()

    # where it would come back after: its left neighbour, or for a map entry the entry
    # its key has now
    left =
      case elem(it, 8) do
        nil ->
          elem(it, 3)

        key ->
          case apply(Yex.Pure.Store, :branch, [s, elem(it, 7)]) do
            %{map: %{^key => cur}} -> cur
            _ -> nil
          end
      end

    left =
      case left do
        nil -> nil
        {c, k} = l -> {c, k, elem(apply(Yex.Pure.Store, :item, [s, l]), 2)}
      end

    {content, elem(it, 8), elem(it, 7), left}
  end

  defp first_mismatch(config, ops, expected, got) do
    undo? = Enum.any?(config.undo, &(&1 != nil))

    [ops, expected, got]
    |> Enum.zip()
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {{op, want, have}, i} ->
      want = want |> normalize() |> canon_updates(op, undo?)
      have = have |> normalize() |> canon_updates(op, undo?)

      if want == have or kept_type?(config, op, want, have),
        do: nil,
        else: {:mismatch, i, op, want, have}
    end)
  end

  # yrs's undo manager keeps in the document everything it ever tracked (until cleared),
  # so a sticky index inside a deleted type still resolves to its start there. Yex.
  # UndoManager keeps only what its stacks can still bring back, outside the document.
  defp kept_type?(
         config,
         {:sticky_get, k},
         {:sticky_get, {:ok, %{index: 0}}},
         {:sticky_get, :error}
       ) do
    _ = k
    Enum.any?(config.undo, &(&1 != nil))
  end

  defp kept_type?(_config, _op, _want, _have), do: false

  # (this implementation only) How updates are compared.
  #
  # Where structs are cut: yrs does not merge back a struct that a position lookup or a
  # remote struct's origin split (so its own updates depend on the order they were
  # applied in); this implementation merges back every split, as Yjs does. Updates are
  # compared with mergeable neighbours joined.
  #
  # With an undo manager: yrs keeps what the manager tracks from the garbage collection,
  # with its content; Yex.UndoManager keeps that content in its own stack and lets the
  # document collect it. So the updates differ in what their own delete set covers:
  # those parts are compared as dead clock ranges.
  def canon_updates({:send, held, up}, {:send, _, _, ver}, undo?),
    do: {:send, held, canon(up, ver, undo?)}

  def canon_updates({:check, docs, checks}, _op, undo?) do
    docs =
      Map.new(docs, fn {i, snap} ->
        {i,
         %{
           snap
           | v1: canon(snap.v1, :v1, undo?),
             v2: canon(snap.v2, :v2, undo?),
             pending: canon(snap.pending, :v1, undo?)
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
             | merged: canon(c.merged, :v1, undo?),
               v2: canon(c.v2, :v2, undo?),
               back: canon(c.back, :v1, undo?),
               diff: canon(c.diff, :v1, undo?),
               meta: if(undo?, do: nil, else: c.meta)
           }}
      end)

    {:check, docs, checks}
  end

  def canon_updates(obs, _op, undo?) when is_tuple(obs) do
    obs
    |> Tuple.to_list()
    |> Enum.map(fn
      %{events: _, updates: ups} = e ->
        %{e | updates: Enum.map(ups, fn {i, {u, o}} -> {i, {canon(u, :v1, undo?), o}} end)}

      x ->
        x
    end)
    |> List.to_tuple()
  end

  def canon_updates(obs, _op, _undo?), do: obs

  defp dead?(%{kind: :gc}, _deleted), do: true
  defp dead?(%{kind: :skip}, _deleted), do: false

  defp dead?(%{id: {_, k}, len: l}, deleted),
    do: Enum.any?(deleted, fn {dk, dl} -> dk <= k and k + l <= dk + dl end)

  defp canon(bin, ver, undo?) when is_binary(bin) do
    {clients, ds, _} =
      case ver do
        :v1 -> Yex.Pure.Update.decode(bin)
        :v2 -> Yex.Pure.UpdateV2.decode(bin)
      end

    clients =
      Map.new(clients, fn {c, structs} ->
        dead? = &(undo? and dead?(&1, Map.get(ds, c, [])))

        parts =
          structs
          |> Enum.sort_by(& &1.id)
          |> Enum.map(&if(dead?.(&1), do: %{kind: :gc, id: &1.id, len: &1.len}, else: &1))
          |> Enum.reduce([], fn
            r, [l | acc] -> join(l, r, c, acc)
            r, [] -> [r]
          end)
          |> Enum.reverse()

        {c, parts}
      end)

    {clients, ds}
  catch
    _ -> bin
  end

  defp canon(other, _ver, _undo?), do: other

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
