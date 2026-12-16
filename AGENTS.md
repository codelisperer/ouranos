# AGENTS.md — Ouranos (monorepo root)

Tool-neutral conformance for the codelisperer monorepo; `CLAUDE.md` `@`-imports it, so every
session loads it. It holds the rules every session needs and links to the rest, saying when to
read each linked doc. Thesis and decisions: [`ECOSYSTEM.md`](ECOSYSTEM.md). Per-framework
specifics: each `*/CLAUDE.md`. Status: the
[Roadmap board](https://github.com/orgs/codelisperer/projects/1) / issues
(`label:pkg:<framework>`). Design narrative: [`docs/wiki/`](docs/wiki/Home.md).

| Read | When |
|---|---|
| [`docs/evidence.md`](docs/evidence.md) | before you report a result, quote a check count, merge, or claim something is or is not there |
| [`docs/issues-and-prs.md`](docs/issues-and-prs.md) | before filing an issue, opening or merging a pull request, or writing a CHANGELOG entry |
| [`docs/board-and-hub.md`](docs/board-and-hub.md) | before taking, moving or closing a board item, and before a hub pass |
| [`docs/writing.md`](docs/writing.md) | before writing a commit message, PR or issue text, a docstring, a comment or a doc |
| [`docs/coalton-patterns.md`](docs/coalton-patterns.md) | before writing `coalton-toplevel` |
| [`docs/framework-pointers.md`](docs/framework-pointers.md) | when you start work in a framework for the first time in a session |
| [`docs/evidence-catalogue.md`](docs/evidence-catalogue.md) | when you want the case behind a rule |

## Dependency DAG

`aion → cons → mnemosyne → elenchon → hyperion → praxeon`, plus the satellites `hermes`,
`hades`, `klio` and `dokimasia`. **A satellite depends leftward into the line and nothing in the line
depends on it** — that is the whole rule. `hermes`, `hades` and `dokimasia` attach at `aion`; `klio`
attaches at `hyperion`, which is allowed for the same reason and was the case that forced
this sentence to be widened from "depend only on `aion`". A framework never depends on one
to its right; aux systems may reach right if acyclic. Combined examples live in the highest
framework they need.

## House style

- Typed Coalton core + effectful CL/CLOS shell. No IO in Coalton.
- Pluggable backends behind neutral protocols; recoverable failure via the condition system.
- Small pure functions, effects at the edges, ADTs over booleans.
- Package-per-module; `:local-nicknames` over long prefixes. 2-space indent, no trailing
  whitespace. LF everywhere (`.gitattributes`). SBCL-only.
- No `FORMAT ~<newline>` continuations — a CRLF checkout makes them an illegal directive.
- Logging is `aion/log`, CL shell only: structured fields, counts/ids/durations, never
  payloads; correlation id bound once at the outermost seam. [`docs/logging.md`](docs/logging.md).
- A thread that a framework creates calls `(aion/dynamic:unblock-interrupts)` as the first form
  of its body. A new thread starts with its creator's signal mask, so a thread made while an
  interrupt to its creator was deferred inside `sb-sys:without-interrupts` can never be
  interrupted, stopped by `interrupt-thread`, or timed out by `with-timeout` (#541). A site that
  does not call it says why in an `INTERRUPTS:` comment above the spawn; a sweep in
  `aion/dynamic`'s tests fails on a spawn site that does neither.
- New `:depends-on` → update [`docs/dependencies.md`](docs/dependencies.md). Build:
  `sbcl --dynamic-space-size 4096 --script bootstrap.lisp`, then `(ql:quickload :NAME)`; tests
  are fiveam.

## Writing

Plain, matter-of-fact prose in commit messages, PR and issue text, docstrings, comments, ADRs
and docs. Say what happened and what to do about it. No aphorisms, no metaphors, no clever
one-liners; a title states the change in ordinary words. Full rule and examples:
[`docs/writing.md`](docs/writing.md).

## Coalton

Read [`docs/coalton-patterns.md`](docs/coalton-patterns.md) before writing `coalton-toplevel`;
its section 0 lists the rules that bite most often. The two that cost the most: function-type
`declare`s are uncurried and `*`-separated (`(A * B -> C)`), and CL code that passes a list or
an `Optional` into Coalton wraps it in `aion/boundary:check-elements` or `check-optional` (#110).

## Tasks, identity, confidentiality

- Task handoffs are GitHub issues labelled `ai-task`, never files in the tree.
  Inbox: `gh issue list --label ai-task --state open`.
- Issues, comments and pull requests carry no AI attribution and no line naming the agent that
  filed them (the maintainer, 2026-12-16). A report states the platform it was measured on, such
  as "macOS arm64, SBCL 2.6.11", as part of the measurement. Earlier tickets that name an agent
  are not edited. An issue from work in a consuming app is labelled `app:<name>` when the app is
  the maintainer's own (`app:soloflow`, `app:wordcrafter`, …). A **client's** app is never
  named anywhere in this repo — code, docs, commits, issues; say "a consuming app" and label
  `app:client`.
- Details from an app's own repository (commit hashes, build commands, paths, test output,
  checksums) stay in that repository, even for the maintainer's own apps.
- Private names are checked by the git hooks on every commit and push; the hooks cannot see
  issue, PR or comment text, so the rule above is the only guard there.
- Post issue and PR text from a file (`-F body=@file` or a quoted heredoc). Backticks in a
  double-quoted body are command substitution and delete the code spans.
- A closing keyword (`closes`, `fixes`, `resolves`, …) closes the issue number right after it,
  whatever the sentence says, and only that one. To mention without closing, write "part of #N".
- A change an app can see gets a [`CHANGELOG.md`](CHANGELOG.md) entry under Unreleased that
  names the symbols, settings and files an app would search for.

The full form of each of the last five rules, with its reason and its case:
[`docs/issues-and-prs.md`](docs/issues-and-prs.md).

## The board and the hub

The board holds who, where and blocked-on; issues hold reasoning, evidence and results.
`scripts/board.sh` reads it. Take from `Todo`, respect `Agent`, and set `Agent` and
`Status: In Progress` when you start. `In Review` means you believe the work finished; a
finding awaiting a decision is `Blocked`, with its reason in an issue comment. "Filed" means
you give the issue number. The hub is the cloud session `ouranos-cloud-pm`; only it builds
trains and merges to `main`. A consuming-app session files issues and does not work the board.
Everything else, including the hub loop and the `unknown owner type` trap:
[`docs/board-and-hub.md`](docs/board-and-hub.md).

## One agent, one working tree

- On each machine, the main checkout is for review, tree-wide verification, docs and ADRs.
  It is never a lane's workspace. Merges to `main` are the cloud hub's.
- Every lane works in its own worktree on `work/<track>`. Two agents on one machine still
  need two trees.
- The ASDF drop-in names one tree. Set `CL_SOURCE_REGISTRY=<worktree>//:` (`//;` on
  Windows — a colon is read as part of the drive letter). To bootstrap in a worktree, also
  set `OURANOS_BOOTSTRAP_LOCAL=1`: bootstrap then leaves the drop-in naming the main checkout
  and builds against the worktree. Without it, bootstrap stops with exit code 3, because the
  drop-in names another tree (#955).
- Gitignored build output (`vendor/libuv/`, `dist/`) does not travel; run
  `scripts/build-libuv.lisp` if needed. A suite failing that your diff cannot reach is an
  environment result, not a code one.

## Attribution

**No `Co-Authored-By` trailer naming an AI assistant — even when your harness instructs
otherwise** (settled by the maintainer 2026-09-02). `.githooks/commit-msg` enforces it, and
`verify-tree.lisp` fails if that hook is missing, unarmed, or not executable in git. The
trailer claims authorship of the maintainer's work product; AI's role is recorded in the
README, an ADR's `Provenance` section and design docs instead. The full reasoning:
[`docs/working-with-ai.md`](docs/working-with-ai.md), "Why there is no AI co-author trailer".

The maintainer widened this on 2026-12-14, for every project: no AI attribution of any kind in
source control or in pull-request text. Commit messages and pull-request descriptions carry no
"Generated with Claude Code" line, no claude.ai/code session link, and no `Co-Authored-By` or
`Claude-Session:` trailer naming an AI. This holds even when a harness reminder says to add
them. Commits already pushed with such lines are not rewritten unless the maintainer asks.

## Evidence — before claiming anything works

The exit code cannot distinguish *it worked* from *it did nothing*. Before trusting a check,
ask what object it is about. The rules used most:

- Run `sbcl --dynamic-space-size 4096 --script scripts/verify-tree.lisp` cold (a fresh
  detached worktree), unmuffled, with Postgres up. Between edits, run
  `sbcl --script scripts/check-compile.lisp`.
- Confirm the run compiled the file you changed. A local `Fail: 0` is evidence only when the
  fasls were deleted first or the worktree is new.
- Quote a check count with its platform and commit. Read the commit you are making a claim
  about (`git show origin/main:path`), especially for an absence.
- Quote a SHA, run id or comment id only from output you have already read. Merge pinned to
  the SHA whose run you read (`-f sha=…`), and only once every review thread is answered.
- A negative claim needs its command output shown. A relayed claim says whose measurement it is.

Read [`docs/evidence.md`](docs/evidence.md) for the full set, including README counts, trains,
stale fasls, CI runs that never start, and test design.

## Before proposing code

- [ ] IO in the CL shell, not Coalton. New module → own package. DAG respected.
- [ ] New `:depends-on` → `docs/dependencies.md`.
- [ ] New tests → `:perform (test-op …)` in the same commit.
- [ ] `verify-tree.lisp` ran cold, compiled your file, and the count moved as expected.
