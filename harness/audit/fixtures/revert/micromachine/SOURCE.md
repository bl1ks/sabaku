# micromachine revert fixture

Upstream: https://github.com/soveran/micromachine
Snapshot: `9040d037f743b2f050e7d0d5498d88cc1b86478f` (MIT).
Files: `lib/micromachine.rb` and `test/*.rb` are copied from that commit.

The project's tests use cutest. `test/cutest_shim.rb` maps cutest's
`setup`/`test` pair onto one Minitest::Test subclass per setup block, and
`test/helper.rb` requires it. The assertions in the three test files are the
upstream assertions unchanged. The benchmark in `harness/audit/revert_bench.rb`
applies one behavioral revert at a time and deletes only the regression test
that the revert makes false.

The three reverts name real upstream fixes:

| Benchmark id | Upstream commit | Reverted behavior |
| --- | --- | --- |
| `predicates-return-booleans` | `19e7d17` | `trigger` and `trigger?` return the state or nil instead of true/false |
| `trigger-bang-raises` | `b792152` | `trigger!` returns false instead of raising `InvalidState` |
| `invalid-event-error` | `589cc41` | an unknown event raises `NoMethodError` instead of `MicroMachine::InvalidEvent` |
