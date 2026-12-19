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

(defun %saved-evp-image (core &key without-init-hook)
  "Save, from a fresh image, an executable CORE that has computed a SHA-256 through aion/evp. The
saving image prints \"SAVED <address>\", the address of EVP_MD_fetch it kept. Run, CORE prints
\"CACHED <address or NIL>\", what it holds for EVP_MD_fetch before any call, and \"FRESH <address>\",
EVP_MD_fetch looked up in the library as loaded now. Without WITHOUT-INIT-HOOK it then prints
\"DIGEST <SHA-256 of abc>\" and \"USED <address>\". WITHOUT-INIT-HOOK removes %FORGET-ADDRESSES from
SB-EXT:*INIT-HOOKS* before the save, for the control, and CORE then calls nothing, because the
address it holds may point anywhere. Returns the saving image's output."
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
                      "(setf sb-ext:*init-hooks* (remove 'aion/evp::%forget-addresses sb-ext:*init-hooks*))"
                      "t")
         "--eval" (format nil "(sb-ext:save-lisp-and-die ~S :executable t :toplevel (lambda () (let ((evp (find-package \"AION/EVP\"))) (flet ((v (name) (symbol-value (find-symbol name evp))) (f (name) (symbol-function (find-symbol name evp)))) (format t \"~~&CACHED ~~A~~%\" (gethash \"EVP_MD_fetch\" (v \"*ADDRESSES*\"))) (format t \"~~&FRESH ~~A~~%\" (funcall (f \"%ADDRESS-IN-LIBRARY\") (v \"*LOADED-PATH*\") \"EVP_MD_fetch\")) ~:[(format t \"~~&DIGEST ~~A~~%\" (funcall (f \"SHA256\") (map '(vector (unsigned-byte 8)) #'char-code \"abc\"))) (format t \"~~&USED ~~A~~%\" (gethash \"EVP_MD_fetch\" (v \"*ADDRESSES*\")))~;~]) (finish-output) (sb-ext:exit :code 0))))"
                          (uiop:native-namestring core) without-init-hook))
   :output :string :error-output :output :ignore-error-status t))

(defun %line-value (prefix output)
  "The text after PREFIX and a space on the first line of OUTPUT that starts with PREFIX, or NIL."
  (let ((line (find-if (lambda (l) (uiop:string-prefix-p (concatenate 'string prefix " ") l))
                       (uiop:split-string output :separator '(#\Newline #\Return)))))
    (and line (subseq line (1+ (length prefix))))))

(test an-image-saved-after-a-digest-looks-the-addresses-up-again
  "An image saved after aion/evp computed a digest starts with no address kept from before the save,
and its first digest uses EVP_MD_fetch as the library is loaded in the new process. Control: the
same image saved without %FORGET-ADDRESSES in SB-EXT:*INIT-HOOKS* still holds the address from
before the save."
  (with-libcrypto
    (let* ((directory (uiop:ensure-directory-pathname
                       (merge-pathnames (format nil "aion-1535-~D-~D/" (get-universal-time)
                                                (random 1000000000 (make-random-state t)))
                                        (uiop:temporary-directory))))
           (core (merge-pathnames "evp" directory))
           (control (merge-pathnames "evp-control" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist directory)
             (let ((saved (%line-value "SAVED" (%saved-evp-image core)))
                   (saved-control (%line-value "SAVED" (%saved-evp-image control :without-init-hook t))))
               (is (and (probe-file core) (probe-file control)) "both images were saved")
               (is (and saved (string/= saved "NIL")) "the saving image kept an address: ~A" saved)
               (let ((out (uiop:run-program (list (uiop:native-namestring core))
                                            :output :string :error-output :output
                                            :ignore-error-status t)))
                 (is (equal "NIL" (%line-value "CACHED" out)) "no address survives the save: ~A" out)
                 (is (equal (second (second *vectors*)) (%line-value "DIGEST" out))
                     "the first digest is right: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the digest used EVP_MD_fetch as loaded in this process: ~A" out))
               (let ((out (uiop:run-program (list (uiop:native-namestring control))
                                            :output :string :error-output :output
                                            :ignore-error-status t)))
                 (is (equal saved-control (%line-value "CACHED" out))
                     "control: without the hook the address from before the save is still held: ~A"
                     out))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))
