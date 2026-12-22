# The CUDA llama-server image

This directory builds a second llama-server image, for hosts with an NVIDIA GPU (#1542). It
runs the same llama.cpp release as the CPU image in [`deploy/llama-server`](../llama-server/README.md),
built from the same source with the same options, plus llama.cpp's CUDA backend.

**The CPU image is the default.** This image is separate: its own directory, its own Iron Bank
name (`opensource/codelisperer/llama-server-cuda`) and its own CI job. Nothing that uses the CPU
image changes.

| File | What it is |
|---|---|
| `Dockerfile` | Two stages, a builder and the runtime, both on NVIDIA's CUDA base image for UBI 9. |
| `cuda.pin` | The CUDA version, the base image and its digest, and NVIDIA's RPMs with their SHA-256. |
| `hardening_manifest.yaml` | Iron Bank's manifest. Its resources are llama.cpp's archive and NVIDIA's RPMs. |
| `fetch-sources.sh` | Downloads those files, checks them, and writes `URLS` and `SHA256SUMS` for `scripts/hardening-manifest.lisp`. |
| `make-context.sh` | Lays out a build context the way Iron Bank does, for a build outside Iron Bank. |
| `build-args.sh` | Prints the build options that use NVIDIA's public image, pinned by digest, instead of Iron Bank's. |

## The base image, and NVIDIA's licence

Both stages start from NVIDIA's CUDA 13.4.2 *base* image for UBI 9. In Iron Bank this is the
approved image `opensource/nvidia/cuda:13.4.2`. Outside Iron Bank the build uses
`docker.io/nvidia/cuda:13.4.2-base-ubi9`, pinned by the digest in `cuda.pin`. That digest is the
one Iron Bank's own manifest for `opensource/nvidia/cuda` names, so both builds start from the same
image.

The base image has the CUDA runtime library and nothing to compile with. llama.cpp's CUDA backend
also needs NVIDIA's compiler, `nvcc`, and cuBLAS. These come from NVIDIA's RPM repository for RHEL
9, as eleven RPMs that `cuda.pin` lists with their SHA-256. They are resources in the hardening
manifest. The builder installs all eleven; the runtime installs only `libcublas`. NVIDIA's network
repository, which the public base image configures, is removed first, so no CUDA package can come
from anywhere except the build context.

**Licence.** NVIDIA's base image and RPMs are not open source. Each RPM's header gives its licence
as "NVIDIA Proprietary". The base image carries NVIDIA's container licence at
`/NGC-DL-CONTAINER-LICENSE`, the "NVIDIA Deep Learning Container License". llama.cpp itself is
under the MIT licence. The image's licences label is `MIT AND LicenseRef-NVIDIA-Proprietary`, and
[`praxeon/docs/licence-policy.md`](../../praxeon/docs/licence-policy.md) lists this image's
licences. The maintainer accepted NVIDIA's licence for this image on #1542.

## The host's GPU and driver

CUDA 13 runs on NVIDIA GPUs of the Turing generation and newer, Blackwell included. It does not
run on Maxwell, Pascal or Volta GPUs, for example the V100, the P100 or the GTX 10 series.

The host's NVIDIA driver must support CUDA 13.4. The base image states its requirement in its
`NVIDIA_REQUIRE_CUDA` label: `cuda>=13.4`, or a driver in branch 535, 570, 580, 590, 595 or 610.
The NVIDIA Container Toolkit reads that label when it starts the container. When the CUDA version
in `cuda.pin` changes, this requirement changes with it; read the new image's label and update this
section.

The container needs the NVIDIA Container Toolkit on the host, and the GPU given to it, for example
`docker run --gpus all` or the NVIDIA device plugin in Kubernetes.

## What CI checks, and what it does not

GitHub's standard runners have no GPU. The `llama-server-cuda` job in
`.github/workflows/praxeon-image.yml` checks what can be checked without one:
- the image builds from the files the hardening manifest lists, and the manifest lists exactly
  those files;
- its user is not root;
- `--rpc` is refused, and there is no RPC backend library;
- the CUDA backend library is in the image, and every library it needs is there except the
  driver's own `libcuda.so.1`, which comes from the host;
- asked for a model over plain HTTP, it sends no request to the server it was given;
- with a read-only root filesystem and no network, it starts with `--offline`, loads llama.cpp's
  tiny test model on the CPU, because there is no GPU, and answers a completion request.

CI does not check inference on a GPU. That was tested once, by hand, and is recorded on #1542
(2026-12-19, the image built from CUDA 13.4.2):
- GPU: NVIDIA GeForce RTX 4080 Laptop GPU, compute capability 8.9.
- Driver: 621.47, reporting CUDA 13.5. The container ran in WSL 2 with Docker Desktop's NVIDIA
  runtime.
- With `--gpus all --n-gpu-layers 99`, llama-server found the GPU as `CUDA0`, logged
  `offloaded 7/7 layers to GPU`, and answered a completion. Without `--gpus`, the control, it
  named no CUDA device and ran on the CPU.

That run used CI's 15-million-parameter test model, so it shows that the image uses the GPU, not
how fast. It covers one GPU generation (Ada) and one driver. A change to the CUDA version in
`cuda.pin` is not covered by it until it is run again.

## Running it

As the CPU image, with the GPU given to the container. `--n-gpu-layers` puts the model's layers on
the GPU:

```sh
docker run --rm --gpus all --read-only --tmpfs /tmp -p 127.0.0.1:8080:8080 \
  -v /srv/models:/models:ro -v /srv/llama-keys:/keys:ro \
  llama-server-cuda -m /models/chat.gguf --n-gpu-layers 99 --api-key-file /keys/api-keys
```

The rest is as for the CPU image: user 1001, port 8080, `--offline --no-ui --no-slots`, models
mounted read-only and checked by the Praxeon service (#1458). The hardening the deployment still
has to do is the same too: let only the Praxeon service reach the port, start llama-server with
`--api-key-file`, and load only model files whose checksums match the manifest. See "Hardening
the deployment still has to do" in [the CPU image's README](../llama-server/README.md).

## Building it outside Iron Bank

From the root of a checkout, with network. The NVIDIA RPMs are about 1.1 GB.

```sh
deploy/llama-server-cuda/fetch-sources.sh /tmp/llama-cuda-sources
sbcl --script scripts/hardening-manifest.lisp /tmp/llama-cuda-sources deploy/llama-server-cuda/hardening_manifest.yaml
deploy/llama-server-cuda/make-context.sh /tmp/llama-cuda-sources /tmp/llama-cuda-context
docker build -t llama-server-cuda $(deploy/llama-server-cuda/build-args.sh) /tmp/llama-cuda-context
```

## Moving to a new CUDA release

1. Read Iron Bank's manifest for `opensource/nvidia/cuda`
   (`repo1.dso.mil/dsop/opensource/nvidia/cuda`, `hardening_manifest.yaml`). Its tag is the CUDA
   version, and its resource is NVIDIA's base image by digest.
2. In `cuda.pin`, set `version`, `image`, `digest` and `ironbank`, and replace the `rpm` lines with
   that release's RPMs: `cuda-nvcc`, `cuda-cudart-devel`, `cuda-driver-devel`, `cuda-nvml-devel`,
   `libcublas` and `libcublas-devel`, and the RPMs they require that the base image does not have. NVIDIA's own
   `devel-ubi9` image for the release names the cuBLAS version to take (`NV_LIBCUBLAS_VERSION`).
3. Set the tags in the `Dockerfile` and `hardening_manifest.yaml`, run `fetch-sources.sh` and
   `scripts/hardening-manifest.lisp --write`, and update the driver section above from the new
   image's `NVIDIA_REQUIRE_CUDA`.

`scripts/check-upstream.lisp` fails when the version in `cuda.pin`, the `Dockerfile` and the
manifest disagree.
