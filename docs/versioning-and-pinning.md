# Versioning and pinning

*How Ouranos names a version of itself, and how a consuming app pins a coherent set of
everything underneath it. 2026-07-29 — a proposal, not yet decided; it depends on Ouranos
having a version number, which pre-publication issue 91 has
not yet settled.*

---

## The problem

`coalton.pin` fixed one axis: which Coalton commit the tree is built against. But a Coalton
SHA is only meaningful **against the version of Ouranos that corresponds to it**. Upgrading
an app's Ouranos should move its Coalton too, and today nothing couples them.

The state that motivates this is not hypothetical drift — it is measured:

- `scripts/versions.env` declares `SBCL_VERSION=2.6.6`. The macOS dev machine runs
  **2.6.5**, and did so through a full tree rebuild and two green verification passes. A
  declared version that nothing checks is decoration.
- Every framework `.asd` says `:version "0.0.0"` — except `praxeon`, which says `0.0.1`.
  Neither number means anything.
- **Ouranos has no version and no git tags.** There is nothing for an app to pin.
- Consuming apps therefore each hardcode a Coalton SHA in their own build files, which is
  the drift `coalton.pin` exists to prevent, one level out.

## Where Common Lisp is actually behind

Worth splitting, because the ecosystem is weak in one half and adequate in the other — and
the design should lean on the adequate half.

**Family (a) — solver + lockfile.** Cargo, npm, Bundler, Poetry/uv. Declared *ranges* → a
resolver → an exact lockfile. This requires a registry with **trustworthy version metadata**,
and CL does not have one. Coalton reports ASDF `:version` `0.0.1` for every commit in the
range we care about (see [`coalton-upstream.md`](coalton-upstream.md)); ASDF supports
`(:version …)` constraints and almost nobody honors them rigorously. A solver with nothing
reliable to solve over is theatre.

**Family (b) — curated snapshot / resolver.** Stack's LTS resolvers, Nix flakes, and
**Quicklisp dists**. One name resolves to a large set of mutually-tested versions. No ranges,
no backtracking, no conflict explanation — a human curates the set and CI proves it.

**We already do (b) without naming it.** `QUICKLISP_DIST=2026-01-01` *is* a resolver;
`coalton.pin` is the one thing outside it. The gap is not a missing lockfile. It is that
nothing binds those to a version of Ouranos.

## The decision: Ouranos publishes the combination; an app pins one thing

The tempting shape is a `dependencies.pin` in each app listing compatible combinations.
**Invert it.** A release of Ouranos ships a manifest:

```
ouranos     0.1.0
coalton     7915fad0        repo: coalton-lang/coalton
quicklisp   2026-01-01
sbcl        >= 2.6.5
```

and an app's lock is one line — `ouranos 0.1.0` — with `cons` resolving the rest
transitively.

Three reasons this beats per-app combination files:

1. **The combination is knowledge Ouranos has and an app does not.** Here it is *tested* by
   Ouranos CI; in an app it is an assertion nobody verifies — which is exactly what
   `versions.env` is today.
