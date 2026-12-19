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

;;; --- #1487's review: no address survives a saved image ------------------------------------

(defun %saved-openssl-image (core &key without-init-hook)
  "Save, from a fresh image, an executable CORE that has called USE-OPENSSL-RANDOM. The saving
image prints \"SAVED <address>\", the address of RAND_bytes it kept. Run, CORE prints \"CACHED
<address or NIL>\", what it holds for RAND_bytes before any call, and \"FRESH <address>\", RAND_bytes
looked up in the library as loaded now. Without WITHOUT-INIT-HOOK it then draws 16 octets and
asks for the FIPS mode, and prints \"USED <address>\", \"DRAWN <count>\" and \"FIPS done\".
WITHOUT-INIT-HOOK removes %FORGET-ADDRESSES from SB-EXT:*INIT-HOOKS* before the save, for the
control, and CORE then calls nothing, because the address it holds may point anywhere. Returns
the saving image's output."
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
                      "(setf sb-ext:*init-hooks* (remove 'aion/evp::%forget-addresses sb-ext:*init-hooks*))"
                      "t")
         "--eval" (format nil "(sb-ext:save-lisp-and-die ~S :executable t :toplevel (lambda () (let ((evp (find-package \"AION/EVP\"))) (flet ((v (name) (symbol-value (find-symbol name evp))) (f (name) (symbol-function (find-symbol name evp)))) (format t \"~~&CACHED ~~A~~%\" (gethash \"RAND_bytes\" (v \"*ADDRESSES*\"))) (format t \"~~&FRESH ~~A~~%\" (funcall (f \"%ADDRESS-IN-LIBRARY\") (v \"*LOADED-PATH*\") \"RAND_bytes\")) ~:[(format t \"~~&DRAWN ~~A~~%\" (length (aion/random:random-octets 16))) (format t \"~~&USED ~~A~~%\" (gethash \"RAND_bytes\" (v \"*ADDRESSES*\"))) (aion/random/openssl:openssl-fips-enabled-p) (format t \"~~&FIPS done~~%\")~;~]) (finish-output) (sb-ext:exit :code 0))))"
                          (uiop:native-namestring core) without-init-hook))
   :output :string :error-output :output :ignore-error-status t))

(defun %line-value (prefix output)
  "The text after PREFIX and a space on the first line of OUTPUT that starts with PREFIX, or NIL."
  (let ((line (find-if (lambda (l) (uiop:string-prefix-p (concatenate 'string prefix " ") l))
                       (uiop:split-string output :separator '(#\Newline #\Return)))))
    (and line (subseq line (1+ (length prefix))))))

(test an-image-saved-after-use-openssl-random-looks-the-addresses-up-again
  "An image saved after USE-OPENSSL-RANDOM starts with no address kept from before the save, and its
first draw and FIPS check use RAND_bytes as the library is loaded in the new process. Control: the
same image saved without %FORGET-ADDRESSES in SB-EXT:*INIT-HOOKS* still holds the address from
before the save, which is the stale pointer the hook exists to drop."
  (with-libcrypto
    (let* ((directory (uiop:ensure-directory-pathname
                       (merge-pathnames (format nil "aion-1487-~D-~D/" (get-universal-time)
                                                (random 1000000000 (make-random-state t)))
                                        (uiop:temporary-directory))))
           (core (merge-pathnames "openssl-random" directory))
           (control (merge-pathnames "openssl-random-control" directory)))
      (unwind-protect
           (progn
             (ensure-directories-exist directory)
             (let ((saved (%line-value "SAVED" (%saved-openssl-image core)))
                   (saved-control (%line-value "SAVED" (%saved-openssl-image control :without-init-hook t))))
               (is (and (probe-file core) (probe-file control)) "both images were saved")
               (is (and saved (string/= saved "NIL")) "the saving image kept an address: ~A" saved)
               (let ((out (uiop:run-program (list (uiop:native-namestring core))
                                            :output :string :error-output :output
                                            :ignore-error-status t)))
                 (is (equal "NIL" (%line-value "CACHED" out))
                     "no address survives the save: ~A" out)
                 (is (equal "16" (%line-value "DRAWN" out)) "the first draw works: ~A" out)
                 (is (equal (%line-value "FRESH" out) (%line-value "USED" out))
                     "the draw used RAND_bytes as loaded in this process: ~A" out)
                 (is (%line-value "FIPS" out) "the FIPS check returns: ~A" out))
               (let ((out (uiop:run-program (list (uiop:native-namestring control))
                                            :output :string :error-output :output
                                            :ignore-error-status t)))
                 (is (equal saved-control (%line-value "CACHED" out))
                     "control: without the hook the address from before the save is still held: ~A"
                     out))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))))

;;; --- #1535: one libcrypto and one FIPS answer, shared with aion/evp ------------------------

(test random-and-evp-use-one-libcrypto-and-give-one-fips-answer
  "RAND_bytes is looked up in the libcrypto aion/evp loaded, and OPENSSL-FIPS-ENABLED-P gives the
answer AION/EVP:FIPS-ENABLED-P gives."
  (with-libcrypto
    (is (cffi:pointer-eq (evp:libcrypto-function "RAND_bytes")
                         (aion/random/openssl::%symbol "RAND_bytes")))
    (let ((fips (nth-value 0 (ossl:openssl-fips-enabled-p))))
      (is (eq (evp:fips-enabled-p) fips)))))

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
