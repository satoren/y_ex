defmodule Yex.Pure.NativeHostileTest do
  # Input that the NIFs must survive as the Elixir code does: ids past 64 bits, updates made
  # to be much work, a process with a limit on its heap.
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.Pure.{Lib0, Native, Store, Update, UpdateV2}

  @big 0x1_0000_0000_0000_0000

  defp uint(n), do: Lib0.var_uint(n)
  defp bin(io), do: IO.iodata_to_binary(io)

  # one struct of client 1 in the root "a"
  defp in_root(ref, content), do: bin([1, 1, 1, 0, ref, 1, 1, ?a, content, 0])

  # structs: `[{client, struct}]`, one each, at clock 0
  defp clients(structs) do
    bin([uint(length(structs)), for({c, st} <- structs, do: [1, uint(c), 0, st]), 0])
  end

  defp load(update, version \\ :v1), do: LocalDoc.apply_update(LocalDoc.new(), update, version)

  defp assert_quick(fun) do
    {us, result} = :timer.tc(fun)
    assert us < 3_000_000, "took #{div(us, 1000)} ms"
    result
  end

  defmodule Server do
    use Yex.LocalDocServer
  end

  describe "a client id past 64 bits" do
    setup do
      # text "xy" with the "x" deleted: structs and a delete set
      update = bin([1, 1, uint(@big), 0, 4, 1, 1, ?a, 2, "xy", 1, uint(@big), 1, 0, 1])
      {:ok, update: update}
    end

    test "is encoded in every form", %{update: update} do
      {:ok, doc} = load(update)
      text = LocalDoc.text("a")
      assert LocalDoc.Text.to_string(doc, text) == "y"

      # enough structs for the encoders to go through the NIF
      doc =
        LocalDoc.transaction(doc, fn doc ->
          Enum.reduce(1..100, doc, fn _, doc -> LocalDoc.Text.insert(doc, text, 0, "z") end)
        end)

      for version <- [:v1, :v2] do
        {:ok, encoded} = LocalDoc.encode_state_as_update(doc, nil, version)
        {:ok, copy} = load(encoded, version)
        assert LocalDoc.Text.to_string(copy, text) == LocalDoc.Text.to_string(doc, text)
        assert copy.store.sv == doc.store.sv
      end

      {:ok, v2} = LocalDoc.Update.to_v2(update)
      assert {:ok, ^update} = LocalDoc.Update.to_v1(v2)
    end

    test "does not stop a server at the next sync", %{update: update} do
      {:ok, server} = Server.start_link([])
      message = &bin([0, &1, uint(byte_size(&2)), &2])
      from = self()
      Yex.LocalDocServer.process_message_v1(server, message.(2, update), from)

      assert {:ok, replies} =
               Yex.LocalDocServer.process_message_v1(server, message.(0, <<0>>), from)

      assert replies != []
      assert Process.alive?(server)
    end

    @tag skip: not Native.enabled?()
    test "is left to Elixir by every encoder" do
      ds = %{@big => [{0, 1}]}
      gc = %{kind: :gc, id: {@big, 0}, len: 1}
      assert Native.encode_ds(ds, [], false) == :fallback
      assert Native.encode_ds(%{}, [{@big, 0, 1}], true) == :fallback
      assert Native.encode_structs(%{}, %{}, [{@big, 0, 0}], {1, true}) == :fallback
      assert Native.encode_store_v2(%{}, %{}, [{@big, 0, 0}], <<0>>, {1, true}) == :fallback
      assert Native.encode_decoded_v2([{@big, [gc]}], <<0>>) == :fallback
    end
  end

  test "an origin at a clock past 62 bits is written in v2 as Elixir writes it" do
    far = 0x7000_0000_0000_0000
    item = [0x84, uint(2), uint(far), 1, ?x]
    update = clients([{1, item}])
    {clients, ds, _} = Update.decode_elixir(update)
    expected = UpdateV2.encode_decoded_elixir(Map.to_list(clients), ds, true)
    assert {:ok, ^expected} = LocalDoc.Update.to_v2(update)
  end

  describe "updates made to be much work" do
    @n 100_000

    test "a map with many keys, as a value and as JSON" do
      any = in_root(8, [1, 118, uint(@n), for(i <- 1..@n, do: [Lib0.var_string("k#{i}"), 126])])
      json = ["{", Enum.map_intersperse(1..@n, ",", &~s("k#{&1}":1)), "}"] |> bin()

      for update <- [any, in_root(5, Lib0.var_string(json))] do
        assert {:ok, doc} = assert_quick(fn -> load(update) end)
        assert [%{content: {_, value}}] = elem(Update.decode_elixir(update), 0)[1]
        assert %{} = value |> List.wrap() |> hd()
        assert Store.item(doc.store, {1, 0})
      end
    end

    test "repeated keys among many: the first one stays" do
      keys = Enum.concat(1..40, 1..40)
      any = for {k, i} <- Enum.with_index(keys), do: [Lib0.var_string("k#{k}"), 125, i]
      json = Enum.map_intersperse(Enum.with_index(keys), ",", fn {k, i} -> ~s("k#{k}":#{i}) end)

      for update <- [
            in_root(8, [1, 118, uint(80), any]),
            in_root(5, Lib0.var_string(bin(["{", json, "}"])))
          ] do
        {structs, _, _} = Update.decode(update)
        assert structs == elem(Update.decode_elixir(update), 0)
        [%{content: {_, value}}] = structs[1]
        assert %{"k1" => 0, "k17" => 16, "k40" => 39} = value |> List.wrap() |> hd()
      end
    end

    @tag skip: not Native.enabled?()
    test "many clients: empty, in the delete set, with ids that share their low bits" do
      empty = bin([uint(@n), for(i <- 1..@n, do: [0, uint(i), 0]), 0])
      in_ds = bin([1, 1, 1, 0, 0, 1, uint(@n), for(i <- 1..@n, do: [uint(i), 0])])
      gcs = clients(for i <- 1..@n, do: {i * 0x1000_0000_0000, [0, 1]})

      for update <- [empty, in_ds, gcs],
          do: assert({:ok, _} = assert_quick(fn -> load(update) end))
    end

    @tag skip: not Native.enabled?()
    test "clients that wait for each other in a chain, in either direction" do
      n = 50_000
      first = [4, 1, 1, ?a, 1, ?x]
      after_client = &[0x84, uint(&1), 0, 1, ?x]
      up = [{n, first} | for(i <- 1..(n - 1), do: {i, after_client.(i + 1)})]
      down = [{1, first} | for(i <- 2..n, do: {i, after_client.(i - 1)})]

      for structs <- [up, down] do
        update = clients(structs)
        assert {:ok, store} = assert_quick(fn -> Update.load_into_empty(%Store{}, update) end)
        assert map_size(store.sv) == n
        assert Yex.Pure.Text.to_string(store, {:root, "a"}) == String.duplicate("x", n)
      end
    end
  end

  test "loading keeps within the heap limit of the process" do
    big = :binary.copy(<<0>>, 5_000_000)
    map = LocalDoc.map("m")
    doc = LocalDoc.Map.set(LocalDoc.new(), map, "big", %Yex.Buffer{data: big})
    {:ok, update} = LocalDoc.encode_state_as_update(doc)

    task =
      Task.async(fn ->
        words = div(80_000_000, :erlang.system_info(:wordsize))
        Process.flag(:max_heap_size, %{size: words, kill: true, error_logger: false})
        {:ok, doc} = load(update)
        {:ok, %Yex.Buffer{data: data}} = LocalDoc.Map.fetch(doc, map, "big")
        byte_size(data)
      end)

    Process.unlink(task.pid)
    assert {:ok, 5_000_000} = Task.yield(task, 5_000) || Task.shutdown(task)
  end

  @tag skip: not Native.enabled?()
  test "many bytes written as JSON numbers leave the normal scheduler" do
    data = :binary.copy(<<0, 9, 10, 99, 100, 255>>, 500_000)
    embed = %{"b" => %Yex.Buffer{data: data}}
    s = LocalDoc.Text.insert_embed(LocalDoc.new(), LocalDoc.text("t"), 0, embed).store
    specs = Update.client_specs(s, %{})
    native = Update.native_specs(s, specs)
    assert Native.encode_structs_v1(s.items, s.index, native, true) == :dirty

    expected = bin(Update.encode_structs_elixir(s, specs))
    assert Native.encode_structs(s.items, s.index, native, {1, true}) == {:ok, expected}
  end

  test "short and long texts read the same" do
    text = LocalDoc.text("t")

    for n <- [0, 1, 31, 32, 33, 34, 100] do
      doc =
        Enum.reduce(1..n//1, LocalDoc.new(), fn i, doc ->
          doc = LocalDoc.Text.insert(doc, text, 0, <<?a + rem(i, 26)>> <> "é!")
          LocalDoc.Text.delete(doc, text, 0, 1)
        end)

      expected = if n > 0, do: String.duplicate("é!", n), else: ""
      assert LocalDoc.Text.to_string(doc, text) == expected
    end
  end
end