2. **An app's lock stays one line.** Adding a fourth pinned thing later — libuv
   ([#84](https://github.com/codelisperer/ouranos/issues/84)), a database engine — touches
   zero apps.
3. It is the **Stack-resolver** model, which is the one that works in a language without
   reliable version metadata: a human curates, CI proves, consumers name.

`coalton.pin` becomes one line of this manifest rather than a separate file, so the two
numbers **cannot** be updated independently.

### The source of a release tag (#1468)

Each release tag `v<version>` has the tagged commit's files published as a tarball, with its
SHA-256 next to it, at:

```
https://github.com/codelisperer/ouranos/releases/download/v<version>/ouranos-<version>.tar.gz
https://github.com/codelisperer/ouranos/releases/download/v<version>/ouranos-<version>.tar.gz.sha256
```

A build that may fetch only declared resources, each with a URL and a checksum, fetches Ouranos
from there. `.github/workflows/release-source.yml` publishes them when a tag is pushed. A release
tagged earlier gets them from a dispatch of that workflow with the tag and `publish` set.

The tarball is built by `scripts/source-tarball.sh <tag>`, and the same tag always gives the same
bytes. The workflow rebuilds it from a separate clone before publishing, and checks the
published file against the rebuild. Anybody can do the same check:

```sh
scripts/source-tarball.sh v<version> /tmp/check
```

Then compare `/tmp/check/ouranos-<version>.tar.gz.sha256` with the published one. The
compressed bytes were measured identical with GNU gzip 1.14. Another gzip, such as macOS's, can
compress the same tar differently. A file already in a release is never replaced, so its
published checksum does not change under its URL.

### SBCL is an axis, and it is the one already drifting

Almost certainly a **floor** (`>=`) rather than an exact pin — forcing an exact SBCL is
hostile to contributors and to distro packaging. But a floor that something actually checks,
which `versions.env` currently is not.

## What this forces

**Ouranos must version itself.** No version, no tags today; there is nothing to pin. This is
a hard prerequisite and it belongs to
pre-publication issue 91 (release scope) — `0.1.0`.

**Co-versioned, not independent.** The thesis already answers this: *"few, cohesive,
**co-versioned**, house-owned."* One Ouranos version; the frameworks inherit it. The stray
`praxeon 0.0.1` is the argument for doing it now rather than later, while there is exactly
one inconsistency to clean up.

Independent per-library release stays possible via the `git subtree split` mirrors already
noted in [`../ECOSYSTEM.md`](../ECOSYSTEM.md) — but that is an escape hatch, not the model.

## What we should *not* build

`cons/CLAUDE.md` currently plans "a native `cons` backend later (real version resolver +
lockfiles) that eventually makes both obsolete."

**Resist that.** A real resolver is a large, subtle piece of engineering — backtracking,
yanked versions, comprehensible conflict messages — and its value scales with the size of an
independently-versioned third-party ecosystem with good metadata. Ouranos deliberately holds
its external surface to **21 libraries** and treats that minimalism as a feature. The
snapshot model delivers nearly all the benefit at nearly none of the cost.

**ocicl** already does per-project lockfiles and is the documented direction in
`ECOSYSTEM.md`; **qlot** is the Bundler-shaped alternative. Borrow before building. *"`cons`
is the unified front-end over CL's fragmented tooling"* is a stronger and more defensible
claim than *"`cons` has its own resolver"* — and it is the claim `cons/CLAUDE.md` already
makes everywhere else.

## Security updates for a pinned native

Pinning answers *"which version does this tree build?"*. It does not answer *"is that
version still safe?"*, and for a native library those are different questions with
different failure modes. `libuv.pin` and `coalton.pin` were written for the first one,
because libuv's cadence is sleepy and Coalton has no network surface.

**That stops being enough the moment the tree vendors a crypto library.** A TLS
implementation publishes security releases several times a year, and upgrading is the easy
part — *noticing* is the hard part. A pin that nobody revisits is not a decision that keeps
holding; it is a decision that was true once.

### The rule

**Every `*.pin` declares two fields beyond the version:**

```
advisories https://github.com/libuv/libuv/security/advisories
reviewed   2026-09-15
```

- **`advisories`** — where a human goes to learn that what we build has a hole in it. It
  lives in the pin because the answer is per-library, and looking it up under time pressure
  is exactly the wrong moment to be searching.
- **`reviewed`** — the date somebody last read that page. This is the only thing that
  distinguishes *"no advisory affects us"* from *"nobody has looked"*. From outside those
  two states are identical, and only one of them is fine. **Bump it when you look, even —
  especially — when the answer is "nothing to do".**

`scripts/check-pins.lisp` enforces the fields' presence in every `*.pin` file in the tree,
not only those at the root, and in each asset's block of an `ASSETS.pin`-style file, where
every asset is a pin of its own (#735). In such a file, a line in the first column that is not
an asset's first line (`NAME VERSION sha256 HASH`, or `sha384`) fails the check, so an asset
whose first line is malformed is reported instead of being merged into the asset above it
(#808). It and `scripts/check-upstream.lisp` read the same files, chosen by
`scripts/pin-files.lisp`: everything except `.git`, the top-level build output `.gitignore`
names (`vendor/`, `dist/`, `dist-*/`) and a checkout nested inside the tree. Each asset in an
`ASSETS.pin`-style file also names its `file`, beside the pin, and the check fails when that file
is missing, when the block has no `file` line, or when the file's bytes do not hash to the
sha256 or sha384 on the asset's first line (#1028; the hashing uses ironclad from the local
Quicklisp, as `scripts/check-assets.lisp` does). It is wired into
CI. No pin is exempt: Coalton carries them too, not because it is dangerous but because a pin
that opts out is a pin nobody reviews, and an exemption outlives the reasoning that justified
it.

### What is checked mechanically, and what deliberately is not

| | checked | why |
|---|---|---|
| fields present | **fails the build** | deterministic, and only changes when somebody edits a pin — so the failure is attributable to the commit that caused it |
| a vendored asset's bytes match its hash | **fails the build** | deterministic, and only changes when somebody edits the file or the pin |
| review age | **reported, never fails** | `--report` prints the age and shouts past 180 days |
| upstream newer than us | **not here** | needs the network |

**Age is deliberately not a build failure.** A check that goes red because a date passed
turns an unrelated PR red on a calendar boundary, and a build that breaks for reasons its
author did not cause is a build people learn to ignore — which costs more than the check
was ever worth.

**The "is upstream ahead of us?" question needs the network**, so it does not belong in a
gate that must be reproducible offline. It belongs in a scheduled job that opens an issue.

### The inventory: `upstream.sexp` (#716)

Every pinned version of an external dependency or API has an entry in
[`upstream.sexp`](../upstream.sexp) at the repository root. The entry says **where** the
version is written and where its latest release is published, not what the version is, so it
cannot disagree with the pin. `scripts/check-upstream.lisp`, run by `verify-tree.lisp`, fails
when an entry no longer finds its pin, or when two places an entry names disagree (for example
`libuv.pin`'s `version` line and its `url` line). It also fails when a pin in one of the places it
scans has no entry. It scans:
- the identity lines of every `*.pin` file;
- the `*_VERSION` keys and `QUICKLISP_DIST` in `scripts/versions.env`;
- in every workflow: the `uses:` lines, the runner images in `runs-on:` and matrix `- os:` lines
  (a value written as an expression, such as `${{ matrix.os }}`, is not one), and the
  `*_VERSION` and `*_COMMIT` keys of `env:` blocks (#749);
- the `image:` lines of compose files at the top of the tree, and the `image=` lines of the
  scripts in `scripts/`, except a value taken from elsewhere such as `image=$2` (#749).

A runner image is therefore tracked like any other pin: moving a workflow to `ubuntu-26.04`, or
adding a job on a new image, fails the gate until `upstream.sexp` says where it is written. A
version written anywhere else, such as an API version string or a default model id in the
source, has no fixed shape to scan for. It is covered only by its entry's `:where`, and a new one
with no entry goes unreported. It is offline and deterministic, like the rest of the gate.

`sbcl --script scripts/check-upstream.lisp --online` compares each entry with its upstream
and prints current, behind, held (behind on purpose, with its reason and issue), manual (an API
version checked by hand, with its review date) or unknown. **Unknown means the source could not
be reached or read, and is never reported as current.** It exits 0 whatever it finds.
`.github/workflows/upstream.yml` runs it every Monday, and on demand, with `issues: write` and no
other permission, and rewrites the one open issue labelled `upstream` with the result. That
issue is the list of what is behind; the inventory says where each pin lives.

### Adopting a new version of a vendored native

`libuv.pin` carries the library-specific steps. Two general ones are easy to miss:

1. **Re-check the transcribed source list.** `scripts/build-libuv.lisp` compiles a list of
   `.c` files copied by hand from upstream's build files — its own header says *"Transcribed
   from libuv's CMakeLists.txt … Verified against 1.53.0."* A new release can add, remove or
   move sources, and the failure mode is not a build error: it is a library missing a file
   it needed, or built without a feature it should have had. **The list is version-specific
   and must be re-verified on every bump**, not just when the build breaks.
2. **Bump `reviewed` in the same commit.** You have just read the release notes; that is the
   review. Leaving it stale after an upgrade is the one moment the field is guaranteed wrong.

### Why the checksum is not the whole story

`libuv.pin` records a sha256 as trust-on-first-use, which turns a silent substitution into a
loud failure. That is integrity, not currency: **a pin can be perfectly verified and
perfectly vulnerable.** The sha256 proves we got the bytes we expected; `reviewed` is the
only field that says anybody asked whether those were still the bytes to want.

## Sequencing

1. **Settle the Ouranos version** — pre-publication issue 91.
   Nothing here can start before it.
2. Publish the manifest from Ouranos; fold `coalton.pin` and `versions.env` into it, so no
   number lives in two files.
3. Make the check real: `setup --check` / `check-coalton.lisp` verify **every** axis,
   including the SBCL floor.
4. `cons` reads the manifest and scaffolds an app lock — the `cons setup` job already
   implied by the ASDF `(:tree)` drop-in generalization.
5. Evaluate ocicl and qlot **before** any native resolver work
   ([#32](https://github.com/codelisperer/ouranos/issues/32)).
