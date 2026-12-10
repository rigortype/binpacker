# 04 — `run --since`: fail-safe selection, reported and checked

Status: needs-triage
Severity: Medium

## What

Under `impact.select: true`, `binpacker run --since <rev>` (or `BINPACKER_SINCE`) runs only the Tests the change can affect.

Fail safe and run everything when any of these holds:

- the map is missing, of another format version, or more than `impact.max_age` commits behind;
- the map's revision is not an ancestor of `HEAD`;
- a changed path matches `impact.full_run_on`;
- a changed source `.rb` is absent from the map.

Otherwise select:

- every Test that called a method whose line range a hunk touches;
- every Test that reached a file with a hunk outside every method body (load-time code);
- every Test whose own file changed;
- every Test matching `impact.always_run`.

Method ranges come from parsing the file at both revisions (Prism when available).

Selection runs before sharding, so every shard cuts the same selected set. The run report gains an `impact` section:

- map revision and digest;
- `--since`;
- the full-run reason, if any;
- the skipped Test keys.

`shards-check` counts skipped Tests toward completeness, and requires every shard to agree on the map digest and `--since`.

## Done when

- Each fail-safe condition has a spec that runs everything and reports the reason.
- A change inside one method selects exactly the Tests that called it, plus `always_run`.
- `shards-check` passes for a selected three-shard matrix, and fails when one shard used another map.
