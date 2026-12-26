defmodule Yex.YjsScenarioTest do
  # Documents have to behave as in Yjs. Random scenarios run here and on the real Yjs, and
  # every step must give the same contents, events, update messages, encoded updates, state
  # vectors, pending updates, undo stacks and sticky indexes (see Yex.YjsScenario).
  # SEEDS sets how many scenarios of each kind run.
  use ExUnit.Case, async: true

  alias Yex.{Array, Doc, LocalDoc, Text, YjsScenario, Yjs, YrsScenario}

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
        {ops, obs} = YrsScenario.generate(config, seed)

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
          :ok = Yex.apply_update(doc, update)
          sv = Yex.encode_state_vector!(doc)
          {:ok, v2} = Yex.encode_state_as_update_v2(doc)

          [
            doc |> Doc.get_text("t") |> Text.to_string(),
            doc |> Doc.get_text("u") |> Text.to_string(),
            doc |> Doc.get_array("a") |> Array.to_list(),
            sv,
            Yex.encode_state_as_update!(doc),
            v2,
            Yex.encode_state_as_update!(doc, sv)
          ]
        end

      assert {order, have} == {order, want}
    end
  end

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
