# Apache Tika with Tesseract, for the offline service

This directory builds the image of the Apache Tika server that the offline service sends documents to
(#1668). It is Tika 4.3.0 with Tesseract 5.5.7, on Red Hat's UBI 9 minimal image, for x86-64. It runs as
a user other than root, and needs no network to do its work. Tika's published image has no Tesseract, so
it cannot read scanned pages.

`tika-config.json` is in the image:

- It names Tesseract as the only program that reads text from images. With a Tika image that has no
  Tesseract, Tika's parse processes do not start, and its log says that the engine `tesseract` is
  unavailable.
- It defines the preset `praxeon-ocr`. A page with little or no text of its own, fewer than ten
  characters, is read with Tesseract. Other pages keep their own text.

It needs Tika 4.1 or later.

## Building it

```sh
deploy/tika/fetch-sources.sh SOURCES
deploy/tika/make-context.sh SOURCES CONTEXT
docker build -t tika-ocr $(deploy/tika/build-args.sh) CONTEXT
deploy/tika/check-image.sh tika-ocr
```

`tika.pin` names every file the build reads, by version and SHA-256, and the two base images, by
digest. The builder checks each file again. The `tika` job of `.github/workflows/praxeon-image.yml` runs
the same steps.

The builder installs its compiler from Red Hat's repositories at the versions they have that day. The
final image installs no package and updates none: it is the pinned base plus the files below.

`check-image.sh` starts the image with no network and a read-only root filesystem, and has it read a
scanned PDF, a PNG, a JPEG, a TIFF, a page turned on its side and a text file. **The TIFF file matters:**
a Tesseract built without TIFF support gives a TIFF file no text and no error.

## Running it

```sh
docker run --rm --network rag --name tika --read-only --tmpfs /tmp tika-ocr
# and for the service:
#   PRAXEON_TIKA_BASE_URL=http://tika:9998  PRAXEON_TIKA_OCR_PRESET=praxeon-ocr
```

Tika's server has no authentication. Put it on a network that only the service can reach. Tika writes
each document to `/tmp` while it reads it, so `/tmp` has to have room for the largest ones.

An application that uses `praxeon/tika` itself passes the preset as
`(make-tika-parser url :ocr-preset "praxeon-ocr")`.

## What is in it

- **Apache Tika's server,** the files of its release without the jars `without-jars.txt` names.
- **Eclipse Temurin's Java runtime 25.**
- **Tesseract,** built from source as one program with Leptonica, libtiff, libjpeg-turbo, libpng and
  zlib. Linux distributions' packages of Tesseract bring in `libjbig0`, which is under the GPL. libtiff is
  built here without JBIG, so a TIFF file compressed with JBIG is not read.
- **`eng.traineddata` and `osd.traineddata`,** Tesseract's data files for English and for finding which
  way up a page is. For another language, add its file to `tika.pin`, `Dockerfile`, `models.sexp` and
  `models/`, and name it in `tika-config.json`.

### What it leaves out of Tika's release

- **RAR archives** give no text. The library that opens them, `junrar`, is under the UnRAR licence. Tika's
  log has a warning that its `RarParser` did not load, and it can be ignored.
- **Source code** is read as plain text, without colours. The library that colours it, `jhighlight`, is
  under the CDDL or the LGPL. Tika's parser for source code ends its process without that library, so it is
  left out too, and with it the text of compiled programs, SAS tables and Matlab files.
- **Two of Tika's three classifiers.** One names a text's language, which the service does not ask for.
  The other, `junkdetect`, checks the choice of a text file's character encoding a second time. On
  2027-01-01, Tika gave the same text with and without them for 188 text files: 16 languages and 26
  encodings, in files from 20 characters to a few hundred.

## Models

Three files in the image are models: Tesseract's two data files, and the classifier in Tika that says
which encoding a text file is in. `models.sexp` lists them with their checksums, and `models/` has the
origin record of each. The licence policy requires them
([`licence-policy.md`](../../praxeon/docs/licence-policy.md)). The Tesseract project publishes no list of
the data its files were trained on that we could find, and their records say so.

The image's build fails when it finds a model in Tika's jars that `models.sexp` does not list. It finds
models by the endings of their names, so for a new Tika release, look through its jars as well.

## Licences

Tika's `LICENSE` file, `/opt/tika-server/LICENSE` in the image, has the licences of its jars. Java's are
in `/opt/java/legal`. Those of Tesseract and its libraries are in
`/usr/share/licenses/tesseract-and-libraries`.

Some are not on the licence policy's list, and the maintainer has not ruled on them yet (#1668):

| Part | Licence |
|---|---|
| the Java runtime | GPL-2.0 with the Classpath Exception |
| `jakarta.annotation-api`, `jakarta.servlet-api`, `jakarta.ws.rs-api` | EPL-2.0, or GPL-2.0 with the Classpath Exception |
| libpng | libpng-2.0 |
| libtiff | libtiff |
| libjpeg-turbo | IJG, with BSD-3-Clause and Zlib |
| `jdom2` | JDOM's own, modelled on Apache 1.1 |

The jars have not been reviewed one at a time as the service's Lisp components have.

## Long documents

One page took between a few tenths of a second and about a second on one machine. Three limits apply
to a long scan:

- the service waits `PRAXEON_SERVICE_TIMEOUT_SECONDS` for Tika, 600 by default;
- Tika's `timeout-limits` ends a document after an hour, by default;
- a page limit, `pages.ocr.maxPages`, can be set in the preset. It is not set here. A document with
  more scanned pages than the limit is refused, and not stored in part.
