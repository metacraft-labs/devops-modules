# A build job's `BATCH_TSV` travels in `env:` and can pass Linux's 131072-byte limit on large batches

|                 |                                                                                                                                                    |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| Status          | open                                                                                                                                               |
| Recorded        | 2026-12-30                                                                                                                                         |
| Observed in     | `.github/workflows/reusable-flake-checks-ci-matrix.yml` at `agents` `c71b571db00b`, lines 1094 and 1471 (the two `Build ${{ matrix.name }}` steps) |
| Area            | flake-checks build batching (`build-max-jobs`)                                                                                                     |
| Reported impact | None yet. A caller with many outputs and a low job cap would see its build step fail to start with "Argument list too long".                       |

## What can happen

Each build step receives its batch as `BATCH_TSV: ${{ matrix.batchTsv }}`,
one row per output it owns. Linux refuses to start a process when any one
argv or environment string is over `MAX_ARG_STRLEN`, 131072 bytes, and the
runner cannot then start the step's shell at all.

The plan step had the same defect with its whole source matrix. It failed
on an infra head with 308 outputs (a 153395-byte matrix) and was moved to
a file in `e12cd198854c`. `BATCH_TSV` is smaller because it holds only one
batch, but it grows with outputs per batch. A row (output name, attribute
path, store path) is about 250 bytes, so:

- infra's Linux cap of 8 jobs, 308 outputs: about 10 KB per batch;
- a cap of 2 (infra's darwin cap): about 500 outputs per batch reach
  131072 bytes.

## Fix direction

Do what `e12cd198854c` did for the plan step. Write `matrix.batchTsv` into
`$RUNNER_TEMP` through a quoted here-document whose end word cannot occur
in the data, pass the path in `BATCH_TSV_FILE`, and read the rows from the
file in both build steps. Extend `checks/ci-build-batching.nix` case A2,
or add a sibling, to run the real build step with a batch over 131072
bytes. It must fail with "Argument list too long" while the batch is in
`env:`.
