;;;; measure.lisp --- the measurements behind aion/docs/iseq-design.md (#19).
;;;;
;;;;   sbcl --dynamic-space-size 4096 --script scripts/with-mode.lisp dev     aion/docs/iseq/measure.lisp
;;;;   sbcl --dynamic-space-size 4096 --script scripts/with-mode.lisp release aion/docs/iseq/measure.lisp
;;;;
;;;; Run it through with-mode.lisp: the numbers differ by Coalton compilation mode, and the
;;;; representation of Coalton's types does too (docs/benchmarking.md).
;;;;
;;;; It prints three sections:
;;;; 1. what Coalton's Seq and HashMap are to CL in this mode: their TYPE-OF, their class, and
;;;;    whether TYPEP and a CLOS method accept them by their Coalton type name;
;;;; 2. checks that the prototype gives the right answers, including the cases a wrong design
;;;;    gets wrong; it exits 1 if any fails;
;;;; 3. nanoseconds per call for COUNT, NTH and CONJ, each dispatched the four ways face.lisp
;;;;    defines, against calling the Coalton function directly, and the bytes CONJ allocates;
;;;; 4. the cost of walking a Seq with FIRST and REST, when REST makes a new Seq and when it
;;;;    is an offset into the same one.

(require :asdf)
(require :uiop)
(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))

(defparameter *here* (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*)))
(defparameter *root* (merge-pathnames "../../../" *here*))

(asdf:initialize-source-registry
 `(:source-registry (:tree ,(truename *root*)) :inherit-configuration))

(defparameter *iterations*
  (let ((tail (member "--iterations" (uiop:command-line-arguments) :test #'string=)))
    (if tail (parse-integer (second tail)) 5000000)))

(funcall (read-from-string "ql:quickload") '(:coalton :named-readtables) :silent t)

(defparameter *mode*
  (if (funcall (read-from-string "coalton-impl/settings:coalton-release-p")) :release :development))

(let ((asked (if (string-equal (or (uiop:getenv "COALTON_ENV") "") "release") :release :development)))
  (unless (eq asked *mode*)
    (format *error-output* "measure: COALTON_ENV asked for ~(~A~) but the image was built ~(~A~); run this through scripts/with-mode.lisp~%" asked *mode*)
    (uiop:quit 1)))

;;; Compile the prototype into a fresh directory of its own, so no earlier build is loaded.
(defparameter *out*
  (uiop:ensure-directory-pathname
   (format nil "~Aaion-iseq-~(~A~)-~D/" (uiop:temporary-directory) *mode* (get-universal-time))))
(ensure-directories-exist *out*)
(dolist (name '("core" "face"))
  (let ((fasl (compile-file (merge-pathnames (format nil "~A.lisp" name) *here*)
                            :output-file (merge-pathnames (format nil "~A.fasl" name) *out*))))
    (unless fasl (format *error-output* "measure: ~A.lisp did not compile~%" name) (uiop:quit 1))
    (load fasl)))

(format t "~&measure: Coalton ~(~A~) mode, SBCL ~A, ~:D iterations per timing~%"
        *mode* (lisp-implementation-version) *iterations*)

(defmacro sym (package name) `(find-symbol ,name ,package))

(defun core (name) (symbol-function (find-symbol name "AION-ISEQ-PROTO/CORE")))
(defun face (name) (symbol-function (find-symbol name "AION-ISEQ-PROTO")))
(defun core-value (name)
  "A Coalton top-level value. Coalton does not make these special variables, so SYMBOL-VALUE
cannot read them; evaluating the symbol as a form expands to however Coalton stores it."
  (eval (find-symbol name "AION-ISEQ-PROTO/CORE")))

(defun coalton-vec (n)
  (let ((v (core-value "VEC-EMPTY")))
    (dotimes (i n v) (setf v (funcall (core "VEC-CONJ") v i)))))

;;; --- 1. representation ---------------------------------------------------------------------

(format t "~%1. What Coalton's types are to CL in this mode~%")
(let ((seq-name (find-symbol "SEQ" "COALTON/SEQ"))
      (map-name (find-symbol "HASHMAP" "COALTON/HASHMAP")))
  (dolist (probe (list (list "Seq, empty" (coalton-vec 0) seq-name)
                       (list "Seq, 3 items" (coalton-vec 3) seq-name)
                       (list "Seq, 100 items" (coalton-vec 100) seq-name)
                       (list "HashMap, empty" (core-value "MAP-EMPTY") map-name)
                       (list "HashMap, 1 entry"
                             (funcall (core "MAP-ASSOC") (core-value "MAP-EMPTY") "k" 1) map-name)))
    (destructuring-bind (label value type) probe
      (format t "  ~16A type-of ~S; class ~S; (typep x '~(~A~)) ~A~%" label
              (type-of value) (class-name (class-of value)) type
              (handler-case (if (typep value type) "T" "NIL")
                (error (e) (format nil "signals ~A" (type-of e)))))))
  (format t "  find-class ~(~A~): ~A; find-class ~(~A~): ~A~%"
          seq-name (if (find-class seq-name nil) "a class" "NIL")
          map-name (if (find-class map-name nil) "a class" "NIL")))

