# Licence and model-origin policy for the offline service

This document says what Praxeon's offline retrieval service (#1454) may ship and load:
- the code that ships in its image;
- the models it loads;
- the programs it runs beside it.

The rules come from #1464. A CI check will enforce them against the model manifest (#1458) and the
bill of materials `cons sbom` writes (#1461). That check is described at the end and is not
written yet.

## Code that ships

**Allowed:** permissive licences, namely Apache-2.0, MIT, the BSD licences (BSD-2-Clause,
BSD-3-Clause) and the PostgreSQL License.

**Excluded:** GPL and AGPL, in any version. For example, Poppler and PyMuPDF are excluded, so PDFs
are parsed by Apache Tika (#1457), which is Apache-2.0.

**LGPL, including the LLGPL that many Lisp libraries use:** allowed only when the component is
named in this document with the reason it is needed. The table under "Findings" lists the ones
the service's graph reaches today.

**What counts as shipping:** everything in the service image. That includes:
- every Lisp system the service loads, with the systems they depend on;
- the SBCL that runs them;
- every native library and program in the image.

The bill of materials lists the Lisp systems. Syft, which Iron Bank's pipeline runs, lists the
packages of the base image.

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

**Open question for the maintainer, from #1454:** OLMo 3 Instruct and Think were post-trained on
the outputs of models of PRC origin (QwQ-32B, DeepSeek R1, Qwen3). Does "built on them" cover a
model trained on such outputs, or only a fine-tune of such a model? Until this is ruled on, the
check treats a model trained on such outputs as excluded.

## Programs beside the service

- **Ollama is excluded,** because of its attack surface (#1455). The inference server is
  llama.cpp's `llama-server`, or vLLM where GPU throughput matters.
- **OCR uses Tesseract, not RapidOCR.** RapidOCR's models are derived from Baidu's PaddleOCR, so
  they fall under the model-origin rule.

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

These are allowed only if this document names them with a reason. That reason is the
maintainer's to give or refuse. Leaving them out means a service with no `praxeon/web`, or a web
layer without `spinneret`.

Other entries that the check cannot pass as they stand:

| Component | Declared licence | Why it needs a decision |
|---|---|---|
| `ironclad`, `log4cl`, `idna`, `cl-utilities`, `mgl-pax.asdf`, `3bmd-ext-code-blocks`, `swank` | none | the system declares no `:license`; the licence must be read from the files it ships |
| `array-utils`, `documentation-utils`, `float-features`, `plump`, `trivial-arguments`, `trivial-indent`, `trivial-mimes` | zlib | permissive, but not among the four licences this policy names |
| `alexandria`, `anaphora`, `trivial-garbage` | public domain (alexandria: "Public Domain / 0-clause MIT") | as above |
| `trivial-macroexpand-all` | Unlicense | as above |
| `introspect-environment` | WTFPL | as above, and it is not approved by the OSI |
| the SBCL contribs (`sb-posix`, `sb-bsd-sockets`, `sb-cltl2`, `sb-rotate-byte`, `sb-introspect`) | none declared | they are part of SBCL, so SBCL's licence applies |

**`swank` is in the `praxeon/web` graph because `clack` depends on it.** `clack.asd` lists
`"swank"` in `:depends-on`. Clack starts a Swank server only when it is given a `:swank-port`,
but the code is loaded and ships in the image. Swank evaluates whatever its client sends, so
#1459 and the image (#1462) should make sure nothing starts it.

## The check (not written yet)

It needs #1458's model manifest and #1461's bill of materials, and runs in CI as follows.

1. Build the service's bill of materials with `cons sbom`.
2. Look up each component in a reviewed table that maps the component and its release to an
   SPDX licence expression. The table lives in the tree. Each entry says who read the licence
   file and when, so that the declared `:license` string is not the only evidence.
3. Fail when a component has no entry, when its expression contains a licence that is not
   allowed, or when it contains an LGPL licence and the component is not named in this document.
4. Read the model manifest. Fail when a model's licence is not allowed, or when its origin or
   base model is on the excluded list. For a fine-tune of an excluded model to be caught, each
   manifest entry has to name its base model, which #1458's manifest does not include yet.
5. Print each failure with the component or model and the rule it breaks.
