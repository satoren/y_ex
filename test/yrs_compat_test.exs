defmodule Yex.YrsCompatTest do
  # Loads what the Rust (yrs) build of y_ex encoded, as when a stored document or a peer
  # still comes from it: every update recorded there must give the contents seen there.
  # (How documents behave is compared with Yjs, see test/yjs_scenario_test.exs.)
  # The fixtures come from test/fixtures/yrs/generate.exs, see Yex.YrsScenario.
  use ExUnit.Case, async: true

  alias Yex.YrsScenario

  @moduletag :yrs_compat

  for file <- Path.wildcard(Path.join(__DIR__, "fixtures/yrs/*.bin")) do
    @external_resource file

    @tag fixture: file
    test Path.basename(file, ".bin"), %{fixture: file} do
      %{config: config, runs: runs} = file |> File.read!() |> :erlang.binary_to_term()

      for %{seed: seed, obs: obs} <- runs, {{:check, docs, _}, i} <- Enum.with_index(obs) do
        for {id, snap} <- docs,
            {fun, update} <- [apply_update_v1: snap.v1, apply_update_v2: snap.v2] do
          doc = Yex.Doc.with_options(%Yex.Doc.Options{offset_kind: config.offset_kind})
          :ok = apply(Yex, fun, [doc, update])
          assert {seed, i, id, YrsScenario.snapshot(doc).roots} == {seed, i, id, snap.roots}
        end
      end
    end
  end
end
