# Campaign benchmark

A repeatable measurement of one cold campaign, split by phase, so a change to
the engine can be judged by a number instead of by reading the source.

```sh
./bin/rt ruby bench/run.rb --reps=5 --jobs=8
```

The driver generates a deterministic minitest project (same seed, same bytes),
then runs the campaign once per rep in a fresh process with the result cache
off. It prints the median and range of the whole wall and of each phase, and it
fails loudly if two reps disagree about any mutant's status: a faster run that
measured different verdicts is not a result.

Two shapes are worth measuring, because they put the cost in different places:

| Shape | Flags | Cost driver |
| --- | --- | --- |
| Cheap tests, many survivors | `--tests=60 --setup-work=2000` | the weak probe pass |
| Heavy tests | `--tests=30 --setup-work=40000` | the serial coverage pass |

`bench/one.rb` is the single run. It times the library's own seams by
prepending wrappers, so the code under measurement is the code users run.

## Reading the phases

- `coverage` is the whole dry run: the sampling pass plus the weak probes.
- `test_run` inside it is the time the adapter spent inside tests. Whatever is
  left is snapshot and bookkeeping.
- `weak` is the probe pass. It used to dominate this benchmark; after the probe
  pool it should be a small share at `--jobs` above one.
- `runner` is the mutant pool. With selection working it is usually the cheap
  half, because each child runs only the tests that reach its mutant.

## Comparing two trees

`bin/rt` mounts the tree it lives in, so a baseline checkout is enough to run
both sides and interleave them:

```sh
git worktree add /tmp/sabaku-head HEAD
cp -r bench /tmp/sabaku-head/
(cd /tmp/sabaku-head && ./bin/rt ruby bench/one.rb bench/project 8 head)
./bin/rt ruby bench/one.rb bench/project 8 new
```

Alternate the two commands per rep. Report the median of each side and the
range: the machine is shared, and a single pair is not a measurement.
