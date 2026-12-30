# Local fork workflow

This checkout is Christoph's working copy of upstream Blood. `AGENTS.md` holds upstream's rules and still applies to every line of code. This file adds how our own changes are organised. It exists only on our branches (it is committed on `local`, see below), never upstream.

There is no standard local variant of `AGENTS.md`, so this file is the one source and each agent gets a pointer to it, all committed on `local`: `CLAUDE.md` imports it for Claude Code, and `AGENTS.override.md` serves Codex (a generated copy of `AGENTS.md` followed by this file, because Codex reads the override instead of `AGENTS.md`). After editing this file, or after upstream changes `AGENTS.md`, run `cat AGENTS.md AGENTS.local.md > AGENTS.override.md` and commit both on `local`.

## Parallel bug fixes

**One agent per bug, one integrator at a time.** The agent coordinating the work in the main checkout (the first entry in `git worktree list`) is the integrator. Only that agent updates `local` and the branch table, merges into `ui-integration` or `integration`, and installs the shared compiler and std-store. A solo agent in the main checkout can do both jobs.

- **Integrator.** List the bugs, branches and dependencies in the coordinating conversation. Give each worker a separate worktree and point them to `git show local:AGENTS.local.md` for current instructions. Keep the main checkout on `integration` while they work. Collect their results and build once for the batch.
- **Worker.** Work only in your assigned worktree. Follow “Working on a bug” below and stop after the handoff, even if you finish last. Never switch branches in another checkout, update the shared toolchain or run `fork-sync`.
- **Independent conversations.** If the fixes started separately, each worktree agent is a worker. Leave the commits on their branches until Christoph asks one agent in the main checkout to integrate them, for example “Integrate the tested fixes from X and Y together.” No worker automatically takes over.

## The model

- `origin` is `anomalyco/blood`, read-only for us. Upstream takes issues, not outside pull requests, and ignores pasted patches. Never push to any remote, file an upstream issue or comment on one unless Christoph asks in that conversation.
- `dev` is a plain copy of `origin/dev`. Never commit on it.
- `local` is `dev` plus our rule files and skills, and nothing else: this file, `AGENTS.override.md`, the extra line in `CLAUDE.md`, and `.agents/skills/` (with the `.claude/skills` links). No code. Every other branch of ours is built on it, so every branch carries the rules.
- Each change lives on its own branch cut from `local`, one branch per upstream issue (filed or planned), so each can be described and dropped on its own. Inspect it with `git diff local...<branch>`. For a dependent branch, use its parent in place of `local`.
- `integration` contains `local`, the tested fixes merged with `--no-ff` and a few commits that need more than one feature. It is rebuilt from scratch on every upstream sync, so nothing may live only there except those commits. Other projects use the compiler installed at `~/.blood/toolchains/integration/`.

## Branches

The integrator registers new branches together on `local` at handoff and updates rows when branches are renamed, filed upstream or dropped. Workers supply the row in their report.

| Branch | What it adds | Touches | Upstream issue |
|---|---|---|---|
| `perf-native-step-counter` | `std.perf.steps_spent()`, `std.perf.count_steps() { .. }`: steps readable in native builds | compiler + std | #7523, filed 2026-12-26 |
| `tree-sitter-custom-grammars` | `bstb_from_parser_c`, `parser_set_custom_scanner`, `apps/ts-corpus` | pkg + apps | not filed |
| `perf-heap-live-counter` | `std.perf.heap_live_bytes()`, `heap_live_blocks()` | std only | not filed; upstream #2912 is related |
| `pure-ui-tests` | `ui.Headless` sessions and `Tape.replay` / `replay_with` for cacheable UI tests | pkg/ui + docs + lint config | #10874, filed 2026-12-28 |
| `mut-layer-params` | Lexically scoped `mut` parameters on `layer` declarations in `provide` with re-entrancy guard and `Pure`/`TargetPure` classification | compiler | not filed |
| `ui-ios-images` | Upload, replace and release Metal images during the iOS event callback | pkg/ui | not filed |
| `ui-ios-text-clipboard` | Read and write text on an active UIKit surface | pkg/ui | not filed |
| `ui-ios-field-edits` | Route UIKit commits and marked text into the current single-line field | pkg/ui + migration | not filed |
| `ui-ios-field-paste` | Normalize pasted lines, retain touch origin and present native edit actions and handles. Based on `ui-ios-field-edits`. | pkg/ui + migration | #3952 |
| `ui-field-hints` | Separate the empty-state hint from the accessible name of ordinary fields | pkg/ui | #533 |
| `ui-ios-keyboard-traits` | Per-field keyboard type, capitalization, correction and Return key | pkg/ui | not filed |

`ui-integration` combines the UI rows for consumers on the pinned compiler. Rebuild it from `local` after a sync by merging `pure-ui-tests` and the six `ui-*` features above in table order with `--no-ff`. Keep compiler and std changes out. When rebasing the stack, record the old `ui-ios-field-edits` tip before moving it, then rebase only the paste commits onto its new tip. Inspect that branch with `git diff ui-ios-field-edits...ui-ios-field-paste`.

Only on `integration` (found again with the command in the `fork-sync` skill): two tests in `pkg/tree_sitter/growth_tests.blood` that need tree-sitter together with a counter.

## Toolchain

No `blood` is on `PATH`. Build and test with the seed that `.github/release/seed.json` pins, and with no other version:

```sh
export PATH=~/.blood/toolchains/v0.0.27:$PATH   # the tag from seed.json; install with: blood toolchain install 0.0.27
```

