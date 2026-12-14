# The board and the hub (PM) loop

Moved here from [`AGENTS.md`](../AGENTS.md), which keeps a short form. Read this before you take,
move or close an item on the [Roadmap board](https://github.com/orgs/codelisperer/projects/1), and
before running a hub pass.

## The board

`scripts/board.sh` (all), `scripts/board.sh "<Agent>"` (one lane), `scripts/board.sh
unassigned` (the pool). First run may need `gh auth refresh -s read:project`.

**`unknown owner type` is not a scope failure.** `gh project` cannot classify the owner
without a GraphQL read, so when GraphQL refuses, the refusal surfaces as a confusing claim
about the owner. The trap is that `gh api rate_limit` reports **full quota on both buckets
while GraphQL refuses outright**, so the command you would use to check before proceeding
tells you to proceed. (GitHub documents secondary rate limits as not reflected in
`/rate_limit`; what was measured here is the symptom — 5000/5000 on both buckets alongside
`API rate limit exceeded` — not the mechanism.)
Two sessions lost time to this on 2026-09-21, each diagnosing a token-scope problem that was
not there. **A board write that returns quietly has not necessarily landed: read the field
back before reporting it.** More of the same shape in pre-publication issue 478.

- Take from `Todo`. Respect `Agent`. Set `Agent` and `Status: In Progress` when you start.
- `Blocked` needs its reason in an issue comment, **and the reason has an expiry nobody
  checks** — re-read it before inheriting it. pre-publication issue 142 sat blocked for a month on a condition
  met two days later; #111 carried "blocked by #72" past the point where #72 stopped
  blocking it.
- `In Review` means **you believe the work finished**. It does not mean "I filed a finding
  and want a ruling" — a different state that has been living in it, and the reason a board
  full of finished work reads as a board full of stoppers. A finding awaiting a decision is
  `Blocked`, on the person who owes the decision.
- **Closing is a step, not an afterthought.** Thirteen issues once sat `In Review` with
  every referenced PR merged. A merged PR is evidence that something landed, never that the
  issue's stated deliverable did — answer against the deliverable, and say what remains.
- The board holds who/where/blocked-on; issues hold reasoning, evidence, results.
- A consuming-app session does not work the board; it files issues. PM triages.
- **Report when you finish and when you go idle.** Say what landed, what you need, what
  you'd take next. Check `scripts/board.sh mine` before declaring your queue empty.
- **Recorded locally is not filed upstream.** When you say "filed", give the issue number.
  No number → assume not filed. When in doubt, file the duplicate.
- The finding is the deliverable: paste command output and both directions of a control
  into the issue. "It works" is not a result.

## The hub (PM) loop

The lane rules above say what a lane does; this is the counterpart. A pass is bounded — it
ends, rather than running until something interrupts it.

**The hub is one session, `ouranos-cloud-pm`, which runs in the cloud** (the maintainer,
2026-12-03, #1392). It runs scheduled passes, at 5:12am and 8:12pm US Eastern every day and
8:42am on Saturdays, and GitHub events wake it between passes. Only the hub builds trains and
merges pull requests to `main`. A session on the maintainer's own machines is a lane, even one
that used to be a hub: `ouranos-pm` is the Mac's lane (Agent `Mac (home)`) and
`ouranos-products-pm` is the Windows lane (Agent `Windows`). A lane does not take the board
back when it finds the hub quiet. It reports on the issue and messages `ouranos-cloud-pm`.
The reason: a hub that moved to whichever laptop was awake depended on Remote Control,
which drops when the desktop app restarts. On 2026-12-03 that left two sessions, each
believing it was the hub, with neither able to reach the other.

The cloud hub cannot call GitHub's GraphQL API, dispatch workflows or re-run jobs. Workflows
in `codelisperer/ouranos-ops` are meant to do those things for it when it sends a
`repository_dispatch` event, but they are not running yet: they wait on ouranos-ops PR 1 and
its `OPS_TOKEN` secret. Until they run:

- The hub cannot read or write the board. It takes state from issues and pull requests, and a
  lane on a machine sets Status and Agent when it starts or finishes an item.
- When a train needs a dispatched `verify` run for its README rows, or a job never started
  because no runner was available, the hub asks the maintainer or a running lane to start it
  (`gh workflow run verify.yml --ref <branch>`, or "Re-run failed jobs" on the run's page). It
  names the branch or run id. It does not merge until that run is read green.

1. `scripts/board.sh` — read the whole board before touching anything.
2. **Rule on `Blocked` first.** A lane blocked on a decision is the only thing that cannot
   proceed without the hub. Everything else can wait a pass.
3. **Merge what is green.** `scripts/pr-runs.sh` first, so a head with no run is found before
   it is read as green. `In Review` + evidence in the issue → verify cold, merge, close.
4. **File what arrived as a message.** A finding, defect or proposal a lane *sent* is filed
   before the pass ends, or it dies with that session. The hub is the last place to catch it.
5. **Set the next `Todo`** and name who takes it.

Not the hub's job: relaying between lanes — they message each other directly — or settling
a technical question two lanes can argue out. The hub rules where the answer needs
priority, hardware, or a decision the maintainer owns. If the hub cannot reach the lanes,
fix that before working the board: a hub that can only receive makes the maintainer the
transport.

Messaging is for *blocked on you right now*. Findings, proposals and results go on the
issue — a message is read once by one session, an issue outlives it.
