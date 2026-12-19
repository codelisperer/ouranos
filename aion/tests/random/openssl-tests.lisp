;;;; openssl-tests.lisp --- aion/random/openssl (#1484).
;;;;
;;;; The tests that call the real RAND_bytes need libcrypto. On Linux it is part of every
;;;; distribution this tree builds on, so a missing library fails there. On macOS and Windows it
;;;; may be absent, and those tests are skipped with a message that says so. The tests of the
;;;; failure path do not call RAND_bytes, so they run everywhere.

(cl:defpackage #:aion/random/openssl/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:rnd #:aion/random) (#:ossl #:aion/random/openssl) (#:evp #:aion/evp))
  (:export #:run-tests))

(in-package #:aion/random/openssl/tests)

(def-suite openssl :description "aion/random/openssl: RAND_bytes as the source of aion/random (#1484).")
(in-suite openssl)

(defun run-tests () (run! 'openssl))

(defmacro with-source-restored (&body body)
  "Run BODY with aion/random's source bound in this thread, so that BODY's USE-RANDOM-SOURCE does
not outlive it."
  `(let ((rnd::*source* rnd::*os-source*))
     ,@body))

(defmacro with-libcrypto (&body body)
  "Run BODY when libcrypto loads. Otherwise fail on Linux and skip elsewhere."
  `(multiple-value-bind (loaded reason) (ossl:load-libcrypto)
     (cond (loaded ,@body)
           ((uiop:os-unix-p)
            (if (uiop:os-macosx-p)
                (skip "libcrypto is not installed here: ~A" reason)
                (fail "libcrypto could not be loaded on Linux: ~A" reason)))
           (t (skip "libcrypto is not installed here: ~A" reason)))))

(defun counting-rand-bytes ()
  "A stand-in for *RAND-BYTES* that calls the real RAND_bytes and counts the calls. Returns the
function and a function that reads the count."
  (let ((calls 0))
    (values (lambda (buffer n)
              (incf calls)
              (aion/random/openssl::%call-rand-bytes buffer n))
            (lambda () calls))))

(test rand-bytes-returns-exactly-the-octets-asked-for
  (with-libcrypto
    (dolist (n '(1 16 32 1000))
      (let ((v (ossl:openssl-random-octets n)))
        (is (= n (length v)) "asked RAND_bytes for ~D octets" n)
        (is (typep v '(simple-array (unsigned-byte 8) (*))))))
    (is (= 0 (length (ossl:openssl-random-octets 0))))))

(test random-octets-come-from-rand-bytes-once-openssl-is-the-source
  ;; The control the issue asks for: which function produced the octets, not only that octets
  ;; came back. The counting stand-in calls the real RAND_bytes, so the count is the number of
  ;; times aion/random reached OpenSSL.
  (with-libcrypto
    (with-source-restored
      (multiple-value-bind (stand-in count) (counting-rand-bytes)
        (let ((aion/random/openssl::*rand-bytes* stand-in))
          (is (eq :openssl (ossl:use-openssl-random)))
          (is (eq :openssl (rnd:random-source)))
          (let ((before (funcall count))
                (v (rnd:random-octets 32)))
            (is (= 32 (length v)))
            (is (= 1 (- (funcall count) before))
                "RANDOM-OCTETS must call RAND_bytes once for one draw")
            (is (= 64 (length (rnd:random-hex 256))))
            (is (= 2 (- (funcall count) before))
                "RANDOM-HEX must reach RAND_bytes too")))))))

(test the-os-source-does-not-reach-rand-bytes
  ;; The other direction of the control above: with the default source, the same counter stays
  ;; at zero, so the count above is caused by USE-OPENSSL-RANDOM and not by the counter.
  (with-libcrypto
    (with-source-restored
      (multiple-value-bind (stand-in count) (counting-rand-bytes)
        (let ((aion/random/openssl::*rand-bytes* stand-in))
          (is (eq :os (rnd:random-source)))
          (is (= 32 (length (rnd:random-octets 32))))
          (is (= 0 (funcall count))))))))

(test the-octets-random-octets-returns-are-the-ones-rand-bytes-wrote
  ;; #1487's review. The tests above check lengths, types and call counts, which a copy that
  ;; returned zeros would also pass. This stand-in writes known non-zero octets into the C buffer,
  ;; and the caller must get exactly those, through RANDOM-OCTETS and RANDOM-HEX. It does not call
  ;; the real RAND_bytes, so it runs everywhere.
  (with-source-restored
    (rnd:use-random-source :openssl #'ossl:openssl-random-octets)
    (let ((aion/random/openssl::*rand-bytes*
            (lambda (buffer n)
              (dotimes (i n 1)
                (setf (cffi:mem-aref buffer :uint8 i) (- 255 (mod (* 7 i) 251)))))))
      (let ((expected (make-array 20 :element-type '(unsigned-byte 8))))
        (dotimes (i 20) (setf (aref expected i) (- 255 (mod (* 7 i) 251))))
        (is (equalp expected (rnd:random-octets 20)))
        (is (string= "fff8f1eae3" (rnd:random-hex 40)))))))

(test a-failing-rand-bytes-signals-and-returns-nothing
  ;; RAND_bytes reports failure with 0 or -1. Neither may produce octets, and the source must not
  ;; fall back to the OS generator.
  (with-source-restored
    (rnd:use-random-source :openssl #'ossl:openssl-random-octets)
    (dolist (code '(0 -1))
      (let ((aion/random/openssl::*rand-bytes*
              (lambda (buffer n) (declare (ignore buffer n)) code))
            (result :none))
        (signals rnd:random-source-failed (setf result (rnd:random-octets 16)))
        (is (eq :none result) "a failed RAND_bytes returned ~S" result)
        (is (eq :openssl (rnd:random-source))
            "a failure must leave OpenSSL as the source, not fall back")))))

(test a-library-that-cannot-be-loaded-leaves-the-source-unchanged
  (with-source-restored
    (let ((aion/evp::*loaded* nil)
          (aion/evp::*loaded-path* nil))
      (handler-case
          (progn (ossl:use-openssl-random :library "/nonexistent/libcrypto-for-a-test.so")
                 (fail "USE-OPENSSL-RANDOM accepted a library that does not exist"))
        (rnd:random-source-failed (c)
          (is (eq :openssl (rnd:random-source-failed-source c)))
          (is (search "could not be loaded" (rnd:random-source-failed-reason c))))))
    (is (eq :os (rnd:random-source)))))

(test require-fips-switches-only-on-a-host-in-fips-mode
  ;; A test host is not normally in FIPS mode, so this checks the refusal there and the switch on
  ;; a host that is. Either way the source afterwards agrees with what OpenSSL reports.
  (with-libcrypto
    (with-source-restored
      (if (ossl:openssl-fips-enabled-p)
          (is (eq :openssl (ossl:use-openssl-random :require-fips t)))
          (progn
            (signals rnd:random-source-failed (ossl:use-openssl-random :require-fips t))
            (is (eq :os (rnd:random-source))))))))

;;; --- #1487's and #1541's reviews: a saved image keeps no address and no library ------------

(defparameter *image-main*
  "(defun cl-user::image-main ()
  (let ((evp (find-package \"AION/EVP\")))
    (flet ((v (name) (symbol-value (find-symbol name evp)))
           (f (name) (symbol-function (find-symbol name evp))))
      (format t \"~&CACHED ~A~%\" (gethash \"RAND_bytes\" (v \"*ADDRESSES*\")))
      (format t \"~&LOADED-AT-START ~A~%\" (v \"*LOADED-PATH*\"))
      (unless CONTROL
        (handler-case
            (format t \"~&DRAWN ~A~%\" (length (aion/random:random-octets 16)))
          (error (e) (format t \"~&FAILED ~A~%\" (remove #\\Newline (princ-to-string e)))))
        (format t \"~&LOADED ~A~%\" (v \"*LOADED-PATH*\"))
        (format t \"~&USED ~A~%\" (gethash \"RAND_bytes\" (v \"*ADDRESSES*\")))
        (format t \"~&FRESH ~A~%\" (and (v \"*LOADED-PATH*\") (funcall (f \"%ADDRESS-IN-LIBRARY\") (v \"*LOADED-PATH*\") \"RAND_bytes\")))
        (aion/random/openssl:openssl-fips-enabled-p)
        (format t \"~&FIPS done~%\")))
    (finish-output)
    (sb-ext:exit :code 0)))
"
  "The toplevel of the image %SAVED-OPENSSL-IMAGE saves, with CONTROL to be replaced by T or NIL.")

(defun %saved-openssl-image (core &key without-init-hook)
  "Save, from a fresh image, an executable CORE that has called USE-OPENSSL-RANDOM. The saving image
prints \"SAVED <address>\", the address of RAND_bytes it kept. Run, CORE prints \"CACHED <address or
NIL>\" and \"LOADED-AT-START <path or NIL>\", what it holds before any call. Without
WITHOUT-INIT-HOOK it then draws 16 octets and prints \"DRAWN <count>\" or \"FAILED <condition>\",
\"LOADED <path>\", \"USED <address>\", the address the draw used, \"FRESH <address>\", RAND_bytes
looked up in the library as loaded now, and \"FIPS done\" after asking for the FIPS mode.
WITHOUT-INIT-HOOK removes %FORGET-LIBRARY from SB-EXT:*INIT-HOOKS* before the save, for the
control, and CORE then calls nothing, because the address it holds may point anywhere. Returns
the saving image's output."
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
           "--eval" "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :aion/random/openssl))"
           "--eval" "(aion/random/openssl:use-openssl-random)"
           "--eval" "(format t \"~&SAVED ~A~%\" (gethash \"RAND_bytes\" aion/evp::*addresses*))"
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

(defun %temporary-directory (prefix)
  (uiop:ensure-directory-pathname
   (merge-pathnames (format nil "~A-~D-~D/" prefix (get-universal-time)
                            (random 1000000000 (make-random-state t)))
                    (uiop:temporary-directory))))

#-win32
(defun %copy-of-libcrypto (directory)
  "Copy the loaded libcrypto's file, found with dladdr from its RAND_bytes, into DIRECTORY and return
the copy's path. The copy is a different file holding the same code, so loading it gives a second
OpenSSL in the process."
  (let ((file (cffi:with-foreign-object (info :pointer 4)
                (cffi:foreign-funcall "dladdr" :pointer (evp:libcrypto-function "RAND_bytes")
                                               :pointer info :int)
                (cffi:foreign-string-to-lisp (cffi:mem-aref info :pointer 0)))))
    (ensure-directories-exist directory)
    (let ((copy (merge-pathnames (concatenate 'string "aion-copy-" (file-namestring file)) directory)))
      (uiop:copy-file file copy)
      (uiop:native-namestring copy))))

(test an-image-saved-after-use-openssl-random-loads-libcrypto-again
  "An image saved after USE-OPENSSL-RANDOM starts holding no library and no address from before the
save. Its first draw loads libcrypto again and uses RAND_bytes as loaded in the new process. With
AION_LIBCRYPTO naming another file, the draw uses that file; with AION_LIBCRYPTO naming a file that
does not exist, the draw signals rather than use the library the image was saved with or another
source. Control: the same image saved without %FORGET-LIBRARY in SB-EXT:*INIT-HOOKS* still holds
the address from before the save, which is the stale pointer the hook exists to drop."
  (with-libcrypto
    (let* ((directory (%temporary-directory "aion-1487"))
           (core (merge-pathnames "openssl-random" directory))
           (control (merge-pathnames "openssl-random-control" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist directory)
             (let ((saved (%line-value "SAVED" (%saved-openssl-image core)))
                   (saved-control (%line-value "SAVED" (%saved-openssl-image control :without-init-hook t))))
               (is (and (probe-file core) (probe-file control)) "both images were saved")
               (is (and saved (string/= saved "NIL")) "the saving image kept an address: ~A" saved)
               (let ((out (%run-image core)))
                 (is (equal "NIL" (%line-value "CACHED" out)) "no address survives the save: ~A" out)
                 (is (equal "NIL" (%line-value "LOADED-AT-START" out)) "no library survives the save: ~A" out)
                 (is (equal "16" (%line-value "DRAWN" out)) "the first draw works: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the draw used RAND_bytes as loaded in this process: ~A" out)
                 (is (%line-value "FIPS" out) "the FIPS check returns: ~A" out))
               #-win32
               (let* ((copy (%copy-of-libcrypto directory))
                      (out (%run-image core copy)))
                 (is (equal copy (%line-value "LOADED" out)) "AION_LIBCRYPTO's file was loaded: ~A" out)
                 (is (equal "16" (%line-value "DRAWN" out)) "the draw works: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the draw used RAND_bytes in AION_LIBCRYPTO's file: ~A" out))
               #-win32
               (let ((out (%run-image core "/nonexistent/aion-1541-libcrypto.so.3")))
                 (is-true (search "could not be loaded" (or (%line-value "FAILED" out) ""))
                          "the draw signals: ~A" out)
                 (is (null (%line-value "DRAWN" out)) "nothing was drawn: ~A" out))
               (let ((out (%run-image control)))
                 (is (equal saved-control (%line-value "CACHED" out))
                     "control: without the hook the address from before the save is still held: ~A"
                     out))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

(test a-saved-image-that-required-fips-checks-again-before-its-first-draw
  "When USE-OPENSSL-RANDOM was told to require FIPS, the first draw in a new process checks FIPS mode
again, and signals there when it is off. Simulated in this process: the source is openssl, FIPS was
required, and %FORGET-CHECK runs as it does when an image starts. On a host in FIPS mode the draw
works instead."
  (with-libcrypto
    (with-source-restored
      (let ((aion/random/openssl::*fips-required* t)
            (aion/random/openssl::*checked* t))
        (rnd:use-random-source :openssl #'ossl:openssl-random-octets)
        (aion/random/openssl::%forget-check)
        (if (ossl:openssl-fips-enabled-p)
            (is (= 16 (length (rnd:random-octets 16))))
            (handler-case (progn (rnd:random-octets 16) (fail "a draw without FIPS mode worked"))
              (rnd:random-source-failed (c)
                (is-true (search "FIPS was required" (rnd:random-source-failed-reason c))
                         "~A" (rnd:random-source-failed-reason c)))))))))

;;; --- #1535: one libcrypto and one FIPS answer, shared with aion/evp ------------------------

#-win32
(test random-and-fips-come-from-the-loaded-libcrypto-with-a-second-openssl-loaded
  "With a second OpenSSL loaded in the process (a copy of the same file, as cl+ssl might load another
libcrypto), RAND_bytes and the FIPS function are the ones in the libcrypto aion/evp loaded, never the
second one's. #1541's review: the test this replaces compared %SYMBOL with the function it calls."
  (with-libcrypto
    (let ((directory (%temporary-directory "aion-1541-second")))
      (unwind-protect
           (let* ((path (evp:load-libcrypto))
                  (copy (%copy-of-libcrypto directory))
                  (second (cffi:load-foreign-library copy)))
             (declare (ignore second))
             (flet ((in (file name) (aion/evp::%address-in-library file name)))
               (is-true (in copy "RAND_bytes") "the second OpenSSL is loaded")
               (is (/= (in path "RAND_bytes") (in copy "RAND_bytes")) "the two are different libraries")
               (is (= (in path "RAND_bytes")
                      (cffi:pointer-address (aion/random/openssl::%symbol "RAND_bytes"))))
               (ossl:openssl-fips-enabled-p)
               (is (eql (in path "EVP_default_properties_is_fips_enabled")
                        (gethash "EVP_default_properties_is_fips_enabled" aion/evp::*addresses*))
                   "the FIPS answer came from the loaded libcrypto")))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

(test the-fips-check-says-which-function-is-missing
  "OPENSSL-FIPS-ENABLED-P with no libcrypto loaded says so, and with a libcrypto loaded that lacks the
FIPS function names that function instead."
  (let ((aion/evp::*loaded* nil)
        (aion/evp::*loaded-path* nil))
    (is (equal "libcrypto is not loaded" (nth-value 1 (ossl:openssl-fips-enabled-p)))))
  (with-libcrypto
    (let ((before (gethash "EVP_default_properties_is_fips_enabled" aion/evp::*addresses*)))
      (setf (gethash "EVP_default_properties_is_fips_enabled" aion/evp::*addresses*) :absent)
      (unwind-protect
           (is (equal "the loaded libcrypto does not define EVP_default_properties_is_fips_enabled"
                      (nth-value 1 (ossl:openssl-fips-enabled-p))))
        (if before
            (setf (gethash "EVP_default_properties_is_fips_enabled" aion/evp::*addresses*) before)
            (remhash "EVP_default_properties_is_fips_enabled" aion/evp::*addresses*))))))

(test a-second-libcrypto-is-refused-and-the-source-is-unchanged
  "Once libcrypto is loaded, USE-OPENSSL-RANDOM naming another file signals and leaves the source as
it was, rather than load a second library whose FIPS answer could differ."
  (with-libcrypto
    (with-source-restored
      (handler-case
          (progn (ossl:use-openssl-random :library "/nonexistent/aion-1535-libcrypto.so.3")
                 (fail "a second libcrypto was accepted"))
        (rnd:random-source-failed (c)
          (is-true (search "already loaded" (rnd:random-source-failed-reason c))
                   "~A" (rnd:random-source-failed-reason c))))
      (is (eq :os (rnd:random-source))))))
