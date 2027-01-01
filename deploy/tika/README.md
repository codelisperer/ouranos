# Apache Tika's configuration for the offline service

`tika-config.json` makes an Apache Tika server read scanned pages with Tesseract when the offline
service asks for it (#1668). It needs Tika 4.1 or later, and was tried with 4.3.0.

- It names Tesseract as the only program that reads text from images. If the image has no Tesseract,
  Tika's parse processes do not start, and its log says that the engine `tesseract` is unavailable.
- It defines the preset `praxeon-ocr`. A page with little or no text of its own, fewer than ten
  characters, is read with Tesseract. Other pages keep their own text.

## Setting it up

Give the file to Tika with `-c`, and name the preset in the service's settings:

```sh
docker run --rm --network rag --name tika -v "$PWD/deploy/tika:/config:ro" \
  TIKA_IMAGE_WITH_TESSERACT -c /config/tika-config.json
# and for the service:
#   PRAXEON_TIKA_BASE_URL=http://tika:9998  PRAXEON_TIKA_OCR_PRESET=praxeon-ocr
```

An application that uses `praxeon/tika` itself passes the name as
`(make-tika-parser url :ocr-preset "praxeon-ocr")`.

## What the image needs

The published `apache/tika:4.3.0` image has no Tesseract. An image for the offline service has to
add these. Building one here is the second part of #1668.

- **The `tesseract` program.** Ubuntu's package for it also installs `libjbig0`, which is under the
  GPL, so the licence policy rules that package out. Build Tesseract and Leptonica from source.
- **Support for PNG, JPEG and TIFF in that build.** Tika sends a PDF's pages as PNG. An image file is
  sent as it is. Without JPEG support, a JPEG file is an error. **Without TIFF support, a TIFF file
  comes back with no text and no error,** because Tesseract then reports success.
- **`eng.traineddata` and `osd.traineddata`,** or the data files for the languages the configuration
  names. Tesseract uses `osd` to find out which way up a page is. A language without its data file is
  an error when a page is read.

Tesseract and its data files need no network.

## Long documents

One page took between a few tenths of a second and about a second on one machine. Three limits apply
to a long scan:

- the service waits `PRAXEON_SERVICE_TIMEOUT_SECONDS` for Tika, 600 by default;
- Tika's `timeout-limits` ends a document after an hour, by default;
- a page limit, `pages.ocr.maxPages`, can be set in the preset. It is not set here. A document with
  more scanned pages than the limit is refused, and not stored in part.
