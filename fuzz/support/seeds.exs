# Writes inputs to start from into fuzz/corpus: MIX_ENV=test mix run fuzz/support/seeds.exs
import Bitwise

write = fn target, inputs ->
  dir = Path.join("fuzz/corpus", target)
  File.mkdir_p!(dir)
  for {input, i} <- Enum.with_index(inputs), do: File.write!(Path.join(dir, "seed-#{i}"), input)
end

# updates that yrs wrote, with the options in the first byte
updates =
  for file <- Path.wildcard("test/fixtures/yrs/*.bin"),
      %{obs: obs} <-
        file |> File.read!() |> :erlang.binary_to_term() |> Map.fetch!(:runs) |> Enum.take(2),
      {:check, docs, _} <- obs,
      {_, snap} <- docs,
      {flag, update} <- [{0, snap.v1}, {1, snap.v2}],
      byte_size(update) < 1500,
      uniq: true,
      do: {flag, update}

updates
|> Enum.sort_by(fn {_, update} -> byte_size(update) end)
|> Enum.take_every(6)
|> Enum.with_index(fn {flag, update}, i -> <<flag ||| rem(i, 8) <<< 1, update::binary>> end)
|> then(&write.("update", &1))

write.("codecs", [
  <<0, 0, 0, 1, 0>>,
  <<2, 0, 1, 2, 0>>,
  <<4, 1, 1, 0, 2, 1, 1, 1, 5>>,
  <<6, ~s({"item":{"client":1,"clock":2},"assoc":0})>>,
  <<8, 1, 5, 1, 9, ~s({"a":[1]})>>,
  <<10, "$.m.k['a'][0:2]..*">>,
  <<12, 1, 1, 3>>
])

:rand.seed(:exsss, 1)
write.("edits", for(i <- 1..40, do: :rand.bytes(20 + 8 * i)))
