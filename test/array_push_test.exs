defmodule Yex.ArrayPushTest do
  # Pushed values are stored as chunks of one struct; that may not show outside.
  use ExUnit.Case, async: true

  alias Yex.LocalDoc
  alias Yex.LocalDoc.Array

  @a LocalDoc.array("a")

  test "arrays grown by pushes encode like a single insert" do
    doc = Enum.reduce(1..600, LocalDoc.new(client_id: 1), &Array.push(&2, @a, &1))
    assert [{:any_chunks, _, 600}] = for({_, it} <- doc.store.items, do: elem(it, 9))

    flat = Array.insert_list(LocalDoc.new(client_id: 1), @a, 0, Enum.to_list(1..600))
    assert LocalDoc.encode_state_as_update!(doc) == LocalDoc.encode_state_as_update!(flat)

    # splitting a chunked list (insert and delete in the middle)
    doc = doc |> Array.insert(@a, 300, "x") |> Array.delete(@a, 10, 5)

    {:ok, copy} = LocalDoc.apply_update(LocalDoc.new(), LocalDoc.encode_state_as_update!(doc))
    assert Array.to_list(copy, @a) == Array.to_list(doc, @a)
    assert Array.length(doc, @a) == 596
  end
end
