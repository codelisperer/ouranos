# Apache Tika's server with Tesseract, for Praxeon's offline deployment (#1668): on UBI 9 minimal, run
# as a non-root user. tika.pin names every file it is made of, and README.md says how to build it.
#
# Tesseract and the libraries it needs are compiled here into one program. Distribution packages of it
# bring in libjbig0, which is under the GPL. The steps that compile run with --network=none.

ARG BASE_REGISTRY=registry1.dso.mil/ironbank
ARG BUILDER_IMAGE=redhat/ubi/ubi9
ARG BUILDER_TAG=9.9
ARG BASE_IMAGE=redhat/ubi/ubi9-minimal
ARG BASE_TAG=9.9

FROM ${BASE_REGISTRY}/${BUILDER_IMAGE}:${BUILDER_TAG} AS builder

USER root
RUN dnf -y install --setopt=install_weak_deps=False gcc gcc-c++ make cmake tar gzip unzip \
 && dnf clean all

COPY . /sources/

# Every file is the one tika.pin names.
RUN --network=none set -eu && cd /sources \
 && awk '$1 == "file" {print $3 "  " $2}' tika.pin > SUMS && test -s SUMS && sha256sum -c SUMS \
 && mkdir -p /build/src /out/licenses \
 && for name in zlib libpng libjpeg-turbo tiff leptonica tesseract; do \
      mkdir "/build/src/$name" && tar -xzf "$name"-[0-9]*.tar.gz -C "/build/src/$name" --strip-components=1; \
    done

ENV C="-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/ocr -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH=/opt/ocr -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF"

# The image formats: PNG, which Tika sends a PDF's pages as, and JPEG and TIFF, which an image file can
# be. WITHOUT TIFF, TESSERACT ANSWERS A TIFF FILE WITH NO TEXT AND EXIT 0, so praxeon-image.yml's check
# reads one. libtiff is built without JBIG, whose library is the GPL one.
RUN --network=none set -eu && cd /build/src \
 && b() { dir=$1; shift; cmake -S "$dir" -B "/build/$dir" $C "$@" && cmake --build "/build/$dir" -j"$(nproc)" && cmake --install "/build/$dir"; } \
 && b zlib -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_TESTING=OFF \
 && b libpng -DPNG_SHARED=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF \
 && b libjpeg-turbo -DENABLE_SHARED=OFF -DWITH_SIMD=OFF \
 && b tiff -Dtiff-tools=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF -Dtiff-docs=OFF -Dcxx=OFF \
      -Djbig=OFF -Dlzma=OFF -Dzstd=OFF -Dwebp=OFF -Dlerc=OFF -Dlibdeflate=OFF \
 && b leptonica -DBUILD_PROG=OFF -DSTRICT_CONF=ON -DENABLE_PNG=ON -DENABLE_JPEG=ON -DENABLE_TIFF=ON \
      -DENABLE_ZLIB=ON -DENABLE_GIF=OFF -DENABLE_WEBP=OFF -DENABLE_OPENJPEG=OFF

# Tesseract without its training tools, its viewer, or anything that downloads. Its build does not look
# for the libraries a static Leptonica needs, so static-libraries.cmake does. LEPT_TIFF_* answer a check
# that would run a program linked without them.
RUN --network=none set -eu && cd /build/src \
 && cmake -S tesseract -B /build/tesseract $C -DBUILD_TRAINING_TOOLS=OFF -DGRAPHICS_DISABLED=ON \
      -DDISABLE_ARCHIVE=ON -DDISABLE_CURL=ON -DOPENMP_BUILD=OFF -DENABLE_NATIVE=OFF \
      -DCMAKE_PROJECT_INCLUDE=/sources/static-libraries.cmake \
      -DCMAKE_CXX_STANDARD_LIBRARIES=/opt/ocr/lib/libjpeg.a \
      -DLEPT_TIFF_RESULT=0 -DLEPT_TIFF_COMPILE_SUCCESS=TRUE \
 && cmake --build /build/tesseract -j"$(nproc)" --target tesseract \
 && install -s /build/tesseract/bin/tesseract /out/tesseract \
 && ldd /out/tesseract \
 && for f in zlib/LICENSE libpng/LICENSE libjpeg-turbo/LICENSE.md libjpeg-turbo/README.ijg tiff/LICENSE.md \
             leptonica/leptonica-license.txt tesseract/LICENSE; do \
      install -D -m 644 "$f" "/out/licenses/$f"; \
    done

