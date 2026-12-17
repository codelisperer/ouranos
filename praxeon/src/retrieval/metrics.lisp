;;;; retrieval/metrics.lisp --- recall@k, MRR and nDCG@k over ranked ids (#1460).
;;;;
;;;; The figures EVALUATE-RETRIEVAL reports for each strategy. Each takes the ids a retrieval
;;;; returned, best first, and the ids that answer the question, as lists of strings. Relevance
;;;; is binary: an id answers the question or it does not.
;;;;
;;;; A REPEATED ID COUNTS ONCE, at its first position. Retrieval returns chunks and the labels
;;;; name sections, so the shell maps each passage to its section id, and two chunks of one
;;;; section then share an id. Counting the second would let one section fill the top of a
;;;; ranking and score as several hits.
;;;;
;;;; Pure, and in Coalton as #1460 asks, called from the CL shell with lists of strings that it
;;;; checks first (docs/coalton-patterns.md §5y).

(cl:in-package #:praxeon/retrieval/metrics)
(named-readtables:in-readtable coalton:coalton)

(coalton-toplevel

  (declare %first-occurrences ((List String) -> (List String)))
  (define (%first-occurrences xs)
    "XS without repeats, each kept where it first appears."
    (list:reverse
     (fold (fn (acc x) (if (list:member x acc) acc (Cons x acc)))
           Nil
           xs)))

  (declare %ratio (UFix * UFix -> F64))
  (define (%ratio a b)
    "A / B as a double, or 0 when B is 0."
    (if (== b 0)
        0
        (lisp (-> F64) (a b) (cl:/ (cl:coerce a 'cl:double-float) b))))

  (declare %divide (F64 * F64 -> F64))
  (define (%divide a b)
    (if (== b 0)
        0
        (lisp (-> F64) (a b) (cl:/ a b))))

  (declare recall-at (UFix * (List String) * (List String) -> F64))
  (define (recall-at k retrieved relevant)
    "The share of the RELEVANT ids that are among the first K of RETRIEVED, from 0 to 1. 0 when
RELEVANT is empty."
    (let ((wanted (%first-occurrences relevant))
          (top (list:take k (%first-occurrences retrieved))))
      (%ratio (list:length (list:filter (fn (id) (list:member id top)) wanted))
              (list:length wanted))))

  (declare %first-hit (UFix * (List String) * (List String) -> UFix))
  (define (%first-hit position ids relevant)
    "The position, counting from POSITION, of the first of IDS in RELEVANT, or 0 if none is."
    (match ids
      ((Nil) 0)
      ((Cons id rest)
       (if (list:member id relevant)
           position
           (%first-hit (+ position 1) rest relevant)))))

  (declare reciprocal-rank ((List String) * (List String) -> F64))
  (define (reciprocal-rank retrieved relevant)
    "1 / the position of the first RELEVANT id in RETRIEVED, counting from 1, or 0 if none is
there. The mean of this over a set of questions is the MRR."
    (let ((position (%first-hit 1 (%first-occurrences retrieved) relevant)))
      (%ratio 1 position)))

  (declare %gain (UFix -> F64))
  (define (%gain position)
    "The discounted gain of a relevant id at POSITION, counting from 1: 1 / log2(POSITION + 1)."
    (lisp (-> F64) (position) (cl:/ 1d0 (cl:log (cl:+ position 1d0) 2d0))))

  (declare %dcg (UFix * (List String) * (List String) -> F64))
  (define (%dcg position ids relevant)
    "The discounted cumulative gain of IDS, the first of which is at POSITION."
    (match ids
      ((Nil) 0)
      ((Cons id rest)
       (+ (if (list:member id relevant) (%gain position) 0)
          (%dcg (+ position 1) rest relevant)))))

  (declare %ideal-dcg (UFix * UFix -> F64))
  (define (%ideal-dcg position n)
    "The gains of positions POSITION to N: the DCG of a ranking with N relevant ids at the top."
    (if (> position n)
        0
        (+ (%gain position) (%ideal-dcg (+ position 1) n))))

  (declare ndcg-at (UFix * (List String) * (List String) -> F64))
  (define (ndcg-at k retrieved relevant)
    "The DCG of the first K of RETRIEVED over the DCG of the best possible first K, from 0 to 1.
0 when RELEVANT is empty."
    (let ((wanted (%first-occurrences relevant))
          (top (list:take k (%first-occurrences retrieved))))
      (%divide (%dcg 1 top wanted) (%ideal-dcg 1 (min k (list:length wanted))))))

  (declare mean ((List F64) -> F64))
  (define (mean xs)
    "The mean of XS, or 0 when XS is empty."
    (%divide (fold + 0 xs) (lisp (-> F64) (xs) (cl:coerce (cl:length xs) 'cl:double-float)))))
