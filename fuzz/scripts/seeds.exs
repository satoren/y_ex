# Writes inputs to start from into fuzz/seeds: MIX_ENV=test mix run fuzz/scripts/seeds.exs
import Bitwise

write = fn target, inputs ->
  dir = Path.join("fuzz/seeds", target)
  File.mkdir_p!(dir)
  for {input, i} <- Enum.with_index(inputs), do: File.write!(Path.join(dir, "#{i}"), input)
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

# The document that the option 2 starts with (see `fill/1` in fuzz/update.exs) sent again, as
# it is and with more behind it
alias Yex.LocalDoc
text = LocalDoc.text("t")

filled =
  LocalDoc.new(client_id: 9)
  |> LocalDoc.Text.insert(text, 0, "abc")
  |> LocalDoc.Text.delete(text, 1, 1)
  |> LocalDoc.Array.insert(LocalDoc.array("a"), 0, 1)
  |> LocalDoc.Map.set(LocalDoc.map("m"), "k", Yex.TextPrelim.from("x"))

resent =
  for doc <- [filled, LocalDoc.Text.insert(filled, text, 1, "de")],
      {flag, version} <- [{2, :v1}, {3, :v2}],
      do: <<flag, LocalDoc.encode_state_as_update!(doc, nil, version)::binary>>

updates
|> Enum.sort_by(fn {_, update} -> byte_size(update) end)
|> Enum.take_every(6)
|> Enum.with_index(fn {flag, update}, i -> <<flag ||| rem(i, 8) <<< 1, update::binary>> end)
|> then(fn updates ->
  write.("update", updates ++ resent)
  write.("native", updates)
end)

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
random = for i <- 1..40, do: :rand.bytes(20 + 8 * i)

# Edits of a nested array that random ones hardly ever get to. A step is the document (0 to
# 2), what to do (see `step/4` in fuzz/edits.exs) and its choices, one byte each.
create = [0, 6, 1, 0, 6]
delete_inner = &[0, 6, 2, &1, 1, 3, 0]
delete_outer = &[&1, 6, 1, 0, 1, 3, 0]
sync = fn to, from -> [to, 2, from, 0] end
undo = [0, 3]

undone = [
  # an update from before the undo, for the array that came back without an element
  [create, sync.(1, 0), [1, 6, 2, 3, 0, 0]] ++
    [delete_inner.(0), delete_outer.(0), undo, [0, 0, 3]],
  # a second undo, after another document deleted what the first one brought back
  [create, delete_inner.(1), delete_outer.(0), undo] ++
    [sync.(1, 0), delete_outer.(1), sync.(0, 1), undo]
]

write.("edits", random ++ for(steps <- undone, do: IO.iodata_to_binary([1, 0 | steps])))

paths = ["$", "@", "$.m.k", "$..k", "$.a[-1].k[*]", "$['m','a']", "$.m.n[0:2]", "$.x[0][0]"]

write.(
  "yrs",
  for(path <- paths, do: <<1, path::binary>>) ++
    [
      <<0, 12, 3, 0, 4, 0>>,
      # an element with bytes in an attribute, then a text with an embed
      <<2, 1, 12>>,
      <<2, 0, 1, 0, 1, 5>>
    ]
)
