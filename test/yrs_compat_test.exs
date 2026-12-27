defmodule Yex.YrsCompatTest do
  # Yex.LocalDoc and Yex.Doc, which is yrs, exchange updates. (How documents behave is
  # compared with Yjs, see test/yjs_scenario_test.exs.)
  use ExUnit.Case, async: true

  alias Yex.{Doc, LocalApi, Scenario}

  @moduletag :yrs_compat

  # Every update recorded there, by yrs 0.28 (this suite ran on it then), must
  # give the contents seen there.
  for file <- Path.wildcard(Path.join(__DIR__, "fixtures/yrs/*.bin")) do
    @external_resource file

    @tag fixture: file
    test "loads what yrs wrote: " <> Path.basename(file, ".bin"), %{fixture: file} do
      %{config: config, runs: runs} = file |> File.read!() |> :erlang.binary_to_term()

      for %{seed: seed, obs: obs} <- runs, {{:check, docs, _}, i} <- Enum.with_index(obs) do
        for {id, snap} <- docs, version <- [:v1, :v2] do
          doc = LocalApi.Doc.new(offset_kind: config.offset_kind)
          :ok = LocalApi.apply_update(doc, Map.fetch!(snap, version), version)
          assert {seed, i, id, Scenario.snapshot(doc).roots} == {seed, i, id, snap.roots}
        end
      end
    end
  end

  test "yrs loads what LocalDoc wrote" do
    config = %{
      client_ids: [10, 20, 30],
      offset_kind: :utf16,
      skip_gc: false,
      undo: [:tracked, nil, :all],
      steps: 160,
      check_every: 16
    }

    for seed <- 1..12 do
      {_ops, obs} = Scenario.generate(config, seed)

      for {{:check, docs}, i} <- Enum.with_index(obs), {id, snap} <- docs do
        for {apply, version} <- [{&Yex.apply_update/2, :v1}, {&Yex.apply_update_v2/2, :v2}] do
          doc = Doc.new()
          :ok = apply.(doc, Map.fetch!(snap, version))
          assert {seed, i, id, contents(doc)} == {seed, i, id, contents(local(snap.v1))}
        end
      end
    end
  end

  defp local(update) do
    {:ok, doc} = Yex.LocalDoc.apply_update(Yex.LocalDoc.new(), update)
    doc
  end

  defp contents(%Doc{} = doc) do
    {
      Yex.Text.to_delta(Doc.get_text(doc, "t")),
      Yex.Array.to_json(Doc.get_array(doc, "a")),
      Yex.Map.to_json(Doc.get_map(doc, "m")),
      doc |> Doc.get_xml_fragment("x") |> Yex.XmlFragment.to_string() |> sort_attributes()
    }
  end

  defp contents(%Yex.LocalDoc{} = doc) do
    {
      Yex.LocalDoc.Text.to_delta(doc, Yex.LocalDoc.text("t")),
      Yex.LocalDoc.to_json(doc, Yex.LocalDoc.array("a")),
      Yex.LocalDoc.to_json(doc, Yex.LocalDoc.map("m")),
      doc
      |> Yex.LocalDoc.XmlFragment.to_string(Yex.LocalDoc.xml_fragment("x"))
      |> sort_attributes()
    }
  end

  # yrs writes the attributes of an element in no particular order
  defp sort_attributes(xml) do
    Regex.replace(~r/(?: [^ ="<>]+="[^"]*")+/, xml, fn attributes ->
      ~r/ [^ =]+="[^"]*"/
      |> Regex.scan(attributes)
      |> List.flatten()
      |> Enum.sort()
      |> Enum.join()
    end)
  end
end
