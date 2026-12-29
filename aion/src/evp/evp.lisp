;;;; evp.lisp --- SHA-256 and signature checks through libcrypto's EVP interface (#1458, #1463).
;;;;
;;;; Every C function is looked up in the loaded libcrypto's own handle on its first call, rather
;;;; than linked by DEFCFUN when this file loads. That way this system loads on a machine without
;;;; libcrypto. When an image starts, %FORGET-LIBRARY drops the addresses and which library was
;;;; loaded, so a saved image loads libcrypto again on its first call, from AION_LIBCRYPTO or the
;;;; platform's list, and keeps no address from the machine that saved it. aion/random/openssl loads libcrypto and looks its functions
;;;; up through this file too, so a process has one libcrypto and one answer to FIPS-ENABLED-P
;;;; (#1535).
;;;;
;;;; The calls, all present in OpenSSL 3.0 and later:
;;;;   EVP_MD *EVP_MD_fetch(OSSL_LIB_CTX *ctx, const char *algorithm, const char *properties);
;;;;   void EVP_MD_free(EVP_MD *md);
;;;;   EVP_MD_CTX *EVP_MD_CTX_new(void);
;;;;   void EVP_MD_CTX_free(EVP_MD_CTX *ctx);
;;;;   int EVP_DigestInit_ex2(EVP_MD_CTX *ctx, const EVP_MD *type, const OSSL_PARAM params[]);
;;;;   int EVP_DigestUpdate(EVP_MD_CTX *ctx, const void *d, size_t cnt);
;;;;   int EVP_DigestFinal_ex(EVP_MD_CTX *ctx, unsigned char *md, unsigned int *s);
;;;;   EVP_PKEY *d2i_PUBKEY(EVP_PKEY **a, const unsigned char **pp, long length);
;;;;   void EVP_PKEY_free(EVP_PKEY *key);
;;;;   int EVP_DigestVerifyInit_ex(EVP_MD_CTX *ctx, EVP_PKEY_CTX **pctx, const char *mdname,
;;;;                               OSSL_LIB_CTX *libctx, const char *props, EVP_PKEY *pkey,
;;;;                               const OSSL_PARAM params[]);
;;;;   int EVP_DigestVerify(EVP_MD_CTX *ctx, const unsigned char *sig, size_t siglen,
;;;;                        const unsigned char *tbs, size_t tbslen);
;;;;   void ERR_clear_error(void);
;;;;   int EVP_default_properties_is_fips_enabled(OSSL_LIB_CTX *libctx);
;;;;   unsigned long ERR_get_error(void);
;;;;   void ERR_error_string_n(unsigned long e, char *buf, size_t len);
;;;;   const char *OpenSSL_version(int type);       ; OPENSSL_VERSION is 0
;;;; Each int-returning EVP call returns 1 on success. EVP_DigestVerify returns 0 for a signature
;;;; that does not match, and a negative number for an error.

(in-package #:aion/evp)

;;; --- conditions ---------------------------------------------------------------------------

(define-condition evp-unavailable (error)
  ((reason :initarg :reason :reader evp-unavailable-reason))
  (:report (lambda (c s)
             (format s "aion/evp: the system's OpenSSL 3 libcrypto could not be loaded, so no digest or signature check is done: ~A"
                     (evp-unavailable-reason c))))
  (:documentation "Signalled when libcrypto cannot be loaded, or does not define a function this
system calls, such as EVP_MD_fetch in a library older than OpenSSL 3. REASON says which. There is
no fallback to code outside OpenSSL."))

(define-condition evp-failed (error)
  ((call :initarg :call :reader evp-failed-call)
   (detail :initarg :detail :initform nil :reader evp-failed-detail))
  (:report (lambda (c s)
             (format s "aion/evp: ~A failed~@[: ~A~]" (evp-failed-call c) (evp-failed-detail c))))
  (:documentation "Signalled when a libcrypto call reports failure. CALL names the C function.
DETAIL is OpenSSL's error string for it, when OpenSSL queued one. On a host in FIPS mode,
EVP_MD_fetch fails this way when the FIPS provider is not available."))

(define-condition key-refused (error)
  ((reason :initarg :reason :reader key-refused-reason))
  (:report (lambda (c s) (format s "aion/evp: the public key is refused: ~A" (key-refused-reason c))))
  (:documentation "Signalled by VERIFY-RS256 and VERIFY-ES256 for a public key no signature should
be checked with. REASON says why. It is about the key, not the signature: a signature that does not
match gives NIL."))

;;; --- loading ---------------------------------------------------------------------------

(defparameter *libcrypto-candidates*
  #+linux '("libcrypto.so.3" "libcrypto.so.4")
  #+darwin '("/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"
             "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib")
  #+(or win32 windows) '("libcrypto-3-x64.dll" "libcrypto-3.dll")
  #-(or linux darwin win32 windows) '()
  "The libcrypto files tried, in order, on this platform, when neither LOAD-LIBCRYPTO's argument nor
AION_LIBCRYPTO names one. See the package documentation for why macOS lists only absolute paths.")

(defvar *loaded* nil
  "The CFFI library object for the libcrypto this image loaded, or NIL before the first success.")

(defvar *loaded-path* nil
  "The file *LOADED* was loaded from, as a string. Set together with *LOADED*.")

(defvar *load-lock* (sb-thread:make-mutex :name "aion/evp load"))

(defvar *addresses* (make-hash-table :test 'equal :synchronized t)
  "Each C function's address in *LOADED*, as an integer, or :ABSENT when that library does not
define it, keyed by name. Filled as functions are first called, and emptied by %FORGET-LIBRARY
when an image starts.")

(defun %forget-library ()
  "Forget the libcrypto loaded before this image was saved, and every address looked up in it. Run
when an image starts. An address kept from before the save would call into whatever is at that
address now. The library is forgotten too, so that the first call in the new process loads
libcrypto as a fresh process does: from AION_LIBCRYPTO when it is set, which can name a different
file on the machine the image runs on, or else from *LIBCRYPTO-CANDIDATES*. Keeping the saved
library would hash with the build machine's file while AION_LIBCRYPTO named another (#1541's
review)."
  (setf *loaded* nil
        *loaded-path* nil)
  (clrhash *addresses*))

(pushnew '%forget-library sb-ext:*init-hooks*)

(defun %sb-alien (name)
  "The SB-ALIEN internal NAME, looked up when called and never written as a symbol: a Windows
SBCL has no SB-ALIEN::DLSYM, and reading the symbol would fail there (aion/libgit's %SB-ALIEN)."
  (or (find-symbol name "SB-ALIEN")
      (error "aion/evp: this SBCL has no SB-ALIEN::~A, which the library lookup needs" name)))

(defun %address-in-library (path name)
  "The address of NAME in the shared library loaded from PATH itself, as an integer, or NIL. It asks
that library's own handle (dlsym, or GetProcAddress on Windows), as aion/libgit's
%ADDRESS-IN-LIBRARY does. CFFI:FOREIGN-SYMBOL-POINTER is not used, because on SBCL it ignores its
:LIBRARY argument and searches every library in the process: with libssl loaded, it finds SSL_new
when asked for it in libcrypto, and with a second OpenSSL loaded, for example by cl+ssl, a function
could come from that one (#1487's review, #1535)."
  (let* ((truename (ignore-errors (truename path)))
         (namestring-of (%sb-alien "SHARED-OBJECT-NAMESTRING"))
         (object (find-if (lambda (o)
                            (let ((file (ignore-errors (truename (funcall namestring-of o)))))
                              (if truename
                                  (equal file truename)
                                  (equal (funcall namestring-of o) path))))
                          (symbol-value (%sb-alien "*SHARED-OBJECTS*"))))
         (raw (and object (funcall (%sb-alien "SHARED-OBJECT-HANDLE") object)))
         (handle (if (integerp raw) (sb-sys:int-sap raw) raw))
         (address (and handle
                       #+windows (cffi:foreign-funcall "GetProcAddress" :pointer handle
                                                       :string name :pointer)
                       #-windows (funcall (%sb-alien "DLSYM") handle name))))
    (and address (not (zerop (sb-sys:sap-int address))) (sb-sys:sap-int address))))

(defun %library-path (library)
  (let ((path (cffi:foreign-library-pathname library)))
    (if (pathnamep path) (namestring path) path)))

(defun %handle-if-loaded (name)
  "The handle of the shared library NAME as the process has it loaded, as an integer, or NIL when
that file is not loaded. It never loads the file. Two spellings of one file, such as a bare name
and the path it was found at, or a link and its target, give the same handle, because the system's
loader decides which file each names. It uses dlopen with RTLD_NOLOAD, or GetModuleHandleA on
Windows. On another system it returns NIL."
  #+windows
  (let ((handle (cffi:foreign-funcall "GetModuleHandleA" :string name :pointer)))
    (unless (cffi:null-pointer-p handle) (cffi:pointer-address handle)))
  #+(and (not windows) (or linux darwin))
  (let ((handle (cffi:foreign-funcall "dlopen" :string name
                                      ;; RTLD_LAZY | RTLD_NOLOAD
                                      :int #+linux #x5 #+darwin #x11
                                      :pointer)))
    (unless (cffi:null-pointer-p handle)
      ;; RTLD_NOLOAD still counts a reference, so give it back. The library stays loaded, and the
      ;; handle stays its identity.
      (prog1 (cffi:pointer-address handle)
        (cffi:foreign-funcall "dlclose" :pointer handle :int))))
  #-(or windows linux darwin)
  (progn name nil))

(defun %open-libcrypto (candidates)
  "Load the first of CANDIDATES that loads and defines EVP_MD_fetch. Return its library object and
the path it was loaded from, or signal EVP-UNAVAILABLE saying what was tried. A candidate that does
not qualify is closed again only when this call loaded it: one that was already loaded, for example
by cl+ssl, is left as it was, because closing it would remove that library's entry too."
  (let ((reasons '()))
    (dolist (name candidates)
      (handler-case
          (let* ((already-loaded (%handle-if-loaded name))
                 (library (cffi:load-foreign-library name))
                 (path (%library-path library)))
            (if (%address-in-library path "EVP_MD_fetch")
                (return-from %open-libcrypto (values library path))
                (progn (unless already-loaded
                         (cffi:close-foreign-library library))
                       (push (format nil "~A does not define EVP_MD_fetch" name) reasons))))
        (cffi:load-foreign-library-error (e)
          (declare (ignore e))
          (push (format nil "~A was not found" name) reasons))))
    (error 'evp-unavailable
           :reason (if candidates
                       (format nil "~{~A~^; ~}" (nreverse reasons))
                       "no libcrypto is known for this platform"))))

(defun %named (library)
  "LIBRARY when it is a non-empty string, else AION_LIBCRYPTO when that is set and non-empty, else
NIL."
  (flet ((named (s) (and (stringp s) (plusp (length s)) s)))
    (or (named library) (named (uiop:getenv "AION_LIBCRYPTO")))))

(defun %same-file-p (a b)
  (let ((ta (ignore-errors (truename a)))
        (tb (ignore-errors (truename b))))
    (if (and ta tb) (equal ta tb) (equal a b))))

(defun %same-library-p (named)
  "True when NAMED names the libcrypto file that is loaded, however either is spelled. The two are
compared by the handle the system's loader gives each, so a bare name the loader searched for and
the full path of the same file are the same library, and a copy of the file elsewhere is not. When
the loaded library's handle cannot be found, the two are compared as files."
  (let ((loaded (%handle-if-loaded *loaded-path*)))
    (if loaded
        (eql loaded (%handle-if-loaded named))
        (%same-file-p named *loaded-path*))))

(defun load-libcrypto (&optional library)
  "Load the libcrypto this process uses for every call made through aion/evp and
aion/random/openssl, if it is not loaded, and return the path it was loaded from.

LIBRARY, or else the environment variable AION_LIBCRYPTO, names the one file to load; when it is
set, no other file is tried. Otherwise the files in *LIBCRYPTO-CANDIDATES* are tried in order. The
file must define EVP_MD_fetch, so it must be OpenSSL 3 or later.

One process loads one libcrypto. When one is loaded and LIBRARY or AION_LIBCRYPTO names a different
file, this signals EVP-UNAVAILABLE rather than load a second, so that the FIPS answer and every
call come from the same library. The two are compared as loaded libraries, so another spelling of
the loaded file, such as its full path when it was found by a bare name, is accepted. It also
signals EVP-UNAVAILABLE when nothing could be loaded. A failure is not remembered, so a library
installed later is found by the next call. An image saved after a load forgets it when it starts,
and loads again on its first call."
  (let ((named (%named library)))
    (flet ((check-loaded ()
             (when (and named (not (%same-library-p named)))
               (error 'evp-unavailable
                      :reason (format nil "libcrypto is already loaded from ~A, and this process does not load a second one from ~A" *loaded-path* named)))
             *loaded-path*))
      (if *loaded*
          (check-loaded)
          (sb-thread:with-mutex (*load-lock*)
            (if *loaded*
                (check-loaded)
                (multiple-value-bind (loaded path)
                    (%open-libcrypto (if named (list named) *libcrypto-candidates*))
                  (clrhash *addresses*)
                  (setf *loaded-path* path
                        *loaded* loaded)
                  path)))))))

(defun %libcrypto ()
  "The loaded libcrypto, loading it on the first call."
  (or *loaded* (progn (load-libcrypto) *loaded*)))

(defun libcrypto-function (name)
  "The address of the C function NAME in the libcrypto LOAD-LIBCRYPTO loaded, as a CFFI pointer,
or NIL when no libcrypto is loaded yet or the loaded one does not define NAME. It looks only in
that file, never in another library loaded in the process, and does not load libcrypto."
  (when *loaded*
    (let ((address (or (gethash name *addresses*)
                       (setf (gethash name *addresses*)
                             (or (%address-in-library *loaded-path* name) :absent)))))
      (and (integerp address) (cffi:make-pointer address)))))

(defun %fn (name)
  "The address of libcrypto's C function NAME, loading libcrypto on the first call."
  (%libcrypto)
  (or (libcrypto-function name)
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

;;; --- signatures (#1505) -------------------------------------------------------------------
;;;
;;; The key comes as the octets a JSON Web Key carries. It is written as a DER SubjectPublicKeyInfo
;;; (RFC 5280, section 4.1) and read by d2i_PUBKEY, which every OpenSSL 3 has and which needs no
;;; OSSL_PARAM structures. d2i_PUBKEY checks that an EC point is on its curve.

(defun %octets-of (octets)
  (coerce octets '(simple-array (unsigned-byte 8) (*))))

(defun %der (tag &rest contents)
  "The DER element with TAG whose content is CONTENTS, octet vectors, one after another."
  (let* ((content (apply #'concatenate '(vector (unsigned-byte 8)) contents))
         (n (length content)))
    (concatenate '(vector (unsigned-byte 8))
                 (list tag)
                 (if (< n 128)
                     (list n)
                     (let ((size (ceiling (integer-length n) 8)))
                       (cons (logior #x80 size)
                             (loop for i from (1- size) downto 0 collect (ldb (byte 8 (* 8 i)) n)))))
                 content)))

(defun %without-leading-zeros (octets)
  (subseq octets (or (position 0 octets :test-not #'eql) (length octets))))

(defun %der-unsigned (octets)
  "The DER INTEGER for the unsigned big-endian number OCTETS. DER integers are signed, so one whose
first bit is 1 gets a zero octet in front, and no other leading zeros are allowed."
  (let ((digits (%without-leading-zeros octets)))
    (%der #x02 (if (or (zerop (length digits)) (logbitp 7 (aref digits 0))) #(0) #()) digits)))

(defparameter +rsa-algorithm+
  ;; SEQUENCE { OID 1.2.840.113549.1.1.1 rsaEncryption, NULL }
  (%der #x30 #(#x06 #x09 #x2a #x86 #x48 #x86 #xf7 #x0d #x01 #x01 #x01) #(#x05 #x00)))

(defparameter +p256-algorithm+
  ;; SEQUENCE { OID 1.2.840.10045.2.1 ecPublicKey, OID 1.2.840.10045.3.1.7 prime256v1 }
  (%der #x30 #(#x06 #x07 #x2a #x86 #x48 #xce #x3d #x02 #x01)
        #(#x06 #x08 #x2a #x86 #x48 #xce #x3d #x03 #x01 #x07)))

(defun %public-key-info (algorithm key)
  "The SubjectPublicKeyInfo for KEY, octets, under ALGORITHM. The 0 is the BIT STRING's count of
unused bits."
  (%der #x30 algorithm (%der #x03 #(0) key)))

(defun %call-with-public-key (der function)
  "Call FUNCTION with the EVP_PKEY read from DER, a SubjectPublicKeyInfo, and free it on every
exit. Signals KEY-REFUSED when OpenSSL does not accept the key."
  (let ((der (%octets-of der)))
    (cffi:with-pointer-to-vector-data (data der)
      (let ((key (cffi:with-foreign-object (position :pointer)
                   (setf (cffi:mem-ref position :pointer) data)
                   (%call "d2i_PUBKEY" :pointer :pointer (cffi:null-pointer)
                                                :pointer position :long (length der)))))
        (when (cffi:null-pointer-p key)
          (error 'key-refused :reason (or (%openssl-error) "OpenSSL does not accept it")))
        (unwind-protect (funcall function key)
          (%call "EVP_PKEY_free" :void :pointer key))))))

(defun %verify-sha256 (der message signature)
  "Whether SIGNATURE, in the form OpenSSL takes, is the signature of MESSAGE's SHA-256 digest by
the key in DER. T or NIL."
  (let ((message (%octets-of message)) (signature (%octets-of signature)))
    (%call-with-public-key
     der
     (lambda (key)
       (let ((ctx (%call "EVP_MD_CTX_new" :pointer)))
         (when (cffi:null-pointer-p ctx)
           (error 'evp-failed :call "EVP_MD_CTX_new" :detail (%openssl-error)))
         (unwind-protect
              (progn
                (%check "EVP_DigestVerifyInit_ex"
                        (%call "EVP_DigestVerifyInit_ex" :int
                               :pointer ctx :pointer (cffi:null-pointer) :string "SHA256"
                               :pointer (cffi:null-pointer) :pointer (cffi:null-pointer)
                               :pointer key :pointer (cffi:null-pointer)))
                (let ((result (cffi:with-pointer-to-vector-data (s signature)
                                (cffi:with-pointer-to-vector-data (m message)
                                  (%call "EVP_DigestVerify" :int
                                         :pointer ctx :pointer s :size (length signature)
                                         :pointer m :size (length message))))))
                  (case result
                    (1 t)
                    ;; OpenSSL queues an error for some signatures that do not match. It is dropped
                    ;; here, or the next failure on this thread would be reported with its text.
                    (0 (%call "ERR_clear_error" :void) nil)
                    (t (error 'evp-failed :call "EVP_DigestVerify" :detail (%openssl-error))))))
           (%call "EVP_MD_CTX_free" :void :pointer ctx)))))))

(defconstant +minimum-rsa-bits+ 2048)

(defun %bits (octets)
  "The number of bits in the unsigned big-endian number OCTETS."
  (let ((digits (%without-leading-zeros octets)))
    (if (zerop (length digits))
        0
        (+ (* 8 (1- (length digits))) (integer-length (aref digits 0))))))

(defun verify-rs256 (message signature &key n e)
  "Whether SIGNATURE is the RS256 signature of MESSAGE by the RSA public key N and E: RSASSA-PKCS1-v1_5
with SHA-256 (RFC 7518, section 3.3), checked by libcrypto. T when it is and NIL when it is not.

All four are vectors of octets. N and E are the modulus and the exponent as big-endian numbers, which
is what a JSON Web Key's n and e hold once decoded from base64url. For a JSON Web Signature, MESSAGE
is the ASCII text of its first two parts with the dot between them.

Signals KEY-REFUSED for a key that no signature should be checked with: a modulus shorter than 2048
bits, an exponent that is even or 1, or one OpenSSL does not accept. With the exponent 1 anyone can
write a matching signature. Signals EVP-UNAVAILABLE when libcrypto cannot be loaded and EVP-FAILED
when the check could not be made, as on a FIPS host whose provider refuses the key."
  (let ((n (%octets-of n)) (e (%octets-of e)))
    (when (< (%bits n) +minimum-rsa-bits+)
      (error 'key-refused :reason (format nil "its modulus has ~D bits, fewer than ~D"
                                          (%bits n) +minimum-rsa-bits+)))
    (unless (and (> (%bits e) 1) (oddp (aref e (1- (length e)))))
      (error 'key-refused :reason "its exponent is not an odd number of at least 3"))
    ;; A signature is exactly as long as the modulus (RFC 8017, section 8.2.2, step 1).
    (and (= (length signature) (ceiling (%bits n) 8))
         (%verify-sha256 (%public-key-info +rsa-algorithm+
                                           (%der #x30 (%der-unsigned n) (%der-unsigned e)))
                         message signature))))

(defun verify-es256 (message signature &key x y)
  "Whether SIGNATURE is the ES256 signature of MESSAGE by the public key at the point X and Y: ECDSA on
P-256 with SHA-256 (RFC 7518, section 3.4), checked by libcrypto. T when it is and NIL when it is not.

All four are vectors of octets. SIGNATURE is r and s, 32 octets each, one after the other, as a JSON
Web Signature carries it, and not the DER form OpenSSL's own tools write. X and Y are 32 octets each,
which is what a JSON Web Key's x and y hold once decoded from base64url.

Signals KEY-REFUSED when X or Y is not 32 octets, or the point is not on the curve; EVP-UNAVAILABLE
when libcrypto cannot be loaded; and EVP-FAILED when the check could not be made."
  (let ((x (%octets-of x)) (y (%octets-of y)) (signature (%octets-of signature)))
    (unless (= 32 (length x) (length y))
      (error 'key-refused :reason "its x and y are not 32 octets each"))
    (let ((der (%public-key-info +p256-algorithm+
                                 (concatenate '(vector (unsigned-byte 8)) #(4) x y))))
      (and (= 64 (length signature))
           (%verify-sha256 der message
                           (%der #x30 (%der-unsigned (subseq signature 0 32))
                                 (%der-unsigned (subseq signature 32))))))))

(defun fips-enabled-p ()
  "True when libcrypto's default properties ask for the FIPS provider, as they do on a host in
FIPS mode. A digest computed here is then computed by the FIPS provider, or EVP_MD_fetch fails.
Signals EVP-UNAVAILABLE when libcrypto cannot be loaded."
  (= 1 (%call "EVP_default_properties_is_fips_enabled" :int :pointer (cffi:null-pointer))))

(defun libcrypto-version ()
  "The loaded libcrypto's version text, such as \"OpenSSL 3.0.13 30 Jan 2024\"."
  (%call "OpenSSL_version" :string :int 0))
