# Tracking Coalton upstream

*How Ouranos stays current with `coalton-lang/coalton`. Aion owns this relationship —
it is the framework closest to the language, and the one whose scope shrinks every time
upstream closes a gap.*

## The setup, and why it matters

Coalton is **not** consumed as a Quicklisp release. It is a **git checkout** at
`~/common-lisp/coalton`, tracking `main` from `git@github.com:coalton-lang/coalton.git`.

That is the right choice — Coalton moves fast, and a Quicklisp dist would leave us months
behind — but it makes currency a *decision we make*, not one made for us. Drift is
silent: nothing warns you that a gap you are about to spend a week filling closed
upstream last month.

That is not hypothetical. The founding gap analysis listed **`Monoid` as a genuine gap**
and scoped work to build it. `Monoid` is in `library/classes.ct`, with `mempty`,
`mempty?`, `mconcat`, `mconcatmap`, and instances across ten modules. Nobody had
re-checked in the interval. **A stale gap list is a plan to write code that already
exists.**

## The cadence

**Check monthly, and before starting any Aion module.** The second half matters more than
the first: the moment before you build a gap-fill is exactly when the gap list needs to be
true.

```bash
cd ~/common-lisp/coalton && git fetch origin && git log --oneline HEAD..origin/main
```

## Triage — adopt fast, but classify first

Default to **adopting promptly**. Falling behind compounds: the longer the gap, the larger
the diff, and the harder it is to attribute a breakage. Waiting needs a reason.

| Class | Examples | Action |
|---|---|---|
| **Additive** | new instances, new library functions, new modules | **Adopt immediately.** Cannot break us; may close a gap. |
| **Fixes** | compiler bug fixes, type-checker corrections | Adopt promptly. Note that a *fix* can surface a latent error in our code that previously compiled — that is a real find, not a regression. |
| **Behavioral** | changes to inference, representation, or optimization | Adopt deliberately: rebuild the tree, run all suites, in **both** compilation modes. |
| **Breaking** | removed/renamed exports, changed signatures | Read the diff first, then adopt on a branch with the call-site fixes in the same commit. |

Good reasons to wait — they should be recorded, not just felt:

- A framework is mid-refactor and a rebuild would confuse attribution.
- The commit is explicitly marked experimental upstream.
- It lands during a release freeze.

"We haven't got around to it" is not one, and is how eighteen days becomes eight months.

## Two traps when verifying a pin

Both were hit independently by different sessions, which is why they are written down rather
than left as folklore.

**1. Coalton's ASDF `:version` is useless as an identifier — always compare the git SHA.**
`(asdf:component-version (asdf:find-system :coalton))` reads `VERSION.txt`, which has been
`0.0.1` across every commit in the range we care about. It returns `0.0.1` for the old pin
and the new one alike. Anything asking "are we on the right Coalton?" **must** compare commit
ids, and [`scripts/check-coalton.lisp`](../scripts/check-coalton.lisp) does. Do not later
"simplify" it into a version check — it would pass unconditionally and verify nothing.

**2. A local `--platform linux/amd64` container build on Apple Silicon proves nothing.**
It runs under QEMU, which mis-emulates SBCL's compile-time 64-bit overflow folding and
produces **spurious** failures in `library/math/bounded` — *"Signed value overflowed 64
bits."* The failure is an emulation artifact, not a real incompatibility, so a red local
amd64 build is not evidence against a pin and a green one is not evidence for it. **The only
meaningful amd64 gate is a native run** (GitHub Actions `ubuntu-latest`) — see
pre-publication issue 87.

## Where a pin has and has not been validated

A pin is only as blessed as the architectures it has actually been built on. Track this
honestly; "it works" usually means "it works where I happened to run it."

| Pin | arm64 macOS | WSL / Windows | **native amd64** |
|---|---|---|---|
| `7915fad0` | ✅ 506 checks, whole tree · ✅ 583 checks incl. a consuming app, cold rebuild from a cleared fasl cache (~86s) | ✅ suites green | ❌ **never** |
| `024d0a17` | ✅ CI leg, run 38776966898 | ✅ 12393 checks, whole tree with every optional axis, cold · ✅ Windows CI leg, run 38776966898 | ✅ Linux CI leg (`ubuntu-latest`), run 38776966898 |
| `a07305a5` | CI leg, recorded on #1326 | ✅ 22965 checks on WSL, whole tree with every optional axis, cold, every suite's count equal to `024d0a17`'s on the same host · Windows CI leg, recorded on #1326 | Linux CI leg, recorded on #1326 |

