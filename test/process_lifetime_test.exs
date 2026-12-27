defmodule Yex.ProcessLifetimeTest do
  # The processes behind documents and awarenesses must not outlive the processes that
  # can use them. They wait 30 s before stopping; `expire/1` ends that wait at once.
  use ExUnit.Case, async: true

  alias Yex.{Awareness, Doc, Map, Text}
  alias Yex.Pure.DocProc

  # runs `fun` in a process that stays until `stop/1`; returns {pid, result}
  defp worker(fun) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {self(), fun.()})
        receive do: (:stop -> :ok)
      end)

    assert_receive {^pid, result}, 5_000
    {pid, result}
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp proc(%Doc{reference: ref}), do: DocProc.proc(ref)
  defp proc(%Awareness{reference: pid}), do: pid

  # Ends the wait of an unused process. Its `:DOWN` messages may still be on their way, so
  # this asks until it stops.
  defp expire(handle) do
    pid = proc(handle)
    ref = Process.monitor(pid)

    Enum.reduce_while(1..100, :alive, fn _, _ ->
      send(pid, :stop_if_unused)

      receive do
        {:DOWN, ^ref, _, _, reason} -> {:halt, reason}
      after
        10 -> {:cont, :alive}
      end
    end)
  end

  defp lives?(handle) do
    pid = proc(handle)
    # lets the :DOWN messages of processes that just exited arrive
    Process.sleep(50)
    send(pid, :stop_if_unused)
    _ = :sys.get_state(pid)
    true
  catch
    :exit, _ -> false
  end

  test "a document stops after its worker" do
    {pid, doc} =
      worker(fn ->
        doc = Doc.new()
        Text.insert(Doc.get_text(doc, "t"), 0, "hello")
        doc
      end)

    assert lives?(doc)
    stop(pid)
    assert expire(doc) == :normal
  end

  test "an unused document waits before it stops" do
    {pid, doc} = worker(fn -> Doc.new() end)
    stop(pid)
    Process.sleep(50)
    {:dictionary, dict} = Process.info(proc(doc), :dictionary)
    assert is_reference(dict[:yex_pure_linger])
    doc = %{doc | worker_pid: self()}
    Text.insert(Doc.get_text(doc, "t"), 0, "taken over")
    assert lives?(doc)
    assert Text.to_string(Doc.get_text(doc, "t")) == "taken over"
  end

  test "a document stops when its worker died inside a transaction" do
    {pid, doc} =
      worker(fn ->
        doc = Doc.new()
        Yex.Nif.doc_begin_transaction(doc, nil)
        doc
      end)

    stop(pid)
    assert expire(doc) == :normal
  end

  test "a document lives with the given worker, not with its creator" do
    {worker, _} = worker(fn -> nil end)
    {creator, doc} = worker(fn -> Doc.new(worker) end)
    stop(creator)
    assert lives?(doc)
    stop(worker)
    assert expire(doc) == :normal
  end

  test "a document stays while another process uses it" do
    {pid, doc} = worker(fn -> Doc.new() end)
    doc = %{doc | worker_pid: self()}
    text = Doc.get_text(doc, "t")
    stop(pid)
    assert lives?(doc)
    Text.insert(text, 0, "still here")
    assert Text.to_string(text) == "still here"
  end

  test "sub documents stop after their parent" do
    {pid, docs} =
      worker(fn ->
        doc = Doc.new()
        sub = Doc.new()
        Map.set(Doc.get_map(doc, "m"), "sub", sub)
        copy = Doc.new()
        :ok = Yex.apply_update(copy, Yex.encode_state_as_update!(doc))
        [doc, sub, copy, Map.fetch!(Doc.get_map(copy, "m"), "sub")]
      end)

    stop(pid)
    for doc <- docs, do: assert(expire(doc) == :normal)
  end

  test "an inserted sub document stays while its parent does" do
    parent = Doc.new()
    map = Doc.get_map(parent, "m")

    {pid, sub} =
      worker(fn ->
        sub = Doc.new()
        Map.set(%{map | doc: %{map.doc | worker_pid: self()}}, "sub", sub)
        sub
      end)

    stop(pid)
    assert lives?(sub)
    assert %Doc{} = Map.fetch!(map, "sub")
  end

  test "a removed sub document does not stay for its parent" do
    parent = Doc.new()
    map = Doc.get_map(parent, "m")

    {pid, sub} =
      worker(fn ->
        sub = Doc.new()
        Map.set(%{map | doc: %{map.doc | worker_pid: self()}}, "sub", sub)
        sub
      end)

    stop(pid)
    Map.delete(map, "sub")
    assert expire(sub) == :normal
  end

  test "a sub document in use outlives its parent as a document of its own" do
    {pid, {parent, sub}} =
      worker(fn ->
        parent = Doc.new()
        sub = Doc.new()
        Map.set(Doc.get_map(parent, "m"), "sub", sub)
        {parent, sub}
      end)

    sub = %{sub | worker_pid: self()}
    text = Doc.get_text(sub, "t")
    stop(pid)
    assert expire(parent) == :normal
    assert lives?(sub)
    Text.insert(text, 0, "x")
    assert :ok = Doc.load(sub)
    Map.set(Doc.get_map(Doc.new(), "m"), "sub", sub)
  end

  test "an awareness and its document stop after their worker" do
    {pid, {doc, awareness}} =
      worker(fn ->
        doc = Doc.new()
        {:ok, awareness} = Awareness.new(doc)
        Awareness.set_local_state(awareness, %{"name" => "a"})
        {doc, awareness}
      end)

    assert lives?(awareness)
    stop(pid)
    assert expire(doc) == :normal
    assert expire(awareness) == :normal
  end
end
