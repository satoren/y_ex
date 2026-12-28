defmodule Yex.YjsScenarioTest do
  # Documents have to behave as in Yjs. Random scenarios run here and on the real Yjs, and
  # every step must give the same contents, events, update messages, encoded updates, state
  # vectors, pending updates, undo stacks and sticky indexes (see Yex.YjsScenario).
  # SEEDS sets how many scenarios of each kind run.
  use ExUnit.Case, async: true

  alias Yex.{LocalApi, LocalDoc, Scenario, Yjs, YjsScenario}
  alias Yex.LocalApi.{Array, Doc, Text, XmlFragment}

  @moduletag :yjs
  @moduletag timeout: :infinity

  @seeds String.to_integer(System.get_env("SEEDS", "12"))

  setup_all do
    {:ok, yjs} = Yjs.start_link()
    %{bridge: yjs}
  end

  for {name, config} <- [
        {"three documents", %{client_ids: [10, 20, 30], skip_gc: false, undo: []}},
        {"client ids of 32 bits",
         %{client_ids: [4_294_967_290, 77], skip_gc: false, undo: [nil, nil]}},
        {"undo managers",
         %{client_ids: [10, 20, 30], skip_gc: false, undo: [:tracked, nil, :all]}},
        {"undo managers without garbage collection",
         %{client_ids: [5, 6], skip_gc: true, undo: [:all, :all]}}
      ] do
    @tag config: config
    test name, %{bridge: yjs, config: config} do
      config = Map.merge(config, %{offset_kind: :utf16, steps: 160, check_every: 16})

      for seed <- 1..@seeds do
        {ops, obs} = Scenario.generate(config, seed)

        with {:mismatch, i, op, want, have} <- YjsScenario.compare(yjs, config, ops, obs) do
          flunk("""
          seed #{seed}, step #{i}: #{inspect(op, limit: :infinity)}
          yjs:  #{inspect(want, limit: :infinity, printable_limit: :infinity)}
          y_ex: #{inspect(have, limit: :infinity, printable_limit: :infinity)}
          """)
        end
      end
    end
  end

  # One client's five transactions arrive in some order: whatever comes before what it
  # follows waits, unseen, and goes along in the encoded state.
  test "updates out of order", %{bridge: yjs} do
    updates =
      Yjs.eval!(yjs, """
      const d = new Y.Doc(); d.clientID = 1
      const updates = []; d.on('update', u => updates.push(u))
      d.getText('t').insert(0, 'a')
      d.getArray('a').insert(0, ['x'])
      d.getText('u').insert(0, 'zz')
      d.getText('t').insert(1, 'b')
      d.getText('t').delete(0, 1)
      return updates
      """)

    for order <- [[0, 1, 2, 3, 4], [2, 0, 1, 3, 4], [4, 3, 2, 1, 0], [3, 0, 4, 2, 1]] do
      updates = Enum.map(order, &Enum.at(updates, &1))

      want =
        Yjs.eval!(
          yjs,
          """
          const d = new Y.Doc()
          return args.updates.map(u => {
            Y.applyUpdate(d, u)
            const sv = Y.encodeStateVector(d)
            return [d.getText('t').toString(), d.getText('u').toString(), d.getArray('a').toJSON(), sv,
              Y.encodeStateAsUpdate(d), Y.encodeStateAsUpdateV2(d), Y.encodeStateAsUpdate(d, sv)]
          })
          """,
          %{updates: Enum.map(updates, &{:bytes, &1})}
        )

      doc = Doc.new()

      have =
        for update <- updates do
          :ok = LocalApi.apply_update(doc, update)
          sv = LocalApi.encode_state_vector(doc)

          [
            doc |> Doc.get_text("t") |> Text.to_string(),
            doc |> Doc.get_text("u") |> Text.to_string(),
            doc |> Doc.get_array("a") |> Array.to_list(),
            sv,
            LocalApi.encode_state_as_update!(doc),
            LocalApi.encode_state_as_update!(doc, nil, :v2),
            LocalApi.encode_state_as_update!(doc, sv)
          ]
        end

      assert {order, have} == {order, want}
    end
  end

  # Edits that reach past the end of a text, each followed by one that relies on where it left
  test "text edits past the end", %{bridge: yjs} do
    bold = %{"b" => true}

    for {name, edits} <- [
          format: [[:format, 1, 9, bold]],
          format_at_the_end: [[:format, 3, 2, bold]],
          format_past_the_end: [[:format, 5, 2, bold]],
          format_before_deleted: [[:delete, 1, 2], [:format, 1, 2, bold], [:insert, 1, "x"]],
          delete: [[:delete, 1, 9], [:insert, 1, "x"]],
          retain: [[:applyDelta, [%{retain: 5}, %{insert: "x"}]], [:insert, 4, "y"]],
          retain_all: [[:applyDelta, [%{retain: 9}]], [:delete, 7, 1]],
          retain_formatted: [[:applyDelta, [%{retain: 5, attributes: bold}, %{insert: "x"}]]],
          delta_delete: [[:applyDelta, [%{retain: 1}, %{delete: 9}, %{insert: "x"}]]],
          delta_all: [[:applyDelta, [%{delete: 9}, %{retain: 2}, %{delete: 1}]]]
        ] do
      [want_delta, want_update] =
        Yjs.eval!(
          yjs,
          """
          const d = new Y.Doc(); d.clientID = 1
          const t = d.getText('t')
          t.insert(0, 'abc')
          for (const [f, ...a] of args.edits) t[f](...a)
          return [t.toDelta(), Y.encodeStateAsUpdate(d)]
          """,
          %{edits: edits}
        )

      doc = Doc.new(client_id: 1, offset_kind: :utf16)
      text = Doc.get_text(doc, "t")
      :ok = Text.insert(text, 0, "abc")

      for [f | args] <- edits do
        f = if f == :applyDelta, do: :apply_delta, else: f
        assert :ok == apply(Text, f, [text | args])
      end

      have = for op <- Text.to_delta(text), do: Map.new(op, fn {k, v} -> {to_string(k), v} end)
      assert {name, have} == {name, want_delta}

      # the same structs (Yjs merges those of one transaction, which can cut them elsewhere)
      copy = Doc.new()
      :ok = LocalApi.apply_update(copy, want_update)
      assert LocalApi.encode_state_vector(copy) == LocalApi.encode_state_vector(doc)
      assert LocalApi.encode_state_as_update!(copy) == LocalApi.encode_state_as_update!(doc)
    end
  end

  test "children of an XML fragment that are not XML", %{bridge: yjs} do
    [update, children, walked] =
      Yjs.eval!(yjs, """
      const d = new Y.Doc(); d.clientID = 1
      const f = d.getXmlFragment('x')
      const a = new Y.XmlElement('a')
      a.insert(0, [new Y.XmlText('t'), new Y.Array(), new Y.XmlElement('c')])
      f.insert(0, [a, new Y.Map(), new Y.XmlHook('h'), new Y.Text('u'), new Y.XmlElement('b')])
      const name = t => t.constructor.name.replace(/^_?Y/, '')
      const walked = []
      for (const n of f.createTreeWalker(() => true)) walked.push(name(n))
      return [Y.encodeStateAsUpdate(d), f.toArray().map(name), walked]
      """)

    doc = Doc.new()
    :ok = LocalApi.apply_update(doc, update)
    fragment = Doc.get_xml_fragment(doc, "x")

    assert Enum.map(XmlFragment.children(fragment), &type_name/1) == children
    assert Enum.map(XmlFragment.descendants(fragment), &type_name/1) == walked
  end

  # (y_ex has no struct for a hook)
  defp type_name(%LocalDoc.UnknownType{}), do: "XmlHook"
  defp type_name(%module{}), do: module |> Module.split() |> List.last()

  test "what waits survives a stored state" do
    a = LocalDoc.new(client_id: 1)
    t = LocalDoc.text("t")
    a1 = LocalDoc.Text.insert(a, t, 0, "one")
    a2 = LocalDoc.Text.insert(a1, t, 3, "two")
    second = LocalDoc.encode_state_as_update!(a2, LocalDoc.encode_state_vector(a1))

    {:ok, b} = LocalDoc.apply_update(LocalDoc.new(), second)
    {:ok, c} = LocalDoc.apply_update(LocalDoc.new(), LocalDoc.encode_state_as_update!(b))
    assert LocalDoc.Text.to_string(c, t) == ""

    {:ok, c} = LocalDoc.apply_update(c, LocalDoc.encode_state_as_update!(a1))
    assert LocalDoc.Text.to_string(c, t) == "onetwo"
    assert LocalDoc.pending_update(c) == nil
  end
end
