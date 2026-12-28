# Fuzzing

Targets for [kabeam](https://hex.pm/packages/kabeam), a coverage-guided fuzzer. They run the
pure Elixir documents (`Yex.LocalDoc`); the NIF is not fuzzed.

| Target | What it checks |
|---|---|
| `update` | An update from anyone is refused, or gives a document that can be read and encoded |
| `codecs` | Messages, sticky indexes, snapshots, awareness updates, state vectors and JSONPath |
| `edits` | Documents that are edited, undone and synced late and out of order end up the same |

```sh
export MIX_ENV=test
mix run fuzz/support/seeds.exs   # once: inputs to start from
mix fuzz.run update --max-time 60 --timeout 5000
mix fuzz.run update fuzz/artifacts/update/error-...   # replays a finding
```

`fuzz/corpus` and `fuzz/artifacts` are not in git. A finding becomes a test in
`test/fuzz_findings_test.exs`.
