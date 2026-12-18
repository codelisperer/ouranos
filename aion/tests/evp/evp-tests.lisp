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