# Tika's server, without the jars without-jars.txt names, and the Java runtime.
RUN --network=none set -eu && cd /sources \
 && mkdir -p /out/tika-server /out/java && unzip -q tika-server-standard-*.zip -d /out/tika-server \
 && grep -v '^#' without-jars.txt | while read -r jar why; do \
      [ -z "$jar" ] || rm -v /out/tika-server/lib/$jar; \
    done \
 && tar -xzf OpenJDK*-jre_x64_linux_*.tar.gz -C /out/java --strip-components=1 \
 && chmod -R a+rX /out

# Every model in the image is one models.sexp lists, and every listed one is here. Models are found in
# Tika's jars by the endings of their names.
RUN --network=none set -eu && mkdir /build/models && cd /build/models \
 && cp /sources/*.traineddata . \
 && find /out/tika-server -name '*.jar' | while read -r jar; do \
      unzip -Z1 "$jar" | { grep -iE '\.(bin|hng|onnx|traineddata|gguf|safetensors|pt|pth|tflite|model)$' || true; } \
        | while read -r name; do \
            echo "model in $(basename "$jar"): $name"; \
            unzip -p "$jar" "$name" > "$(basename "$jar")-$(basename "$name")"; \
          done; \
    done \
 && sha256sum ./* | awk '{print $1}' | sort > /build/found \
 && grep -oE ':sha256 "[0-9a-f]{64}"' /sources/models.sexp | cut -d'"' -f2 | sort > /build/listed \
 && if [ "$(cat /build/listed)" != "$(cat /build/found)" ]; then \
      echo "the image's models are not the ones models.sexp lists:" >&2; sha256sum ./* >&2; exit 1; \
    fi

FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG}

COPY --from=builder /out/java /opt/java
COPY --from=builder /out/tika-server /opt/tika-server
COPY --from=builder /out/tesseract /usr/local/bin/tesseract
COPY --from=builder /out/licenses /usr/share/licenses/tesseract-and-libraries
COPY eng.traineddata osd.traineddata /usr/local/share/tessdata/
COPY tika-config.json /etc/tika/tika-config.json
COPY models.sexp /usr/share/doc/tika/models.sexp
COPY eng.sexp osd.sexp hashed-ngram.sexp /usr/share/doc/tika/models/

# JAVA_TOOL_OPTIONS are the limits on XML that Tika's own image sets.
ENV PATH=/opt/java/bin:/usr/local/bin:/usr/bin:/bin \
    TESSDATA_PREFIX=/usr/local/share/tessdata \
    HOME=/tmp \
    TMPDIR=/tmp \
    JAVA_TOOL_OPTIONS="-Djdk.xml.entityExpansionLimit=64000 -Djdk.xml.elementAttributeLimit=10000 -Djdk.xml.maxGeneralEntitySizeLimit=0 -Djdk.xml.totalEntitySizeLimit=50000000 -Djdk.xml.maxElementDepth=0 -Djdk.xml.entityReplacementLimit=3000000 -Djdk.xml.maxParameterEntitySizeLimit=1000000"

# Tika looks for its plugins under the working directory.
WORKDIR /opt/tika-server
# Not root. The root filesystem can be read-only, with a writable /tmp.
USER 1001
EXPOSE 9998

ENTRYPOINT ["java", "-cp", "/opt/tika-server/*:/opt/tika-server/lib/*", \
            "org.apache.tika.server.core.TikaServerCli", "-h", "0.0.0.0", "-c", "/etc/tika/tika-config.json"]
