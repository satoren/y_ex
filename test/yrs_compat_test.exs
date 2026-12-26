defmodule Yex.YrsCompatTest do
  # Replays scenarios recorded on the Rust (yrs) build of y_ex and compares every
  # observation: return values, events, update messages, encoded updates v1/v2, state
  # vectors, pending updates, undo stacks, sticky indexes and the update functions.
  # The fixtures come from test/fixtures/yrs/generate.exs, see Yex.YrsScenario.
  use ExUnit.Case, async: true

  alias Yex.YrsScenario

  @moduletag :yrs_compat

  for file <- Path.wildcard(Path.join(__DIR__, "fixtures/yrs/*.bin")) do
    @external_resource file
    name = Path.basename(file, ".bin")
    %{runs: runs} = file |> File.read!() |> :erlang.binary_to_term()

    for %{seed: seed} <- runs do
      @tag fixture: file, seed: seed
      test "#{name} seed #{seed}", %{fixture: file, seed: seed} do
        %{config: config, runs: runs} = file |> File.read!() |> :erlang.binary_to_term()
        %{ops: ops, obs: expected} = Enum.find(runs, &(&1.seed == seed))
        check_run(config, ops, expected)
      end
    end
  end

  defp check_run(config, ops, expected) do
    case YrsScenario.compare(config, ops, expected) do
      :ok ->
        :ok

      {:mismatch, i, op, want, have} ->
        flunk("""
        step #{i}: #{inspect(op, limit: :infinity)}
        yrs:  #{inspect(want, limit: :infinity, printable_limit: :infinity)}
        pure: #{inspect(have, limit: :infinity, printable_limit: :infinity)}
        """)
    end

    # the updates yrs encoded load here into the same contents (a document with an undo
    # manager does not compare its bytes, see YrsScenario.canon_updates/3)
    {:check, docs, _} = List.last(expected)

    for {_i, snap} <- docs do
      for {fun, update} <- [apply_update_v1: snap.v1, apply_update_v2: snap.v2] do
        doc = Yex.Doc.with_options(%Yex.Doc.Options{offset_kind: config.offset_kind})
        :ok = apply(Yex, fun, [doc, update])
        assert YrsScenario.snapshot(doc).roots == snap.roots
      end
    end
  end
end