;;; --- 2. correctness ------------------------------------------------------------------------

(format t "~%2. Checks~%")
(defparameter *failures* 0)
(defun check (label got expected)
  (let ((ok (equal got expected)))
    (unless ok (incf *failures*))
    (format t "  ~:[FAIL~;ok  ~]  ~A: ~S~:[ (expected ~S)~;~*~]~%" ok label got ok expected)))

(let* ((m (funcall (face "MAKE-PMAP") "a" 1 '(1 2) 2))
       (v (funcall (face "MAKE-PVEC") :x :y :z))
       (count-g (face "COUNT-G")) (nth-g (face "NTH-G")) (conj-g (face "CONJ-G"))
       (get-or (core "MAP-GET-OR")) (value (face "PMAP-VALUE")))
  (check "a string key is found by an EQUAL string, not only the same object"
         (funcall get-or (funcall value m) (copy-seq "a") :none) 1)
  (check "a list key is found by an EQUAL list" (funcall get-or (funcall value m) (list 1 2) :none) 2)
  (check "a missing key gives the caller's default, not None" (funcall get-or (funcall value m) "b" :none) :none)
  (check "an index past the end gives the default" (funcall nth-g v 3 :none) :none)
  (check "NIL is an element, not the absence of one"
         (funcall nth-g (funcall (face "MAKE-PVEC") nil) 0 :none) nil)
  (check "count of a pvec, list and vector"
         (list (funcall count-g v) (funcall count-g '(1 2)) (funcall count-g #(1 2 3 4))) '(3 2 4))
  (check "conj leaves the original pvec unchanged"
         (let ((v2 (funcall conj-g v :w))) (list (funcall count-g v) (funcall count-g v2))) '(3 4))
  (check "conj on a pmap adds an entry" (funcall count-g (funcall conj-g m (cons "c" 3))) 3)
  (check "the -T functions agree with the -G ones"
         (list (funcall (face "COUNT-T") v) (funcall (face "NTH-T") v 1)) '(3 :y))
  (check "a pvec satisfies the ISEQ protocol" (funcall (face "SATISFIES-P") (sym "AION-ISEQ-PROTO" "ISEQ") v) t)
  (check "control: a pmap does not, because ISEQ has no NTH-P method for it"
         (funcall (face "SATISFIES-P") (sym "AION-ISEQ-PROTO" "ISEQ") m) nil)
  (let ((s (funcall (face "MAKE-PSEQ") :a :b :c)))
    (check "CL:LENGTH and CL:ELT on the extensible-sequence wrapper" (list (length s) (elt s 2)) '(3 :c))
    ;; Not a check: what CL:REVERSE makes of a class that defines only LENGTH and ELT.
    (format t "  info  CL:REVERSE on it: ~A~%"
            (handler-case (let ((r (reverse s))) (format nil "~S, a ~S" (coerce r 'list) (type-of r)))
              (error (e) (format nil "signals ~A: ~A" (type-of e) e))))))

;;; --- 3. timings ----------------------------------------------------------------------------

(defvar *sink* nil)

(defmacro timing (form)
  "Nanoseconds per evaluation of FORM, the median of three runs of *ITERATIONS*, and the bytes
consed per evaluation."
  `(let ((runs '()) (consed 0))
     (dotimes (r 3)
       (let ((start (get-internal-real-time)) (before (sb-ext:get-bytes-consed)))
         (dotimes (i *iterations*) (setf *sink* ,form))
         (setf consed (- (sb-ext:get-bytes-consed) before))
         (push (/ (* 1d9 (/ (- (get-internal-real-time) start) internal-time-units-per-second))
                  *iterations*)
               runs)))
     (values (second (sort runs #'<)) (round consed *iterations*))))

(defun report-line (label ns bytes)
  (format t "  ~40A ~7,1F ns  ~4D bytes~%" label ns bytes))

(format t "~%3. Per call, median of 3 runs~%")
(let* ((cv (coalton-vec 32))
       (pv (apply (face "MAKE-PVEC") (loop for i below 32 collect i)))
       (ps (apply (face "MAKE-PSEQ") (loop for i below 32 collect i)))
       (lst (loop for i below 32 collect i))
       (vec (coerce lst 'vector))
       (mixed (vector lst vec pv))
       (vec-count (core "VEC-COUNT")) (vec-nth-or (core "VEC-NTH-OR")) (vec-conj (core "VEC-CONJ"))
       (count-g (face "COUNT-G")) (count-t (face "COUNT-T")) (count-p (face "COUNT-P"))
       (nth-g (face "NTH-G")) (nth-t (face "NTH-T"))
       (conj-g (face "CONJ-G")) (conj-t (face "CONJ-T")))
  (format t " count, on a 32-item Seq~%")
  (multiple-value-call #'report-line "Coalton vec-count, direct" (timing (funcall vec-count cv)))
  (multiple-value-call #'report-line "-G generic on the PVEC wrapper" (timing (funcall count-g pv)))
  (multiple-value-call #'report-line "-P protocol macro, same" (timing (funcall count-p pv)))
  (multiple-value-call #'report-line "-T etypecase on PVEC" (timing (funcall count-t pv)))
  (multiple-value-call #'report-line "CL:LENGTH on the PSEQ wrapper" (timing (length ps)))
  (let ((seq-class (find-class (find-symbol "SEQ" "COALTON/SEQ") nil)))
    (if seq-class
        (let ((gf (eval `(progn (defgeneric count-c (c))
                                (defmethod count-c ((c ,(class-name seq-class)))
                                  (funcall ,vec-count c))
                                #'count-c))))
          (multiple-value-call #'report-line "generic on Coalton's own Seq class" (timing (funcall gf cv))))
        (format t "  ~40A not possible: Seq is not a class in this mode~%" "generic on Coalton's own Seq class")))
  (format t " count, cycling through a list, a vector and a PVEC~%")
  (multiple-value-call #'report-line "-G generic" (timing (funcall count-g (svref mixed (mod i 3)))))
  (multiple-value-call #'report-line "-T etypecase" (timing (funcall count-t (svref mixed (mod i 3)))))
  (format t " nth 17, on a 32-item Seq~%")
  (multiple-value-call #'report-line "Coalton vec-nth-or, direct" (timing (funcall vec-nth-or cv 17 nil)))
  (multiple-value-call #'report-line "-G generic on the PVEC wrapper" (timing (funcall nth-g pv 17)))
  (multiple-value-call #'report-line "-T etypecase on PVEC" (timing (funcall nth-t pv 17)))
  (multiple-value-call #'report-line "CL:ELT on the PSEQ wrapper" (timing (elt ps 17)))
  (format t " conj, onto a 32-item Seq (allocates a new Seq each time)~%")
  (multiple-value-call #'report-line "Coalton vec-conj, direct" (timing (funcall vec-conj cv 99)))
  (multiple-value-call #'report-line "-G generic on the PVEC wrapper" (timing (funcall conj-g pv 99)))
  (multiple-value-call #'report-line "-T etypecase on PVEC" (timing (funcall conj-t pv 99))))

;;; --- 4. walking a Seq with FIRST and REST ---------------------------------------------------

(format t "~%4. Walking a 1000-item Seq from the front, per walk, median of 3 runs~%")
(let* ((cv (coalton-vec 1000))
       (walks (max 1 (floor *iterations* 1000)))
       (vec-count (core "VEC-COUNT")) (vec-nth-or (core "VEC-NTH-OR")) (vec-drop (core "VEC-DROP")))
  (flet ((walk-by-drop ()
           ;; REST makes a new Seq without its first item.
           (loop with v = cv with sum = 0
                 until (zerop (funcall vec-count v))
                 do (incf sum (funcall vec-nth-or v 0 0))
                    (setf v (funcall vec-drop v 1))
                 finally (return sum)))
         (walk-by-view ()
           ;; REST is the same Seq with the offset one further on, as Clojure's vector seq is.
           (loop with n = (funcall vec-count cv) with sum = 0
                 for offset from 0 below n
                 do (incf sum (funcall vec-nth-or cv offset 0))
                 finally (return sum))))
    (check "both walks give the same sum" (walk-by-drop) (walk-by-view))
    (let ((*iterations* walks))
      (multiple-value-call #'report-line "REST as a new Seq (seq:drop 1)" (timing (walk-by-drop)))
      (multiple-value-call #'report-line "REST as an offset into the same Seq" (timing (walk-by-view))))))

(uiop:delete-directory-tree *out* :validate t)
(format t "~%measure: ~D check~:P failed~%" *failures*)
(uiop:quit (if (zerop *failures*) 0 1))
