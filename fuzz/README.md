# Fuzzing

Targets for [kabeam](https://hex.pm/packages/kabeam), a coverage-guided fuzzer. They run the
pure Elixir documents (`Yex.LocalDoc`). The NIF is only there to compare with.

| Target | What it checks |
|---|---|
| `update` | An update from anyone is refused, or gives a document that can be read and encoded |
| `native` | The NIFs of `Yex.LocalDoc` load and decode an update as the Elixir code does |
| `codecs` | Messages, sticky indexes, snapshots, awareness updates, state vectors and JSONPath |
| `edits` | Documents that are edited, undone and synced late and out of order end up the same |
| `yrs` | A JSONPath and XML as a string give what yrs gives |

```sh
export MIX_ENV=test
mix run fuzz/scripts/seeds.exs   # once: inputs to start from
mix fuzz.run update --max-time 60 --timeout 5000
mix fuzz.run update fuzz/artifacts/update/error-...   # replays a finding
```

`fuzz/seeds`, `fuzz/corpus` and `fuzz/artifacts` are not in git. A finding becomes a test in
`test/fuzz_findings_test.exs`.
