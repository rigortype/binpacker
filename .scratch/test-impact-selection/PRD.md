# Test impact selection — run only the Tests a change can reach

Status: needs-triage

## Source

GitHub issue [rigortype/binpacker#27](https://github.com/rigortype/binpacker/issues/27), filed from rigortype/rigor's CI work on 2026-12-10.

On that date Rigor's suite ran as three binpacker shards of 15-25 minutes each, about 235 worker-minutes per full run. The next lever after balancing is running less: a pull request that touches the CLI should not run every type-inference spec.

## Problem

`binpacker run` always runs every discovered Test. Running a subset by hand (a narrower `test_pattern`, or a file list passed to the runner) is invisible to binpacker. `shards-check` compares `discovered` with the shards' `selected`, so a deliberately narrowed run either fails the check or, if the narrowing happens before discovery, hides a dropped Test. Selection must happen inside binpacker for the safety check to stay meaningful.

## Goal

Under an opt-in profile, `binpacker run` selects the Tests a change between a base revision and the working tree can affect, runs only those, and says so: the run report names every Test it left out and why, and `shards-check` verifies `selected + skipped == discovered`.

The selection must be **fail-safe**. Whenever binpacker cannot show that a Test is unaffected, the Test runs. A wrong selection that runs too much costs minutes. A wrong selection that runs too little ships a regression nobody saw.

## Non-goals

- **Replacing a full run.** Selection is for fast feedback on pull requests. A merge queue or default-branch run stays full; the docs say so, and the feature is off by default.
- **Knowing a project's data inputs.** Binpacker cannot know that Rigor's engine reads `data/*.yml` and `sig/*.rbs`. A project declares those as force-full globs.
- **Coverage across process boundaries.** A Test that spawns a subprocess, or runs code in a non-main Ractor, is not observed. The project lists such Tests as always-run.

## Constraints from the current code

- **RSpec runs out of process.** `exe/binpacker-worker`'s `run_rspec` runs `rspec --format json --out <tmp> … files` as a child per batch, then reads the JSON. Recording coverage for RSpec therefore needs code inside that child: an injected `--require` of a binpacker recorder that writes a sidecar file the worker reads back, like the JSON outfile.
- **Minitest runs in process.** `run_minitest` loads and runs the files in the worker, so its recorder can call `Coverage` directly.
- **A Test is a file by default.** `test_granularity` defaults to `file` (Rigor uses it); `example` enumerates examples by dry run. The map is keyed by the profile's Test key, so it follows whichever granularity is scheduled.
- **Shards see only their slice.** Each shard records coverage for its own Tests only. The map needs the same fold `shards-merge` gives timing files: per Test, take the shard that re-recorded it.

## Design

### The impact map

One file per profile, `impact.map_file`. It is stamped with the revision it was recorded at and the recorder's format version. For each Test key, it holds:

- the source files the Test reached, as repository-relative paths;
- per file, the methods it called, each as `name@first_line-last_line` from `Coverage`'s `methods:` mode.

It is written only by a run under `impact.record: true`. Coverage slows a run, so recording belongs in a scheduled full run on the default branch, not in every pull request.

### Recording

- **RSpec.** `binpacker/impact/rspec` is required into the child. It starts `Coverage` (`methods: true`) before the spec files load. On each top-level example group's start it clears the counters (`Coverage.result(stop: false, clear: true)`). On its finish it attributes the delta to the group's file. Clearing at group boundaries rather than per example keeps `before(:context)` and `after(:context)` work with the file that ran it. The recorder writes `{test_key => {file => [methods]}}` to a sidecar path the worker passes in an environment variable.
- **Minitest.** The same delta around each selected runnable, in the worker.
- **Protocol.** The worker streams one `impact` record per Test beside the existing `timing` records. The orchestrator writes the map at the end of the run. A shard writes its slice, and `shards-merge --impact` folds slices against the base map.

### Selecting

`binpacker run --since <rev>` (or `BINPACKER_SINCE`) under `impact.select: true`:

1. **Fail safe, run everything** when any of these holds:
   - the map is missing, of another format version, or recorded more than `impact.max_age` commits from `<rev>`;
   - the map's revision is not an ancestor of `HEAD`;
   - a changed path matches `impact.full_run_on`;
   - a changed `.rb` file under the project's source roots is absent from the map (new code nobody has reached yet).
2. **Map each changed source file to changed methods** by diffing `<rev>..HEAD` hunks against method line ranges. The ranges come from a parse of the file (Prism when available, `RubyVM::AbstractSyntaxTree` otherwise) at both revisions. A hunk outside every method body is a load-time change: every Test that reached that file is selected.
3. **Select**:
   - every Test that called a changed method;
   - every Test whose own file changed;
   - every Test matching `impact.always_run`.
4. **Report.** The run report gains an `impact` section: the map's revision and digest, `<rev>`, the reason for a full run if there was one, and the skipped Test keys. `selected` keeps meaning "this shard's slice of what was chosen to run".

### Checking

`shards-check` adds the skipped count to its completeness sum. It also requires every shard to agree on the map digest and `<rev>`, as it already requires agreement on the timing file. Shards that selected from different maps would cut different sets.

### Configuration (illustrative names)

```yaml
profiles:
  record:
    extends: ci
    impact:
      record: true
      map_file: tmp/binpacker.impact
  pr:
    extends: ci
    impact:
      select: true
      map_file: tmp/binpacker.impact
      max_age: 200
      full_run_on: ["data/**", "sig/**", "spec/support/**", "spec/fixtures/**", "Gemfile.lock", "*.gemspec", ".*.yml"]
      always_run: ["spec/rigor/cli/*_subprocess_spec.rb", "spec/rigor/cli/run_cache_probe_spec.rb"]
```

## Plan

The work is cut so the first two issues answer whether the rest is worth building.

| # | Slug | Summary |
|---|------|---------|
| 01 | [record-impact-map](issues/01-record-impact-map.md) | Record per-Test method coverage into a map file (RSpec sidecar, Minitest in process) |
| 02 | [replay-estimate](issues/02-replay-estimate.md) | `binpacker impact replay`: what a range of past commits would have selected, and the time it would have saved. **Go/no-go gate.** |
| 03 | [merge-impact-maps](issues/03-merge-impact-maps.md) | Fold the shards' map slices in `shards-merge` |
| 04 | [select-on-change](issues/04-select-on-change.md) | `run --since`: fail-safe selection, report section, `shards-check` accounting |
| 05 | [document-pairing](issues/05-document-pairing.md) | README and skills: the PR-selects, queue-runs-everything pairing, and how to choose `full_run_on` and `always_run` |

## Evidence that sets expectations

These are Rigor's numbers from 2026-12-10, measured with `Coverage.start(methods: true)` around single spec files. `lib/` has 792 files and 19,125 methods.

| spec | lib files with a called method | methods called |
|---|---|---|
| an inference spec | 447 | 4,375 |
| an integration spec | 371 | 2,701 |
| a configuration spec | 55 | 272 |
| a small unit spec | 67 | 299 |

- Inference specs reach most of the engine, so a change in the inference core will select nearly all of them. Method granularity is what could still help there, because Rigor's core files run to thousands of lines.
- CLI, configuration, tooling and plugin changes should select far fewer Tests.
- Rigor's subprocess specs (about 1,000 s of CI time) must be `always_run`. They test process boundaries, and coverage cannot see into them.

If the replay in 02 shows the median Rigor pull request saving less than about a quarter of its spec time, stop after 02 and record why here.

## Measurements

Issue 01, recording overhead. Binpacker's own suite (178 examples, 4 workers, dynamic scheduler with `lpt`, cold-start timings warmed by one run first), `binpacker run --quiet` wall time, alternating runs, macOS arm64, Ruby 4.0:

| | run 1 | run 2 | run 3 | mean |
|---|---|---|---|---|
| `impact.record: false` | 7.87 s | 8.09 s | 7.90 s | 7.95 s |
| `impact.record: true` | 7.94 s | 7.99 s | 7.93 s | 7.95 s |

No overhead is measurable here. That suite is dominated by specs that start nested rspec and Minitest processes, so it says little about a CPU-bound suite. The CPU-bound figure comes from Rigor below.

Rigor, 2026-12-10, at rigortype/rigor 093cd73: `spec/rigor/{cli,configuration,sig_gen}/*_spec.rb` without the subprocess specs, which is 77 files and 1,807 examples. Run with 4 workers and `lpt`, under `bundle exec`, two alternating pairs:

| | pair 1 | pair 2 |
|---|---|---|
| `impact.record: false` | 233 s | 240 s |
| `impact.record: true` | 325 s | 316 s |

- **Overhead.** Recording costs about 35% more wall time on a CPU-bound suite. Recording belongs in a scheduled run, not in every pull request.
- **Map size.** The map is 6.9 MB for these 77 Tests. The narrowest Test, `configuration/defaults_spec.rb`, reached 56 files and 188 methods. The median, `sig_gen/alias_rendering_spec.rb`, reached 294 files and 2,055 methods. The widest, `cli/json_document_spec.rb`, reached 636 files and 7,867 methods. A full Rigor map would run to tens of MB, so issue 02 should consider interning method ids if the size matters for a CI cache.
- **Paths.** No path under `vendor/` or a gem directory was recorded.

Map sanity check on the same run (17 Tests, one per spec file): `scheduler_spec.rb` reached `scheduler.rb`, `test_discovery.rb` and `worker_queue.rb` and not `cli.rb` or `orchestrator.rb`; `orchestrator_spec.rb` reached `orchestrator.rb`, `worker.rb`, `report.rb` and other run-path files; `config_spec.rb` reached only `config.rb`. Binpacker's suite has no CLI spec, so no entry reaches `cli.rb`. A spec file with no `def` of its own records no entry for itself, so "a Test whose own file changed" (issue 04) must not rely on the map for that.

### Issue 02: replay on Rigor (go/no-go)

**Map.** On 2026-12-10, CI recorded a full map over Rigor's default suite: rigortype/rigor run 48545481184, branch `probe/impact-map`, six shards. It covers 1,236 Test files, all green, about 77 MB in total. With recording on, the shards took 556–1,339 s each.

**Replay inputs.**
- The last 60 merged pull requests on master, replayed as `first-parent..second-parent` of each merge commit.
- Weights from the CI timing file of run 48532322750, 17,174 s in total.
- The profile:

  | Key | Globs |
  |---|---|
  | `full_run_on` | `data/**`, `sig/**`, `spec/support/**`, `spec/fixtures/**`, `spec/spec_helper.rb`, the lockfile, the gemspec, `.rspec`, `binpacker.yml`, `.rigor*.yml` |
  | `always_run` | `spec/docs/**`, `spec/tool/**`, the subprocess specs, `mcp/server_spec.rb`, `self_check_gates_config_spec.rb` |
  | `ignore` | Markdown, `docs/**`, `changelog.d/**`, `approval-queue.d/**`, `.claude/**`, `.github/**` |

  The `always_run` set costs 15% of the suite, so no range can save more than 85%.

**Variants.**
- **a.** The profile above.
- **b.** Variant a, also ignoring the specs that other CI jobs run: plugin and example integration specs and the pool runner spec. It also ignores `apps/**`, `editors/**` and the RuboCop configuration.
- **c.** Variant b, with `spec/support` read as source instead of forcing a full run.
- **d.** Variant c, also ignoring `sig/**`. This is an optimistic upper bound: whether any spec reads `sig/` was not checked.

**Results.** 44 of the 60 ranges touched code. The other 16 touched only docs or CI, which Rigor's CI already skips.

| Variant | Full runs, all 60 ranges | Code ranges: full runs | Saving p25 | Median | p75 | Mean |
|---|---|---|---|---|---|---|
| a | 39 (65%) | — | — | — | — | — |
| b | 34 (57%) | 30 of 44 | 0% | 0% | 5.5% | 13.1% |
| c | — | 30 of 44 | 0% | 0% | 5.5% | 13.1% |
| d | — | 23 of 44 | 0% | 0% | 6.3% | 16.0% |

For variant a, the median saving over all 60 ranges was 0% and the mean 22.7%.

**Why the saving is small.**
- **Full runs.** Rigor's pull requests routinely add rows to `spec/fixtures`, `spec/support`, `sig/` and `data/`, and those force a full run. A fixture is read as data, so coverage cannot attribute it to a Test. A few more full runs came from new, unmapped source files.
- **Engine changes.** When a pull request touches only `lib/rigor/{environment,scope,analysis}`, method-level selection still picks 650–760 of the 1,236 files, a 4–10% saving. Rigor's specs are mostly end-to-end over the engine, as the coverage counts above already suggested.
- **Where selection pays.** Changes confined to `tool/` or one plugin saved 67–85%. Those pull requests are a minority.

**Decision: no-go for Rigor.** The median code-touching pull request saves 0%, against the bar of about 25%. Issues 03 and 04 are not worth building for Rigor's sake.

The replay command and the recorder stay useful to projects whose specs are more unit-shaped. Whether to ship `impact replay` on its own is a separate call. Rigor's CI time is better attacked through the per-file costs: environment-build reuse, and spec files over the per-worker floor.
