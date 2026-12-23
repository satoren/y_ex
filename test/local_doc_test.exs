defmodule Yex.LocalDocTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  doctest LocalDoc

  test "syncs with a process-backed Yex.Doc in both directions" do
    local =
      LocalDoc.new(client_id: 10)
      |> LocalDoc.text_insert("t", 0, "hello")
      |> LocalDoc.array_insert_list("a", 0, [1, "two"])
      |> LocalDoc.map_set("m", "k", %{"x" => 1})

    doc = Yex.Doc.new()
    {:ok, u} = LocalDoc.encode_state_as_update(local)
    :ok = Yex.apply_update(doc, u)
    assert Yex.Text.to_string(Yex.Doc.get_text(doc, "t")) == "hello"
    assert Yex.Array.to_list(Yex.Doc.get_array(doc, "a")) == [1.0, "two"]

    Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 5, " world")
    {:ok, sv} = LocalDoc.encode_state_vector(local)
    {:ok, diff} = Yex.encode_state_as_update(doc, sv)
    {:ok, local} = LocalDoc.apply_update(local, diff)
    assert LocalDoc.text_to_string(local, "t") == "hello world"
    assert LocalDoc.map_to_map(local, "m") == %{"k" => %{"x" => 1}}
  end

  test "transaction commits once and deletes" do
    doc =
      LocalDoc.new()
      |> LocalDoc.transaction(fn d ->
        Enum.reduce(1..100, d, fn i, d -> LocalDoc.text_insert(d, "t", i - 1, "x") end)
      end)
      |> LocalDoc.text_delete("t", 10, 80)

    assert LocalDoc.text_length(doc, "t") == 20
    assert {:error, {:encoding_exception, _}} = LocalDoc.apply_update(doc, <<1, 2, 3>>)
  end

  describe "transaction_with_update/3" do
    test "returns exactly the change, which brings a synced peer up to date" do
      doc = LocalDoc.new(client_id: 1) |> LocalDoc.text_insert("t", 0, "hello world")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(client_id: 2), state)
      {:ok, sv} = LocalDoc.encode_state_vector(doc)

      {doc, update} =
        LocalDoc.transaction_with_update(doc, fn d ->
          d
          |> LocalDoc.text_insert("t", 11, "!")
          |> LocalDoc.text_delete("t", 0, 6)
          |> LocalDoc.map_set("m", "k", 1)
          |> LocalDoc.array_push("a", "x")
        end)

      # no earlier delete exists, so it equals the diff against the state before it
      assert LocalDoc.encode_state_as_update(doc, sv) == {:ok, update}

      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.text_to_string(peer, "t") == "world!"
      assert LocalDoc.map_to_map(peer, "m") == %{"k" => 1.0}
      assert LocalDoc.array_to_list(peer, "a") == ["x"]
    end

    test "a delete alone gives an update, no change gives nil" do
      doc = LocalDoc.new() |> LocalDoc.text_insert("t", 0, "abc")
      {:ok, state} = LocalDoc.encode_state_as_update(doc)
      {:ok, peer} = LocalDoc.apply_update(LocalDoc.new(), state)

      {doc, update} = LocalDoc.transaction_with_update(doc, &LocalDoc.text_delete(&1, "t", 0, 1))
      {:ok, peer} = LocalDoc.apply_update(peer, update)
      assert LocalDoc.text_to_string(peer, "t") == "bc"

      assert {_, nil} = LocalDoc.transaction_with_update(doc, & &1)
      assert {_, nil} = LocalDoc.transaction_with_update(doc, &LocalDoc.map_delete(&1, "m", "k"))
    end

    test "is the update a Yex.Doc in the same state broadcasts" do
      {:ok, state} =
        LocalDoc.new(client_id: 7)
        |> LocalDoc.text_insert("t", 0, "abcdef")
        |> LocalDoc.text_delete("t", 1, 1)
        |> LocalDoc.encode_state_as_update()

      doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 8})
      :ok = Yex.apply_update(doc, state)
      {:ok, _} = Yex.Doc.monitor_update(doc)
      :ok = Yex.Text.insert(Yex.Doc.get_text(doc, "t"), 2, "Z")
      assert_receive {:update_v1, broadcast, _, _}

      {:ok, local} = LocalDoc.apply_update(LocalDoc.new(client_id: 8), state)

      assert {_, ^broadcast} =
               LocalDoc.transaction_with_update(local, &LocalDoc.text_insert(&1, "t", 2, "Z"))
    end
  end

  test "single reads agree with the whole array and map" do
    source = Yex.Doc.new()
    a = Yex.Doc.get_array(source, "a")
    Yex.Array.insert_list(a, 0, [1, "two", nil, %{"x" => [1]}])
    Yex.Array.push(a, Yex.MapPrelim.from(%{"nested" => Yex.TextPrelim.from("hi")}))
    Yex.Array.delete(a, 1)
    m = Yex.Doc.get_map(source, "m")
    Yex.Map.set(m, "nil", nil)
    Yex.Map.set(m, "k", "old")
    Yex.Map.set(m, "k", "new")
    Yex.Map.set(m, "arr", Yex.ArrayPrelim.from([1, true]))
    Yex.Map.set(m, "gone", 1)
    Yex.Map.delete(m, "gone")

    {:ok, u} = Yex.encode_state_as_update(source)
    {:ok, doc} = LocalDoc.apply_update(LocalDoc.new(), u)

    list = LocalDoc.array_to_list(doc, "a")
    assert List.last(list) == %{"nested" => "hi"}
    assert LocalDoc.array_length(doc, "a") == length(list)

    for i <- -6..6,
        do: assert(LocalDoc.array_fetch(doc, "a", i) == Enum.fetch(list, i))

    map = LocalDoc.map_to_map(doc, "m")
    assert map == %{"nil" => nil, "k" => "new", "arr" => [1.0, true]}

    for k <- ["nil", "k", "arr", "gone", "never"] do
      assert LocalDoc.map_fetch(doc, "m", k) == Map.fetch(map, k)
      assert LocalDoc.map_get(doc, "m", k, :none) == Map.get(map, k, :none)
      assert LocalDoc.map_has_key?(doc, "m", k) == Map.has_key?(map, k)
    end

    assert LocalDoc.array_get(doc, "a", 99, :none) == :none
    assert LocalDoc.array_fetch(doc, "missing", 0) == :error
    assert LocalDoc.array_length(doc, "missing") == 0
    assert LocalDoc.map_fetch(doc, "missing", "k") == :error
  end
end
