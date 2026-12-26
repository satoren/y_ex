defmodule Yex.EncodeWalkTest do
  use ExUnit.Case, async: true
  alias Yex.LocalDoc
  alias Yex.LocalDoc.{Array, Map, Text}
  alias Yex.Pure.{Update, UpdateV2}

  # The v1 encoder walks each client's structs by clock and writes the common ones itself;
  # the v2 encoder goes another way. Both must hold the same, for any document and any
  # remote state vector.
  test "v1 and v2 updates hold the same" do
    t = LocalDoc.text("t")
    a = LocalDoc.array("a")
    m = LocalDoc.map("m")

    for seed <- 1..10 do
      :rand.seed(:exsss, {seed, 3, 1})
      docs = for c <- [3_000_000_001, 5, 4_000_000_003], do: LocalDoc.new(client_id: c)

      docs =
        Enum.reduce(1..120, docs, fn _, docs ->
          try do
            step(docs, t, a, m)
          rescue
            ArgumentError -> docs
          end
        end)

      check(docs)
    end
  end

  defp step(docs, t, a, m) do
    k = :rand.uniform(3) - 1
    d = Enum.at(docs, k)
    n = Text.length(d, t)

    d =
      case :rand.uniform(7) do
        1 -> Text.insert(d, t, :rand.uniform(n + 1) - 1, Enum.random(["x", "yz", "é"]))
        2 when n > 2 -> Text.delete(d, t, :rand.uniform(n - 2) - 1, 1)
        3 -> Text.insert(d, t, :rand.uniform(n + 1) - 1, "b", %{"bold" => true})
        4 -> Array.push(d, a, :rand.uniform(9))
        5 -> Map.set(d, m, "k#{:rand.uniform(3)}", "v#{:rand.uniform(9)}")
        _ -> Text.insert(d, t, n, "e")
      end

    other = rem(k + 1, 3)
    {:ok, u} = LocalDoc.encode_state_as_update(d, nil)

    {:ok, o} =
      if :rand.uniform(3) == 1,
        do: LocalDoc.apply_update(Enum.at(docs, other), u),
        else: {:ok, Enum.at(docs, other)}

    docs |> List.replace_at(k, d) |> List.replace_at(other, o)
  end

  defp check(docs) do
    for d <- docs, peer <- docs do
      {remote, _} = Update.decode_sv(LocalDoc.encode_state_vector(peer))

      for remote <- [%{}, remote, Elixir.Map.new(remote, fn {c, k} -> {c, div(k, 2)} end)] do
        v1 = d.store |> Update.encode_state_as_update(remote) |> Update.decode()
        v2 = d.store |> UpdateV2.encode_state_as_update(remote) |> UpdateV2.decode()
        assert v1 == v2
      end
    end
  end
end
