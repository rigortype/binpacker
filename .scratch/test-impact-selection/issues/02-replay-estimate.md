# 02 — `binpacker impact replay`: estimate the saving before building selection

Status: needs-triage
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
