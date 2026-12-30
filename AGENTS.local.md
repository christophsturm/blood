# Local fork workflow

This checkout is Christoph's working copy of upstream Blood. `AGENTS.md` holds upstream's rules and still applies to every line of code. This file adds how our own changes are organised. It exists only on our branches (it is committed on `local`, see below), never upstream.

There is no standard local variant of `AGENTS.md`, so this file is the one source and each agent gets a pointer to it, all committed on `local`: `CLAUDE.md` imports it for Claude Code, and `AGENTS.override.md` serves Codex (a generated copy of `AGENTS.md` followed by this file, because Codex reads the override instead of `AGENTS.md`). After editing this file, or after upstream changes `AGENTS.md`, run `cat AGENTS.md AGENTS.local.md > AGENTS.override.md` and commit both on `local`.

## The model

- `origin` is `anomalyco/blood`, read-only for us. Upstream takes issues, not outside pull requests, and ignores pasted patches. There is no GitHub fork. Never push, and never file or comment on an upstream issue, unless Christoph asks in that conversation.
- `dev` is a plain copy of `origin/dev`. Never commit on it.
- `local` is `dev` plus our rule files and skills, and nothing else: this file, `AGENTS.override.md`, the extra line in `CLAUDE.md`, and `.agents/skills/` (with the `.claude/skills` links). No code. Every other branch of ours is built on it, so every branch carries the rules.
- Each change we want lives on its own branch cut from `local`, one branch per upstream issue (filed or planned), so each can be described and dropped on its own. All feature branches sit on the same `local` commit. What a feature changes is `git diff local...<branch>`.
- `integration` is `local` plus every feature branch merged with `--no-ff`, plus a few commits that need more than one feature. It is rebuilt from scratch on every upstream sync, so nothing may live only there except those commits. The compiler built from it is installed at `~/.blood/toolchains/integration/` and is what other projects use.

## Branches

Keep this table current: add a row when a branch is created, and change it when a branch is renamed, filed upstream, or dropped. The table changes on `local` (see "Changing the rules").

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

## Starting a new feature

1. `git status` must be clean. Do not sync with upstream first unless asked; a new branch starts from `local`, like the others.
2. `git checkout -b <plain-kebab-name> local`. If the feature cannot work without another of our branches, say so before starting; cutting it from that branch is allowed but must be noted in the table.
3. Before designing, search upstream for the same request (`gh search issues --repo anomalyco/blood ...`) and read what `AGENTS.md` routes to.
4. Build it, with tests, docs and `///` comments in the same commit as the code.
5. Finish gate on the branch, with `local` as the base: the tests that reach the change, `blood check`, `blood lint` (no findings of our own), `blood-dev ci ratchet-diff --base local --ratchet lint --scope std --scope compiler --include-advice`, and `BASE_REF=local blood-dev kaizen --strict`. A runtime or allocator change also runs its tests under `BLOOD_RT_SCRUB=1 BLOOD_RT_NOCACHE=1`.
6. Commit on the feature branch. Local commits on feature branches, `local` and `integration` are part of this workflow and need no extra permission; pushing does.
7. Add the row to the table (next section).

## Changing the rules

Rule files and skills change on `local` only, never on a feature branch or on `integration`:

```sh
git checkout local            # edit, regenerate AGENTS.override.md if this file or AGENTS.md changed, commit
old=$(git rev-parse local~1)  # the commit the other branches still sit on
git rebase --onto local $old <branch>    # once per feature branch
```

Then merge `local` into `integration` (`git checkout integration && git merge local`), or let the next sync recreate it. For a table row alone it is fine to commit on `local` and leave the rebases to the next sync.

## Putting a finished feature into the integration build

1. `git checkout integration && git merge --no-ff <branch>`. Conflicts between our branches are expected in files that several of them append to; keep both sides, then check the file still parses (`blood check`).
2. A test that needs two features goes on `integration` as its own commit, never on a feature branch.
3. Rebuild and install, then run the tests of every feature with the installed compiler:

```sh
T=~/.blood/toolchains/integration
blood build blood.drive.main -o $T/blood                  # with the seed on PATH
chmod -R u+rwX $T/std-store && rm -r $T/std-store && $T/blood build --std-store $T/std-store
```

4. `blood-dev kaizen --strict` on `integration` as well.

A project outside this repo depends on a package of ours with `source: .Git { url: "file:///Volumes/thundy/Projects/lang/blood", branch: "integration", path: "pkg/<name>" }`, and needs `blood pkg update` after `integration` changes.

## Syncing with upstream

Use the `fork-sync` skill, or read `.agents/skills/fork-sync/SKILL.md` directly if skills are not available. It moves `dev`, `local`, every branch in the table and `integration` onto current upstream, reinstalls the compiler, and lists the conflicts that come back every time.

## Reporting

Say per branch what was run and what passed, and name anything not run. State plainly that nothing was pushed.
