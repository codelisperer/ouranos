;;;; core.lisp --- the Coalton half of the #19 prototype: Coalton's Seq and HashMap with a
;;;; monomorphic face that CL can call (docs/coalton-patterns.md §5).
;;;;
;;;; Not a shipped system. measure.lisp compiles and loads this file; aion/docs/iseq-design.md
;;;; reports what it measured.
;;;;
;;;; A CL user's elements and keys are any CL objects, so they are held in LispObject, a type
;;;; whose representation is CL:T. Its equality is CL:EQUAL and its hash is CL:SXHASH, which
;;;; agree: (equal a b) implies (= (sxhash a) (sxhash b)). Every function a CL caller uses is
;;;; monomorphic in LispObject, because a function with a Hash constraint takes a hidden
;;;; dictionary argument and cannot be called from CL (§5). Lookups return a default the
;;;; caller supplies instead of an Optional, because an Optional crossing into CL is not
;;;; checked and None is true in CL (§5y, §5z).

(cl:defpackage #:aion-iseq-proto/core
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames (#:seq #:coalton/seq) (#:hm #:coalton/hashmap) (#:hash #:coalton/hash))
  (:export #:LispObject
           #:vec-empty #:vec-conj #:vec-count #:vec-nth-or #:vec-drop
           #:map-empty #:map-assoc #:map-count #:map-get-or))

(cl:in-package #:aion-iseq-proto/core)

(named-readtables:in-readtable coalton:coalton)

(coalton-toplevel
  (repr :native cl:t)
  (define-type LispObject)

  (define-instance (Eq LispObject)
    (define (== a b)
      (lisp (-> Boolean) (a b) (cl:equal a b))))

  (hash:define-sxhash-hasher LispObject)

  ;; Seq, an RRB vector.
  (declare vec-empty (Seq LispObject))
  (define vec-empty (seq:new))

  (declare vec-conj (Seq LispObject * LispObject -> Seq LispObject))
  (define (vec-conj v x) (seq:push v x))

  (declare vec-count (Seq LispObject -> UFix))
  (define (vec-count v) (seq:size v))

  (declare vec-drop (Seq LispObject * UFix -> Seq LispObject))
  (define (vec-drop v n) (seq:drop v n))

  (declare vec-nth-or (Seq LispObject * UFix * LispObject -> LispObject))
  (define (vec-nth-or v i default)
    (match (seq:get v i)
      ((Some x) x)
      ((None) default)))

  ;; HashMap, a HAMT, keyed by EQUAL.
  (declare map-empty (hm:HashMap LispObject LispObject))
  (define map-empty hm:empty)

  (declare map-assoc (hm:HashMap LispObject LispObject * LispObject * LispObject
                      -> hm:HashMap LispObject LispObject))
  (define (map-assoc m k v) (hm:insert m k v))

  (declare map-count (hm:HashMap LispObject LispObject -> Integer))
  (define (map-count m) (hm:count m))

  (declare map-get-or (hm:HashMap LispObject LispObject * LispObject * LispObject -> LispObject))
  (define (map-get-or m k default)
    (match (hm:lookup m k)
      ((Some x) x)
      ((None) default))))
