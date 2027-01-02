# Licence and model-origin policy for the offline service

This document says what Praxeon's offline retrieval service (#1454) may ship and load:
- the code that ships in its image;
- the models it loads;
- the programs it runs beside it.

The rules come from #1464. The check `praxeon/licences` enforces them against the model manifest
(#1458) and the bill of materials `cons sbom` writes (#1461), and the image's CI job runs it. "The
check", at the end, says what it reads and what it does not cover yet.

## Code that ships

**Allowed:** permissive licences, namely Apache-2.0, MIT, the BSD licences (BSD-2-Clause,
BSD-3-Clause), the PostgreSQL License, zlib, the Unlicense, and public domain. The maintainer added
the last three on 2026-12-22 (#1464).

**Excluded:** GPL and AGPL, in any version. For example, Poppler and PyMuPDF are excluded, so PDFs
are parsed by Apache Tika (#1457), which is Apache-2.0.

**The LLGPL, which many Lisp libraries use, is allowed with notices.** The maintainer ruled on
2026-12-22, in #1464 comment 7938916446, as for the other rulings dated that day below. The image
ships each LLGPL component's licence text and notices. The component table records where the
component's source can be obtained (`:source`) and which notices file ships (`:notices`), and the
check fails an LLGPL component whose entry lacks either.

**Other LGPL licences, and any licence not allowed above:** allowed only by an explicit exception.
Each exception names the component and its release, the licence, the reason it is needed, and who
approved it and when. They are listed under `:exceptions` in
`deploy/praxeon-service/licence-policy.sexp`. One is approved:

| Component | Release | Licence | Reason | Approved |
|---|---|---|---|---|
| `introspect-environment` | 20241012-git | WTFPL | `trivia`, which `spinneret` uses, reaches it; WTFPL is not allowed generally | the maintainer, 2026-12-22 |

**What counts as shipping:** everything in the service image. That includes:
- every Lisp system the service loads, with the systems they depend on;
- the SBCL that runs them;
- every native library and program the build adds to the image, such as libuv;
- the packages of the base image.

The bill of materials lists the Lisp systems. Syft, which Iron Bank's pipeline runs, lists the
packages of the image.

**Open question for the maintainer: the base image's own packages.** Red Hat's UBI 9 images carry
GPL packages. For example, UBI 9 Minimal includes `microdnf`, which is GPL-2.0-or-later. Applied
to the whole image, the rule above would reject every UBI-based build, including the Iron Bank
image (#1462). The choices are:
- apply the code rules to what the build adds, and treat the base image's packages as accepted
  with the base image;
- remove the GPL packages the service does not need, such as the package manager, in the image
  build, and list the rest as exceptions.

Until this is ruled on, the check applies the code rules to what the build adds and reports the
base image's GPL packages without failing on them. The maintainer confirmed that on 2026-12-22
(#1464).

## Models

**Allowed:** models whose weights are released under a permissive licence, such as Apache-2.0 or
MIT. The licence is that of the weights file the manifest names, not of the code that trains or
runs the model.

**Excluded:**
- **Models of PRC origin, and models built on them.** By name:
  - of PRC origin: Qwen, DeepSeek, Yi, GLM, Baichuan, InternLM, BAAI's BGE and Alibaba's GTE;
  - built on them: Snowflake Arctic-embed v2.0 and mxbai-rerank-v2.
- **Models under the Llama community licence, and their fine-tunes.**
- **Gemma 1 to 3,** which are under the Gemma terms of use. Gemma 4 is Apache-2.0 and is not
  excluded by this rule.
- **Jina's embedding models,** because of their licence.

**A model trained on the outputs of excluded models is excluded too** (the maintainer, 2026-12-22,
#1464). The question came from #1454: OLMo 3 Instruct and Think were post-trained on the outputs of
models of PRC origin (QwQ-32B, DeepSeek R1, Qwen3), so they are excluded.

**A usage policy is not approved for the offline service because it is approved elsewhere.** Muse
Glimmer 1.5 may be used in the maintainer's own commercial apps. It stays off this policy's
approved list, because government acceptance of its usage policy would take time.

**What the check needs to know about a model.** A model's licence and its base model can be read
from its card. Whether its training data included outputs of an excluded model cannot be read
from its weights. So each model the service may load needs a reviewed origin record:
- who developed it, and where;
- every model in its ancestry, each at its own revision, back to the first pretrained model;
- what is published about its training data, including any outputs of other models used in
  post-training;
- who reviewed this, and when.

A model whose record is missing, incomplete, or names an excluded model or origin anywhere is
rejected. That includes a model whose licence is allowed but whose origin is unknown.

## Programs beside the service

- **Ollama is excluded,** because of its attack surface (#1455). The inference server is
  llama.cpp's `llama-server`, or vLLM where GPU throughput matters.
- **The CUDA llama-server image carries NVIDIA's licence.** `deploy/llama-server-cuda/` (#1542)
  builds on NVIDIA's CUDA base image and installs NVIDIA's compiler and cuBLAS RPMs. They are not
  open source: each RPM's header says "NVIDIA Proprietary", and the base image carries the
  "NVIDIA Deep Learning Container License" at `/NGC-DL-CONTAINER-LICENSE`. The maintainer accepted
  NVIDIA's licence for the CUDA image when approving #1542. The CPU image,
  `deploy/llama-server/`, has no NVIDIA code and stays the default.
- **OCR uses Tesseract, not RapidOCR.** RapidOCR's models are derived from Baidu's PaddleOCR, so
  they fall under the model-origin rule. Tesseract runs in the Tika server's image (#1668;
  [`deploy/tika`](../../deploy/tika/README.md)). Its `eng` and `osd` data files are Apache-2.0. The
  Tesseract project publishes no list of the data they were trained on that we could find, and their
  origin records, in `deploy/tika/models/`, say so.

## Findings in the service's Lisp graph

**Sample.**
- Graphs: `praxeon/tika` (which includes `praxeon/retrieval` and core `praxeon`) and `praxeon/web`.
- Source: `cons sbom` (#1461), run on 2026-12-16 on the macOS lane.
- Tree: the #1480 branch, whose code is `main` plus the retrieval changes in #1477 and #1480.
- Registry: that machine's ASDF registry. Coalton, Parenscript and Swank came from git checkouts
  in its local registry, not from Quicklisp. An image's registry can resolve differently, so the
  check must run on the image's own bill of materials.

The licence column is the string each system's `:license` declares. That string is a claim by the
library's author. Nobody has yet compared it with the licence file the library ships.

`praxeon/tika` reaches 56 components. None declares GPL, AGPL, LGPL or LLGPL.

`praxeon/web` reaches 88 components. Seven declare LLGPL, all reached through `spinneret`, the HTML
generator `praxeon/web` uses:

| Component | Declared licence | Reached through |
|---|---|---|
| `trivia` (with `trivia.level0`, `trivia.level1`, `trivia.level2`, `trivia.trivial`, `trivia.balland2006`) | LLGPL | `spinneret`, and `serapeum` |
| `type-i` | LLGPL | `trivia` |
| `lisp-namespace` | LLGPL | `trivia.level2` and `type-i` |
| `in-nomine` | LLGPL | `spinneret` |
| `trivial-cltl2` | LLGPL | `trivia` |

The LLGPL is now allowed with notices (above), so these pass once their table entries record
their source and notices.

Other entries that the check cannot pass as they stand. The zlib, public-domain and Unlicense
components that were listed here pass since the ruling of 2026-12-22:

| Component | Declared licence | Why it needs a decision |
|---|---|---|
| `ironclad`, `log4cl`, `idna`, `cl-utilities`, `mgl-pax.asdf`, `3bmd-ext-code-blocks`, `swank` | none | the system declares no `:license`; the licence must be read from the files it ships |
| `introspect-environment` | WTFPL | a named exception now (above) |
| the SBCL contribs (`sb-posix`, `sb-bsd-sockets`, `sb-cltl2`, `sb-rotate-byte`, `sb-introspect`) | none declared | they are part of SBCL, so SBCL's licence applies |

**`swank` is in the `praxeon/web` graph because `clack` depends on it.** `clack.asd` lists
`"swank"` in `:depends-on`. Clack starts a Swank server only when it is given a `:swank-port`,
but the code is loaded and ships in the image. Swank evaluates whatever its client sends, so
#1459 and the image (#1462) should make sure nothing starts it.

## The check

`praxeon/licences` is the check, and `scripts/check-licences.lisp` runs it:

```sh
sbcl --script scripts/check-licences.lisp --policy deploy/praxeon-service/licence-policy.sexp \
  [--sbom SBOM --components TABLE] [--manifest MANIFEST] [--image-models LIST] \
  [--programs FILE ...]
```

It prints one `FAIL` line for each thing that breaks the policy, naming it and the rule. It exits 1
when anything does, and 2 when a file cannot be read in the form below. A file it cannot read is an
error, never a pass.

**The rules are data.** `deploy/praxeon-service/licence-policy.sexp` holds:

- the allowed licences, by SPDX identifier. Public domain and the LLGPL have no SPDX identifier,
  so they are written `LicenseRef-Public-Domain` and `LicenseRef-LLGPL`;
- the licences that need notices (`:notice-licences`), and the named exceptions (`:exceptions`);
- the excluded model names and developers;
- the excluded countries;
- the excluded programs;
- the approved usage policies.

A ruling by the maintainer is an edit to that file. An excluded name matches as a run of whole
words, and a word with only digits after the name's word also matches: "Qwen" matches "Qwen2.5-7B",
and "Yi" does not match "Yield". Gemma 1's model names carry no number, so a Gemma 1 model is
caught by its licence, the Gemma terms of use, which is not allowed.

**Licence expressions.** The check reads one SPDX identifier, or identifiers joined by `OR`, or
identifiers joined by `AND`. For `OR`, one allowed licence is enough; for `AND`, every licence must
be allowed. It refuses an expression with parentheses, `WITH`, or both `AND` and `OR`, so a person
has to look at it.

**Components (`--sbom`, `--components`).** Every library component in the bill of materials needs
an entry in a reviewed table for its own release:

```lisp
(:component-table
 (:component :name "cl-ppcre" :release "20250622-git" :spdx "BSD-2-Clause"
             :licence-file "LICENSE" :read-by "<who read it>" :read-on "2026-12-21")
 (:component :name "sb-posix" :group "sbcl-contrib" :release nil :spdx "..." ...))
```

A component fails when:

- the table has no entry for it;
- the entry is for another release;
- the entry's licence is not allowed, and no exception names this component, release and licence;
- it is used under a notice licence and its entry has no `:source` or `:notices`. For `A OR B`,
  a component is taken to be used under an allowed licence that needs no notices when there is
  one.

The licence a component declares in its `.asd` file is quoted in the failure and never used to pass
it.

**Models (`--manifest`).** For each model in the manifest:

- its licence must be allowed;
- no excluded name may appear in its id, source, path or origin;
- the file its `:origin-record` names, relative to the manifest's directory, must exist and be
  complete.

An origin record is:

```lisp
(:origin-record
 :model-id "<the manifest's model id>"
 :developer "..." :country "..."
 :ancestry ((:model "<the model itself>" :revision "...")
            (:model "<what it was trained from>" :revision "...")) ; back to the first pretrained model
 :training-data "<what is published about it, including other models' outputs>"
 :usage-policy :none
 :reviewed-by "..." :reviewed-on "YYYY-MM-DD")
```

The record fails when its country is excluded, or when an excluded name appears in its developer, in
any model of its ancestry, or in its training data: a model trained on the outputs of an excluded
model is excluded (above).

**Models in another program's image (`--image-models`).** The service's manifest names the models
the service loads. A program beside it can carry models of its own: the Tika image has Tesseract's
two data files and Tika's character-encoding model. Such an image has a list of them, as
`deploy/tika/models.sexp` is:

```lisp
(:image-models
 (:model :model-id "..." :file "<the file, and the archive it is in>" :sha256 "..."
         :licence "..." :source "..." :origin-record "<path beside this list>")
 ...)
```

The `tika` job of `.github/workflows/praxeon-image.yml` runs this check. Every field is required, and each
model is held to the rules above. The check does not hash the
files. The Tika image's build does: it fails when the models in the image are not the ones listed.

**Usage policies.** A model's weights can be under an allowed licence while its card binds its use
to a separate usage or acceptable-use policy. Muse Glimmer 1.5 is an example (#1571): its weights
are Apache-2.0, and its card points to a policy that prohibits military, warfare, ITAR and
critical-infrastructure uses. A check that read only the licence would pass it. So each origin
record states its model's usage policy:

- `:none`, which the reviewer writes only after reading the model's card and finding no policy
  besides the licence;
- or `(:url "..." :sha256 "...")`: where the policy is, and the SHA-256 of the text the reviewer
  read.

A usage policy passes only when the same URL and SHA-256 are on the policy file's approved list.
The maintainer approves entries; the list is empty. Text that changed at the same URL has another
SHA-256, so it is not approved.

**Programs (`--programs`).** A file that names an excluded program as a whole word fails, such as a
Dockerfile that installs Ollama.

**In CI.** The `image` job of `.github/workflows/praxeon-image.yml` copies the bill of materials
out of the built image (`/usr/share/praxeon/sbom.cdx.json`), because the image's registry decides
what ships, and checks it against `deploy/praxeon-service/licences.sexp`. It also checks the three
Dockerfiles in `deploy/` with `--programs`.

**The reviewed component table** is `deploy/praxeon-service/licences.sexp`. It has one entry for
each of the 54 library components of the service's graph, and each entry names the file its licence
was read from. The table covers the Linux graph and the Windows one, which differ in one component:
`dexador` uses `cl+ssl` on Linux and `winhttp` on Windows. Ten components ship no licence file;
their entries name the README section or source header the licence was read from instead. None of
the 54 is under the LLGPL, so none needs notices yet. Every system that
`deploy/praxeon-service/build.lisp` loads is covered: a component is a whole `.asd` file, so `aion/random/openssl` is part of the `aion`
component, and the systems it depends on (`ironclad`, `bordeaux-threads`, `cffi`) are in the graph.

Two things about `cons sbom` were found while writing the table. They are recorded here because they
affect what the table must hold:
- It names only the first system it is given; `cons sbom A B` ignores `B` and says nothing.
- It describes an SBCL contrib such as `sb-posix` in two ways. Found under the running SBCL's own
  directory, it gets the group `sbcl-contrib` and SBCL's version. Found by ASDF elsewhere, it is a
  directory system with no group and no version, which is how both the Windows and the Linux (WSL)
  runs here described all four contribs. The table lists each contrib both ways.

**Not done yet:**

1. **Shipping the notices.** No component of today's graph is under the LLGPL. When one enters it,
   the image has to carry that component's licence text and notices, and the check fails until the
   table's entry records them with `:source` and `:notices`. Nothing in the image build copies
   notices yet.
2. **The base image's packages,** from Syft's output, reported without failing, as the open
   question above says.
3. **The deployment's list of programs** (#1462). Until it exists, `--programs` checks the
   Dockerfiles this tree builds.
