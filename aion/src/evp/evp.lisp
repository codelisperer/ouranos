;;;; evp.lisp --- SHA-256 through libcrypto's EVP interface (#1458, #1463).
;;;;
;;;; Every C function is looked up when it is called, through CFFI:FOREIGN-SYMBOL-POINTER, rather
;;;; than linked by DEFCFUN when this file loads. That way this system loads on a machine without
;;;; libcrypto, and no address is kept across a saved image. aion/libsecret does the same (#357).
;;;;
;;;; The calls, all present in OpenSSL 3.0 and later:
;;;;   EVP_MD *EVP_MD_fetch(OSSL_LIB_CTX *ctx, const char *algorithm, const char *properties);
;;;;   void EVP_MD_free(EVP_MD *md);
;;;;   EVP_MD_CTX *EVP_MD_CTX_new(void);
;;;;   void EVP_MD_CTX_free(EVP_MD_CTX *ctx);
;;;;   int EVP_DigestInit_ex2(EVP_MD_CTX *ctx, const EVP_MD *type, const OSSL_PARAM params[]);
;;;;   int EVP_DigestUpdate(EVP_MD_CTX *ctx, const void *d, size_t cnt);
;;;;   int EVP_DigestFinal_ex(EVP_MD_CTX *ctx, unsigned char *md, unsigned int *s);
;;;;   int EVP_default_properties_is_fips_enabled(OSSL_LIB_CTX *libctx);
;;;;   unsigned long ERR_get_error(void);
;;;;   void ERR_error_string_n(unsigned long e, char *buf, size_t len);
;;;;   const char *OpenSSL_version(int type);       ; OPENSSL_VERSION is 0
;;;; Each int-returning EVP call returns 1 on success.

(in-package #:aion/evp)

;;; --- conditions ---------------------------------------------------------------------------

(define-condition evp-unavailable (error)
  ((reason :initarg :reason :reader evp-unavailable-reason))
  (:report (lambda (c s)
             (format s "aion/evp: the system's OpenSSL 3 libcrypto could not be loaded, so no digest is computed: ~A"
                     (evp-unavailable-reason c))))
  (:documentation "Signalled when libcrypto cannot be loaded, or does not define a function this
system calls, such as EVP_MD_fetch in a library older than OpenSSL 3. REASON says which. There is
no fallback to a hash outside OpenSSL."))

(define-condition evp-failed (error)
  ((call :initarg :call :reader evp-failed-call)
   (detail :initarg :detail :initform nil :reader evp-failed-detail))
  (:report (lambda (c s)
             (format s "aion/evp: ~A failed~@[: ~A~]" (evp-failed-call c) (evp-failed-detail c))))
  (:documentation "Signalled when a libcrypto call reports failure. CALL names the C function.
DETAIL is OpenSSL's error string for it, when OpenSSL queued one. On a host in FIPS mode,
EVP_MD_fetch fails this way when the FIPS provider is not available."))

;;; --- loading ------------------------------------------------------------------------------

(defparameter *libcrypto-candidates*
  #+linux '("libcrypto.so.3" "libcrypto.so.4")
  #+darwin '("/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"
             "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib")
  #+(or win32 windows) '("libcrypto-3-x64.dll" "libcrypto-3.dll")
  #-(or linux darwin win32 windows) '()
  "The libcrypto files tried, in order, on this platform. See the package documentation for why
macOS lists only absolute paths.")

(defvar *loaded* nil
  "The CFFI library object for the libcrypto this image loaded, or NIL before the first success.")

(defvar *load-lock* (sb-thread:make-mutex :name "aion/evp load"))

(defun %open-libcrypto (candidates)
  "Load the first of CANDIDATES that loads and defines EVP_MD_fetch. Return its library object, or
signal EVP-UNAVAILABLE saying what was tried."
  (let ((reasons '()))
    (dolist (name candidates)
      (handler-case
          (let ((library (cffi:load-foreign-library name)))
            (if (cffi:foreign-symbol-pointer "EVP_MD_fetch" :library library)
                (return-from %open-libcrypto library)
                (progn (cffi:close-foreign-library library)
                       (push (format nil "~A does not define EVP_MD_fetch" name) reasons))))
        (cffi:load-foreign-library-error (e)
          (declare (ignore e))
          (push (format nil "~A was not found" name) reasons))))
    (error 'evp-unavailable
           :reason (if candidates
                       (format nil "~{~A~^; ~}" (nreverse reasons))
                       "no libcrypto is known for this platform"))))

(defun %libcrypto ()
  "The loaded libcrypto, loading it on the first call. A failure is not remembered, so a library
installed later is found by the next call."
  (or *loaded*
      (sb-thread:with-mutex (*load-lock*)
        (or *loaded* (setf *loaded* (%open-libcrypto *libcrypto-candidates*))))))

(defun %fn (name)
  "The address of libcrypto's C function NAME."
  (or (cffi:foreign-symbol-pointer name :library (%libcrypto))
      (error 'evp-unavailable :reason (format nil "the loaded libcrypto does not define ~A" name))))

(defmacro %call (name return-type &rest types-and-arguments)
  `(cffi:foreign-funcall-pointer (%fn ,name) () ,@types-and-arguments ,return-type))

(defun %openssl-error ()
  "OpenSSL's error string for the oldest queued error, or NIL when none is queued. Clears it."
  (let ((code (%call "ERR_get_error" :unsigned-long)))
    (unless (zerop code)
      (cffi:with-foreign-pointer-as-string (buffer 256)
        (%call "ERR_error_string_n" :void :unsigned-long code :pointer buffer :size 256)))))

(defun %check (call result)
  "Signal EVP-FAILED for CALL unless RESULT is 1."
  (unless (eql result 1)
    (error 'evp-failed :call call :detail (%openssl-error))))

;;; --- the digest ---------------------------------------------------------------------------

(defconstant +sha256-length+ 32)

(defun %hex (octets)
  (with-output-to-string (s)
    (loop for octet across octets do (format s "~(~2,'0x~)" octet))))

(defun %call-with-sha256-context (function)
  "Call FUNCTION with a new EVP_MD_CTX set up for SHA-256, then return the digest as a lowercase
hex string. FUNCTION feeds the context with %UPDATE. The context and the fetched digest are freed
on every exit."
  (let ((md (%call "EVP_MD_fetch" :pointer :pointer (cffi:null-pointer)
                                           :string "SHA256" :pointer (cffi:null-pointer))))
    (when (cffi:null-pointer-p md)
      (error 'evp-failed :call "EVP_MD_fetch(SHA256)" :detail (%openssl-error)))
    (unwind-protect
         (let ((ctx (%call "EVP_MD_CTX_new" :pointer)))
           (when (cffi:null-pointer-p ctx)
             (error 'evp-failed :call "EVP_MD_CTX_new" :detail (%openssl-error)))
           (unwind-protect
                (progn
                  (%check "EVP_DigestInit_ex2"
                          (%call "EVP_DigestInit_ex2" :int :pointer ctx :pointer md
                                                           :pointer (cffi:null-pointer)))
                  (funcall function ctx)
                  (cffi:with-foreign-objects ((out :unsigned-char +sha256-length+)
                                              (out-length :unsigned-int))
                    (%check "EVP_DigestFinal_ex"
                            (%call "EVP_DigestFinal_ex" :int :pointer ctx :pointer out
                                                             :pointer out-length))
                    (let ((n (cffi:mem-ref out-length :unsigned-int)))
                      (unless (= n +sha256-length+)
                        (error 'evp-failed :call "EVP_DigestFinal_ex"
                                           :detail (format nil "it wrote ~D bytes, not ~D"
                                                           n +sha256-length+)))
                      (let ((digest (make-array n :element-type '(unsigned-byte 8))))
                        (dotimes (i n) (setf (aref digest i) (cffi:mem-aref out :unsigned-char i)))
                        (%hex digest)))))
             (%call "EVP_MD_CTX_free" :void :pointer ctx)))
      (%call "EVP_MD_free" :void :pointer md))))

(defun %update (ctx octets end)
  "Feed the first END octets of OCTETS, a simple (UNSIGNED-BYTE 8) vector, to CTX."
  (when (plusp end)
    (cffi:with-pointer-to-vector-data (pointer octets)
      (%check "EVP_DigestUpdate"
              (%call "EVP_DigestUpdate" :int :pointer ctx :pointer pointer :size end)))))

(defun sha256 (octets)
  "The SHA-256 digest of OCTETS, a vector of (UNSIGNED-BYTE 8), as 64 lowercase hex digits,
computed by libcrypto. Signals EVP-UNAVAILABLE when libcrypto cannot be loaded and EVP-FAILED when
a call fails."
  (let ((octets (coerce octets '(simple-array (unsigned-byte 8) (*)))))
    (%call-with-sha256-context (lambda (ctx) (%update ctx octets (length octets))))))

(defun file-sha256 (path &key (block-size (* 1024 1024)))
  "The SHA-256 digest of the file at PATH, computed by libcrypto, as two values: 64 lowercase hex
digits, and the number of bytes read. The file is read in blocks of BLOCK-SIZE bytes, so a file of
any size is hashed in fixed memory. The count is the bytes actually read, not the length the file
system reports, so a file that changes while it is read is not mistaken for one that did not.
Signals EVP-UNAVAILABLE when libcrypto cannot be loaded, EVP-FAILED when a call fails, and a file
error when PATH cannot be read."
  (check-type block-size (integer 1))
  (let ((buffer (make-array block-size :element-type '(unsigned-byte 8)))
        (total 0))
    (with-open-file (in path :element-type '(unsigned-byte 8))
      (values (%call-with-sha256-context
               (lambda (ctx)
                 (loop for n = (read-sequence buffer in)
                       while (plusp n)
                       do (%update ctx buffer n)
                          (incf total n))))
              total))))

(defun fips-enabled-p ()
  "True when libcrypto's default properties ask for the FIPS provider, as they do on a host in
FIPS mode. A digest computed here is then computed by the FIPS provider, or EVP_MD_fetch fails.
Signals EVP-UNAVAILABLE when libcrypto cannot be loaded."
  (= 1 (%call "EVP_default_properties_is_fips_enabled" :int :pointer (cffi:null-pointer))))

(defun libcrypto-version ()
  "The loaded libcrypto's version text, such as \"OpenSSL 3.0.13 30 Jan 2024\"."
  (%call "OpenSSL_version" :string :int 0))
