# The Praxeon offline service image (#1462): built on UBI 9, run on UBI 9 minimal, as a non-root
# user with nothing to write but /tmp.
#
# The build reads no network for anything of ours. Every file it needs is a resource in
# hardening_manifest.yaml, which Iron Bank downloads, checks and places in the build context by
# file name; deploy/praxeon-service/make-context.sh lays out the same context for a build outside
# Iron Bank. The builder copies them into /sources and runs scripts/setup.sh and bootstrap.lisp
# with OURANOS_SOURCES_DIR=/sources, which take each file from there and check it against its
# pin (#1469). Every step after the dnf install runs with --network=none, so a step that tried to
# download something would fail rather than download.
#
# The builder installs a compiler and git with dnf. Whether Iron Bank's build allows that from
# its Red Hat repository mirror is not confirmed yet (#1462).

ARG BASE_REGISTRY=registry1.dso.mil/ironbank
ARG BUILDER_IMAGE=redhat/ubi/ubi9
ARG BUILDER_TAG=9.9
ARG BASE_IMAGE=redhat/ubi/ubi9-minimal
ARG BASE_TAG=9.9

FROM ${BASE_REGISTRY}/${BUILDER_IMAGE}:${BUILDER_TAG} AS builder

# The Ouranos source, as a tarball of the tree with one top-level directory: a release's
# ouranos-<version>.tar.gz (#1468), or the one make-context.sh writes from a checkout.
ARG OURANOS_SOURCE=ouranos-src.tar.gz

USER root
# gcc and make for SBCL and for the C files Lisp libraries compile; libzstd-devel for SBCL's
# compressed cores; binutils, whose readelf and objdump scripts/build-sbcl.sh reads the built
# runtime with; git for scripts/tree-id.sh; bzip2 for the SBCL tarballs.
RUN dnf -y install --setopt=install_weak_deps=False \
      gcc make binutils libzstd-devel zlib-devel git-core tar bzip2 gzip findutils \
 && dnf clean all

COPY *.tgz *.tar.gz *.tar.bz2 quicklisp.tar setup.lisp asdf.lisp client-info.sexp distinfo.txt releases.txt systems.txt /sources/

ENV HOME=/build \
    OURANOS_SOURCES_DIR=/sources \
    PATH=/build/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

RUN --network=none mkdir -p /build/src /out \
 && tar -xzf "/sources/${OURANOS_SOURCE}" -C /build/src --strip-components=1

WORKDIR /build/src

# SBCL, built here from its source. The pinned SBCL binary needs glibc 2.38 and UBI 9 has 2.34,
# so it cannot run in this stage (#1462). The SBCL that sbcl.pin's xc-host lines name runs on
# 2.34 and compiles the first build; the first build compiles the second, which is installed.
# Both files are read from sbcl.pin, so this stage names no version of its own. SBCL's own test
# suite is skipped: .github/workflows/sbcl-build.yml runs it on every build of this pin.
RUN --network=none set -eu \
 && pin() { awk -v k="$1" '$1 == k {print $2; exit}' sbcl.pin; } \
 && xc_url=$(pin xc-host-url) && xc=/sources/${xc_url##*/} \
 && [ "$(sha256sum "$xc" | cut -d' ' -f1)" = "$(pin xc-host-sha256)" ] \
 && mkdir -p /build/xc-unpack && tar -xjf "$xc" -C /build/xc-unpack --strip-components=1 \
 && (cd /build/xc-unpack && INSTALL_ROOT=/build/xc-host sh install.sh >/dev/null) \
 && scripts/build-sbcl.sh --skip-tests --system-zstd \
      --xc-host "/build/xc-host/bin/sbcl --disable-debugger --no-sysinit --no-userinit" \
      --source-archive "/sources/sbcl-$(pin commit).tar.gz" \
      --work /build/sbcl-work --out /build/sbcl-out \
 && mkdir -p /build/sbcl-unpack \
 && tar -xjf /build/sbcl-out/sbcl-*-binary.tar.bz2 -C /build/sbcl-unpack --strip-components=1 \
 && (cd /build/sbcl-unpack && INSTALL_ROOT=/build/.local sh install.sh >/dev/null) \
 && rm -rf /build/xc-unpack /build/xc-host /build/sbcl-work /build/sbcl-unpack

# libuv, which the service's HTTP server runs on, is built here from the source libuv.pin names.
# The bill of materials comes after the program, because building the program is what installs the
# libraries bootstrap.lisp does not need, and `cons sbom' describes only what is installed.
RUN --network=none ./scripts/setup.sh --use-installed-sbcl \
 && sbcl --script scripts/build-libuv.lisp \
 && mkdir -p /out/libuv && cp vendor/libuv/lib/libuv.so.1 vendor/libuv/src/libuv-*/LICENSE* /out/libuv/ \
 && sbcl --dynamic-space-size 4096 --script bootstrap.lisp \
 && sbcl --dynamic-space-size 4096 --script deploy/praxeon-service/build.lisp /out/praxeon-service \
 && bin/cons sbom praxeon/service --output /out/sbom.cdx.json

FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG}

COPY --from=builder /out/praxeon-service /usr/local/bin/praxeon-service
COPY --from=builder /out/libuv/libuv.so.1 /usr/local/lib/praxeon-service/libuv.so.1
COPY --from=builder /out/libuv/LICENSE* /usr/share/licenses/libuv/
# The bill of materials for everything the program loads (#1461).
COPY --from=builder /out/sbom.cdx.json /usr/share/praxeon/sbom.cdx.json

# Not root. The models are mounted read-only and named by PRAXEON_MODEL_MANIFEST (#1458), so the
# image holds no model files and a model update does not rebuild it. The root filesystem can be
# read-only: the program writes only to TMPDIR.
USER 1001
ENV HOME=/tmp \
    TMPDIR=/tmp \
    AION_UV_LIBRARY=/usr/local/lib/praxeon-service/libuv.so.1 \
    PRAXEON_OFFLINE=1
# PRAXEON_SERVICE_PORT's default. The service listens on loopback until PRAXEON_SERVICE_HOST says
# otherwise, because it does not authenticate its callers (README.md).
EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/praxeon-service"]