A change to `std/`, `pkg/` or `apps/` only: the seed tests the working tree directly. A change to `compiler/`: build a compiler from the branch into the session scratchpad (`blood build blood.drive.main -o <scratchpad>/blood`, about a minute) and test with that one. When `std/` on the branch uses something the seed does not know (the step counter does), `check`, `lint` and `ratchet-diff` also need that compiler first on `PATH` (`ratchet-diff` runs whichever `blood` comes first).

`blood-dev` is built from the checkout, as upstream's CI does, because the seed's copy falls behind the repo within a day (its `kaizen` then fails on plain `dev`). It takes a few seconds:

```sh
BLOOD_STD_STORE=0 sh tools/build-bdev.sh ~/.blood/toolchains/v0.0.27/blood <scratchpad>/bdev/src <scratchpad>/bdev/db <scratchpad>/bdev/blood-dev
```

Use that binary wherever this file or the skill says `blood-dev`.

## Working on a bug

1. Check `git worktree list` and `git status --short --branch`. Start clean. Use the existing branch and worktree for a follow-up once its owner has handed it over. Do not sync with upstream first unless asked.
2. Start a new fix from `local`, even when the caller is on `integration`. In a fresh worktree supplied by T3, use `git switch -c <plain-kebab-name> local` unless the correct branch is already checked out. For a manual worktree, use `git worktree add -b <plain-kebab-name> <path> local` and work in that directory. If a fix requires another branch, say so first, base it on that branch and record the dependency.
3. Use the worktree's default Blood store (`blood load --stage-only .` once) or a private `BLOOD_DB`. Give each worker its own scratchpad for `blood`, `blood-dev` and build outputs.
4. Before designing, search upstream for the same request (`gh search issues --repo anomalyco/blood ...`) and read what `AGENTS.md` routes to. Keep tests, docs and `///` comments in the same commit as the code.
5. Run the tests that reach the change, `blood check`, `blood lint` (no findings of our own), `blood-dev ci ratchet-diff --base local --ratchet lint --scope std --scope compiler --include-advice`, and `BASE_REF=local blood-dev kaizen --strict`. A runtime or allocator change also runs its tests under `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1`.
6. Commit on the feature branch. Local commits in the assigned role need no extra permission.

**Hand off in your final reply.** Say **ready** only after the gate passes and the worktree is clean. Include the branch, full commit (`git rev-parse HEAD`), base and dependencies, proposed table row, commands and results. Otherwise say **blocked** and explain what remains. Further edits require a fresh handoff.

## Changing the rules

The integrator edits rules, skills and table rows only on `local`. Use its clean worktree or create one with `git worktree add <path> local`. Regenerate the Codex copy as described above, commit, then merge `local` into `integration` from the main checkout. A rules-only merge needs no compiler rebuild.

For table-only edits or while workers are active, defer feature rebases as a group until the next sync. Otherwise, record `old=$(git rev-parse local)` and the old tips of stacked parents before editing. After committing, rebase each feature with `git rebase --onto local "$old" <branch>`, following the worktree and dependency rules in step 3 of `fork-sync`.

## Integrating a batch

1. Account for every assigned bug. Set aside blocked fixes and their dependants. Check `git rev-parse <branch>` against each handoff. If the tip moved, get fresh results. For an independent fix with no report, run the branch gate yourself after the worker finishes.
2. Review `git log --oneline local..<tested-sha>` for each fix. If it brings in unrelated work or a different upstream base, return it to the worker before merging. Register the ready branches together on `local` (see “Changing the rules”).
3. Keep the existing merges on `integration`. From its clean checkout, merge the ready commits in table order, dependencies first. Use `git merge --no-ff -m "Merge <branch> into integration" <tested-sha>`. Worker branches can stay checked out elsewhere. Group UI rows by merging them with `--no-ff` in the clean `ui-integration` worktree, testing with the seed, then merging that verified tip once into `integration`.
4. Preserve both fixes when resolving conflicts. Run `blood check` and the affected tests with a compiler that understands the merged code. Send single-feature corrections back to their branch for another gate. Commit tests that require several features separately on the combined branch.
5. Verify `git merge-base --is-ancestor <tested-sha> integration` for every accepted commit. Run `BASE_REF=local blood-dev kaizen --strict`. Once the whole batch passes, build and install **once** from `integration` with the pinned seed on `PATH`.

   ```sh
   T=~/.blood/toolchains/integration
   blood build blood.drive.main -o "$T/blood" &&
   chmod -R u+rwX "$T/std-store" && rm -r "$T/std-store" &&
   "$T/blood" build --std-store "$T/std-store"
   ```

6. Put `$T` first on `PATH` and run every feature's tests, including the new regressions and combined tests (see step 7 of `fork-sync`). Report the integrated SHA, which fixes it includes, any omissions and whether the installed build passed.

A project outside this repo depends on a package of ours with `source: .Git { url: "file:///Volumes/thundy/Projects/lang/blood", branch: "integration", path: "pkg/<name>" }`, and needs `blood pkg update` after `integration` changes.

## Syncing with upstream

Only the integrator runs `fork-sync`, when asked to sync or rebuild from scratch and after workers have finished. Read `.agents/skills/fork-sync/SKILL.md` directly if skills are unavailable. A normal batch uses the existing `integration` branch and needs no upstream sync.

## Reporting

Say per branch what was run and what passed, and name anything not run. State plainly that nothing was pushed.
