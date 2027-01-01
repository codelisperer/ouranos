# Finds the libraries a static Leptonica needs, for Tesseract's build, which does not look for them.
# deploy/tika/Dockerfile passes this file as CMAKE_PROJECT_INCLUDE (#1668).
find_package(ZLIB REQUIRED)
find_package(PNG REQUIRED)
find_package(JPEG REQUIRED)
find_package(TIFF REQUIRED)
