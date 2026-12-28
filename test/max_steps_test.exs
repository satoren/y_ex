defmodule Yex.MaxStepsTest do
  # The limit on what an update may cost beyond its size: `:max_steps` of
  # LocalDoc.apply_update/4 and `:max_update_steps` of the servers.
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Yex.{LocalDoc, LocalSharedDoc, LocalSync}
  alias Yex.LocalDoc.{Array, Text}

  @list LocalDoc.array("a")
  @text LocalDoc.text("t")

  defp uint(n), do: n |> Yex.Pure.Lib0.var_uint() |> IO.iodata_to_binary()

  # `n` values of client 1, each put at the front of the list
  defp ones(n), do: [uint(n), 1, 0, List.duplicate([0x08, 1, 1, "a", 1, 125, 1], n)]

  # as many of client 9, whose first one waits for the last of client 1: each has to go
  # past all of client 1's
  defp nines(n) do
    first = [0x88, 1, uint(n - 1), 1, 125, 2]
    [uint(n + 1), 9, 0, first, List.duplicate([0x08, 1, 1, "a", 1, 125, 3], n)]
  end

  defp update(clients), do: IO.iodata_to_binary([length(clients), clients, 0])

  # values of client 2 all over a long list of client 1
  defp cuts(n) do
    list = [1, 1, 0, 0x08, 1, 1, "a", uint(4 * n), List.duplicate([125, 1], 4 * n)]
    places = for i <- 1..n, do: if(rem(i, 2) == 0, do: i, else: 4 * n - i)
    update([[uint(n), 2, 0, for(i <- places, do: [0x88, 1, uint(i), 1, 125, 2])], list])
  end

  describe "apply_update/4 with :max_steps" do
    test "refuses an update that costs more, and leaves the document alone" do
      doc = LocalDoc.new() |> Text.insert(@text, 0, "here")

      for update <- [update([nines(500), ones(500)]), cuts(3000)] do
        assert {:error, :too_many_steps} =
                 LocalDoc.apply_update(doc, update, :v1, max_steps: 5000)

        {:ok, v2} = LocalDoc.Update.to_v2(update)
        assert {:error, :too_many_steps} = LocalDoc.apply_update(doc, v2, :v2, max_steps: 5000)

        # with a limit that is high enough it is as without one
        {:ok, limited} = LocalDoc.apply_update(doc, update, :v1, max_steps: 10_000_000)
        {:ok, free} = LocalDoc.apply_update(doc, update)
        assert LocalDoc.encode_state_as_update!(limited) == LocalDoc.encode_state_as_update!(free)
      end
    end

    test "does not count the size of an update" do
      doc =
        Enum.reduce(1..3000, LocalDoc.new(), fn i, doc ->
          doc |> Text.insert(@text, div(i, 2), "é") |> Array.insert(@list, 0, i)
        end)

      update = LocalDoc.encode_state_as_update!(doc)
      assert {:ok, loaded} = LocalDoc.apply_update(LocalDoc.new(), update, :v1, max_steps: 1)
      assert Text.to_string(loaded, @text) == Text.to_string(doc, @text)
    end

    test "counts what splitting a list goes through, whichever way it is held" do
      list = [1, 1, 0, 0x08, 1, 1, "a", uint(20_000), List.duplicate([125, 1], 20_000)]
      {:ok, flat} = LocalDoc.apply_update(LocalDoc.new(), update([list]))

      at = fn client, places ->
        update([
          [uint(length(places)), client, 0, for(i <- places, do: [0x88, 1, uint(i), 1, 125, 2])]
        ])
      end

      # near the end of a flat list, and then near the start of its chunks
      assert {:error, :too_many_steps} =
               LocalDoc.apply_update(flat, at.(2, [19_000]), :v1, max_steps: 10)

      {:ok, chunked} = LocalDoc.apply_update(flat, at.(2, [19_000]))
      front = at.(3, Enum.to_list(1..50))

      assert {:error, :too_many_steps} =
               LocalDoc.apply_update(chunked, front, :v1, max_steps: 100)

      assert {:ok, _} = LocalDoc.apply_update(chunked, front, :v1, max_steps: 1000)
    end

    test "leaves people who write at the same place much room" do
      start = LocalDoc.new(client_id: 1) |> Text.insert(@text, 0, "0123456789")

      updates =
        for client <- 2..100 do
          {:ok, doc} =
            LocalDoc.new(client_id: client)
            |> LocalDoc.apply_update(LocalDoc.encode_state_as_update!(start))

          changed =
            Enum.reduce(1..20, doc, fn i, doc ->
              doc |> Text.insert(@text, 5, "x") |> Array.insert(@list, 0, i)
            end)

          LocalDoc.diff(doc, changed)
        end

      {:ok, all} = LocalDoc.Update.merge(updates)
      assert {:ok, _} = LocalDoc.apply_update(start, all, :v1, max_steps: 100_000)
    end

    test "counts for each update of a transaction, and not for the edits after it" do
      update = update([nines(100), ones(100)])

      doc =
        LocalDoc.transaction(LocalDoc.new(), fn doc ->
          {:ok, doc} = LocalDoc.apply_update(doc, update, :v1, max_steps: 11_000)
          {:ok, doc} = LocalDoc.apply_update(doc, update, :v1, max_steps: 1)
          assert doc.store.txn.steps_left == :infinity
          doc
        end)

      assert Array.length(doc, @list) == 201
    end

    test "raises for another value" do
      for bad <- [0, -1, 1.5, "1000"] do
        assert_raise ArgumentError, ~r/limit of steps/, fn ->
          LocalDoc.apply_update(LocalDoc.new(), <<0, 0>>, :v1, max_steps: bad)
        end
      end
    end
  end

  describe "a server with :max_update_steps" do
    defp send_update(pid, update) do
      message = LocalSync.encode!({:sync, {:sync_update, update}})
      assert :ok = LocalSharedDoc.send_yjs_message(pid, message)
    end

    # from a process of its own, which is the origin
    defp send_as_other(pid, update),
      do: Task.await(Task.async(fn -> send_update(pid, update) end))

    defp start(opts) do
      start_supervised!({LocalSharedDoc, [doc_name: "doc", auto_exit: false] ++ opts})
    end

    defp count(pid), do: LocalSharedDoc.read(pid, &Array.length(&1, @list))

    test "drops an update that costs more, and goes on" do
      pid = start(max_update_steps: 5000)

      log =
        capture_log(fn ->
          send_update(pid, update([nines(500), ones(500)]))
          assert count(pid) == 0
        end)

      assert log =~ "too_many_steps"

      send_update(pid, update([ones(500)]))
      assert count(pid) == 500
    end

    test "counts what waited for the one who sent it" do
      pid = start(max_update_steps: 5000)
      send_as_other(pid, update([nines(500)]))
      assert count(pid) == 0

      log =
        capture_log(fn ->
          # what the other one's update waits for: it is that one which is dropped
          send_update(pid, update([ones(500)]))
          assert count(pid) == 500
        end)

      assert log =~ "too_many_steps"
    end

    test "takes what waited once it can go in" do
      pid = start(max_update_steps: 1_000_000)
      send_as_other(pid, update([nines(50)]))
      send_update(pid, update([ones(50)]))
      assert count(pid) == 101
    end

    test "has no limit by default" do
      pid = start([])
      send_update(pid, update([nines(500), ones(500)]))
      assert count(pid) == 1001
    end

    defmodule Stored do
      @behaviour Yex.LocalSharedDoc.Persistence
      def bind(update, _name, doc) do
        {:ok, doc} = LocalDoc.apply_update(doc, update)
        {doc, nil}
      end
    end

    test "loads what is stored without a limit" do
      stored = update([nines(500), ones(500)])
      pid = start(max_update_steps: 5000, persistence: {Stored, stored})
      assert count(pid) == 1001
    end

    defmodule Kept do
      @behaviour Yex.LocalSharedDoc.Persistence
      def bind({_pid, update} = arg, _name, doc) do
        {:ok, doc} = LocalDoc.apply_update(doc, update)
        {doc, arg}
      end

      def unbind({pid, _}, _name, doc),
        do: send(pid, {:saved, LocalDoc.encode_state_as_update!(doc)})
    end

    defp restart(pid, opts) do
      GenServer.stop(pid)
      assert_receive {:saved, saved}
      stop_supervised(LocalSharedDoc)
      start([persistence: {Kept, {self(), saved}}] ++ opts)
    end

    test "saves what waits with the document, and limits it when it is loaded again" do
      limit = [max_update_steps: 5000]
      pid = start([persistence: {Kept, {self(), <<0, 0>>}}] ++ limit)
      send_as_other(pid, update([nines(50)]))
      pid = restart(pid, limit)
      assert count(pid) == 0
      send_update(pid, update([ones(50)]))
      assert count(pid) == 101

      pid =
        start_supervised!(
          {LocalSharedDoc,
           [doc_name: "b", auto_exit: false, persistence: {Kept, {self(), <<0, 0>>}}] ++ limit},
          id: :b
        )

      send_as_other(pid, update([nines(500)]))
      GenServer.stop(pid)
      assert_receive {:saved, saved}
      stop_supervised(LocalSharedDoc)
      pid = start([persistence: {Kept, {self(), saved}}] ++ limit)

      assert capture_log(fn ->
               send_update(pid, update([ones(500)]))
               assert count(pid) == 500
             end) =~ "too_many_steps"
    end

    test "does not start with another value" do
      Process.flag(:trap_exit, true)

      assert {:error, {%ArgumentError{}, _}} =
               LocalSharedDoc.start_link(doc_name: "doc", max_update_steps: 0)
    end
  end
end
