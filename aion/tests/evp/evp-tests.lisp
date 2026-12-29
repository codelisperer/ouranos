;;;; evp-tests.lisp --- aion/evp: SHA-256 computed by the system's libcrypto (#1458).
;;;;
;;;; The digests are checked two ways: against the published SHA-256 test vectors (FIPS 180-2,
;;;; appendix B), and against Ironclad, a second implementation that shares no code with OpenSSL.
;;;; Ironclad is used here only as that check, never by aion/evp.
;;;;
;;;; libcrypto is required on Linux, where the offline service runs, so there a missing library
;;;; fails the suite. On macOS and Windows a missing library skips the tests that need it, saying so.

(cl:defpackage #:aion/evp/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:evp #:aion/evp))
  (:export #:run-tests))

(in-package #:aion/evp/tests)

(def-suite evp :description "aion/evp: SHA-256 through libcrypto's EVP interface (#1458).")
(in-suite evp)

(defun run-tests () (run! 'evp))

(defun %available-p ()
  "True when libcrypto loads. On Linux the suite requires it, so this is checked by a test there."
  (handler-case (progn (evp:libcrypto-version) t)
    (evp:evp-unavailable () nil)))

(defmacro with-libcrypto (&body body)
  "Run BODY when libcrypto loads. Otherwise skip it, except on Linux, where the suite requires it."
  `(if (or (%available-p) (member :linux *features*))
       (progn ,@body)
       (skip "libcrypto (OpenSSL 3) is not installed on this host")))

(defun %octets (string)
  (map '(vector (unsigned-byte 8)) #'char-code string))

(defun %ironclad-sha256 (octets)
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (coerce octets '(simple-array (unsigned-byte 8) (*))))))

(defvar *vectors*
  `(("" "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    ("abc" "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
     "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    (,(make-string 1000000 :initial-element #\a)
     "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"))
  "SHA-256 test vectors from FIPS 180-2, appendix B, and the empty string.")

(test libcrypto-loads-on-linux
  "On Linux the offline service needs libcrypto, so the suite fails rather than skips without it."
  (if (member :linux *features*)
      (is-true (%available-p) "libcrypto.so.3 or libcrypto.so.4 loads")
      (if (%available-p)
          (pass)
          (skip "libcrypto (OpenSSL 3) is not installed on this host"))))

(test sha256-matches-the-published-vectors
  (with-libcrypto
    (loop for (input expected) in *vectors*
          do (is (equal expected (evp:sha256 (%octets input)))
                 "a message of ~D bytes" (length input)))))

(test sha256-agrees-with-a-second-implementation
  "Messages of lengths around SHA-256's 64-byte block, where padding is easiest to get wrong."
  (with-libcrypto
    (dolist (n '(1 55 56 63 64 65 119 120 127 128 1000))
      (let ((octets (make-array n :element-type '(unsigned-byte 8))))
        (dotimes (i n) (setf (aref octets i) (mod (* 31 (1+ i)) 256)))
        (is (equal (%ironclad-sha256 octets) (evp:sha256 octets)) "~D bytes" n)))))

(defun %write-file (octets)
  "A new file in a fresh directory, holding OCTETS. Returns its path."
  (let* ((dir (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "aion-evp-~36R/" (random (expt 36 10) (make-random-state t)))
                                (uiop:temporary-directory))))
         (path (merge-pathnames "model.bin" dir)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :element-type '(unsigned-byte 8))
      (write-sequence octets out))
    path))

(test file-sha256-hashes-a-file-in-blocks-and-counts-what-it-read
  "A file of 1,000,000 bytes, read in blocks of 4096 bytes and of 1 MiB: the digest is the published
vector for that message and equals SHA256 of the same bytes, and the count is the file's length.
An empty file gives the empty message's digest and a count of 0."
  (with-libcrypto
    (destructuring-bind (input expected) (fourth *vectors*)
      (let ((path (%write-file (%octets input))))
        (unwind-protect
             (dolist (block-size (list 4096 (* 1024 1024)))
               (multiple-value-bind (digest count) (evp:file-sha256 path :block-size block-size)
                 (is (equal expected digest) "block size ~D" block-size)
                 (is (= 1000000 count) "block size ~D: read ~D bytes" block-size count)))
          (uiop:delete-directory-tree (uiop:pathname-directory-pathname path) :validate t))))
    (let ((path (%write-file (make-array 0 :element-type '(unsigned-byte 8)))))
      (unwind-protect
           (multiple-value-bind (digest count) (evp:file-sha256 path)
             (is (equal (first (rest (first *vectors*))) digest))
             (is (= 0 count)))
        (uiop:delete-directory-tree (uiop:pathname-directory-pathname path) :validate t)))))

(test file-sha256-differs-when-one-byte-differs
  "Two files of 10,000 bytes that differ in their last byte have different digests, each equal to
Ironclad's for the same bytes."
  (with-libcrypto
    (let* ((a (make-array 10000 :element-type '(unsigned-byte 8) :initial-element 7))
           (b (copy-seq a)))
      (setf (aref b 9999) 8)
      (let ((path-a (%write-file a)) (path-b (%write-file b)))
        (unwind-protect
             (let ((digest-a (evp:file-sha256 path-a :block-size 4096))
                   (digest-b (evp:file-sha256 path-b :block-size 4096)))
               (is (not (equal digest-a digest-b)))
               (is (equal (%ironclad-sha256 a) digest-a))
               (is (equal (%ironclad-sha256 b) digest-b)))
          (dolist (p (list path-a path-b))
            (uiop:delete-directory-tree (uiop:pathname-directory-pathname p) :validate t)))))))

(test a-library-that-cannot-be-loaded-signals-evp-unavailable
  "%OPEN-LIBCRYPTO with names that do not exist signals EVP-UNAVAILABLE naming each one, and with
no names says no libcrypto is known. It never falls back to another hash."
  (handler-case (progn (aion/evp::%open-libcrypto '("libaion-evp-absent.so.9" "libaion-evp-absent-2.so.9"))
                       (fail "no condition"))
    (evp:evp-unavailable (e)
      (let ((reason (evp:evp-unavailable-reason e)))
        (is-true (search "libaion-evp-absent.so.9 was not found" reason) "~A" reason)
        (is-true (search "libaion-evp-absent-2.so.9 was not found" reason) "~A" reason))))
  (handler-case (progn (aion/evp::%open-libcrypto '()) (fail "no condition"))
    (evp:evp-unavailable (e)
      (is (equal "no libcrypto is known for this platform" (evp:evp-unavailable-reason e))))))

(test fips-enabled-p-answers-and-the-version-is-openssl-3-or-later
  "FIPS-ENABLED-P returns a boolean. The version text names OpenSSL 3 or later, the first with
EVP_MD_fetch. This host's answers are printed, so a gate log records them."
  (with-libcrypto
    (let ((fips (evp:fips-enabled-p))
          (version (evp:libcrypto-version)))
      (format t "~&  aion/evp: ~A, FIPS properties ~:[off~;on~]~%" version fips)
      (is (member fips '(t nil)))
      (is-true (and (stringp version) (search "OpenSSL " version)
                    (let ((major (parse-integer version :start 8 :junk-allowed t)))
                      (and major (>= major 3))))
               "~S" version))))

;;; --- one libcrypto, looked up in its own handle (#1535) -----------------------------------

(defun %libssl-beside (libcrypto-path)
  "The libssl file that belongs to the libcrypto at LIBCRYPTO-PATH: the same name with libssl for
libcrypto, such as libssl.so.3 for libcrypto.so.3."
  (let ((at (search "libcrypto" libcrypto-path :from-end t)))
    (and at (concatenate 'string (subseq libcrypto-path 0 at) "libssl"
                         (subseq libcrypto-path (+ at (length "libcrypto")))))))

(test functions-are-looked-up-in-the-loaded-libcrypto-and-not-in-the-rest-of-the-process
  "With libssl loaded beside libcrypto, LIBCRYPTO-FUNCTION finds EVP_MD_fetch, which libcrypto
defines, and not SSL_new, which only libssl defines. Control: CFFI:FOREIGN-SYMBOL-POINTER, asked for
SSL_new with :LIBRARY set to the same libcrypto, finds it, because on SBCL it searches every library
in the process; that is the lookup aion/evp used before #1535. Not checked on Windows, where how
SBCL searches has not been measured."
  (with-libcrypto
    (let* ((path (evp:load-libcrypto))
           (libssl-name (%libssl-beside path))
           (libssl (and libssl-name
                        (handler-case (cffi:load-foreign-library libssl-name)
                          (cffi:load-foreign-library-error () nil)))))
      (cond (libssl
             (is-true (evp:libcrypto-function "EVP_MD_fetch"))
             (is (null (evp:libcrypto-function "SSL_new"))
                 "SSL_new was found in ~A, which does not define it" path)
             #-win32
             (is-true (cffi:foreign-symbol-pointer "SSL_new" :library aion/evp::*loaded*)
                      "control: CFFI's lookup searches the whole process"))
            ((member :linux *features*)
             (fail "~A could not be loaded beside ~A" libssl-name path))
            (t (skip "no libssl beside ~A" path))))))

(test the-named-file-is-the-only-one-tried
  "LOAD-LIBCRYPTO with a file named tries that file and no other: the reason names it alone. A
different file named once a libcrypto is loaded is refused, and naming the loaded file again is
not."
  (let ((aion/evp::*loaded* nil)
        (aion/evp::*loaded-path* nil))
    (handler-case (progn (evp:load-libcrypto "/nonexistent/aion-1535-libcrypto.so.3")
                         (fail "no condition"))
      (evp:evp-unavailable (e)
        (is (equal "/nonexistent/aion-1535-libcrypto.so.3 was not found"
                   (evp:evp-unavailable-reason e))))))
  (with-libcrypto
    (let ((path (evp:load-libcrypto)))
      (is (equal path (evp:load-libcrypto path)))
      (handler-case (progn (evp:load-libcrypto "/nonexistent/aion-1535-libcrypto.so.3")
                           (fail "a second libcrypto was accepted"))
        (evp:evp-unavailable (e)
          (is-true (search "already loaded" (evp:evp-unavailable-reason e))
                   "~A" (evp:evp-unavailable-reason e)))))))

#-win32
(test aion-libcrypto-names-the-file
  "AION_LIBCRYPTO names the file when no argument does, and then no other file is tried."
  (let ((aion/evp::*loaded* nil)
        (aion/evp::*loaded-path* nil)
        (before (uiop:getenv "AION_LIBCRYPTO")))
    (sb-posix:setenv "AION_LIBCRYPTO" "/nonexistent/aion-1535-env-libcrypto.so.3" 1)
    (unwind-protect
         (handler-case (progn (evp:sha256 #(1 2 3)) (fail "no condition"))
           (evp:evp-unavailable (e)
             (is (equal "/nonexistent/aion-1535-env-libcrypto.so.3 was not found"
                        (evp:evp-unavailable-reason e)))))
      (if before
          (sb-posix:setenv "AION_LIBCRYPTO" before 1)
          (sb-posix:unsetenv "AION_LIBCRYPTO")))))

#-win32
(defun %file-defining (pointer)
  "The file of the shared library that holds POINTER, as the system's loader reports it (dladdr), or
NIL."
  (cffi:with-foreign-object (info :pointer 4)
    (and (not (zerop (cffi:foreign-funcall "dladdr" :pointer pointer :pointer info :int)))
         (not (cffi:null-pointer-p (cffi:mem-aref info :pointer 0)))
         (cffi:foreign-string-to-lisp (cffi:mem-aref info :pointer 0)))))

#-win32
(defun %loaded-file ()
  "The file the loaded libcrypto was read from, found from the address of its EVP_MD_fetch, so a bare
name such as libcrypto.so.3 comes back as the full path the loader found."
  (evp:load-libcrypto)
  (%file-defining (evp:libcrypto-function "EVP_MD_fetch")))

#-win32
(defun %copy-of-libcrypto (directory)
  "Copy the loaded libcrypto's file into DIRECTORY and return the copy's path. The copy holds the same
code as the loaded file but is a different file, so loading it gives a second libcrypto."
  (let* ((file (%loaded-file))
         (copy (merge-pathnames (concatenate 'string "aion-copy-" (file-namestring file))
                                directory)))
    (ensure-directories-exist directory)
    (uiop:copy-file file copy)
    (uiop:native-namestring copy)))

(defun %temporary-directory (prefix)
  (uiop:ensure-directory-pathname
   (merge-pathnames (format nil "~A-~D-~D/" prefix (get-universal-time)
                            (random 1000000000 (make-random-state t)))
                    (uiop:temporary-directory))))

#-win32
(test another-spelling-of-the-loaded-file-is-the-same-library
  "LOAD-LIBCRYPTO naming the loaded file by another spelling returns it rather than refuse: by the
full path the loader found, which on Linux differs from the bare name libcrypto.so.3 it was loaded
by, and by a link to it. A copy of the same file is a different library, and is refused. #1541's
review: comparing the spellings as text refused the full path when the bare name was loaded."
  (with-libcrypto
    (let* ((path (evp:load-libcrypto))
           (file (%loaded-file))
           (directory (%temporary-directory "aion-1541-spelling"))
           (link (uiop:native-namestring (merge-pathnames "aion-link-to-libcrypto" directory))))
      (unwind-protect
           (progn
             (ensure-directories-exist directory)
             (sb-posix:symlink file link)
             (is (equal path (evp:load-libcrypto file)) "~A loaded, ~A named" path file)
             (is (equal path (evp:load-libcrypto link)) "~A loaded, a link to it named" path)
             (let ((copy (%copy-of-libcrypto directory)))
               (handler-case (progn (evp:load-libcrypto copy)
                                    (fail "a copy of the file was taken for the loaded library"))
                 (evp:evp-unavailable (e)
                   (is-true (search "already loaded" (evp:evp-unavailable-reason e))
                            "~A" (evp:evp-unavailable-reason e))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

#-win32
(test a-rejected-candidate-that-was-already-loaded-stays-loaded
  "A file that does not qualify as libcrypto, and that something else in the process had loaded, is
left loaded: here zlib, which does not define EVP_MD_fetch, loaded first as another library would
load it. #1541's review: closing it would remove the other user's library. (libssl would not do
here: a lookup in libssl's handle also searches libcrypto, which libssl depends on.)"
  (let* ((name #+darwin "/usr/lib/libz.1.dylib" #-darwin "libz.so.1")
         (zlib (handler-case (cffi:load-foreign-library name)
                 (cffi:load-foreign-library-error () nil))))
    (if (null zlib)
        (skip "~A could not be loaded" name)
        (let ((zlib-path (aion/evp::%library-path zlib)))
          (is-true (aion/evp::%address-in-library zlib-path "zlibVersion") "zlib is loaded")
          (let ((aion/evp::*loaded* nil)
                (aion/evp::*loaded-path* nil))
            (handler-case (progn (evp:load-libcrypto name) (fail "zlib was accepted"))
              (evp:evp-unavailable (e)
                (is-true (search "does not define EVP_MD_fetch" (evp:evp-unavailable-reason e))
                         "~A" (evp:evp-unavailable-reason e)))))
          (is-true (aion/evp::%address-in-library zlib-path "zlibVersion")
                   "zlib is still loaded after it was rejected")))))

(defparameter *image-main*
  "(defun cl-user::image-main ()
  (let ((evp (find-package \"AION/EVP\")))
    (flet ((v (name) (symbol-value (find-symbol name evp)))
           (f (name) (symbol-function (find-symbol name evp))))
      (format t \"~&CACHED ~A~%\" (gethash \"EVP_MD_fetch\" (v \"*ADDRESSES*\")))
      (format t \"~&LOADED-AT-START ~A~%\" (v \"*LOADED-PATH*\"))
      (unless CONTROL
        (handler-case
            (format t \"~&DIGEST ~A~%\" (funcall (f \"SHA256\") (map '(vector (unsigned-byte 8)) #'char-code \"abc\")))
          (error (e) (format t \"~&FAILED ~A~%\" (remove #\\Newline (princ-to-string e)))))
        (format t \"~&LOADED ~A~%\" (v \"*LOADED-PATH*\"))
        (format t \"~&USED ~A~%\" (gethash \"EVP_MD_fetch\" (v \"*ADDRESSES*\")))
        (format t \"~&FRESH ~A~%\" (and (v \"*LOADED-PATH*\") (funcall (f \"%ADDRESS-IN-LIBRARY\") (v \"*LOADED-PATH*\") \"EVP_MD_fetch\")))))
    (finish-output)
    (sb-ext:exit :code 0)))
"
  "The toplevel of the image %SAVED-EVP-IMAGE saves, with CONTROL to be replaced by T or NIL.")

(defun %saved-evp-image (core &key without-init-hook)
  "Save, from a fresh image, an executable CORE that has computed a SHA-256 through aion/evp. The
saving image prints \"SAVED <address>\", the address of EVP_MD_fetch it kept. Run, CORE prints
\"CACHED <address or NIL>\", what it holds for EVP_MD_fetch before any call, and \"LOADED-AT-START
<path or NIL>\", the library it holds. Without WITHOUT-INIT-HOOK it then computes a digest and prints
\"DIGEST <SHA-256 of abc>\" or \"FAILED <condition>\", then \"LOADED <path>\", \"USED <address>\", the
address the digest used, and \"FRESH <address>\", EVP_MD_fetch looked up in the library as loaded
now. WITHOUT-INIT-HOOK removes %FORGET-LIBRARY from SB-EXT:*INIT-HOOKS* before the save, for the
control, and CORE then calls nothing, because the address it holds may point anywhere. Returns the
saving image's output."
  (let ((main (merge-pathnames "image-main.lisp" core)))
    (with-open-file (out main :direction :output :if-exists :supersede)
      (write-string (uiop:frob-substrings *image-main* '("CONTROL")
                                          (if without-init-hook "T" "NIL"))
                    out))
    (uiop:run-program
     (list (uiop:native-namestring sb-ext:*runtime-pathname*)
           "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
           "--eval" "(require :asdf)"
           "--eval" (format nil "(load ~S)"
                            (uiop:native-namestring
                             (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
           "--eval" "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :aion/evp))"
           "--eval" "(aion/evp:sha256 #(1 2 3))"
           "--eval" "(format t \"~&SAVED ~A~%\" (gethash \"EVP_MD_fetch\" aion/evp::*addresses*))"
           "--eval" (if without-init-hook
                        "(setf sb-ext:*init-hooks* (remove 'aion/evp::%forget-library sb-ext:*init-hooks*))"
                        "t")
           "--load" (uiop:native-namestring main)
           "--eval" (format nil "(sb-ext:save-lisp-and-die ~S :executable t :toplevel 'cl-user::image-main)"
                            (uiop:native-namestring core)))
     :output :string :error-output :output :ignore-error-status t)))

(defun %run-image (core &optional libcrypto)
  "Run the executable CORE and return its output. LIBCRYPTO, when given, is set as AION_LIBCRYPTO in
CORE's environment."
  (uiop:run-program (if libcrypto
                        (list "env" (format nil "AION_LIBCRYPTO=~A" libcrypto)
                              (uiop:native-namestring core))
                        (list (uiop:native-namestring core)))
                    :output :string :error-output :output :ignore-error-status t))

(defun %line-value (prefix output)
  "The text after PREFIX and a space on the first line of OUTPUT that starts with PREFIX, or NIL."
  (let ((line (find-if (lambda (l) (uiop:string-prefix-p (concatenate 'string prefix " ") l))
                       (uiop:split-string output :separator '(#\Newline #\Return)))))
    (and line (subseq line (1+ (length prefix))))))

(test an-image-saved-after-a-digest-loads-libcrypto-again
  "An image saved after aion/evp computed a digest starts holding no library and no address from
before the save. Its first digest loads libcrypto again and uses EVP_MD_fetch as loaded in the new
process. With AION_LIBCRYPTO naming another file, that file is the one loaded and used; with
AION_LIBCRYPTO naming a file that does not exist, the digest signals rather than use the library
the image was saved with. Control: the same image saved without %FORGET-LIBRARY in
SB-EXT:*INIT-HOOKS* still holds the address and the library from before the save."
  (with-libcrypto
    (let* ((directory (%temporary-directory "aion-1535"))
           (core (merge-pathnames "evp" directory))
           (control (merge-pathnames "evp-control" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist directory)
             (let ((saved (%line-value "SAVED" (%saved-evp-image core)))
                   (saved-control (%line-value "SAVED" (%saved-evp-image control :without-init-hook t))))
               (is (and (probe-file core) (probe-file control)) "both images were saved")
               (is (and saved (string/= saved "NIL")) "the saving image kept an address: ~A" saved)
               (let ((out (%run-image core)))
                 (is (equal "NIL" (%line-value "CACHED" out)) "no address survives the save: ~A" out)
                 (is (equal "NIL" (%line-value "LOADED-AT-START" out)) "no library survives the save: ~A" out)
                 (is (equal (second (second *vectors*)) (%line-value "DIGEST" out))
                     "the first digest is right: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the digest used EVP_MD_fetch as loaded in this process: ~A" out))
               #-win32
               (let* ((copy (%copy-of-libcrypto directory))
                      (out (%run-image core copy)))
                 (is (equal copy (%line-value "LOADED" out)) "AION_LIBCRYPTO's file was loaded: ~A" out)
                 (is (equal (second (second *vectors*)) (%line-value "DIGEST" out))
                     "the digest is right: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the digest used EVP_MD_fetch in AION_LIBCRYPTO's file: ~A" out))
               #-win32
               (let ((out (%run-image core "/nonexistent/aion-1541-libcrypto.so.3")))
                 (is-true (search "was not found" (or (%line-value "FAILED" out) ""))
                          "the digest signals: ~A" out)
                 (is (null (%line-value "DIGEST" out)) "no digest was computed: ~A" out))
               (let ((out (%run-image control)))
                 (is (equal saved-control (%line-value "CACHED" out))
                     "control: without the hook the address from before the save is still held: ~A"
                     out)
                 (is (not (equal "NIL" (%line-value "LOADED-AT-START" out)))
                     "control: without the hook the library from before the save is still held: ~A"
                     out))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

;;; --- signatures (#1505) -------------------------------------------------------------------

(defun %base64url (text)
  "The octets TEXT encodes in base64url without padding."
  (let ((alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        (out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer t))
        (bits 0) (count 0))
    (loop for c across text
          do (setf bits (logior (ash bits 6) (position c alphabet)))
             (incf count 6)
             (when (>= count 8)
               (decf count 8)
               (vector-push-extend (ldb (byte 8 count) bits) out)
               (setf bits (ldb (byte count 0) bits))))
    out))

(defparameter *rfc7515-rs256*
  (concatenate 'string "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlL"
               "mNvbS9pc19yb290Ijp0cnVlfQ.cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7"
               "AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--"
               "f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--"
               "xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhW"
               "kWywlVmtVrBp0igcN_IoypGlUPQGe77Rw")
  "The complete JWS of RFC 7515, appendix A.2, signed with RS256.")

(defparameter *rfc7515-rsa-n*
  (concatenate 'string "ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-"
               "Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-"
               "pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-"
               "bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-"
               "UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-"
               "DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ")
  "The modulus of the key of RFC 7515, appendix A.2. Its exponent is AQAB, 65537.")

(defparameter *rfc7515-es256*
  (concatenate 'string "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlL"
               "mNvbS9pc19yb290Ijp0cnVlfQ.DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-"
               "F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q")
  "The complete JWS of RFC 7515, appendix A.3, signed with ES256.")

(defparameter *rfc7515-ec-x* "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU")
(defparameter *rfc7515-ec-y* "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0")

(defun %signed-part-and-signature (jws)
  "The octets JWS's signature covers, and the signature."
  (let ((dot (position #\. jws :from-end t)))
    (values (%octets (subseq jws 0 dot)) (%base64url (subseq jws (1+ dot))))))

(defun %changed (octets index)
  "A copy of OCTETS with the lowest bit of the octet at INDEX changed."
  (let ((copy (copy-seq octets)))
    (setf (aref copy index) (logxor 1 (aref copy index)))
    copy))

(test verify-rs256-accepts-the-published-example-and-nothing-near-it
  "RFC 7515, appendix A.2. Each refusal changes one thing of the call that is accepted."
  (with-libcrypto
    (multiple-value-bind (message signature) (%signed-part-and-signature *rfc7515-rs256*)
      (let ((n (%base64url *rfc7515-rsa-n*)) (e (%base64url "AQAB")))
        (is (eq t (evp:verify-rs256 message signature :n n :e e)))
        (is (eq t (evp:verify-rs256 message signature :n (concatenate 'vector #(0 0) n) :e e))
            "leading zero octets in the modulus do not matter")
        (is (null (evp:verify-rs256 (%changed message 0) signature :n n :e e)) "another message")
        (is (null (evp:verify-rs256 message (%changed signature 200) :n n :e e)) "another signature")
        (is (null (evp:verify-rs256 message signature :n (%changed n 100) :e e)) "another key")
        (is (null (evp:verify-rs256 message signature :n n :e #(3))) "another exponent")
        (is (null (evp:verify-rs256 message (subseq signature 1) :n n :e e)) "a short signature")
        (is (null (evp:verify-rs256 message #() :n n :e e)) "no signature")
        (is (null (evp:verify-rs256 message (concatenate 'vector #(0) signature) :n n :e e))
            "a signature with an octet in front")
        (is (eq t (evp:verify-rs256 message signature :n n :e e))
            "and the good one is still accepted after the refusals")))))

(test verify-es256-accepts-the-published-example-and-nothing-near-it
  "RFC 7515, appendix A.3. The signature is r and s, 32 octets each, as JWS writes it."
  (with-libcrypto
    (multiple-value-bind (message signature) (%signed-part-and-signature *rfc7515-es256*)
      (let ((x (%base64url *rfc7515-ec-x*)) (y (%base64url *rfc7515-ec-y*)))
        (is (eq t (evp:verify-es256 message signature :x x :y y)))
        (is (null (evp:verify-es256 (%changed message 0) signature :x x :y y)) "another message")
        (is (null (evp:verify-es256 message (%changed signature 0) :x x :y y)) "another r")
        (is (null (evp:verify-es256 message (%changed signature 63) :x x :y y)) "another s")
        (is (null (evp:verify-es256 message (subseq signature 0 63) :x x :y y)) "a short signature")
        (is (null (evp:verify-es256 message #() :x x :y y)) "no signature")
        (is (null (evp:verify-es256 message (make-array 64 :initial-element 0) :x x :y y))
            "r and s both 0, which a broken verifier accepts for every message (CVE-2022-21449)")
        (is (null (evp:verify-es256 message (make-array 64 :initial-element 255) :x x :y y))
            "r and s larger than the curve's order")
        (is (eq t (evp:verify-es256 message signature :x x :y y))
            "and the good one is still accepted after the refusals")))))

(test a-key-that-cannot-be-trusted-is-refused-before-the-check
  "With the exponent 1 every message has a signature anyone can write, so it is not a key."
  (with-libcrypto
    (multiple-value-bind (message signature) (%signed-part-and-signature *rfc7515-rs256*)
      (let ((n (%base64url *rfc7515-rsa-n*)) (e (%base64url "AQAB")))
        (signals evp:key-refused (evp:verify-rs256 message signature :n n :e #(1)))
        (signals evp:key-refused (evp:verify-rs256 message signature :n n :e #(4)))
        (signals evp:key-refused (evp:verify-rs256 message signature :n n :e #()))
        (signals evp:key-refused (evp:verify-rs256 message signature :n (subseq n 0 128) :e e)
          "a 1024-bit modulus")
        (signals evp:key-refused (evp:verify-rs256 message signature :n #() :e e))))
    (multiple-value-bind (message signature) (%signed-part-and-signature *rfc7515-es256*)
      (let ((x (%base64url *rfc7515-ec-x*)) (y (%base64url *rfc7515-ec-y*)))
        (signals evp:key-refused (evp:verify-es256 message signature :x x :y (%changed y 31))
          "a point that is not on the curve")
        (signals evp:key-refused (evp:verify-es256 message signature :x (subseq x 1) :y y))))))

(test signatures-made-by-ironclad-are-verified
  "Ironclad shares no code with OpenSSL. It signs twenty messages with a new P-256 key, so r and s
with a high first bit and with leading zero octets are both likely to be met, and OpenSSL checks
them. The DER integers written for those two cases differ."
  (with-libcrypto
    (multiple-value-bind (private public) (ironclad:generate-key-pair :secp256r1)
      (let* ((point (getf (ironclad:destructure-public-key public) :y))
             (x (subseq point 1 33)) (y (subseq point 33 65)))
        (dotimes (i 20)
          (let* ((message (%octets (format nil "message ~D" i)))
                 (digest (ironclad:digest-sequence :sha256 (coerce message '(simple-array (unsigned-byte 8) (*)))))
                 (signature (ironclad:sign-message private digest)))
            (is (eq t (evp:verify-es256 message signature :x x :y y)) "message ~D" i)))))))