The amd64 gap closes when pre-publication issue 87 lands,
and until then no pin should be described as fully validated. The `024d0a17` row's native
amd64 result is the Linux leg of the pull-request CI run, on a GitHub-hosted runner.

## Consuming apps (separate repos)

**Unsolved.** Apps that consume the frameworks live in their own repos and currently each
hardcode a Coalton SHA in their own build files — which is the same drift the pin exists to
remove, one level out. `coalton.pin` is authoritative *inside* Ouranos; a consuming repo
needs a way to read it rather than copy it, analogous to how it already onboards with its own
ASDF `(:tree)` source-registry drop-in (see [`../ECOSYSTEM.md`](../ECOSYSTEM.md)). Generalizing
that is naturally `cons setup`'s job. Until then, a consuming app copying the SHA should at
least cite this file as the source.

Related: apps have needed a **source-registry shadow** so ASDF resolves `:coalton` to the
pinned checkout rather than a Quicklisp dist release. That is the same hazard
`check-coalton.lisp`'s provenance check exists to catch, found independently from the app
side — the scaffolding should emit the shadow pattern by default rather than have every app
re-derive it.

## After adopting

1. Rebuild from scratch — `bootstrap.lisp`, then load every system. Coalton compiles
   slowly; a stale fasl cache produces confusing failures. Clear `~/.cache/common-lisp`
   when anything looks impossible.
2. Run every framework's fiveam suite.
3. **Re-audit the gap list** — `aion/docs/coalton-gap-analysis.md`. Any gap that closed
   upstream is work Aion should *delete from its plan*, and that deletion is the single
   highest-value output of this whole process.
4. Record the new upstream SHA in the gap analysis header.
5. If anything broke, note it in the decisions log — a pattern of breakage is an argument
   for pinning, and we should only make that argument from evidence.

## Keeping machines in sync — the pin

A git checkout means **every machine tracks upstream independently**. With work happening
on macOS and Windows simultaneously, that is a live reproducibility hazard: two machines
on different Coalton commits produce "works on mine, not on yours" with no visible cause,
and Coalton is the *compiler* — a divergence there can change typechecking, representation,
or optimization.

Nothing short of vendoring can force two machines to be identical. But **divergence can be
made detectable, and silent divergence is the actual enemy.**

**The mechanism: [`coalton.pin`](../coalton.pin) at the repo root** records the SHA this
tree is built and tested against. Adopting a new Coalton becomes an ordinary commit that
propagates through git like everything else — which is exactly the shape the rest of the
cross-machine brain already has.

The flow:

