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
;;;; THE LIBRARY IS LOADED BY THE CALL, NOT WHEN THIS FILE LOADS, so this system loads on a
;;;; machine without libcrypto. AION_LIBCRYPTO, or the :LIBRARY argument, names the file to load.
;;;; Otherwise it is libcrypto.so.3 on Linux and libcrypto-3-x64.dll on Windows. On macOS only
;;;; Homebrew's openssl@3 is tried, by absolute path: the unversioned libcrypto.dylib that macOS
;;;; carries aborts the process when a program loads it.
;;;;
;;;; EVERY C FUNCTION IS LOOKED UP IN THE LIBRARY THIS CODE LOADED (#1487's review). On SBCL,
;;;; CFFI:FOREIGN-SYMBOL-POINTER searches every library loaded in the process, so with another
;;;; OpenSSL already loaded, for example by cl+ssl, RAND_bytes could be found in that one and not
;;;; in the file :LIBRARY or AION_LIBCRYPTO named, and with two versions the FIPS check and
;;;; RAND_bytes could come from different libraries. LOAD-LIBCRYPTO asks the loaded file's own
;;;; handle for each function (dlsym, or GetProcAddress on Windows), as aion/libgit's
;;;; %ADDRESS-IN-LIBRARY does, and keeps the addresses.
;;;;
;;;; NO ADDRESS IS KEPT ACROSS A SAVED IMAGE (#1487's review). An image saved with
;;;; SAVE-LISP-AND-DIE after LOAD-LIBCRYPTO reopens libcrypto when it starts, usually at another
;;;; address, so an address kept from before the save would call into whatever is there now.
;;;; %FORGET-ADDRESSES, in SB-EXT:*INIT-HOOKS*, drops them when an image starts, and the next call
;;;; looks each one up again in the library at the path LOAD-LIBCRYPTO recorded. aion/evp keeps no
;;;; address at all, and aion/retry resets its random state the same way.

(cl:defpackage #:aion/random/openssl
  (:use #:cl)
  (:local-nicknames (#:rnd #:aion/random))
  (:documentation "OpenSSL's RAND_bytes as the source of aion/random, for FIPS deployments (#1484).")
  (:export #:use-openssl-random #:load-libcrypto #:openssl-random-octets
           #:openssl-fips-enabled-p))

(in-package #:aion/random/openssl)

(cffi:define-foreign-library libcrypto
  (:linux (:or "libcrypto.so.3" "libcrypto.so"))
  (:darwin (:or "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"
                "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib"))
  (:windows (:or "libcrypto-3-x64.dll" "libcrypto-3.dll")))

(defvar *libcrypto* nil
  "The library LOAD-LIBCRYPTO loaded, or NIL before it has succeeded.")

(defparameter *entry-points*
  '("RAND_bytes" "ERR_get_error" "ERR_error_string_n" "EVP_default_properties_is_fips_enabled")
  "The C functions this file calls. Only RAND_bytes is required; the others may be absent from an
older OpenSSL, and the code that uses them says so.")

(defvar *libcrypto-path* nil
  "The file *LIBCRYPTO* was loaded from, as a string. Set by LOAD-LIBCRYPTO together with
*LIBCRYPTO*, and used to look the addresses up again after an image starts.")

(defvar *addresses* nil
  "An alist from each name in *ENTRY-POINTS* to its address in *LIBCRYPTO*, as an integer, or NIL
when that library does not define it. NIL as a whole until the addresses have been looked up in
this process: LOAD-LIBCRYPTO sets it, and %FORGET-ADDRESSES clears it when an image starts.")

(defun %forget-addresses ()
  "Drop the addresses looked up before this image was saved, so the next call looks them up in the
library as it is loaded now. Run when an image starts."
  (setf *addresses* nil))

(pushnew '%forget-addresses sb-ext:*init-hooks*)

(defun %sb-alien (name)
  "The SB-ALIEN internal NAME, looked up when called and never written as a symbol: a Windows
SBCL has no SB-ALIEN::DLSYM, and reading the symbol would fail there (aion/libgit's %SB-ALIEN)."
  (or (find-symbol name "SB-ALIEN")
      (error "aion/random/openssl: this SBCL has no SB-ALIEN::~A, which the library lookup needs" name)))

(defun %address-in-library (path name)
  "The address of NAME in the shared library loaded from PATH itself, as an integer, or NIL. Asks
that library's own handle, not the whole process (aion/libgit's %ADDRESS-IN-LIBRARY)."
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

(defun %look-up-addresses (path)
  "The alist *ADDRESSES* holds, for the library loaded from PATH."
  (mapcar (lambda (name) (cons name (%address-in-library path name))) *entry-points*))

(defun load-libcrypto (&optional (library (uiop:getenv "AION_LIBCRYPTO")))
  "Load libcrypto if it is not loaded. LIBRARY, when it is a non-empty string, is the file to load;
otherwise the names in this file's header are tried. Returns T, or NIL and a string saying why it
could not be loaded. A failure is not remembered, so a library installed later is found by the
next call."
  (if *libcrypto*
      t
      (handler-case
          (let* ((loaded (if (and library (plusp (length library)))
                             (cffi:load-foreign-library library)
                             (cffi:load-foreign-library 'libcrypto)))
                 (path (cffi:foreign-library-pathname loaded))
                 (path (if (pathnamep path) (namestring path) path))
                 (addresses (%look-up-addresses path)))
            (if (cdr (assoc "RAND_bytes" addresses :test #'string=))
                (progn (setf *addresses* addresses
                             *libcrypto-path* path
                             *libcrypto* loaded)
                       t)
                (values nil (format nil "~A was loaded, but RAND_bytes could not be found in it" path))))
        (cffi:load-foreign-library-error (e)
          (values nil (princ-to-string e))))))

(defun %symbol (name)
  "NAME's address in the libcrypto LOAD-LIBCRYPTO loaded, as a pointer, or NIL when that library is
not loaded or does not define NAME."
  (let ((address (and *libcrypto*
                       (cdr (assoc name (or *addresses*
                                            (setf *addresses* (%look-up-addresses *libcrypto-path*)))
                                   :test #'string=)))))
    (and address (cffi:make-pointer address))))

(defun %call-rand-bytes (buffer n)
  "Call RAND_bytes(BUFFER, N) and return its result: 1 on success, 0 or -1 on failure."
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
  "True when the loaded OpenSSL's default library context fetches from the FIPS provider, as
EVP_default_properties_is_fips_enabled reports it. On a RHEL 9 host in FIPS mode this is true.
Returns NIL and a reason when libcrypto is not loaded or has no such function (before 3.0)."
  (let ((f (%symbol "EVP_default_properties_is_fips_enabled")))
    (cond ((not *libcrypto*) (values nil "libcrypto is not loaded"))
          ((null f) (values nil "this OpenSSL has no EVP_default_properties_is_fips_enabled; it is older than 3.0"))
          (t (/= 0 (cffi:foreign-funcall-pointer f () :pointer (cffi:null-pointer) :int))))))

(defun use-openssl-random (&key (library (uiop:getenv "AION_LIBCRYPTO")) require-fips)
  "Make aion/random draw every octet from OpenSSL's RAND_bytes. LIBRARY names the libcrypto file
to load, as for LOAD-LIBCRYPTO. With REQUIRE-FIPS true, it also refuses unless
OPENSSL-FIPS-ENABLED-P is true.

It loads libcrypto and draws 16 octets before switching, so a library that cannot be loaded or a
RAND_bytes that fails is found here, at start, and not at the first secret. On any of these it
signals AION/RANDOM:RANDOM-SOURCE-FAILED and leaves the current source in place. Returns :OPENSSL."
  (multiple-value-bind (loaded reason) (load-libcrypto library)
    (unless loaded
      (error 'rnd:random-source-failed :source :openssl
                                       :reason (format nil "libcrypto could not be loaded: ~A" reason))))
  (when require-fips
    (multiple-value-bind (fips reason) (openssl-fips-enabled-p)
      (unless fips
        (error 'rnd:random-source-failed
               :source :openssl
               :reason (format nil "FIPS was required and OpenSSL is not in FIPS mode~@[: ~A~]" reason)))))
  (openssl-random-octets 16)
  (rnd:use-random-source :openssl #'openssl-random-octets))
