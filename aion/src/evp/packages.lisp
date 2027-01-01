;;;; packages.lisp --- aion/evp: SHA-256 and signature checks by the system's OpenSSL, through EVP (#1458, #1463).

(cl:defpackage #:aion/evp
  (:use #:cl)
  (:export #:sha256 #:file-sha256 #:fips-enabled-p #:libcrypto-version
           #:verify-rs256 #:verify-es256 #:key-refused #:key-refused-reason
           #:load-libcrypto #:libcrypto-function
           #:evp-unavailable #:evp-unavailable-reason
           #:evp-failed #:evp-failed-call #:evp-failed-detail)
  (:documentation
   "SHA-256, and the check of an RS256 or ES256 signature (#1505), computed by the system's OpenSSL
3 libcrypto through its EVP interface (#1458).

WHY OPENSSL AND NOT A LISP HASH. In a FIPS 140-3 deployment only cryptography done by the
validated module counts, and on a RHEL or UBI host that module is the system OpenSSL with its FIPS
provider (#1463). A hash that decides whether a file may be loaded is such cryptography. So this
system calls libcrypto, and it has no fallback to Ironclad: when libcrypto cannot be loaded, a
call signals EVP-UNAVAILABLE, rather than computing the digest outside the boundary without saying
so.

The digest is fetched with EVP_MD_fetch(NULL, \"SHA256\", NULL), so libcrypto's default properties
choose the implementation. On a host in FIPS mode those properties ask for the FIPS provider.
FIPS-ENABLED-P reports whether they do.

WHICH LIBRARY. libcrypto is loaded on the first call, or by LOAD-LIBCRYPTO, not when this system
loads, so a machine without it still loads the system. aion/random/openssl loads it through this
system too, so one process uses one libcrypto (#1535). The environment variable AION_LIBCRYPTO, or
LOAD-LIBCRYPTO's argument, names the one file to load. Otherwise these are tried:
  - Linux: libcrypto.so.3, the distribution's OpenSSL 3, or else libcrypto.so.4.
  - macOS: only Homebrew's OpenSSL 3, by its absolute path. /usr/lib/libcrypto.dylib is LibreSSL,
    which has no EVP_MD_fetch, and macOS stops a process that loads it without a version.
  - Windows: libcrypto-3-x64.dll, found on the DLL search path."))