1. **One machine adopts** — pull, rebuild, run every suite (below), update `coalton.pin`,
   commit. The pin has three lines that name the commit: `sha`, `commit` (the full id,
   `git rev-parse <sha>`) and `tree` (`git rev-parse <sha>^{tree}`). Update all three;
   `scripts/check-coalton.lisp` fails when they disagree (#1462).
2. **Every other machine follows the repo** — pull the Ouranos change, see the new pin,
   check its Coalton out to that SHA, rebuild.
3. **Mismatch is loud, not silent** — the build should compare the pin against the actual
   checkout and say so.

Locating the checkout must work on every OS, so **resolve it through ASDF, never a
hard-coded path**:

```lisp
(asdf:system-source-directory :coalton)
```

`~/common-lisp/coalton` on this machine is an accident of setup, not something to encode.

Checking out the pin puts Coalton in **detached HEAD**, which is correct — it makes "we
are on a specific commit, not wherever `main` drifted to" explicit rather than
accidental. Moving forward means fetching and checking out the new pin, i.e. a decision,
which is the point.

## The other direction: contribute upstream

Two Aion threads are better as upstream contributions than as local layers, and both are
identified in [`cl-shell-design.md`](../aion/docs/cl-shell-design.md):

- **Transients** need mutable access to the RRB-tree and HAMT internals, which `Seq` and
  `hashmap` do not expose. Building them outside means vendoring the structures — a fork
  of exactly the substrate the gap analysis says not to reimplement.
- **`break`/`continue` in `experimental/loops`**, and the `return`-refers-to-the-enclosing-function
  wart, are documented upstream limitations rather than things to work around locally.

Upstreaming is cheaper than carrying a fork, and it is the relationship a framework built
*on* Coalton should want with it.

## Status

| | |
|---|---|
| **Pinned** ([`coalton.pin`](../coalton.pin)) | **`a07305a5`** — *Use sentence case for documentation headings* (2026-11-22) |
| Adopted | 2026-11-22, from `024d0a17` (55 commits), in #1326 |
| Behind `origin/main` | **0** on 2026-11-23 |

### Adoption record — 2026-11-22

55 upstream commits, from `024d0a17` to `a07305a5`, read from upstream `main` with
`git ls-remote` on 2026-11-23 at 00:43 UTC. Upstream made no release and has published no security advisory
(`gh api repos/coalton-lang/coalton/security-advisories` returned an empty list). What it
changes for code built on Coalton:

- Programs the compiler now rejects:
  - `30c9eb00`: a constructor field that names a type variable the type's head does not declare
    is an `Unknown type variable` error. See [`coalton-patterns.md`](coalton-patterns.md) §8a.
  - `cd15e48d`: an unmatched close paren in a `coalton-toplevel` form is an error; before, the
    input after it was dropped.
  - `93ba26ab`: stricter value restriction, so an expansive binding such as `(cell:new [])` no
    longer generalizes; also fixes to builder inference and keyword parameters.
  - `4d7b6258`, `4d2d3f08`: recursive instance constraints and superclass functional
    dependencies are expanded and checked correctly; `f3dbc436` scopes hidden superclass
    variables during that check.
- Output that changes without an error: `53054fc0` makes `coalton/format`'s `~A` print a
  string's or character's contents instead of its `Show` form. Nothing in this tree uses
  `coalton/format`.
- Removed: heuristic inlining and its settings (`35493dda`); the `sb-mpfr` dependency, with one
  portable `Big-Float` implementation on every Lisp (`72ec1133`). Nothing in this tree named
  either, and no `.asd` here depends on `sb-mpfr`, so `docs/dependencies.md` is unchanged.
- Code generation: pattern matches compile to decision DAGs (`124ea72a`), multi-entrypoint
  calling conventions and an SBCL unboxed worker ABI (`1d0ee3f2`), scalar replacement and
  unboxing (`2b8b0424`, `6e146fd1`), release-mode constants (`65ceda44`, `9d589ce9`,
  `9413acf1`) and a fix to constant propagation (`34cc9323`).
- Added: predicative rank-N polymorphism (`a7c21e65`), derived `Ord` for ADTs, structs and
  tuples (`d4b22052`, `835bcdfa`), `Seq` operations (`69581048`), alias patterns in `catch`,
  `handle` and resumable branches (`52cd8974`), and `FileError` as an exception (`e53270bf`).
- Also: compiler refactors, and `coalton-compiler.asd` no longer depends on `source-error`
  (`a5a5467c`). Nothing in this tree names that system.

**Upstream rewrote `main` during this adoption.** At 2026-11-22 20:52 UTC, `main` was
`98eda469`, and #1330 first pinned that commit. Within a few hours upstream re-made every commit
after `72ec1133` under a new id and added 13 more, to `a07305a5`. The rewritten commit with
`98eda469`'s subject, `f3dbc436`, has an identical tree (`git diff --stat` is empty); the other
rewritten commits were matched by subject only. `98eda469` stopped being
reachable from `main`, so `git fetch` no longer brought it in, and every CI leg's `setup.sh`
failed with `commit 98eda469 not found`. The commit ids in this record are the rewritten ones.
`024d0a17` stayed an ancestor of `main`. **Before reporting an adoption ready and again before
merging it, check that the pin is reachable:** after a fresh fetch,
`git merge-base --is-ancestor <pin> origin/main` must succeed.

None of these needed a change in this tree: every system compiled with no warning, and no
suite's check count changed.

**Verification** (SBCL 2.6.9, Linux on WSL, x86-64; Coalton's fasls and the worktree's fasls
deleted before each run): `verify-tree.lisp` with every optional axis
(base+uv+tls+libgit+view), Postgres 18.6 with pgvector 0.8.7, and a throwaway Secret Service
executed 22965 checks with Coalton at `a07305a5`, on the branch rebased onto `main` fe259264, and
22965 with Coalton at `98eda469` on `main` 59775428. A control run on `main` 59775428 with Coalton
at `024d0a17` executed 22965 checks too, and all 78 suite rows of all three runs match, count and
status. All three runs failed the same four browser suites (`DOKIMASIA/TESTS`, `DOKIMASIA/HYPERION/TESTS`,
`DOKIMASIA/EXAMPLES/ACTIVE-SEARCH/TESTS`, `AION/CDP/TESTS`), all 21 failures with "no Chrome or
Edge was found, and OURANOS_REQUIRE_BROWSER=1": this machine has no Linux browser, and CI's
runners do. `check-coalton.lisp` confirmed that the Coalton that loaded was the pinned one in each run. The four CI
legs, release mode included, are recorded on #1326.

### Adoption record — 2026-10-15

157 upstream commits, from `7915fad0` to `024d0a17`. Upstream made no release and published
no security advisory in that range. What it changes for code built on Coalton:

- `94cd7f25`: discarding a `Result` is a full warning, so it fails an ASDF build. See
  [`coalton-patterns.md`](coalton-patterns.md) §8a.
- `5e888bf5`: a toplevel list left open at the end of a file is an error. Before, it was
  read silently and swallowed every form after it.
- `587bb8c6`: `unwrap`, `expect` and `error` signal a `Panic` condition that prints the
  message as written, instead of passing it to `cl:error` as a format string.
- `846effd1`: `error` takes only a `String`; `Signalable` and `result:ok-or-error` are
  removed.
- `8052b977`: the identity `Into`/`Iso` instances, `Cell` to `String`, and the tuple-swap
  conversions are removed.
- `coalton` exports `need`, `protect` and `handle`.
- Wrong-code fixes in argument evaluation order under inlining, match simplification,
  loop-variable capture, and dictionary hoisting with keyword parameters (`8772d134`,
  `68ef80f0`, `97e8fb16`, `7abed9f3`, `d18c8b1a`), and soundness fixes that may reject code
  that compiled before (`df6d1614`, `ffdad0b8`, `68fedb7c`).

None of these needed a change in this tree: every system compiled with no warning, and no
suite's check count changed.

**Verification** (SBCL 2.6.9, Linux on WSL, x86-64, base `main` 0c69742, fasl cache cleared
first): `verify-tree.lisp` with every optional axis (base+uv+tls+libgit+view) and Postgres
passed with 12393 checks. Every suite's count equals the same gate's at `7915fad0` on the
same commit and host. `check-coalton.lisp` confirmed the Coalton that loaded was `024d0a17`.
The four CI legs, release mode included, are recorded on #697.

### Adoption record — 2026-07-29

Two commits, both **additive**, fast-forwarded cleanly:

- `c8a9f473` — Define `IntoIterator` instance for `FileStream`
- `7915fad0` — Add `Optional` & `Result` instances for `Foldable`

Diff was three library files (`file.ct`, `optional.ct`, `result.ct`), 65 insertions. The
`Foldable` instances are directly useful — that is the shape elenchon's finding-collection
and mnemosyne's result handling keep reaching for.

**Verification: every system loads, every suite passes.**

| | |
|---|---|
| Systems loaded | **9/9** — aion, aion/csv, aion/log, cons, mnemosyne, elenchon, hyperion, praxeon, hermes |
| Suites passed | **6/6** |
| Checks | **506**, 100% pass, 0 fail (cons 80 · mnemosyne 139 · hyperion 203 · praxeon 52 · hermes 32 · aion) |

No fasl-cache clear was needed — ASDF's dependency tracking handled a purely additive
change. Keep the clear in reserve for behavioral or breaking adoptions.

Note this was verified in **development mode** only; per
[`cl-shell-design.md`](../aion/docs/cl-shell-design.md) §3 a release-mode run would be the
stronger check, and is the one that would catch a representation assumption.
