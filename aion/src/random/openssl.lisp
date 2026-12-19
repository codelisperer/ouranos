;;;; openssl.lisp --- aion/random/openssl: OpenSSL's RAND_bytes as the source of aion/random (#1484).
;;;;
;;;; In a FIPS 140-3 deployment, random numbers for secrets come from the validated module's own
;;;; generator. On a RHEL 9 host in FIPS mode that module is the OpenSSL FIPS provider, and its
;;;; security policy says its public DRBG is reached through RAND_bytes. USE-OPENSSL-RANDOM makes
;;;; aion/random draw from RAND_bytes, so session ids, stream tickets and nonces made through
;;;; aion/random come from that DRBG.
;;;;
;;;; HOW IT IS CHOSEN. By a call, not by default on Linux. A service that needs it calls
;;;; USE-OPENSSL-RANDOM once at start, with :REQUIRE-FIPS T if it must refuse to run on a host that
;;;; is not in FIPS mode. The reasons:
;;;;   * aion/random has to load and work without OpenSSL, because a macOS or Windows desktop build
;;;;     does not ship it (#905, #249). This system is separate, and nothing loads it by default.
;;;;   * Whether FIPS applies is a property of the deployment, not of the operating system. A Linux
;;;;     desktop build has no reason to depend on the system libcrypto, and a default that changed
;;;;     with the platform would make the source of a secret depend on where the code ran.
;;;;   * A service that needs FIPS should fail at start when it cannot have it, not mint secrets
;;;;     from another source. The call signals instead of falling back.
;;;;
;;;; THE LIBRARY IS LOADED THROUGH AION/EVP (#1535), by the call and not when this file loads, so
;;;; this system loads on a machine without libcrypto. AION/EVP:LOAD-LIBCRYPTO loads the file and
;;;; looks each function up in that file's own handle, and AION/EVP:FIPS-ENABLED-P answers whether
;;;; FIPS is on. So the SHA-256 that aion/evp computes, RAND_bytes, and the FIPS answer all come from
;;;; one libcrypto. AION_LIBCRYPTO, or the :LIBRARY argument, names the file; otherwise aion/evp's
;;;; list for the platform is tried. The library must be OpenSSL 3 or later.
;;;;
;;;; NO ADDRESS OR LIBRARY IS KEPT ACROSS A SAVED IMAGE (#1487's and #1541's reviews). aion/evp
;;;; forgets the library and its addresses when an image starts. When openssl is the random source
;;;; in a saved image, its first draw in the new process loads libcrypto again, as
;;;; USE-OPENSSL-RANDOM did, and checks FIPS mode again when USE-OPENSSL-RANDOM was told to require
;;;; it. If either fails, the draw signals; it never falls back to another source.

(cl:defpackage #:aion/random/openssl
  (:use #:cl)
  (:local-nicknames (#:rnd #:aion/random) (#:evp #:aion/evp))
  (:documentation "OpenSSL's RAND_bytes as the source of aion/random, for FIPS deployments (#1484).")
  (:export #:use-openssl-random #:load-libcrypto #:openssl-random-octets
           #:openssl-fips-enabled-p))

(in-package #:aion/random/openssl)

(defun load-libcrypto (&optional library)
  "Load libcrypto through AION/EVP:LOAD-LIBCRYPTO, if it is not loaded. LIBRARY, or else
AION_LIBCRYPTO, names the file. Returns T, or NIL and a string saying why it could not be loaded or
does not define RAND_bytes. A thin wrapper kept for callers of #1484's interface (#1535)."
  (handler-case
      (let ((path (evp:load-libcrypto library)))
        (if (evp:libcrypto-function "RAND_bytes")
            t
            (values nil (format nil "~A was loaded, but RAND_bytes could not be found in it" path))))
    (evp:evp-unavailable (e)
      (values nil (evp:evp-unavailable-reason e)))))

(defun %symbol (name)
  "NAME's address in the libcrypto aion/evp loaded, as a pointer, or NIL when no libcrypto is
loaded or it does not define NAME."
  (evp:libcrypto-function name))

(defvar *fips-required* nil
  "True when the last USE-OPENSSL-RANDOM that switched the source was told to require FIPS mode.")

(defvar *checked* nil
  "True once this process has loaded libcrypto and, when *FIPS-REQUIRED*, found it in FIPS mode.
%FORGET-CHECK clears it when an image starts, so a saved image checks again before its first
draw.")

(defun %forget-check ()
  "Run when an image starts: the check made before the save was about the saving process."
  (setf *checked* nil))

(pushnew '%forget-check sb-ext:*init-hooks*)

(defun %check-library (library require-fips)
  "Load libcrypto, naming LIBRARY or else AION_LIBCRYPTO, and when REQUIRE-FIPS is true require it to
be in FIPS mode. Signals AION/RANDOM:RANDOM-SOURCE-FAILED when either fails."
  (multiple-value-bind (loaded reason) (load-libcrypto library)
    (unless loaded
      (error 'rnd:random-source-failed :source :openssl
                                       :reason (format nil "libcrypto could not be loaded: ~A" reason))))
  (when require-fips
    (multiple-value-bind (fips reason) (openssl-fips-enabled-p)
      (unless fips
        (error 'rnd:random-source-failed
               :source :openssl
               :reason (format nil "FIPS was required and OpenSSL is not in FIPS mode~@[: ~A~]" reason))))))

(defun %call-rand-bytes (buffer n)
  "Call RAND_bytes(BUFFER, N) and return its result: 1 on success, 0 or -1 on failure. The first
call in a process started from a saved image runs %CHECK-LIBRARY again first."
  (unless *checked*
    (%check-library nil *fips-required*)
    (setf *checked* t))
  (cffi:foreign-funcall-pointer (or (%symbol "RAND_bytes")
                                    (error 'rnd:random-source-failed
                                           :source :openssl
                                           :reason "RAND_bytes is not loaded; LOAD-LIBCRYPTO must succeed first"))
                                ()
                                :pointer buffer :int n :int))

(defvar *rand-bytes* '%call-rand-bytes
  "The function OPENSSL-RANDOM-OCTETS calls to fill its buffer, with the same arguments and result
as RAND_bytes. It is a variable only so that the tests can make RAND_bytes fail and can count the
calls; nothing else binds it.")

(defun %last-error ()
  "The text of the first error on OpenSSL's error queue for this thread, or NIL. Reading it removes
it from the queue."
  (let ((get (%symbol "ERR_get_error"))
        (text (%symbol "ERR_error_string_n")))
    (when (and get text)
      (let ((code (cffi:foreign-funcall-pointer get () :unsigned-long)))
        (unless (zerop code)
          (cffi:with-foreign-pointer-as-string (buffer 256)
            (cffi:foreign-funcall-pointer text () :unsigned-long code :pointer buffer
                                                  :size 256 :void)))))))

(defun openssl-random-octets (n)
  "N octets from OpenSSL's RAND_bytes, as a fresh (simple-array (unsigned-byte 8) (*)). Signals
AION/RANDOM:RANDOM-SOURCE-FAILED when RAND_bytes reports a failure, and then returns nothing. The
C buffer is zeroed before it is freed."
  (check-type n (integer 0 #x7fffffff))
  (if (zerop n)
      (make-array 0 :element-type '(unsigned-byte 8))
      (cffi:with-foreign-pointer (buffer n)
        (unwind-protect
             (let ((result (funcall *rand-bytes* buffer n)))
               (unless (eql result 1)
                 (error 'rnd:random-source-failed
                        :source :openssl
                        :reason (format nil "RAND_bytes returned ~S~@[ (~A)~]" result (%last-error))))
               (let ((octets (make-array n :element-type '(unsigned-byte 8))))
                 (dotimes (i n octets)
                   (setf (aref octets i) (cffi:mem-aref buffer :uint8 i)))))
          (dotimes (i n)
            (setf (cffi:mem-aref buffer :uint8 i) 0))))))

(defun openssl-fips-enabled-p ()
  "AION/EVP:FIPS-ENABLED-P for the loaded libcrypto, as two values: true when its default library
context fetches from the FIPS provider, as it does on a RHEL 9 host in FIPS mode; or NIL and a
reason when libcrypto is not loaded or cannot answer. It does not load libcrypto. A thin wrapper
kept for callers of #1484's interface (#1535)."
  (cond ((null (evp:libcrypto-function "EVP_MD_fetch"))
         (values nil "libcrypto is not loaded"))
        ((null (evp:libcrypto-function "EVP_default_properties_is_fips_enabled"))
         (values nil "the loaded libcrypto does not define EVP_default_properties_is_fips_enabled"))
        (t
         (handler-case (evp:fips-enabled-p)
           (evp:evp-unavailable (e) (values nil (evp:evp-unavailable-reason e)))))))

(defun use-openssl-random (&key library require-fips)
  "Make aion/random draw every octet from OpenSSL's RAND_bytes. LIBRARY, or else AION_LIBCRYPTO,
names the libcrypto file to load, as for AION/EVP:LOAD-LIBCRYPTO. With REQUIRE-FIPS true, it also refuses unless
OPENSSL-FIPS-ENABLED-P is true.

It loads libcrypto and draws 16 octets before switching, so a library that cannot be loaded or a
RAND_bytes that fails is found here, at start, and not at the first secret. On any of these it
signals AION/RANDOM:RANDOM-SOURCE-FAILED and leaves the current source in place. Returns :OPENSSL."
  (%check-library library require-fips)
  (let ((*checked* t))
    (openssl-random-octets 16))
  (setf *fips-required* (and require-fips t)
        *checked* t)
  (rnd:use-random-source :openssl #'openssl-random-octets))
