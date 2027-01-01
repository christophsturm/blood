---
name: fork-sync
description: Sync the Blood fork to a stable upstream release, rebase the rules and feature branches, rebuild integration and reinstall the compiler. Use when asked to sync or update Blood, or to rebuild integration from scratch.
---

# Sync the fork with upstream

Only the integrator in the main checkout runs this procedure. Read the current rules and branch table with `git show local:AGENTS.local.md`. For a batch of finished fixes, follow “Integrating a batch” there instead. Nothing here pushes.

Starting with `v0.0.31`, build `local` on the selected stable release tag, then rebase the features and rebuild `integration`. Keep `dev` as a tracking mirror. A request to refresh the mirror alone ends after fast-forwarding it.

Work through the steps in order and keep a checklist. Stop and report, without guessing, if a rebase conflict is in code you cannot judge.

## 1. Before changing anything

Use “Branches required in integration” on `local` as the sole list of features and merge targets. Run `git worktree list` and `git -C <path> status --short --branch` for each affected checkout. A clean checkout can still be in use. Wait for workers to hand off their branches before moving shared refs. Reconcile `git branch --no-merged integration` with the table and owners. Flag missing branches or pending changes before rebuilding so a listed fix cannot silently disappear. Never force a branch out of another worktree or stash someone else's edits.

Keep the primary checkout on `integration`. Use linked worktrees for `local`, the feature branches and `ui-integration`. For a branch without a checkout use `git worktree add <path> <branch>`. For a rebuild without an upstream sync, use the current seed, record the combined branches' commits below and continue at step 4. Skip the fetch and rebases.

```sh
git status --short                       # must be empty; commit or ask if not
old_local=$(git rev-parse local)
old_edits=$(git rev-parse ui-ios-field-edits)
first_local=$(git log -1 --first-parent --diff-filter=A --format=%H local -- AGENTS.local.md)
old_base=$(git rev-parse "$first_local^")
git diff --name-only "$old_base" "$old_local"
git fetch origin
git ls-remote --refs --tags --sort=-version:refname origin 'refs/tags/v*' |
  awk '$2 ~ /^refs\/tags\/v[0-9]+\.[0-9]+\.[0-9]+$/ { print $2 }' | head
```

Verify the old base by checking that the diff contains only our rule files and skills. Select the newest stable tag listed, or the release Christoph specified. If no stable release from `v0.0.31` onward is available, retain the current base. Never roll back to `v0.0.30` or advance to a development snapshot as a fallback.

Set `release` to the chosen tag name, such as `v0.0.31`. Fetch it from upstream and record the exact commit and its bootstrap seed.

```sh
git fetch origin tag "$release"
base=$(git rev-parse "refs/tags/$release^{commit}")
seed=$(git show "$base:.github/release/seed.json" | jq -er '.tag')
git rev-list --count "$old_base..$base"
```

If `base` equals `old_base`, the fork is already on this release. Skip the rebase. Rebuild only if requested. If the seed is missing, install it with `blood toolchain install "${seed#v}"`. Follow the toolchain instructions in `AGENTS.local.md`.

Record each combined branch's own commits separately, oldest first, before moving `local`.

```sh
git log --first-parent --no-merges --reverse --format='%H %s' local..ui-integration
git log --first-parent --no-merges --reverse --format='%H %s' local..integration
```

Feature commits arrive through merges. The non-merge commits on each first-parent line include the tests that depend on several fixes.

## 2. Refresh the mirror and rebase the rules

In the `local` worktree, confirm that `dev` is free before refreshing the mirror. Replay only the rules onto the release commit. A release can be cut from a different branch than the previous base.

```sh
git merge-base --is-ancestor dev origin/dev && git branch -f dev origin/dev
git rebase --onto "$base" "$old_base" local
git merge-base --is-ancestor "$base" local
git diff --name-only "$base" local
```

`local` only adds files of ours and one line in `CLAUDE.md`, so a conflict here means upstream changed `CLAUDE.md` or added a file with one of our names. Then, if upstream changed `AGENTS.md`:

```sh
cat AGENTS.md AGENTS.local.md > AGENTS.override.md && git commit -am "chore(local): refresh the Codex copy of AGENTS.md"
```

Read upstream's new `AGENTS.md` once: a changed gate or rule there may need a matching change in `AGENTS.local.md` or in this skill.

## 3. Rebase the feature branches

Process one branch at a time in table order. Check `git log --oneline "$old_local"..<branch>` before replaying it. If a branch was rebased separately, substitute its actual old base so you replay only its own commits. Rebase and gate the branch in its own idle worktree.

```sh
git -C <path> rebase --onto local "$old_local"
```

For a stacked fix, substitute its new parent and the parent's recorded old tip. In particular, rebase `ui-ios-field-paste` with `--onto ui-ios-field-edits "$old_edits"` after moving `ui-ios-field-edits`.

Use `--onto` with the recorded commit, not a plain `git rebase local`: `local` was rewritten, and a plain rebase would try to replay its old commits. Check `git status` after each one: a loop over branches keeps going after a conflict and hides it. Resolve by keeping upstream's new shape and re-adding our part. Seen so far, all in `perf-native-step-counter`:

- `compiler/query/stage_inst.blood` and `stage_unit.blood`: upstream changes a condition or `match` arm that we extend with `.StepsSpent`.
- In `compiler/ir/intrinsics.blood`, append `StepsSpent` after the last upstream intrinsic in the enum, the `ROW_*` constants, `ROWS`, and the `row_at` match. Check the array lengths and loop bounds against the new row count. Verify the count and ordinal in `compiler/ir/intrinsics_tests.blood`, then the count, wire length and digest in `compiler/cfg/cfg_tests.blood`. Run `blood test -k 'IntrinsicId bind.Pack' compiler/cfg/cfg_tests.blood` with the branch compiler to get the new digest and verify the updated assertion.
- A file upstream deleted that one of our commits still edits (`compiler/drive/guide_data.blood` once): `git rm` it and continue.

If a rule file has to change during the sync (upstream renamed a gate, a new seed), commit that on `local` before this step, so the branches are rebased only once.

## 4. Gate each branch

Per branch, with `local` as the base (see the finish gate in `AGENTS.local.md`). A branch that touches `compiler/` needs its own compiler built into the scratchpad and its tests run with that binary.

Lint prints upstream's own findings too. Use `ratchet-diff` against `local`, or compare the same paths on the selected release with the same binary.

`blood-dev kaizen --strict` on `local` and on every branch. It has caught what tests did not:

- `docs/guide/*.md` pages have size caps. Use the current limit reported by Kaizen. Leave room in `perf.md` for both counters together and keep details in `///` docs.
- A folder may not hold a family of `x_*` files; move them into `x/`.

## 5. Recreate the combined branches

Rebuild `ui-integration` from `local` with the rows targeting it in table order using `--no-ff`. Replay its own commits from step 1 and test it with the seed. In the primary checkout, merge the direct `integration` rows and the verified UI group once each. Follow “Conflict feedback” in `AGENTS.local.md` for both targets. Return implementation questions to their owners before retrying.

```sh
git checkout -B integration local
git merge --no-ff <tested-sha>           # one at a time, in table order
git cherry-pick <commits recorded for integration in step 1>
```

Conflicts that come back every time when `perf-heap-live-counter` is merged after `perf-native-step-counter`:

- Both branches add a counter to the same line in `docs/guide/perf.md`. Keep both names within the page limit.
- Both branches append tests to `std/perf_tests.blood`. Keep both sets and restore the `}` and blank line after the last step test. Before committing the merge, run `blood check std/perf_tests.blood` with the compiler built from the rebased step-counter branch in step 4. The seed lacks the step intrinsic and the previous integration compiler may predate upstream manifest changes.

Verify `git merge-base --is-ancestor <tested-sha> integration` for every row in the table and repeat against `ui-integration` for its rows. Report any missing or changed tips. Run `BASE_REF=local blood-dev kaizen --strict` on `integration`.

## 6. Rebuild and install

Run the install commands in “Integrating a batch” in `AGENTS.local.md` once from `integration` with the seed on `PATH`. The std-store is sealed to one exact binary, so it is rebuilt every time the binary is.

## 7. Verify with the installed compiler

With `~/.blood/toolchains/integration` first on `PATH`:

- On a release sync, verify that `blood --version` matches the selected release. In a scratch consumer with a plain `.Blood` dependency, run `blood pkg lock`, `blood pkg fetch` and `blood --frozen check`. Verify the dependency's locked commit equals `base`. Report any mismatch before recommending a package update.
- The tests of every feature: `std/perf_tests.blood std/rt/buf_tests.blood std/sync/shared_tests.blood std/hot_tests.blood pkg/tree_sitter/ compiler/ir/intrinsics_tests.blood compiler/query/stage_unit_tests.blood`, and `-k steps` in `compiler/asm/native_tests.blood compiler/cfg/cfg_tests.blood`. For `pure-ui-tests`, include the tests from `git diff --name-only local...pure-ui-tests -- 'pkg/ui/*_tests.blood'`. Add the tests of any branch added since.
- The runtime tests again under `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1`.
- `blood check` and `blood lint` on `pkg/tree_sitter/ apps/ts-corpus/`.
- Grammar corpora, if the tree-sitter branch or its dependencies changed: build `ts_corpus.main` and run it on the grammars in `/Volumes/thundy/Projects/codeStructure/grammars`. Baseline: Go 67 of 69, Rust 171 of 174, Kotlin 22 of 26 (the grammar's `scanner.c` gained a rule on 2026-12-26 that `apps/ts-corpus/scan/kotlin.blood` does not have yet), Swift 332 of 333, Blood 36 of 36, TypeScript 114 of 114, TSX 114 of 114. A lower number is a regression.

## 8. Finish

- If a branch was renamed, dropped, or made unnecessary because upstream now has the feature: delete the branch, fix the table in `AGENTS.local.md` on `local` (see "Changing the rules" there), and say so.
- Remind that projects depending on `integration` need `blood pkg update`.
- Report the release tag and commit, seed, installed version, conflicts and resolutions, results per branch and for `integration`, anything not run and that nothing was pushed.
