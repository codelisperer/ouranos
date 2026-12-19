# The CUDA llama-server image for Praxeon's offline deployment (#1542): llama.cpp's llama-server
# with its CUDA backend, built from the release llama-cpp.pin names, on NVIDIA's CUDA base image for
# UBI 9, and run on the same image as a non-root user. The CPU image, deploy/llama-server, is the
# default; this one is for hosts with an NVIDIA GPU.
#
# Both stages start from NVIDIA's CUDA "base" image (cuda.pin): in Iron Bank its
# opensource/nvidia/cuda, outside it NVIDIA's own image pinned by digest (build-args.sh). That image
# has the CUDA runtime library and no compiler or cuBLAS, so NVIDIA's RPMs for those are resources
# of the build (hardening_manifest.yaml) and are installed from the build context. NVIDIA's network
# repository, which the public image configures, is removed first, so no CUDA package can come
# from anywhere but the context.
#
# The llama.cpp archive is checked as in the CPU image: the builder refuses it unless its files hash
# to llama-cpp.pin's tree id (scripts/tree-id.sh). The steps that read it and compile run with
# --network=none.
#
# Build options are the CPU image's (deploy/llama-server/Dockerfile says why each is there), plus:
#   GGML_CUDA=ON               the CUDA backend, built for the GPU architectures llama.cpp chooses
#                              for this CUDA version when none is given, as llama.cpp's own CUDA
#                              image does. For CUDA 13 those are Turing and newer.
#   -Wl,--allow-shlib-undefined
#                              as in llama.cpp's own CUDA image: libggml-cuda is linked against the
#                              stub libcuda.so of cuda-driver-devel, and the real one comes from the
#                              host's driver when the container runs.

ARG BASE_REGISTRY=registry1.dso.mil/ironbank
ARG BUILDER_IMAGE=opensource/nvidia/cuda
ARG BUILDER_TAG=13.4.2
ARG BASE_IMAGE=opensource/nvidia/cuda
ARG BASE_TAG=13.4.2

FROM ${BASE_REGISTRY}/${BUILDER_IMAGE}:${BUILDER_TAG} AS builder

USER root
# GCC 14 from gcc-toolset-14 as in the CPU image, with cmake and git, from UBI 9's repositories; and
# NVIDIA's RPMs from the build context: nvcc, the CUDA runtime's headers, cuBLAS, the driver's
# link stub and the NVML header. cuda-nvcc requires gcc-c++, which comes from UBI 9 too. Whether
# Iron Bank's build lets dnf reach its Red Hat repository mirror is not confirmed yet (#1462).
COPY *.rpm /rpms/
RUN rm -f /etc/yum.repos.d/cuda*.repo \
 && dnf -y install --setopt=install_weak_deps=False \
      gcc-toolset-14-gcc gcc-toolset-14-gcc-c++ gcc-toolset-14-binutils make cmake git-core tar gzip \
      /rpms/*.rpm \
 && dnf clean all \
 && rm -rf /rpms
ENV PATH=/opt/rh/gcc-toolset-14/root/usr/bin:/usr/local/cuda/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

COPY llama-cpp.pin tree-id.sh llama.cpp-*.tar.gz /sources/

RUN --network=none set -eu \
 && pin() { awk -v k="$1" '$1 == k {print $2; exit}' /sources/llama-cpp.pin; } \
 && commit=$(pin commit) && tree=$(pin tree) \
 && mkdir -p /build/src \
 && tar -xzf "/sources/llama.cpp-$commit.tar.gz" -C /build/src --strip-components=1 \
 && got=$(sh /sources/tree-id.sh /build/src) \
 && if [ "$got" != "$tree" ]; then \
      echo "the llama.cpp archive's files hash to tree $got, but llama-cpp.pin's tree is $tree" >&2; exit 1; \
    fi \
 && echo "llama.cpp source is the tree of $commit ($tree), as pinned"

WORKDIR /build/src
RUN --network=none cmake -S . -B build \
      -DCMAKE_C_COMPILER=/opt/rh/gcc-toolset-14/root/usr/bin/gcc \
      -DCMAKE_CXX_COMPILER=/opt/rh/gcc-toolset-14/root/usr/bin/g++ \
      -DCMAKE_CUDA_COMPILER=/usr/local/cuda/bin/nvcc \
      -DCMAKE_CUDA_HOST_COMPILER=/opt/rh/gcc-toolset-14/root/usr/bin/g++ \
      -DCMAKE_EXE_LINKER_FLAGS=-Wl,--allow-shlib-undefined \
      -DGGML_CCACHE=OFF -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
      -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_CONNECT=OFF -DLLAMA_OPENSSL=OFF \
      -DGGML_RPC=OFF -DGGML_OPENMP=OFF \
      -DGGML_NATIVE=OFF -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON \
      -DGGML_CUDA=ON \
 && cmake --build build --config Release --target llama-server -j"$(nproc)" \
 && mkdir -p /out/lib \
 && cp build/bin/llama-server /out/ \
 && cp -P build/bin/*.so* /out/lib/ \
 && cp LICENSE /out/LICENSE

FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG}

USER root
# cuBLAS, which libggml-cuda links, from the build context. The base image has the CUDA runtime.
COPY libcublas-1*.rpm /rpms/
RUN rm -f /etc/yum.repos.d/cuda*.repo \
 && dnf -y install --setopt=install_weak_deps=False /rpms/*.rpm \
 && dnf clean all \
 && rm -rf /rpms

# The executable and its libraries in one directory, as in the CPU image: ggml loads its backends
# (libggml-cpu-*.so, libggml-cuda.so) from the directory of the running executable.
COPY --from=builder /out/llama-server /out/lib/ /usr/local/lib/llama-server/
COPY --from=builder /out/LICENSE /usr/share/licenses/llama.cpp/LICENSE

# LD_LIBRARY_PATH keeps the base image's directories: /usr/local/nvidia/lib and lib64 are where
# the NVIDIA container runtime puts the host driver's libraries in some setups, and
# /usr/local/cuda/lib64 holds the CUDA runtime and cuBLAS. NVIDIA_VISIBLE_DEVICES and
# NVIDIA_DRIVER_CAPABILITIES come from the base image too.
ENV LD_LIBRARY_PATH=/usr/local/lib/llama-server:/usr/local/nvidia/lib:/usr/local/nvidia/lib64:/usr/local/cuda/lib64 \
    HOME=/tmp \
    TMPDIR=/tmp

# Not root. The models are mounted read-only and checked by the Praxeon service with its model
# manifest (#1458); this image holds none. The root filesystem can be read-only.
USER 1001
EXPOSE 8080

# The same entrypoint as the CPU image: --offline, --no-ui and --no-slots (deploy/llama-server/
# Dockerfile says why). Give the model and, to put its layers on the GPU, --n-gpu-layers, for
# example
#   -m /models/chat.gguf --n-gpu-layers 99
ENTRYPOINT ["/usr/local/lib/llama-server/llama-server", "--host", "0.0.0.0", "--port", "8080", \
            "--offline", "--no-ui", "--no-slots"]
