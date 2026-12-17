;;;; openssl-tests.lisp --- aion/random/openssl (#1484).
;;;;
;;;; The tests that call the real RAND_bytes need libcrypto. On Linux it is part of every
;;;; distribution this tree builds on, so a missing library fails there. On macOS and Windows it
;;;; may be absent, and those tests are skipped with a message that says so. The tests of the
;;;; failure path do not call RAND_bytes, so they run everywhere.

(cl:defpackage #:aion/random/openssl/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:rnd #:aion/random) (#:ossl #:aion/random/openssl))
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
    (let ((aion/random/openssl::*libcrypto* nil))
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
