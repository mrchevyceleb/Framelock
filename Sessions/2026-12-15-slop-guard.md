# Framelock Slop Guard and feature map

## Focus
Help contributors find existing Windows and Mac code and catch recurring mistakes before merge.

## What changed
PR #8, commit `0505101`, added `scripts/slop-guard.mjs`, a read-only PR workflow and `docs/FEATURE-MAP.md`. The map has 100 links to 90 files.

## Bugs found and root causes
Replayed eight old file versions. They exposed missing mic and path checks, late file cuts, AMD encoder failures, H.264 frame reordering on resume, reuse of unfinished Mac file names and draft release lookups by tag. The guard now catches those patterns.

## Gotchas for future agents
Stage new files before running the guard. Keep map links case-correct and update source checks when moving the methods they inspect. Add a rule only after reproducing the failure.

## Open items
None for the recorder. No app behavior changed.

## How to verify
Run `node scripts/slop-guard.mjs --base origin/master` from the root. Both independent reviews and both GitHub checks passed on the implementation. Clean runs took under a second.

## Anything else
Keep `[skip release]` in the merge message for this tooling change. There is no staging service to deploy.
