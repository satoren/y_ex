defmodule Yex.ArrayPushTest do
  # Pushed values are stored as chunks of one struct; that may not show outside.
  use ExUnit.Case, async: true

  alias Yex.{Doc, Array}
  alias Yex.Pure.DocProc

  defp store(%Doc{reference: pid}), do: DocProc.raw(pid, fn s -> {s, s} end)

  test "arrays grown by pushes encode like a single insert" do
    doc = Doc.new()
    a = Doc.get_array(doc, "a")
    for i <- 1..600, do: Array.push(a, i)

    s = store(doc)
    assert [{:any_chunks, _, 600}] = for({_, it} <- s.items, do: elem(it, 9))

    flat = Doc.new()
    Array.insert_list(Doc.get_array(flat, "a"), 0, Enum.to_list(1..600))
    {:ok, flat_u} = Yex.encode_state_as_update(flat)
    {:ok, u} = Yex.encode_state_as_update(doc)
    # same struct layout as one insert (only the client id differs)
    assert byte_size(u) == byte_size(flat_u)

    # splitting a chunked list (insert and delete in the middle)
    Array.insert(a, 300, "x")
    Array.delete_range(a, 10, 5)

    copy = Doc.new()
    {:ok, u} = Yex.encode_state_as_update(doc)
    :ok = Yex.apply_update(copy, u)
    assert Array.to_list(Doc.get_array(copy, "a")) == Array.to_list(a)
    assert length(Array.to_list(a)) == 596
  end
end
