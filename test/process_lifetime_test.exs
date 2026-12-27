defmodule Yex.ProcessLifetimeTest do
  # Documents, awarenesses, subscriptions, undo managers and event buffers live as long as
  # something refers to their handles, as the NIF's resources did (Yex.Pure.Guard).
  use ExUnit.Case, async: true

  alias Yex.{Awareness, Doc, EventBuffer, Map, Subscription, Text, UndoManager}
  alias Yex.Pure.{DocProc, Guard}
  alias Yex.Pure.Guard.Polling

  # A process that runs `fun.(what it returned last)` for `on/2` and keeps only what that
  # returns. What the test gets is `show.(result)`, so that it holds no handle itself.
  defp holder do
    pid = spawn_link(fn -> hold(nil) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp hold(kept) do
    receive do
      {:on, from, ref, fun} ->
        {shown, kept} = fun.(kept)
        send(from, {ref, shown})
        :erlang.garbage_collect()
        hold(kept)

      :stop ->
        :ok
    end
  end

  # fun.(kept) -> {shown to the test, kept from now on}
  defp on(pid, fun) do
    ref = make_ref()
    send(pid, {:on, self(), ref, fun})
    assert_receive {^ref, shown}, 5_000
    shown
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp pid(%Doc{reference: ref}), do: DocProc.proc(ref)
  defp pid(%Awareness{reference: {:yex_awareness, pid, _}}), do: pid

  # what would happen by itself within some seconds: idle processes clean up, and guards
  # without native code are looked at
  defp settle(pids) do
    :erlang.garbage_collect()
    for pid <- pids, do: :erlang.garbage_collect(pid)
    Process.sleep(2)
    look()
  end

  if Guard.implementation() == Polling,
    do: defp(look, do: Polling.sweep()),
    else: defp(look, do: :ok)

  defp stops?(pid, others \\ []) do
    Enum.any?(1..200, fn _ ->
      settle([pid | others])
      not Process.alive?(pid)
    end)
  end

  defp stays?(pid) do
    for _ <- 1..10, do: settle([pid])
    Process.alive?(pid)
  end

  defp state(pid), do: :sys.get_state(pid).store

  defp until(pid, fun) do
    Enum.any?(1..200, fn _ ->
      settle([pid])
      fun.(state(pid))
    end)
  end

  describe "a document" do
    test "stops when its handle is collected, in a process that goes on" do
      holder = holder()

      pid =
        on(holder, fn _ ->
          doc = Doc.new()
          Text.insert(Doc.get_text(doc, "t"), 0, "hello")
          {pid(doc), doc}
        end)

      assert stays?(pid)
      on(holder, fn _ -> {:ok, nil} end)
      assert stops?(pid)
    end

    test "stays with a shared type of it" do
      holder = holder()

      pid =
        on(holder, fn _ ->
          text = Doc.get_text(Doc.new(), "t")
          {pid(text.doc), text}
        end)

      assert stays?(pid)
      on(holder, fn text -> {Text.insert(text, 0, "x"), text} end)
      on(holder, fn _ -> {:ok, nil} end)
      assert stops?(pid)
    end

    test "stops after the process that held it" do
      holder = holder()

      pid =
        on(holder, fn _ ->
          doc = Doc.new()
          Text.insert(Doc.get_text(doc, "t"), 0, "hello")
          {pid(doc), doc}
        end)

      stop(holder)
      assert stops?(pid)
    end

    test "survives the process that made it, however long, while it is held" do
      holder = holder()
      doc = on(holder, fn _ -> {Doc.new(), nil} end)
      stop(holder)
      assert stays?(pid(doc))
      doc = %{doc | worker_pid: self()}
      Text.insert(Doc.get_text(doc, "t"), 0, "taken over")
      assert Text.to_string(Doc.get_text(doc, "t")) == "taken over"
    end

    test "stops when its holder died inside a transaction" do
      holder = holder()

      pid =
        on(holder, fn _ ->
          doc = Doc.new()
          {pid(doc), Yex.Nif.doc_begin_transaction(doc, nil)}
        end)

      assert stays?(pid)
      stop(holder)
      assert stops?(pid)
    end

    test "many made and dropped in one process do not pile up" do
      holder = holder()

      pids =
        on(holder, fn _ ->
          pids =
            for i <- 1..5_000 do
              doc = Doc.new()
              if rem(i, 2) == 0, do: Text.insert(Doc.get_text(doc, "t"), 0, "x")
              pid(doc)
            end

          {pids, nil}
        end)

      # on their own, soon after their last use
      assert Enum.any?(1..100, fn _ ->
               Process.sleep(100)
               not Enum.any?(pids, &Process.alive?/1)
             end)
    end
  end

  describe "subdocuments" do
    test "stop with their parent" do
      holder = holder()

      pids =
        on(holder, fn _ ->
          doc = Doc.new()
          sub = Doc.new()
          Map.set(Doc.get_map(doc, "m"), "sub", sub)
          copy = Doc.new()
          :ok = Yex.apply_update(copy, Yex.encode_state_as_update!(doc))
          docs = [doc, sub, copy, Map.fetch!(Doc.get_map(copy, "m"), "sub")]
          {Enum.map(docs, &pid/1), docs}
        end)

      on(holder, fn _ -> {:ok, nil} end)
      for pid <- pids, do: assert(stops?(pid))
    end

    test "stay with their parent" do
      parent = Doc.new()
      map = Doc.get_map(parent, "m")
      holder = holder()

      sub =
        on(holder, fn _ ->
          sub = Doc.new()
          Map.set(%{map | doc: %{map.doc | worker_pid: self()}}, "sub", sub)
          {pid(sub), nil}
        end)

      stop(holder)
      assert stays?(sub)
      assert pid(Map.fetch!(map, "sub")) == sub

      Map.delete(map, "sub")
      assert stops?(sub, [pid(parent)])
      assert Yex.Pure.Subdocs.subdocs(state(pid(parent))) == %{}
      assert Map.to_map(map) == %{}
    end

    test "in use outlive their parent as documents of their own" do
      holder = holder()

      {parent, sub} =
        on(holder, fn _ ->
          parent = Doc.new()
          sub = Doc.new()
          Map.set(Doc.get_map(parent, "m"), "sub", sub)
          {{pid(parent), sub}, parent}
        end)

      stop(holder)
      assert stops?(parent)
      sub = %{sub | worker_pid: self()}
      assert stays?(pid(sub))
      Text.insert(Doc.get_text(sub, "t"), 0, "x")
      assert :ok = Doc.load(sub)
      Map.set(Doc.get_map(Doc.new(), "m"), "sub", sub)
    end
  end

  describe "subscriptions" do
    test "end with the process that made them, and do not keep the document then" do
      holder = holder()
      doc = Doc.new()
      array = Doc.get_array(doc, "a")

      on(holder, fn _ ->
        doc = %{doc | worker_pid: self()}
        {:ok, _} = Doc.monitor_update(doc)
        Yex.SharedType.observe(%{array | doc: doc})
        {:ok, nil}
      end)

      assert stays?(pid(doc))
      assert map_size(state(pid(doc)).subs) == 2
      stop(holder)
      assert until(pid(doc), &(&1.subs == %{}))
      # (the document is still used here, or it would be gone too)
      assert Doc.guid(doc)

      # the default metadata of a monitor is the document itself
      other = holder()

      pid =
        on(other, fn _ ->
          doc = Doc.new()
          {:ok, _} = Doc.monitor_update(doc)
          {pid(doc), nil}
        end)

      assert stays?(pid)
      stop(other)
      assert stops?(pid)
    end

    test "keep the document while they are registered" do
      holder = holder()

      {pid, ref} =
        on(holder, fn _ ->
          doc = Doc.new()
          {:ok, ref} = Doc.monitor_update(doc, metadata: nil)
          {{pid(doc), ref}, nil}
        end)

      assert stays?(pid)
      on(holder, fn _ -> {Subscription.unsubscribe(ref), nil} end)
      assert stops?(pid)
    end
  end

  describe "undo managers" do
    test "stop tracking when they are collected" do
      holder = holder()
      doc = Doc.new()
      text = Doc.get_text(doc, "t")

      on(holder, fn _ ->
        {:ok, um} = UndoManager.new(%{doc | worker_pid: self()}, text)
        {:ok, um}
      end)

      Text.insert(text, 0, "x")
      assert stays?(pid(doc))
      assert on(holder, fn um -> {UndoManager.can_undo?(um), um} end)
      on(holder, fn _ -> {:ok, nil} end)
      assert until(pid(doc), &(Yex.Pure.Undo.managers(&1) == %{}))
      assert Text.to_string(text) == "x"
    end

    test "go on without the process that made them" do
      holder = holder()
      doc = Doc.new()
      text = Doc.get_text(doc, "t")

      um =
        on(holder, fn _ ->
          {:ok, um} = UndoManager.new(%{doc | worker_pid: self()}, text)
          {um, nil}
        end)

      stop(holder)
      Text.insert(text, 0, "x")
      assert stays?(pid(doc))
      um = %{um | doc: doc}
      assert UndoManager.can_undo?(um)
      UndoManager.undo(um)
      assert Text.to_string(text) == ""
    end

    test "stay while they are observed, and keep the document while they are held" do
      holder = holder()

      pid =
        on(holder, fn _ ->
          doc = Doc.new()
          {:ok, um} = UndoManager.new(doc, Doc.get_text(doc, "t"))
          ref = UndoManager.observe(um)
          {pid(doc), {ref, Doc.get_text(doc, "t")}}
        end)

      assert stays?(pid)
      assert map_size(Yex.Pure.Undo.managers(state(pid))) == 1

      on(holder, fn {ref, _text} -> {Subscription.unsubscribe(ref), nil} end)
      assert stops?(pid)
    end
  end

  test "an awareness keeps its document and stops when it is collected" do
    holder = holder()

    {doc, awareness} =
      on(holder, fn _ ->
        doc = Doc.new()
        {:ok, awareness} = Awareness.new(doc)
        Awareness.set_local_state(awareness, %{"name" => "a"})
        {{pid(doc), pid(awareness)}, awareness}
      end)

    assert stays?(awareness)
    assert stays?(doc)

    # so does a subscription to it
    on(holder, fn awareness ->
      _ = Awareness.monitor_change(awareness)
      {:ok, nil}
    end)

    assert stays?(awareness)

    stop(holder)
    assert stops?(awareness)
    assert stops?(doc)
  end

  test "an event buffer is freed when it is collected" do
    holder = holder()
    entry = fn ref -> :ets.member(:yex_pure_event_buffers, ref) end

    ref =
      on(holder, fn _ ->
        buffer = EventBuffer.new()
        {elem(buffer, 0), buffer}
      end)

    for _ <- 1..5, do: settle([])
    assert entry.(ref)
    on(holder, fn _ -> {:ok, nil} end)

    assert Enum.any?(1..200, fn _ ->
             settle([])
             not entry.(ref)
           end)
  end

  test "a document stays until a running call on it is answered" do
    # nothing refers to the handle any more once the call is sent
    for _ <- 1..200 do
      assert is_binary(Doc.guid(Doc.new()))
    end
  end
end
