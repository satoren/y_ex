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
end
