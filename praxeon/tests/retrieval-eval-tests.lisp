;;;; retrieval-eval-tests.lisp --- the retrieval evaluation harness (#1460).
;;;;
;;;; The metrics and the loader need no database and are in the CHUNKERS suite. The fixture
;;;; corpus is synced and searched in RETRIEVAL, so it runs on Postgres and on SQLite, with the
;;;; WORD-EMBEDDER stand-in, and each strategy's figures are asserted.

(in-package #:praxeon/retrieval/tests)

(in-suite chunkers)

(defun %close-to (expected actual)
  (< (abs (- expected actual)) 1d-9))

(defun %gain-at (position) (/ 1d0 (log (+ position 1d0) 2d0)))

(test (recall-at-k-counts-the-relevant-ids-in-the-top-k-once-each :suite chunkers)
  (is (%close-to 0.5d0 (praxeon/retrieval/metrics:recall-at 2 '("a" "b" "c") '("b" "e"))))
  (is (%close-to 0d0 (praxeon/retrieval/metrics:recall-at 1 '("a" "b" "c") '("b" "e"))))
  (is (%close-to 1d0 (praxeon/retrieval/metrics:recall-at 3 '("a" "b" "e") '("b" "e"))))
  (is (%close-to 0.5d0 (praxeon/retrieval/metrics:recall-at 2 '("b" "b" "c") '("b" "c" "x" "y")))
      "a repeated id is one entry of the top k, so the top 2 here is b and c")
  (is (%close-to 0d0 (praxeon/retrieval/metrics:recall-at 5 '("a") '()))
      "no relevant ids is 0, not a division by zero"))

(test (reciprocal-rank-is-one-over-the-first-relevant-position :suite chunkers)
  (is (%close-to (/ 1d0 3) (praxeon/retrieval/metrics:reciprocal-rank '("a" "b" "c") '("c"))))
  (is (%close-to 1d0 (praxeon/retrieval/metrics:reciprocal-rank '("c" "a") '("c" "a"))))
  (is (%close-to 0.5d0 (praxeon/retrieval/metrics:reciprocal-rank '("a" "a" "b") '("b")))
      "a repeated id keeps its first position only")
  (is (%close-to 0d0 (praxeon/retrieval/metrics:reciprocal-rank '("a" "b") '("z")))))

(test (ndcg-at-k-compares-the-ranking-with-the-best-possible-one :suite chunkers)
  (is (%close-to (/ (+ (%gain-at 2) (%gain-at 3)) (+ (%gain-at 1) (%gain-at 2)))
                 (praxeon/retrieval/metrics:ndcg-at 3 '("a" "b" "c") '("b" "c"))))
  (is (%close-to 1d0 (praxeon/retrieval/metrics:ndcg-at 3 '("b" "c" "a") '("b" "c")))
      "the relevant ids first is the best ranking")
  (is (%close-to 1d0 (praxeon/retrieval/metrics:ndcg-at 1 '("b") '("b" "c")))
      "with k 1, the best possible top 1 holds one relevant id")
  (is (%close-to (/ (%gain-at 2) (%gain-at 1))
                 (praxeon/retrieval/metrics:ndcg-at 3 '("b" "b" "c") '("c")))
      "the repeat of b does not push c to position 3")
  (is (%close-to 0d0 (praxeon/retrieval/metrics:ndcg-at 3 '("a") '()))))

(test (the-mean-of-no-figures-is-zero :suite chunkers)
  (is (%close-to 0d0 (praxeon/retrieval/metrics:mean '())))
  (is (%close-to 0.5d0 (praxeon/retrieval/metrics:mean '(1d0 0d0)))))

(defun %eval-fixture ()
  (asdf:system-relative-pathname :praxeon "tests/fixtures/retrieval-eval/questions.jsonl"))

(test (a-labelled-set-is-read-from-json-lines-and-blank-lines-are-skipped :suite chunkers)
  (let ((questions (rt:load-eval-questions (%eval-fixture))))
    (is (equal '("when is my payout sent" "refund for error TS-999" "privacy of my data")
               (mapcar #'rt:eval-question-query questions)))
    (is (equal '(("handbook" . "payouts") ("handbook" . "disputes"))
               (rt:eval-question-answers (first questions))))
    (is (equal '(("doc-1" . "4"))
               (rt:eval-question-answers (rt:make-eval-question :query "q" :document-id "doc-1"
                                                                :section-id "4")))
        "a question made with DOCUMENT-ID and SECTION-ID still names its one section")))

(defun %load-lines (&rest lines)
  (uiop:with-temporary-file (:pathname path :stream out :external-format :utf-8)
    (format out "~{~A~%~}" lines)
    (finish-output out)
    (close out)
    (rt:load-eval-questions path)))

(test (a-line-that-is-not-a-labelled-question-is-refused-with-its-number :suite chunkers)
  (flet ((refused-line (&rest lines)
           (handler-case (progn (apply #'%load-lines lines) nil)
             (rt:invalid-eval-question (c)
               (is (null (search "secret" (princ-to-string c))) "the report leaves the text out")
               (rt:invalid-eval-question-line c)))))
    (let ((good "{\"question\": \"q\", \"relevant\": [{\"document\": \"d\", \"section\": \"s\"}]}"))
      (is (eql 2 (refused-line good "{\"question\": \"secret\"")))
      (is (eql 2 (refused-line good "{\"question\": \"secret\", \"relevant\": []}")))
      (is (eql 3 (refused-line good "" "{\"question\": \"secret\", \"relevant\": [{\"document\": \"d\"}]}")))
      (is (eql 1 (refused-line "[\"secret\"]")))
      (is (= 1 (length (%load-lines good))) "control: the good line alone loads"))))

;;; --- the fixture corpus, in RETRIEVAL ------------------------------------------------------

(in-suite retrieval)

(defparameter +eval-handbook+
  ;; WORD-EMBEDDER embeds a text by its counts of "payout", "refund" and "privacy".
  (list (sec "payouts" "A payout is sent every Friday." :document-id "handbook")
        (sec "refunds" "A refund takes five days. A refund needs a receipt." :document-id "handbook")
        (sec "privacy" "Privacy: we never sell your data." :document-id "handbook")
        (sec "errors" "Error TS-999 appears when a card expires." :document-id "handbook")
        (sec "disputes" "A refund or payout dispute goes to support." :document-id "handbook")))

(test each-passage-records-the-stage-that-ranked-it
  (with-store (store)
    (let ((corpus (rt:make-corpus store "handbook"))
          (embedder (make-instance 'word-embedder)))
      (rt:ingest corpus +eval-handbook+ embedder)
      (flet ((stages (result)
               (remove-duplicates (mapcar #'rt:passage-stage (rt:retrieval-result-passages result)))))
        (is (equal '(:vector) (stages (rt:retrieve-similar corpus embedder "payout"))))
        (is (equal '(:keyword) (stages (rt:retrieve-keyword corpus "payout" :locale "en"))))
        (is (equal '(:fused) (stages (rt:retrieve-hybrid corpus embedder "payout" :locale "en"))))
        (is (equal '(nil) (stages (rt:retrieve-whole corpus))) "a result that is not ranked")))))

(test evaluate-retrieval-reports-recall-mrr-and-ndcg-on-the-fixture-corpus
  (with-store (store)
    (let ((corpus (rt:make-corpus store "handbook"))
          (embedder (make-instance 'word-embedder))
          (questions (rt:load-eval-questions (%eval-fixture))))
      (rt:ingest corpus +eval-handbook+ embedder)
      (let* ((report (rt:evaluate-retrieval corpus embedder questions :k 2 :locale "en"))
             (by (lambda (s) (find s report :key (lambda (r) (getf r :strategy))))))
        ;; At k = 2, with WORD-EMBEDDER:
        ;; - similarity ranks refunds and disputes first for "refund for error TS-999", whose
        ;;   answer is errors, so that question scores 0 and the others 1: 2/3 for each figure;
        ;; - keywords put every answer first: 1 for each figure;
        ;; - hybrid merges refunds (1st by similarity, 2nd by keywords) above errors (3rd and
        ;;   1st), so errors is 2nd: recall 1, MRR (1 + 1/2 + 1) / 3, and nDCG
        ;;   (1 + 1/log2(3) + 1) / 3.
        (flet ((figures (strategy)
                 (let ((r (funcall by strategy)))
                   (list (getf r :hits) (getf r :section-recall) (getf r :mrr) (getf r :ndcg)))))
          (destructuring-bind (hits recall mrr ndcg) (figures :similar)
            (is (= 2 hits))
            (is (%close-to (/ 2d0 3) recall))
            (is (%close-to (/ 2d0 3) mrr))
            (is (%close-to (/ 2d0 3) ndcg)))
          (destructuring-bind (hits recall mrr ndcg) (figures :keyword)
            (is (= 3 hits))
            (is (%close-to 1d0 recall))
            (is (%close-to 1d0 mrr))
            (is (%close-to 1d0 ndcg)))
          (destructuring-bind (hits recall mrr ndcg) (figures :hybrid)
            (is (= 3 hits))
            (is (%close-to 1d0 recall))
            (is (%close-to (/ 5d0 6) mrr))
            (is (%close-to (/ (+ 2d0 (%gain-at 2)) 3) ndcg))))
        (is (every (lambda (r) (and (= 3 (getf r :questions)) (= 0 (getf r :incomplete))))
                   report))))))
