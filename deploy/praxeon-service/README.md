# The Praxeon offline service image

This directory builds a container image of the Praxeon service that runs with no network
access to anything outside its own deployment (#1462). It is laid out the way Iron Bank, the
DoD's hardened-container repository, expects a project, so that it can be submitted there.
The same files also build the image anywhere else.

| File | What it is |
|---|---|
| `Dockerfile` | Two stages: a builder on UBI 9 and the runtime on UBI 9 minimal. |
| `hardening_manifest.yaml` | Iron Bank's manifest: the image's name, tags, base images, labels, and `resources:`, every file the build reads with its URL and SHA-256. |
| `build.lisp` | Builds the program, `praxeon/service` (`praxeon/src/service.lisp`), into an executable. |
| `licences.sexp`, `licence-policy.sexp` | The reviewed licence of each component the program loads, and the rules they are checked against. |
| `stand-in-servers.py` | Stands in for the model servers and Tika when CI checks the image. It is not in the image. |
| `make-context.sh` | Lays out a build context the way Iron Bank does, for a build outside Iron Bank. |

## What the image runs

A small HTTP service that answers questions from the deployment's own documents (#1517). It takes
documents in at `POST /ingest`, answers at `POST /ask` with the id of every chunk the model was
given, returns the chunks a search finds with their scores at `POST /retrieve`, and answers a platform's probes at `GET /healthz` and `GET /readyz`. The requests, replies
and settings are in the user guide,
["An offline question-answering service"](../../praxeon/docs/user-guide.md#an-offline-question-answering-service-praxeonservice).

It needs these, each reached over plain HTTP or the Postgres protocol inside the deployment:
- a llama-server for the chat model and one for the embedding model;
- Apache Tika, to read documents;
- Postgres with the `vector` extension, for the chunks;
- a reranker, which is optional.

**It does not authenticate its callers**, so it listens on loopback until `PRAXEON_SERVICE_HOST`
says otherwise. Put a proxy that authenticates callers and terminates TLS in front of it.

**Its Lisp heap is 4 GB**, fixed when the image is built, so give the container about 5 GB of memory.
At the default settings, four documents that each came back from Tika as 16 MB of very dense markup,
the most the service reads, took up to 1.4 GB of the heap when they were sent at once.

It checks its settings before it listens. It refuses to start, with a message that names the
setting to fix, when:

| Exit | Cause |
|---|---|
| 2 | `PRAXEON_OFFLINE` is not on. The image sets it to 1. |
| 3 | `PRAXEON_MODEL_MANIFEST` is not set, or a model file's size or SHA-256 differs from the manifest (#1458). |
| 4 | A provider's URL names a host that is not loopback and not in `PRAXEON_OFFLINE_HOSTS` (#1459). |
| 5 | A provider cannot be made for another reason, such as a missing model setting. |
| 6 | `PRAXEON_FIPS` is on and OpenSSL is not in FIPS mode, or `PRAXEON_FIPS` is neither on (1, true, yes, on) nor off (0, false, no, off, or unset) (#1540). |
| 7 | `DATABASE_URL` is missing or is not a Postgres URL, the database cannot be reached, or its tables are not the ones the settings need. |
| 8 | One of the service's own settings is missing or not usable, or it cannot listen on its address. |

On SIGTERM it finishes the requests in progress and exits 0. It keeps accepting for 5 seconds with
`/readyz` answering 503, then waits up to `PRAXEON_SERVICE_DRAIN_TIMEOUT_SECONDS` (20).

At start the program prints the libcrypto it loaded, that library's version, and whether OpenSSL
is in FIPS mode, so the log records which library the process ran on.

### FIPS 140-3

Set `PRAXEON_FIPS=1` when the deployment needs FIPS 140-3. The program then checks, before it
hashes the model files or makes any secret, that OpenSSL's default properties ask for the FIPS
provider. That is the second of the three conditions in
[`praxeon/docs/fips.md`](../../praxeon/docs/fips.md) for the system OpenSSL to count as the
validated module. If they do not, it refuses to start (exit 6). If they do, `aion/random` draws
every random octet from OpenSSL's `RAND_bytes` from then on.

The other two conditions, a validated OpenSSL build and a host kernel in FIPS mode, are
properties of the image and the host, and the program does not check them. On a RHEL 9 host in
FIPS mode the container's OpenSSL selects the FIPS provider by itself; no setting other than
`PRAXEON_FIPS=1` is needed.

The chat provider and the embedding provider are always made. The reranker is made when
`PRAXEON_RERANK_IMPL` is set. They are configured with the usual `PRAXEON_*` settings; see
[`praxeon/docs/user-guide.md`](../../praxeon/docs/user-guide.md).

The image holds no models. Mount them read-only with their manifest, and set
`PRAXEON_MODEL_MANIFEST` to the manifest's path in the container, so that a model update does
not rebuild the image.

The image runs as user 1001. Its root filesystem can be read-only: the program writes only to
`/tmp`, so give it a tmpfs there:

```sh
docker run --rm --read-only --tmpfs /tmp --network rag \
  -v /srv/models:/models:ro -e PRAXEON_MODEL_MANIFEST=/models/manifest.sexp \
  -e PRAXEON_OFFLINE_HOSTS=llama-chat,llama-embed,tika \
  -e PRAXEON_LLM_IMPL=llama-cpp -e PRAXEON_LLAMA_CPP_MODEL=... \
  -e PRAXEON_LLAMA_CPP_BASE_URL=http://llama-chat:8080/v1 \
  -e PRAXEON_EMBED_IMPL=llama-cpp -e PRAXEON_LLAMA_CPP_EMBED_MODEL=... \
  -e PRAXEON_EMBED_BASE_URL=http://llama-embed:8080/v1 -e PRAXEON_EMBED_DIMENSIONS=... \
  -e PRAXEON_TIKA_BASE_URL=http://tika:9998 \
  -e PRAXEON_SERVICE_HOST=0.0.0.0 -e PRAXEON_SERVICE_NAMES=praxeon \
  -e DATABASE_URL='postgres://USER:PASSWORD@db:5432/praxeon?sslmode=disable' \
  --name praxeon praxeon-service
```

The bill of materials for everything the program loads is `/usr/share/praxeon/sbom.cdx.json`
(CycloneDX, written by `bin/cons sbom`, #1461). It lists the Lisp components. The one
shared library the image adds, libuv, is `/usr/local/lib/praxeon-service/libuv.so.1`, built from the
source `libuv.pin` names, and its licence is in `/usr/share/licenses/libuv/`.

## How it is built

The build downloads nothing of its own. Every file it reads is listed in
`hardening_manifest.yaml`. Iron Bank downloads each file, checks its SHA-256 and puts it in the
build context under its file name. The builder stage copies them to `/sources` and builds with
`OURANOS_SOURCES_DIR=/sources` (#1469):

1. SBCL is built from its source. The pinned SBCL binary needs glibc 2.38 and UBI 9 has 2.34, so
   it cannot run there. The SBCL binary named by `sbcl.pin`'s `xc-host` lines runs on 2.34 and
   compiles the first build, and the first build compiles the second.
   `scripts/build-sbcl.sh --source-archive` refuses an archive whose files do not hash to
   `sbcl.pin`'s `tree` line.
2. `scripts/setup.sh --use-installed-sbcl` installs Quicklisp and the pinned dist from the
   sources. It installs Coalton from its archive, checked against `coalton.pin`'s `tree` line.
3. `scripts/build-libuv.lisp` builds libuv, `bootstrap.lisp` builds the tree,
   `build.lisp` builds the program, and `bin/cons sbom` writes the bill of materials.

Steps 1 to 3 run with `RUN --network=none`, so the build of the tree reads only the files in the
build context: a step that tried to download something fails instead.

The builder installs a compiler, `git` and a few tools with `dnf`, which is the one step that uses
the network. It has not been confirmed whether Iron Bank's build lets `dnf` reach its Red Hat
repository mirror (#1462).

The Ouranos source comes in as `ouranos-src.tar.gz`, a tarball of the tree with one top-level
directory. In Iron Bank that will be a release's source tarball (#1468). It is not in the
manifest's `resources:` yet, because no release has published one.

## Building it outside Iron Bank

On Linux with network, from the root of a checkout, after `scripts/setup.sh`:

```sh
sbcl --dynamic-space-size 4096 --script scripts/offline-sources.lisp --sbcl-from-source /tmp/sources
sbcl --script scripts/hardening-manifest.lisp /tmp/sources deploy/praxeon-service/hardening_manifest.yaml
deploy/praxeon-service/make-context.sh /tmp/sources /tmp/context
docker build -t praxeon-service $(deploy/ubi9-build-args.sh) /tmp/context
```

`deploy/ubi9-build-args.sh` prints the options that use Red Hat's public UBI 9 images, by the digests in
`deploy/ubi9.pin`. The image gets no package updates of its own, so Red Hat's fixes arrive when a digest
there moves.

The second command exits 1 and lists every difference when the manifest no longer matches the
files. After a pin changes, rewrite the manifest's `resources:` with `--write` and commit it.
`make-context.sh` puts the checkout's committed files, `git archive HEAD`, into
`ouranos-src.tar.gz`, so commit a change before building it.

`.github/workflows/praxeon-image.yml` runs these steps. It runs on pull requests that change
`deploy/`, weekly, and when dispatched. It then checks the image:
- its user is not root;
- its bill of materials is present;
- with a read-only root filesystem, on a network that reaches only Postgres and
  `stand-in-servers.py`, it starts, takes a document in, answers a question from it citing the right
  chunk, and exits 0 on SIGTERM. The stand-in holds no model, so this checks the image and not the
  quality of an answer;
- it exits 3 without a model manifest or with a changed model file, 4 with a provider at a host that
  is not allowed, and 7 without a database or with a wrong password;
- with `PRAXEON_FIPS=1` it exits 6 under the image's own OpenSSL configuration, and serves under
  a configuration that activates the RHEL 9 FIPS provider and makes `fips=yes` the default
  property. This shows that the program accepts a process where OpenSSL's FIPS provider is active
  and `fips=yes` is the default. It does not show a FIPS-validated host (kernel `fips=1`, the RHEL
  crypto policy), which a CI runner is not. `PRAXEON_FIPS=required` exits 6.
