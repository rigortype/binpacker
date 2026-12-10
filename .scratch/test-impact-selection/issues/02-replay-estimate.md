# 02 — `binpacker impact replay`: estimate the saving before building selection

Status: done (no-go for Rigor; see PRD "Issue 02: replay on Rigor")
Severity: Medium

## What

`binpacker impact replay --map <file> <rev>...` takes a list of past commits (for example, each merged PR's base and head). For each, it applies the selection rules 04 will use and prints:

- the Tests selected and skipped;
- the reason when it would have run everything;
- the predicted saving, from the timing file's weights.

It changes nothing and runs no Tests.

## Why first

Rigor's inference specs each reach more than half of `lib/`. Selection may save little for the changes Rigor makes most. Replaying about 60 recent merged PRs against one recorded map answers that before 03 and 04 are built.

## Done when

- The replay runs on Rigor with a map recorded by 01 on its default branch, over its last 60 merged PRs.
- It reports the distribution of the predicted saving and the share of full-run fallbacks by reason.
- The PRD records the go/no-go decision. The bar set there: the median PR saving at least about a quarter of its spec time.

## Implementation notes

`binpacker impact replay` is a driver over `Binpacker::ImpactSelection`, which issue 04 will reuse at run time (and where it will add the map freshness checks replay skips). Rules that refine the PRD:

- **Merge-base diff.** Each `BASE..HEAD` is diffed from `git merge-base BASE HEAD`, with `--no-renames` (delete plus add).
- **Classification order**, per changed path: `impact.ignore` (nothing) → `impact.full_run_on` (full run) → a Test file (select its Tests by key, not via the map) → a `.rb` under `impact.source_roots` (default `lib`, `app`) → otherwise **unclassified, a full run**. Unknown paths are never silently ignored.
- **Name matching.** The map may be recorded at another revision, so recorded line ranges are not comparable with the diff. A changed hunk line is attributed to the innermost `def` on its side (old lines against the base parse, new lines against the HEAD parse), and a Test is selected when its `reached[file]` holds a method id whose name part (before the last `@`) is a changed name. A repeated name over-selects.
- **Cosmetic lines.** Blank and `#` comment-only lines are ignored, except magic comments (`frozen_string_literal`, `encoding`, `coding`, `warn_indent`, `shareable_constant_value`). This is judged per line, not per hunk, so a blank line beside a new method does not make the hunk load-time.
- **Load-time.** A changed code line inside no `def` selects every Test that reached the file. A side that does not parse has no defs, so all its code lines are load-time.
- **Unmapped.** A source file absent from every Test's `reached` is a full run (`unmapped source: <path>`), including a deleted one. A deleted mapped file selects its reachers.
- **Test files.** A changed path counts as a Test file when it is a discovered Test's file, or matches the profile's `test_pattern` (a replayed range may delete a spec that is no longer discovered).
- **Tests the map has no entry for** are selected (never recorded, so not provably unaffected) and listed as `unmapped` on the result; they do not make a run full.
- `always_run` globs match Test files; `full_run_on` globs support `**/` and a trailing `/**`.
