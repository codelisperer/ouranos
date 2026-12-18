# The llama-server image for Praxeon's offline deployment (#1462): llama.cpp's llama-server, built
# from the release llama-cpp.pin names, on UBI 9, run on UBI 9 minimal as a non-root user.
#
# Its one resource is GitHub's archive of the pinned commit. hardening_manifest.yaml lists it, and
# deploy/llama-server/make-context.sh lays out the same build context outside Iron Bank. The
# builder refuses the archive unless its files hash to llama-cpp.pin's tree id
# (scripts/tree-id.sh).
#
# The steps that read the archive and compile run with --network=none. A step of llama.cpp's
# build that tried to download something would fail there rather than download.
#
# Build options, beyond a release build of llama-server alone:
#   GGML_RPC=OFF               no RPC backend. Its remote code execution advisory,
#                              GHSA-j8rj-fmpv-wcxw, names no fixed version (llama-cpp.pin).
#   LLAMA_OPENSSL=OFF          no HTTPS. llama-server serves plain HTTP inside the cluster
#                              (praxeon/docs/fips.md), and without OpenSSL it cannot download a
#                              model from a URL either.
#   LLAMA_BUILD_UI=OFF, LLAMA_USE_PREBUILT_UI=OFF
#                              no chat UI. The prebuilt one is downloaded during the build, and
#                              Praxeon uses only the HTTP API.
#   LLAMA_CONNECT=OFF          no llama-connect tool, which downloads a prebuilt binary.
#   GGML_NATIVE=OFF, GGML_BACKEND_DL=ON, GGML_CPU_ALL_VARIANTS=ON
#                              the CPU backend is built for each x86-64 instruction-set level and
#                              the one the machine supports is loaded when llama-server starts, as
#                              in llama.cpp's own images. Without this, the image would need the
#                              build machine's CPU.
#   GGML_OPENMP=OFF            ggml's own thread pool instead of OpenMP, so the runtime image needs
#                              no libgomp, which UBI 9 minimal does not have.

ARG BASE_REGISTRY=registry1.dso.mil/ironbank
ARG BUILDER_IMAGE=redhat/ubi/ubi9
ARG BUILDER_TAG=9.9
ARG BASE_IMAGE=redhat/ubi/ubi9-minimal
ARG BASE_TAG=9.9

FROM ${BASE_REGISTRY}/${BUILDER_IMAGE}:${BUILDER_TAG} AS builder

USER root
# GCC 14 from gcc-toolset-14, with cmake, for llama.cpp; git for scripts/tree-id.sh. UBI 9's own
# GCC 11 compiles llama.cpp, but its binutils 2.35 cannot assemble the AVX-VNNI instructions of
# the alderlake CPU variant (`unsupported instruction vpdpbusd'); gcc-toolset-14's binutils 2.41
# can. A program built with gcc-toolset links the system's libstdc++, so the runtime image needs
# nothing from it. Whether Iron Bank's build lets dnf reach its Red Hat repository mirror is not
# confirmed yet (#1462).
RUN dnf -y install --setopt=install_weak_deps=False \
      gcc-toolset-14-gcc gcc-toolset-14-gcc-c++ gcc-toolset-14-binutils make cmake git-core tar gzip \
 && dnf clean all
ENV PATH=/opt/rh/gcc-toolset-14/root/usr/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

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
      -DGGML_CCACHE=OFF -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
      -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_CONNECT=OFF -DLLAMA_OPENSSL=OFF \
      -DGGML_RPC=OFF -DGGML_OPENMP=OFF \
      -DGGML_NATIVE=OFF -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON \
 && cmake --build build --config Release --target llama-server -j"$(nproc)" \
 && mkdir -p /out/lib \
 && cp build/bin/llama-server /out/ \
 && cp -P build/bin/*.so* /out/lib/ \
 && cp LICENSE /out/LICENSE

FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG}

# The executable and its libraries in one directory. ggml loads the CPU backend for the machine's
# instruction set (libggml-cpu-*.so) from the directory of the running executable when llama-server
# starts, not from LD_LIBRARY_PATH; with the executable elsewhere it loaded none and refused the
# model ("no backends are loaded"). LD_LIBRARY_PATH is for the libraries it links, libllama and
# libggml.
COPY --from=builder /out/llama-server /out/lib/ /usr/local/lib/llama-server/
COPY --from=builder /out/LICENSE /usr/share/licenses/llama.cpp/LICENSE

ENV LD_LIBRARY_PATH=/usr/local/lib/llama-server \
    HOME=/tmp \
    TMPDIR=/tmp

# Not root. The models are mounted read-only and checked by the Praxeon service with its model
# manifest (#1458); this image holds none. The root filesystem can be read-only.
USER 1001
EXPOSE 8080

# llama-server listens on 8080 on every interface, for the Praxeon service in the same cluster.
#   --offline   it never downloads. LLAMA_OPENSSL=OFF removes only HTTPS: without this flag,
#               `--model-url http://...' or `-hf' over plain HTTP still fetches a model
#               (measured on #1522: the server sent a request to a local HTTP server).
#   --no-ui     no chat UI (there is none in this build, but the server would offer the route).
#   --no-slots  no /slots endpoint, which shows the requests being processed.
# These are the flags praxeon/docs/user-guide.md lists for this server. The model and its other
# options are given as arguments, for example
#   -m /models/chat.gguf
# Give --api-key-file too where anything besides the Praxeon service can reach the port.
ENTRYPOINT ["/usr/local/lib/llama-server/llama-server", "--host", "0.0.0.0", "--port", "8080", \
            "--offline", "--no-ui", "--no-slots"]
