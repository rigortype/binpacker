# 01 — Record per-Test method coverage into an impact map

Status: needs-triage
Severity: Medium

## What

Under `impact.record: true`, a run writes `impact.map_file`: for each Test key, the repository-relative source files it reached and, per file, the methods it called (`name@first-last`). The map is stamped with the recorded revision (`git rev-parse HEAD`) and a format version.

## How

- **RSpec** runs as a child of the worker (`run_rspec`). Add `--require binpacker/impact/rspec` to its argv when recording, and pass a sidecar path in an environment variable. The recorder:
  - starts `Coverage` with `methods: true` before spec files load;
  - clears counters on each top-level example group's start (`Coverage.result(stop: false, clear: true)`);
  - attributes the delta to that group's file on its finish;
  - writes the sidecar at exit.

  Group boundaries keep `before(:context)` and `after(:context)` work with the file that ran it. Under `test_granularity: example`, attribute per example instead.
- **Minitest** runs in the worker (`run_minitest`): take the same delta around each selected runnable.
- **Protocol.** After each batch the worker emits one `{type: "impact", file:, name:, reached: {path => [methods]}}` per Test, beside the `timing` records. The orchestrator writes the map at the end of the run, keeping the previous entry for any Test this run did not execute (a shard's slice).
- **Paths.** Only paths under the project root count, outside `vendor/` and the gem home. Paths are made relative.

## Done when

- A recorded run over binpacker's own suite produces a map whose entries are plausible: a CLI spec reaches `lib/binpacker/cli.rb`, and a scheduler spec does not.
- The recording overhead is measured on binpacker's suite and on Rigor's `ci` profile, and noted in the PRD.
- `impact.record` off leaves the worker's argv and protocol byte-identical to today.
