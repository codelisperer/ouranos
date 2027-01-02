;;;; face.lisp --- the CL half of the #19 prototype: the same three operations, COUNT, NTH and
;;;; CONJ, dispatched four ways, so measure.lisp can compare them.
;;;;
;;;; Not a shipped system. The names end in a letter for the way they dispatch:
;;;;   -G  CLOS generic functions, specialised on list, vector, and Aion's own wrapper structs
;;;;       PVEC and PMAP, which hold the Coalton value. Methods for other types can be added
;;;;       by anyone.
;;;;   -T  one function with ETYPECASE over the same types. The set of types is closed.
;;;;   -P  the same generic functions written with DEFINE-PROTOCOL, the Clojure-style macro
;;;;       below, to show what it expands to.
;;;;   PSEQ  a class that inherits SEQUENCE through SBCL's extensible sequences, so CL:LENGTH
;;;;       and CL:ELT work on it directly.
;;;; Specialising CLOS methods on Coalton's own types is measured in measure.lisp, not here,
;;;; because whether those are classes depends on the compilation mode.

(defpackage #:aion-iseq-proto
  (:use #:cl)
  (:local-nicknames (#:core #:aion-iseq-proto/core))
  (:export #:pvec #:pmap #:make-pvec #:make-pmap #:pvec-value #:pmap-value
           #:count-g #:nth-g #:conj-g #:count-t #:nth-t #:conj-t
           #:define-protocol #:count-p #:nth-p #:conj-p #:satisfies-p
           #:pseq #:make-pseq
           #:seq-view #:first-g #:rest-g))

(in-package #:aion-iseq-proto)

;;; The wrappers. Aion owns these types, so dispatching on them depends on nothing in
;;; Coalton's representation (docs/coalton-patterns.md §7).

(defstruct (pvec (:constructor %pvec (value))) (value nil :read-only t))
(defstruct (pmap (:constructor %pmap (value))) (value nil :read-only t))

(defun make-pvec (&rest items)
  (%pvec (reduce #'core:vec-conj items :initial-value core:vec-empty)))

(defun make-pmap (&rest keys-and-values)
  (%pmap (loop with m = core:map-empty
               for (k v) on keys-and-values by #'cddr
               do (setf m (core:map-assoc m k v))
               finally (return m))))

(defmethod print-object ((v pvec) stream)
  (print-unreadable-object (v stream :type t) (format stream "~D" (core:vec-count (pvec-value v)))))

(defmethod print-object ((m pmap) stream)
  (print-unreadable-object (m stream :type t) (format stream "~D" (core:map-count (pmap-value m)))))

;;; -G: CLOS generic functions.

(defgeneric count-g (collection))
(defmethod count-g ((c list)) (length c))
(defmethod count-g ((c vector)) (length c))
(defmethod count-g ((c pvec)) (core:vec-count (pvec-value c)))
(defmethod count-g ((c pmap)) (core:map-count (pmap-value c)))

(defgeneric nth-g (collection index &optional default))
(defmethod nth-g ((c list) index &optional default)
  (let ((tail (nthcdr index c))) (if tail (car tail) default)))
(defmethod nth-g ((c vector) index &optional default)
  (if (< index (length c)) (aref c index) default))
(defmethod nth-g ((c pvec) index &optional default)
  (core:vec-nth-or (pvec-value c) index default))

(defgeneric conj-g (collection item))
(defmethod conj-g ((c list) item) (cons item c))
(defmethod conj-g ((c pvec) item) (%pvec (core:vec-conj (pvec-value c) item)))
(defmethod conj-g ((c pmap) item) (%pmap (core:map-assoc (pmap-value c) (car item) (cdr item))))

;;; -T: one closed function per operation.

(defun count-t (c)
  (etypecase c
    (list (length c))
    (vector (length c))
    (pvec (core:vec-count (pvec-value c)))
    (pmap (core:map-count (pmap-value c)))))

(defun nth-t (c index &optional default)
  (etypecase c
    (list (let ((tail (nthcdr index c))) (if tail (car tail) default)))
    (vector (if (< index (length c)) (aref c index) default))
    (pvec (core:vec-nth-or (pvec-value c) index default))))

(defun conj-t (c item)
  (etypecase c
    (list (cons item c))
    (pvec (%pvec (core:vec-conj (pvec-value c) item)))
    (pmap (%pmap (core:map-assoc (pmap-value c) (car item) (cdr item))))))

;;; -P: a Clojure-style protocol macro. It names a group of generic functions, and
;;; EXTEND-PROTOCOL-style method definitions follow. What it adds over DEFGENERIC is the name
;;; of the group and SATISFIES-P; dispatch is DEFGENERIC's.

(defvar *protocols* (make-hash-table) "Protocol name -> the names of its generic functions.")

(defmacro define-protocol (name &body signatures)
  "Define the generic functions in SIGNATURES, each (FUNCTION-NAME LAMBDA-LIST), as protocol NAME."
  `(progn
     ,@(loop for (fname lambda-list) in signatures
             collect `(defgeneric ,fname ,lambda-list))
     (setf (gethash ',name *protocols*) ',(mapcar #'first signatures))
     ',name))

(defun satisfies-p (protocol object)
  "True when every generic function of PROTOCOL has a method applicable to OBJECT as its first
argument."
  (every (lambda (f)
           (some (lambda (m)
                   (let ((s (first (sb-mop:method-specializers m))))
                     (typep object s)))
                 (sb-mop:generic-function-methods (fdefinition f))))
         (gethash protocol *protocols*)))

(define-protocol iseq
  (count-p (collection))
  (nth-p (collection index &optional default))
  (conj-p (collection item)))

(defmethod count-p ((c list)) (length c))
(defmethod count-p ((c vector)) (length c))
(defmethod count-p ((c pvec)) (core:vec-count (pvec-value c)))
(defmethod nth-p ((c list) index &optional default)
  (let ((tail (nthcdr index c))) (if tail (car tail) default)))
(defmethod nth-p ((c vector) index &optional default)
  (if (< index (length c)) (aref c index) default))
(defmethod nth-p ((c pvec) index &optional default)
  (core:vec-nth-or (pvec-value c) index default))
(defmethod conj-p ((c list) item) (cons item c))
(defmethod conj-p ((c pvec) item) (%pvec (core:vec-conj (pvec-value c) item)))
;; PMAP has two of the three methods and not NTH-P, so the control in measure.lisp tells EVERY
;; from SOME: a SATISFIES-P that asked for any one method would accept it.
(defmethod count-p ((c pmap)) (core:map-count (pmap-value c)))
(defmethod conj-p ((c pmap) item) (%pmap (core:map-assoc (pmap-value c) (car item) (cdr item))))

;;; FIRST and REST over a persistent vector, two ways, so measure.lisp can compare walking with
;;; each. Both dispatch through generic functions, as the protocol would.
;;;   PVIEW  what the design proposes: REST returns a new view, the same Seq and the next offset.
;;;   PVEC   REST returns a new PVEC holding the Seq without its first item (seq:drop).
;;; Each returns NIL for REST of the last item.

(defstruct (pview (:constructor %pview (value offset)))
  (value nil :read-only t) (offset 0 :type fixnum :read-only t))

(defun seq-view (v)
  "A view of the PVEC V from its first item, or NIL when V is empty."
  (and (plusp (core:vec-count (pvec-value v))) (%pview (pvec-value v) 0)))

(defgeneric first-g (s))
(defgeneric rest-g (s))
(defmethod first-g ((s pview)) (core:vec-nth-or (pview-value s) (pview-offset s) nil))
(defmethod rest-g ((s pview))
  (let ((next (1+ (pview-offset s))))
    (and (< next (core:vec-count (pview-value s))) (%pview (pview-value s) next))))
(defmethod first-g ((s pvec)) (core:vec-nth-or (pvec-value s) 0 nil))
(defmethod rest-g ((s pvec))
  (let ((v (core:vec-drop (pvec-value s) 1)))
    (and (plusp (core:vec-count v)) (%pvec v))))

;;; PSEQ: SBCL's extensible sequences. The class must inherit SEQUENCE and STANDARD-OBJECT,
;;; so it is a DEFCLASS rather than a DEFSTRUCT, and it is a second wrapper, not PVEC.

(defclass pseq (sequence standard-object)
  ((value :initarg :value :reader pseq-value)))

(defun make-pseq (&rest items)
  (make-instance 'pseq :value (reduce #'core:vec-conj items :initial-value core:vec-empty)))

(defmethod sb-sequence:length ((s pseq)) (core:vec-count (pseq-value s)))
(defmethod sb-sequence:elt ((s pseq) index) (core:vec-nth-or (pseq-value s) index nil))
