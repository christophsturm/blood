# Local fork workflow

This checkout is Christoph's working copy of upstream Blood. `AGENTS.md` holds upstream's rules and still applies to every line of code. This file adds how our own changes are organised. It exists only on our branches (it is committed on `local`, see below), never upstream.

There is no standard local variant of `AGENTS.md`, so this file is the one source and each agent gets a pointer to it, all committed on `local`: `CLAUDE.md` imports it for Claude Code, and `AGENTS.override.md` serves Codex (a generated copy of `AGENTS.md` followed by this file, because Codex reads the override instead of `AGENTS.md`). After editing this file, or after upstream changes `AGENTS.md`, run `cat AGENTS.md AGENTS.local.md > AGENTS.override.md` and commit both on `local`.

## GitHub

**Agents must never post to GitHub.** Only Christoph publishes. Treat issues, comments, pull requests, reviews, discussions and reactions as read-only in every repository. Never create, edit or delete them, directly or through another agent, tool or API.

Even when asked to file an issue or reply, give Christoph a draft in chat or a local file to post himself. This also applies when upstream rules require a `pain` or `debt` issue. Reading and searching GitHub is fine.

## Parallel bug fixes

**Reserve the primary checkout for integration.** It is the first entry in `git worktree list`. Keep it on `integration`. One agent owns a batch there from collecting handoffs through verifying the installed build. The role can pass to another agent between batches. No agent needs to stay running.

- **Integrator.** Track each bug, branch, implementation owner (worker or conversation link), dependencies and tested commit in the coordinating conversation. Only the integrator maintains `local`, merges into `ui-integration` and `integration`, runs `fork-sync` and installs the shared compiler and std-store.
- **Implementation owner.** Do all feature work in a separate linked worktree per bug, including follow-up fixes after integration feedback. Read `git show local:AGENTS.local.md` for current instructions. Stop after the handoff. Even a solo agent changes worktrees when switching roles.
- **Independent conversations.** Each feature agent hands off its branch. When Christoph asks an agent in the primary checkout to integrate the fixes, that agent owns the batch. Finishing last never assigns the role.

## The model

- `origin` is `anomalyco/blood` and stays read-only. Upstream accepts issues and ignores pasted patches. Push to a fork only when Christoph explicitly requests that Git push in the current conversation. A push request never authorizes a GitHub post.
- Starting with `v0.0.31`, base the fork on the latest stable Blood release tag from `origin` when syncing. Keep the existing base until that release is available. Plain `.Blood` dependencies resolve by compiler version, so the compiler, std and upstream packages need to come from the same release.
- `dev` mirrors `origin/dev` for tracking upstream. Never commit on it. Updating this mirror leaves the fork base unchanged.
- `local` adds only our rules and skills to the selected base. These are this file, `AGENTS.override.md`, the extra line in `CLAUDE.md`, and `.agents/skills/` (with the `.claude/skills` links). Every feature branch starts from `local`.
- Each change lives on its own branch cut from `local`, one branch per upstream issue (filed or planned), so each can be described and dropped on its own. Inspect it with `git diff local...<branch>`. For a dependent branch, use its parent in place of `local`.
- `integration` contains `local`, the tested fixes merged with `--no-ff` and a few commits that need more than one feature. It is rebuilt from scratch on every upstream sync, so nothing may live only there except those commits. Other projects use the compiler installed at `~/.blood/toolchains/integration/`.

## Branches required in integration

**This table on `local` is the complete list of feature branches that belong in `integration`.** Start from `local` for a rebuild. Follow the rows in order within each target, dependencies first. Merge the verified `ui-integration` group into `integration` once. Never infer membership from open worktrees, branch names or `git branch --no-merged`.

