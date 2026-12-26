# Records the scenarios of Yex.YrsScenario on the Rust (yrs) build of y_ex.
#
# Run it from a checkout of the yrs build (the main branch), with this repository's
# scenario file:
#
#     cd <yrs checkout>
#     mix run <this repo>/test/fixtures/yrs/generate.exs <this repo>
#
# It writes test/fixtures/yrs/*.bin in this repository (SEEDS runs of STEPS steps per
# configuration; FIRST sets the first seed). test/yrs_compat_test.exs replays
# them here and compares every observation.
[root | _] = System.argv()
Code.require_file(Path.join(root, "test/support/yrs_scenario.ex"))

configs = [
  {"two_bytes",
   %{client_ids: [1, 2], offset_kind: :bytes, skip_gc: false, undo: [:all, :tracked]}},
  {"three_utf16",
   %{client_ids: [10, 20, 30], offset_kind: :utf16, skip_gc: false, undo: [:tracked, nil, :all]}},
  {"big_ids",
   %{
     client_ids: [4_294_967_290, 77, 123_456_789],
     offset_kind: :bytes,
     skip_gc: false,
     undo: [nil, :all, nil]
   }},
  {"skip_gc", %{client_ids: [5, 6], offset_kind: :utf16, skip_gc: true, undo: [:all, :all]}},
  {"no_undo", %{client_ids: [3, 1, 2], offset_kind: :bytes, skip_gc: false, undo: []}}
]

first = String.to_integer(System.get_env("FIRST", "1"))
seeds = String.to_integer(System.get_env("SEEDS", "12"))
steps = String.to_integer(System.get_env("STEPS", "160"))

for {name, config} <- configs do
  config = Map.merge(config, %{steps: steps, check_every: 16})

  runs =
    for seed <- first..seeds do
      {ops, obs} = Yex.YrsScenario.generate(config, seed)
      %{seed: seed, ops: ops, obs: obs}
    end

  bin = :erlang.term_to_binary(%{config: config, runs: runs}, [:compressed, minor_version: 2])
  path = Path.join(root, "test/fixtures/yrs/#{name}.bin")
  File.write!(path, bin)
  IO.puts("#{name}: #{length(runs)} runs, #{byte_size(bin)} bytes")
end
