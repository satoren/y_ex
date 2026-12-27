defmodule Yex.EventBufferTest do
  use ExUnit.Case, async: true
  alias Yex.{Array, Awareness, Doc, EventBuffer, UndoManager}
  doctest Yex.EventBuffer

  @awareness_update <<1, 210, 165, 202, 167, 8, 1, 2, 123, 125>>

  defp push(doc, value, origin \\ nil) do
    Doc.transaction(doc, origin, fn -> Array.push(Doc.get_array(doc, "array"), value) end)
  end

  test "takes the updates instead of sending them" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update_v1(doc, buffer: buffer)
    {:ok, _} = Doc.monitor_update_v2(doc, buffer: buffer, metadata: :v2)

    push(doc, 1, "origin")

    assert [{:update_v1, v1, "origin", ^doc}, {:update_v2, v2, "origin", :v2}] =
             EventBuffer.take(buffer)

    refute_received {:update_v1, _, _, _}
    refute_received {:update_v2, _, _, _}

    for {update, apply} <- [{v1, &Yex.apply_update/2}, {v2, &Yex.apply_update_v2/2}] do
      other = Doc.new()
      :ok = apply.(other, update)
      assert Array.to_json(Doc.get_array(other, "array")) == [1.0]
    end

    assert EventBuffer.take(buffer) == []
  end

  test "keeps the events of several subscriptions in the order they happened" do
    doc = Doc.with_options(%Doc.Options{client_id: 10})
    {:ok, awareness} = Awareness.new(doc)
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer, metadata: :doc)
    Awareness.monitor_change(awareness, buffer: buffer, metadata: :change)
    Awareness.monitor_update(awareness, buffer: buffer, metadata: :update)

    push(doc, 1, :first)
    Awareness.apply_update(awareness, @awareness_update, :second)
    push(doc, 2, :third)

    assert [
             {:update_v1, _, :first, :doc},
             {:awareness_change, %{added: [2_230_489_810], updated: [], removed: []}, :second,
              :change},
             {:awareness_update, %{added: [2_230_489_810]}, :second, :update},
             {:update_v1, _, :third, :doc}
           ] = EventBuffer.take(buffer)
  end

  test "keeps origins of every kind" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)

    origins = [nil, :atom, self(), "binary", 42, {:tuple, [1, 2]}, %{"map" => true}]
    for {origin, i} <- Enum.with_index(origins), do: push(doc, i, origin)

    assert Enum.map(EventBuffer.take(buffer), &elem(&1, 2)) == origins
  end

  test "an undo carries its undo manager as the origin" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, manager} = UndoManager.new(doc, Doc.get_array(doc, "array"))
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)

    push(doc, 1)
    UndoManager.undo(manager)

    assert [{:update_v1, _, nil, _}, {:update_v1, _, ^manager, _}] = EventBuffer.take(buffer)
  end

  test "keeps the resources of the origin and the metadata alive until taken" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer, metadata: {:meta, Doc.new()})

    # Nothing but the event references the origin's doc once the transaction is over.
    push(doc, 1, {:conn, Doc.new()})
    :erlang.garbage_collect()

    assert [{:update_v1, _, {:conn, origin_doc}, {:meta, meta_doc}}] = EventBuffer.take(buffer)
    assert Doc.root_refs(origin_doc) == []
    assert Doc.root_refs(meta_doc) == []
  end

  test "an unsubscribed subscription adds no more events" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, ref} = Doc.monitor_update(doc, buffer: buffer)

    push(doc, 1)
    :ok = Yex.Subscription.unsubscribe(ref)
    push(doc, 2)

    assert [{:update_v1, _, nil, _}] = EventBuffer.take(buffer)
  end

  test "without the option, events are still sent" do
    doc = Doc.new()
    {:ok, _} = Doc.monitor_update(doc, metadata: :sent)

    push(doc, 1, "origin")

    assert_received {:update_v1, _, "origin", :sent}
  end

  test "tells the creating process of events from changes made in another process" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)

    # A change in the creating process sends nothing.
    push(doc, 1)
    refute_received {:yex_event_buffer, _}
    assert [_] = EventBuffer.take(buffer)

    # Another process's document takes this one as a subdocument and changes it through
    # the fetched reference, in that process.
    test = self()

    spawn_link(fn ->
      parent = Doc.new()
      Yex.Map.set(Doc.get_map(parent, "m"), "sub", doc)
      sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")
      push(sub, 2, :first)
      push(sub, 3, :second)
      send(test, :changed)
    end)

    assert_receive :changed
    # Once until the events are taken.
    assert_received {:yex_event_buffer, ^buffer}
    refute_received {:yex_event_buffer, _}

    assert [{:update_v1, _, :first, _}, {:update_v1, _, :second, _}] = EventBuffer.take(buffer)
  end

  test "tells the creating process even when its own events are not taken yet" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)

    push(doc, 1, :own)
    test = self()

    spawn_link(fn ->
      parent = Doc.new()
      Yex.Map.set(Doc.get_map(parent, "m"), "sub", doc)
      sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")
      push(sub, 2, :foreign)
      send(test, :changed)
    end)

    assert_receive :changed
    assert_received {:yex_event_buffer, ^buffer}
    assert [{:update_v1, _, :own, _}, {:update_v1, _, :foreign, _}] = EventBuffer.take(buffer)
  end

  test "takes every event, more than one native batch included, in order" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)

    for i <- 1..2_500, do: push(doc, i, i)

    assert Enum.map(EventBuffer.take(buffer), &elem(&1, 2)) == Enum.to_list(1..2_500)
    assert EventBuffer.take(buffer) == []
  end

  test "size counts the events without taking them, from any process" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    assert EventBuffer.size(buffer) == 0

    for i <- 1..3, do: push(doc, i, i)
    assert EventBuffer.size(buffer) == 3
    assert Task.await(Task.async(fn -> EventBuffer.size(buffer) end)) == 3

    assert length(EventBuffer.take(buffer)) == 3
    assert EventBuffer.size(buffer) == 0
  end

  test "clear drops the events, saved origins included, and keeps the subscriptions" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    assert EventBuffer.clear(buffer) == 0

    for i <- 1..2_500, do: push(doc, i, {:origin, i})
    assert EventBuffer.clear(buffer) == 2_500
    assert EventBuffer.size(buffer) == 0
    assert EventBuffer.take(buffer) == []

    push(doc, 1, :after)
    assert [{:update_v1, _, :after, _}] = EventBuffer.take(buffer)
  end

  test "after clear, a change in another process tells the creating process again" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    test = self()

    # Another process's document takes this one as a subdocument once, then changes it
    # through the fetched reference, in that process, whenever it is asked to.
    other =
      spawn_link(fn ->
        parent = Doc.new()
        Yex.Map.set(Doc.get_map(parent, "m"), "sub", doc)
        sub = Yex.Map.fetch!(Doc.get_map(parent, "m"), "sub")

        Stream.repeatedly(fn ->
          receive do
            {:push, origin} -> push(sub, 1, origin)
          end

          send(test, :changed)
        end)
        |> Stream.run()
      end)

    change_in_another_process = fn origin ->
      send(other, {:push, origin})
      assert_receive :changed
    end

    change_in_another_process.(:first)
    assert_received {:yex_event_buffer, ^buffer}
    assert EventBuffer.clear(buffer) == 1

    change_in_another_process.(:second)
    assert_received {:yex_event_buffer, ^buffer}
    assert [{:update_v1, _, :second, _}] = EventBuffer.take(buffer)
  end

  test "only the creating process can clear the buffer" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    push(doc, 1, :kept)

    assert {:raised, %ArgumentError{message: message}} =
             Task.await(
               Task.async(fn ->
                 try do
                   EventBuffer.clear(buffer)
                 rescue
                   e -> {:raised, e}
                 end
               end)
             )

    assert message =~ "process that created it"
    assert [{:update_v1, _, :kept, _}] = EventBuffer.take(buffer)
  end

  test "only the creating process can take the events" do
    doc = Doc.new()
    buffer = EventBuffer.new()
    {:ok, _} = Doc.monitor_update(doc, buffer: buffer)
    push(doc, 1, :kept)

    assert {:raised, %ArgumentError{message: message}} =
             Task.await(
               Task.async(fn ->
                 try do
                   EventBuffer.take(buffer)
                 rescue
                   e -> {:raised, e}
                 end
               end)
             )

    assert message =~ "process that created it"
    # Nothing was taken.
    assert [{:update_v1, _, :kept, _}] = EventBuffer.take(buffer)
  end

  test "only the creating process can subscribe with the buffer" do
    doc = Doc.with_options(%Doc.Options{client_id: 10})
    {:ok, awareness} = Awareness.new(doc)
    other = Task.await(Task.async(&EventBuffer.new/0))

    for subscribe <- [
          &Doc.monitor_update(doc, buffer: &1),
          &Doc.monitor_update_v1(doc, buffer: &1),
          &Doc.monitor_update_v2(doc, buffer: &1),
          &Awareness.monitor_update(awareness, buffer: &1),
          &Awareness.monitor_change(awareness, buffer: &1)
        ] do
      assert_raise ArgumentError, ~r/process that created it/, fn -> subscribe.(other) end
    end

    # No subscription was left behind.
    push(doc, 1)
    Awareness.apply_update(awareness, @awareness_update)
    assert EventBuffer.size(other) == 0
  end

  test "rejects a buffer that is not one" do
    assert_raise ArgumentError, fn -> Doc.monitor_update(Doc.new(), buffer: :nope) end
  end

  test "gives every event once, in order, while other processes add them" do
    buffer = EventBuffer.new()
    parent = self()

    tasks =
      for id <- 1..4 do
        {:ok, awareness} = Awareness.new(Doc.with_options(%Doc.Options{client_id: id}))
        Awareness.monitor_update(awareness, buffer: buffer, metadata: id)

        Task.async(fn ->
          for n <- 1..2_000, do: Awareness.set_local_state(awareness, %{"n" => n})
          send(parent, :added)
        end)
      end

    taken = take_while_running(buffer, length(tasks), [])
    Task.await_many(tasks)
    events = Enum.concat(Enum.reverse(taken, [EventBuffer.take(buffer)]))

    per_client = Enum.frequencies_by(events, fn {_kind, _summary, _origin, id} -> id end)
    assert per_client == %{1 => 2_000, 2 => 2_000, 3 => 2_000, 4 => 2_000}

    for id <- 1..4 do
      # a client is added once, first, and then only updated
      assert [%{added: [^id]} | rest] = for({_, summary, _, ^id} <- events, do: summary)
      assert Enum.all?(rest, &match?(%{added: [], updated: [^id]}, &1))
    end
  end

  defp take_while_running(_buffer, 0, taken), do: taken

  defp take_while_running(buffer, running, taken) do
    taken = [EventBuffer.take(buffer) | taken]

    receive do
      :added -> take_while_running(buffer, running - 1, taken)
    after
      0 -> take_while_running(buffer, running, taken)
    end
  end

  test "size, take and clear refuse what is no buffer" do
    for fun <- [&EventBuffer.size/1, &EventBuffer.take/1, &EventBuffer.clear/1] do
      assert_raise FunctionClauseError, fn -> fun.(:nope) end
    end
  end
end