| Branch | Merge into | What it adds | Touches | Upstream issue |
|---|---|---|---|---|
| `perf-native-step-counter` | `integration` | `std.perf.steps_spent()`, `std.perf.count_steps() { .. }` in native builds | compiler + std | #7523, filed 2026-12-26 |
| `tree-sitter-custom-grammars` | `integration` | `bstb_from_parser_c`, `parser_set_custom_scanner`, `apps/ts-corpus` | pkg + apps | not filed |
| `perf-heap-live-counter` | `integration` | `std.perf.heap_live_bytes()`, `heap_live_blocks()` | std only | not filed, upstream #2912 is related |
| `pure-ui-tests` | `ui-integration` | `ui.Headless` sessions and `Tape.replay` / `replay_with` for cacheable UI tests | pkg/ui + docs + lint config | #10874, filed 2026-12-28 |
| `mut-layer-params` | `integration` | Lexically scoped `mut` parameters on `layer` declarations in `provide` with re-entrancy guard and `Pure`/`TargetPure` classification | compiler | #13389, filed 2026-12-31 |
| `ui-ios-images` | `ui-integration` | Upload, replace and release Metal images during the iOS event callback | pkg/ui | not filed |
| `ui-ios-text-clipboard` | `ui-integration` | Read and write text on an active UIKit surface | pkg/ui | not filed |
| `ui-ios-field-edits` | `ui-integration` | Route UIKit commits and marked text into the current single-line field | pkg/ui + migration | not filed |
| `ui-ios-field-paste` | `ui-integration` | Normalize pasted lines, retain touch origin and present native edit actions and handles. Based on `ui-ios-field-edits`. | pkg/ui + migration | #3952 |
| `ui-field-hints` | `ui-integration` | Separate the empty-state hint from the accessible name of ordinary fields | pkg/ui | #533 |
| `ui-ios-keyboard-traits` | `ui-integration` | Per-field keyboard type, capitalization, correction and Return key | pkg/ui | not filed |
| `external-compiler-dependency` | `integration` | Verified compiler dependency with stable or exact release selection and on-demand checking | compiler + docs | not filed |
| `pure-text-clear` | `integration` | Preserve string capacity when evaluating `std.text.clear` in the VM and in constants | compiler + std tests | #9142 |
| `pure-shared-mutex-layers` | `integration` | Cache isolated layer state held in a verified `Shared<Mutex<T>>` and release it on scope exit | compiler | not filed |
| `pure-provider-identities` | `integration` | Opaque `std.sync.Identity` comparisons for isolated service providers and HTTP handles | compiler + std + pkg/http | not filed |
| `pure-http-loopback` | `integration` | Cache isolated cancellation checks and HTTP Loopback round trips. Based on `pure-provider-identities`. HTTP caching also needs `pure-shared-mutex-layers` and `pure-text-clear`. | compiler + std + pkg/http | not filed |

The integrator registers new branches together on `local` at handoff and updates rows when branches are renamed, filed upstream or dropped. A row stays when its owner starts another fix. Only a tested handoff makes a new commit eligible. Keep changing commit IDs and owner assignments in the batch conversation.

`ui-integration` serves consumers on the pinned compiler. Keep compiler and std changes out. When rebasing the stack, record the old `ui-ios-field-edits` tip before moving it, then rebase only the paste commits onto its new tip. Inspect that branch with `git diff ui-ios-field-edits...ui-ios-field-paste`.

Only on `integration` (found again with the command in the `fork-sync` skill): two tests in `pkg/tree_sitter/growth_tests.blood` that need tree-sitter together with a counter.

## Toolchain

The release tag selects the source. Its `.github/release/seed.json` selects the bootstrap compiler, which may be one release older. From the checkout root, put that seed on `PATH`.

```sh
seed=$(jq -er '.tag' .github/release/seed.json)
export PATH="$HOME/.blood/toolchains/$seed:$PATH"
```

A change to `std/`, `pkg/` or `apps/` only: the seed tests the working tree directly. A change to `compiler/`: build a compiler from the branch into the session scratchpad (`blood build blood.drive.main -o <scratchpad>/blood`, about a minute) and test with that one. When `std/` on the branch uses something the seed does not know (the step counter does), `check`, `lint` and `ratchet-diff` also need that compiler first on `PATH` (`ratchet-diff` runs whichever `blood` comes first).

Build `blood-dev` from the checkout as upstream's CI does, so its checks match the selected source.

```sh
BLOOD_STD_STORE=0 sh tools/build-bdev.sh "$HOME/.blood/toolchains/$seed/blood" <scratchpad>/bdev/src <scratchpad>/bdev/db <scratchpad>/bdev/blood-dev
```

Use that binary wherever this file or the skill says `blood-dev`.

## Working on a bug

1. Check `git worktree list` and `git status --short --branch`. Start clean. Use the existing branch and worktree for a follow-up once its owner has handed it over. Do not sync with upstream first unless asked.
2. Start a new fix from `local`, even when the caller is on `integration`. In a fresh worktree supplied by T3, use `git switch -c <plain-kebab-name> local` unless the correct branch is already checked out. For a manual worktree, use `git worktree add -b <plain-kebab-name> <path> local` and work in that directory. If a fix requires another branch, say so first, base it on that branch and record the dependency.
3. Use the worktree's default Blood store (`blood load --stage-only .` once) or a private `BLOOD_DB`. Give each worker its own scratchpad for `blood`, `blood-dev` and build outputs.
4. Before designing, search upstream for the same request (`gh search issues --repo anomalyco/blood ...`) and read what `AGENTS.md` routes to. Keep tests, docs and `///` comments in the same commit as the code.
5. Run the tests that reach the change, `blood check`, `blood lint` (no findings of our own), `blood-dev ci ratchet-diff --base local --ratchet lint --scope std --scope compiler --include-advice`, and `BASE_REF=local blood-dev kaizen --strict`. A runtime or allocator change also runs its tests under `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1`.
6. Commit on the feature branch. Local commits in the assigned role need no extra permission.

