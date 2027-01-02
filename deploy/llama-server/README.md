# The llama-server image

This directory builds the image that serves local models to the Praxeon offline service
(#1462). The image runs llama.cpp's `llama-server`, built from source from the release that
[`llama-cpp.pin`](../../llama-cpp.pin) names. The layout is the one Iron Bank expects, as in
[`deploy/praxeon-service`](../praxeon-service/README.md).

This is the CPU build, and the default. A CUDA build for hosts with an NVIDIA GPU is in
[`deploy/llama-server-cuda`](../llama-server-cuda/README.md).

| File | What it is |
|---|---|
| `Dockerfile` | Two stages: a builder on UBI 9 and the runtime on UBI 9 minimal. |
| `hardening_manifest.yaml` | Iron Bank's manifest. Its one resource is GitHub's archive of the pinned llama.cpp commit. |
| `fetch-sources.sh` | Downloads that archive, checks it, and writes `URLS` and `SHA256SUMS` for `scripts/hardening-manifest.lisp`. |
| `make-context.sh` | Lays out a build context the way Iron Bank does, for a build outside Iron Bank. |

## What is left out of llama-server, and why

| Build option | Why |
|---|---|
| `GGML_RPC=OFF` | No RPC backend. Advisory GHSA-j8rj-fmpv-wcxw, remote code execution through it, names no fixed version. `--rpc` is still listed in `--help`, because llama.cpp lists it in every build, but this build refuses it with "RPC not supported in this build". |
| `LLAMA_OPENSSL=OFF` | No HTTPS client or server. llama-server serves plain HTTP inside the cluster (`praxeon/docs/fips.md`). This does not stop a download over plain HTTP; `--offline` does (below). |
| `LLAMA_BUILD_UI=OFF`, `LLAMA_USE_PREBUILT_UI=OFF` | No chat UI. The prebuilt UI is downloaded during the build, and Praxeon uses only the HTTP API. The image also starts llama-server with `--no-ui`. |
| `LLAMA_CONNECT=OFF` | No `llama-connect` tool, which downloads a prebuilt binary. |
| `GGML_OPENMP=OFF` | ggml's own thread pool instead of OpenMP, so the runtime image needs no `libgomp`. |

The CPU backend is built once for each x86-64 instruction-set level (`GGML_CPU_ALL_VARIANTS`).
llama-server loads the one the machine supports when it starts, so the image does not depend
on the CPU it was built on.

The builder uses GCC 14 from `gcc-toolset-14`. UBI 9's own binutils cannot assemble the AVX-VNNI
instructions of one of those variants.

The steps that read llama.cpp's source and compile it run with `RUN --network=none`. A download
anywhere in llama.cpp's build would fail the build there rather than happen.

## Running it

The image runs as user 1001. Its root filesystem can be read-only. It listens on port 8080 on
every interface. Models are not in the image: mount them read-only and name one with `-m`.

The entrypoint starts llama-server with the flags `praxeon/docs/user-guide.md` lists for it:
- `--offline`, so it never downloads a model, over HTTP or otherwise;
- `--no-ui`;
- `--no-slots`, which turns off the `/slots` endpoint.

```sh
docker run --rm --read-only --tmpfs /tmp -p 127.0.0.1:8080:8080 \
  -v /srv/models:/models:ro -v /srv/llama-keys:/keys:ro \
  llama-server -m /models/chat.gguf --api-key-file /keys/api-keys
```

Point the service's llama-cpp provider at this server's address, with one of the keys in
`PRAXEON_LLAMA_CPP_API_KEY`, and list that host in `PRAXEON_OFFLINE_HOSTS` (#1459).

## Hardening the deployment still has to do

The image cannot do these things itself, because each depends on where it runs. Do all three.

1. **Let only the Praxeon service reach the port.** Inside the container llama-server listens on
   every interface (`--host 0.0.0.0`), because a server bound to the container's own loopback
   address cannot be reached from outside the container. So restrict the port where it is
   published:
   - with Docker or Podman on one host, publish it on loopback (`-p 127.0.0.1:8080:8080`, as in
     the example above), or on a local address that only the service's host can reach;
   - in Kubernetes, give the pod no external Service, and add a `NetworkPolicy` that allows
     ingress on port 8080 only from the Praxeon service's pods;
   - when llama-server runs outside a container, start it with `--host 127.0.0.1`.
2. **Require a key.** Start llama-server with `--api-key-file <path>`. Without it, llama-server
   answers any request that reaches the port, with no authentication. Mount the key file
   read-only, and give the service one of its keys in `PRAXEON_LLAMA_CPP_API_KEY`. Do not use
   `--api-key <key>`, which puts the key in the process list.
3. **Load only model files whose checksums match the manifest.** Mount models read-only. The
   Praxeon service checks every file its model manifest lists when it starts, and refuses
   to start when a size or SHA-256 differs (`praxeon/models`, #1458). That check runs in the
   service, not in this image, so llama-server must load the same files from the same mount: name
   the file with `-m`, and never use `-hf`, `--model-url` or `--docker-repo`, which download a
   model.

## Building it outside Iron Bank

From the root of a checkout, with network:

```sh
deploy/llama-server/fetch-sources.sh /tmp/llama-sources
sbcl --script scripts/hardening-manifest.lisp /tmp/llama-sources deploy/llama-server/hardening_manifest.yaml
deploy/llama-server/make-context.sh /tmp/llama-sources /tmp/llama-context
docker build -t llama-server $(deploy/ubi9-build-args.sh) /tmp/llama-context
```

`deploy/ubi9-build-args.sh` prints the options that use Red Hat's public UBI 9 images, by the digests in
`deploy/ubi9.pin`. The image gets no package updates of its own, so Red Hat's fixes arrive when a digest
there moves.

`.github/workflows/praxeon-image.yml`'s `llama-server` job runs these steps. It runs on pull
requests that change `deploy/` or `llama-cpp.pin`, weekly, and when dispatched. It then checks
the image:
- its user is not root;
- `--rpc` is refused, and there is no RPC backend library;
- asked for a model over plain HTTP, it sends no request to the server it was given;
- with a read-only root filesystem and no network, it loads llama.cpp's tiny test model, reports
  healthy, and answers a completion request.

To adopt a new llama.cpp release, follow the steps in `llama-cpp.pin`.
