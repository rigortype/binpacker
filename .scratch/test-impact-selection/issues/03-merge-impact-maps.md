# 03 — Fold the shards' impact maps in `shards-merge`

Status: needs-triage
Severity: Low

## What

`shards-merge --impact --base <map> --output <map> <shard maps...>` folds the per-shard maps the way it folds timing files. Per Test key, the shard whose entry differs from the base is the one that recorded it. If two shards disagree, the later one wins and the Test is counted as a conflict. The merged map keeps the base's revision stamp only when every shard recorded at the same revision; otherwise the merge fails.

## Done when

- A three-shard recorded run merges into one map equal to an unsharded recorded run's map, for the Tests both ran.
- A merge of maps recorded at different revisions is refused with a message naming them.