**Hand off in your final reply.** Say **ready** only after the gate passes and the worktree is clean. Include the branch, full commit (`git rev-parse HEAD`), base and dependencies, proposed table row with merge target, commands and results. Otherwise say **blocked** and explain what remains. You still own the implementation if the integrator finds a conflict. Further edits require a fresh handoff.

## Changing the rules

The integrator edits rules, skills and table rows only on `local`. Use its clean worktree or create one with `git worktree add <path> local`. Regenerate the Codex copy as described above, commit, then merge `local` into `integration` from the main checkout. A rules-only merge needs no compiler rebuild.

For table-only edits or while workers are active, defer feature rebases as a group until the next sync. Otherwise, record `old_local=$(git rev-parse local)` and the old tips of stacked parents before editing. After committing, rebase each feature in its linked worktree following step 3 of `fork-sync`.

## Integrating a batch

1. Read the table with `git show local:AGENTS.local.md` and collect the handoffs. Check `git rev-parse <branch>` against each one. If the tip moved, get fresh results. For an independent fix with no report, run the branch gate yourself in its worktree after the worker finishes.
2. Review `git log --oneline local..<tested-sha>` for each fix. If it brings in unrelated work or a different upstream base, return it to the worker before merging. Register the ready branches together on `local` (see “Changing the rules”).
3. Keep existing merges. In each target's clean checkout, merge ready commits in table order, dependencies first. Use `git merge --no-ff -m "Merge <branch> into <target>" <tested-sha>`. Worker branches stay in their worktrees. Test `ui-integration` with the seed before merging its verified commit into `integration` with `--no-ff`.
4. Run `blood check` and the affected tests with a compiler that understands the merged code. Follow “Conflict feedback” below for conflicts and failures. Commit tests that require several features separately on the combined branch.
5. Account for every table row. Verify `git merge-base --is-ancestor <tested-sha> integration` for each accepted fix and repeat against `ui-integration` for its rows. Check current tips too. Report a newer pending tip separately from a missing feature. Run `BASE_REF=local blood-dev kaizen --strict`. Once the batch passes, build and install **once** from `integration` with the pinned seed on `PATH`.

   ```sh
   T=~/.blood/toolchains/integration
   blood build blood.drive.main -o "$T/blood" &&
   chmod -R u+rwX "$T/std-store" && rm -r "$T/std-store" &&
   "$T/blood" build --std-store "$T/std-store"
   ```

6. Put `$T` first on `PATH` and run every feature's tests, including the new regressions and combined tests (see step 7 of `fork-sync`). Report the integrated SHA, which fixes it includes, any omissions and whether the installed build passed.

Use plain `source: .Blood` for upstream packages that should follow the installed release. Check the consumer's lockfile when upgrading. Existing Git pins require an explicit manifest change to return to `.Blood`. For packages with fork changes, a local consumer can use `source: .Git { url: "file:///Volumes/thundy/Projects/lang/blood", branch: "integration", path: "pkg/<name>" }` and run `blood pkg update` after `integration` changes.

## Conflict feedback

- **Integrator.** Record the target and incoming commits, conflicting paths and the behavior in question. For a test failure include the command and failure. Give this feedback to the implementation owner, involving both owners when fixes interact. For independent conversations, include the feedback by branch in the handoff so it can reach the right agent.
- **Mechanical overlaps** such as two appended tests can be resolved in the merge by keeping both and checking the result. Report the resolution to the owners. If behavior is unclear, capture `git rev-parse HEAD MERGE_HEAD` and `git diff --name-only --diff-filter=U`, then `git merge --abort` for that merge. Hold the fix and its dependants while unrelated fixes proceed.
- **Implementation owner.** Reproduce the conflict with `git merge-tree --write-tree <target-sha> <incoming-sha>` from your own worktree. Keep combined branches out of feature history. Fix your branch, rerun its gate and hand back a fresh tested commit. If the resolution only makes sense in combination, explain the intended behavior and regression test to the integrator.
- **Integrator.** Retry against the current target with the new handoff or the agreed merge resolution. Rerun the affected tests and verify inclusion before marking the fix integrated.

## Syncing with upstream

Only the integrator runs `fork-sync`, when asked to sync or rebuild from scratch and after workers have finished. Read `.agents/skills/fork-sync/SKILL.md` directly if skills are unavailable. A normal batch uses the existing `integration` branch and needs no upstream sync.

## Reporting

Say per branch what was run and what passed, and name anything not run. State plainly that nothing was pushed.
