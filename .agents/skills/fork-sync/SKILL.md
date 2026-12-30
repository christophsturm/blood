---
name: fork-sync
description: Bring the local Blood fork up to date with upstream - fast-forward dev, rebase the local rules branch and every feature branch, rebuild the integration branch and reinstall the integration compiler. Use when asked to pull, rebase, sync or update from upstream Blood, or to rebuild the integration branch or integration build from scratch.
---

# Sync the fork with upstream

Read `AGENTS.local.md` in the repo root first: it has the model, the branch table and the toolchain setup. This skill is the procedure for the one job that touches every branch. Nothing here pushes.

The layers, bottom to top: `dev` (upstream) → `local` (rule files and skills) → one branch per feature → `integration`.

Work through the steps in order and keep a checklist. Stop and report, without guessing, if a rebase conflict is in code you cannot judge.

## 1. Before changing anything

```sh
git status --short                       # must be empty; commit or ask if not
git fetch origin
git rev-list --count dev..origin/dev     # how far behind
git show origin/dev:.github/release/seed.json   # the pinned seed
old_local=$(git rev-parse local)         # the commit every feature branch sits on now
```

If the pinned tag changed, install it (`blood toolchain install X.Y.Z`, no leading `v`) and use it for everything below. Never build with an older seed "to see if it still works".

Record the commits that live only on `integration`, oldest first, before the branch is recreated:

```sh
git log --first-parent --no-merges --reverse --format='%H %s' local..integration
```

Feature commits reach `integration` through merges, so the non-merge commits on its first-parent line are exactly the ones made there. Run this before `local` moves.

## 2. Move `dev` and `local`

```sh
git checkout local
git branch -f dev origin/dev
git rebase dev local
```

`local` only adds files of ours and one line in `CLAUDE.md`, so a conflict here means upstream changed `CLAUDE.md` or added a file with one of our names. Then, if upstream changed `AGENTS.md`:

```sh
cat AGENTS.md AGENTS.local.md > AGENTS.override.md && git commit -am "chore(local): refresh the Codex copy of AGENTS.md"
```

Read upstream's new `AGENTS.md` once: a changed gate or rule there may need a matching change in `AGENTS.local.md` or in this skill.

## 3. Rebase the feature branches

```sh
git rebase --onto local $old_local <branch>     # once per branch in the table, one at a time
```

Use `--onto` with the recorded commit, not a plain `git rebase local`: `local` was rewritten, and a plain rebase would try to replay its old commits. Check `git status` after each one: a loop over branches keeps going after a conflict and hides it. Resolve by keeping upstream's new shape and re-adding our part. Seen so far, all in `perf-native-step-counter`:

- `compiler/query/stage_inst.blood` and `stage_unit.blood`: upstream changes a condition or `match` arm that we extend with `.StepsSpent`.
- In `compiler/ir/intrinsics.blood`, append `StepsSpent` after the last upstream intrinsic in the enum, the `ROW_*` constants, `ROWS`, and the `row_at` match. Check the array lengths and loop bounds against the new row count. Verify the count and ordinal in `compiler/ir/intrinsics_tests.blood`, then the count, wire length and digest in `compiler/cfg/cfg_tests.blood`. Run `blood test -k 'IntrinsicId bind.Pack' compiler/cfg/cfg_tests.blood` with the branch compiler to get the new digest and verify the updated assertion.
- A file upstream deleted that one of our commits still edits (`compiler/drive/guide_data.blood` once): `git rm` it and continue.

If a rule file has to change during the sync (upstream renamed a gate, a new seed), commit that on `local` before this step, so the branches are rebased only once.

## 4. Gate each branch

Per branch, with `local` as the base (see the finish gate in `AGENTS.local.md`). A branch that touches `compiler/` needs its own compiler built into the scratchpad and its tests run with that binary.

Lint prints upstream's own findings too. To see whether any are ours, use `ratchet-diff`, or lint the same paths on `dev` with the same binary and diff the two outputs.

`blood-dev kaizen --strict` on `local` and on every branch. It has caught what tests did not:

- `docs/guide/*.md` pages have size caps. Use the current limit reported by Kaizen. Leave room in `perf.md` for both counters together and keep details in `///` docs.
- A folder may not hold a family of `x_*` files; move them into `x/`.

## 5. Recreate `integration`

```sh
git checkout -B integration local
git merge --no-ff <branch>               # every branch in the table, in table order
git cherry-pick <the commits recorded in step 1>
```

Conflicts that come back every time when `perf-heap-live-counter` is merged after `perf-native-step-counter`:

- Both branches add a counter to the same line in `docs/guide/perf.md`. Keep both names within the page limit.
- Both branches append tests to `std/perf_tests.blood`. Keep both sets and restore the `}` and blank line after the last step test. Before committing the merge, run `blood check std/perf_tests.blood` with the compiler built from the rebased step-counter branch in step 4. The seed lacks the step intrinsic and the previous integration compiler may predate upstream manifest changes.

Then `blood-dev kaizen --strict` on `integration`.

## 6. Rebuild and install

```sh
T=~/.blood/toolchains/integration
blood build blood.drive.main -o $T/blood
chmod -R u+rwX $T/std-store && rm -r $T/std-store && $T/blood build --std-store $T/std-store
```

The std-store is sealed to one exact binary, so it is rebuilt every time the binary is.

## 7. Verify with the installed compiler

With `~/.blood/toolchains/integration` first on `PATH`:

- The tests of every feature: `std/perf_tests.blood std/rt/buf_tests.blood std/sync/shared_tests.blood std/hot_tests.blood pkg/tree_sitter/ compiler/ir/intrinsics_tests.blood compiler/query/stage_unit_tests.blood`, and `-k steps` in `compiler/asm/native_tests.blood compiler/cfg/cfg_tests.blood`. For `pure-ui-tests`, include the tests from `git diff --name-only local...pure-ui-tests -- 'pkg/ui/*_tests.blood'`. Add the tests of any branch added since.
- The runtime tests again under `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1`.
- `blood check` and `blood lint` on `pkg/tree_sitter/ apps/ts-corpus/`.
- Grammar corpora, if the tree-sitter branch or its dependencies changed: build `ts_corpus.main` and run it on the grammars in `/Volumes/thundy/Projects/codeStructure/grammars`. Baseline: Go 67 of 69, Rust 171 of 174, Kotlin 22 of 26 (the grammar's `scanner.c` gained a rule on 2026-12-26 that `apps/ts-corpus/scan/kotlin.blood` does not have yet), Swift 332 of 333, Blood 36 of 36, TypeScript 114 of 114, TSX 114 of 114. A lower number is a regression.

## 8. Finish

- If a branch was renamed, dropped, or made unnecessary because upstream now has the feature: delete the branch, fix the table in `AGENTS.local.md` on `local` (see "Changing the rules" there), and say so.
- Remind that projects depending on `integration` need `blood pkg update`.
- Report: commits pulled, conflicts and how each was resolved, results per branch and for `integration`, what was not run, and that nothing was pushed.
