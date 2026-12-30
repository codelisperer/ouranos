;;;; retrieval-structure-tests.lisp --- the heading and token-budget chunker, and llama-server's
;;;; tokens (#1457).
;;;;
;;;; In the CHUNKERS suite, which needs no database. The chunker tests use a tokenizer that
;;;; makes each word one token, so a test can say how many tokens a text has by counting its
;;;; words. The llama-server tests run a local HTTP server that answers /tokenize as
;;;; llama-server does.

(in-package #:praxeon/retrieval/tests)

(in-suite chunkers)

(defun %space-p (char) (member char '(#\Space #\Newline #\Tab #\Return)))

(defclass %word-tokenizer (rt:model-tokenizer) ()
  (:documentation "Each word is one token, starting at the word and running to the next one."))

(defmethod rt:model-tokenizer-id ((tokenizer %word-tokenizer)) "words/1")

(defmethod rt:token-starts ((tokenizer %word-tokenizer) text)
  (coerce (loop for i from 0 below (length text)
                when (or (zerop i)
                         (and (not (%space-p (char text i))) (%space-p (char text (1- i)))))
                  collect i)
          'vector))

(defclass %fixed-tokenizer (rt:model-tokenizer)
  ((starts :initarg :starts :reader %fixed-starts)
   (text :initarg :text :initform nil :reader %fixed-text))
  (:documentation "Returns STARTS whatever the text, to check what the chunker accepts. When TEXT
is given, a piece of TEXT gets the STARTS that fall inside it, moved to the piece's own offsets,
with 0 first when the piece starts inside a token, so a piece counts as many tokens alone as it
does inside TEXT. The chunker tokenizes each chunk again on its own (#1457's review)."))

(defmethod rt:model-tokenizer-id ((tokenizer %fixed-tokenizer)) "fixed/1")
(defmethod rt:token-starts ((tokenizer %fixed-tokenizer) text)
  (let ((whole (%fixed-text tokenizer)) (starts (%fixed-starts tokenizer)))
    (if (or (null whole) (string= text whole))
        starts
        (let* ((at (search text whole))
               (inside (loop for start across starts
                             when (and (<= at start) (< start (+ at (length text))))
                               collect (- start at))))
          (coerce (if (eql 0 (first inside)) inside (cons 0 inside)) 'vector)))))

(defclass %merging-tokenizer (rt:model-tokenizer) ()
  (:documentation "A byte-fallback tokenizer over UTF-8 octets whose only merge joins the octet of
\"a\", 97, with 195, the first octet of e-acute. Each token starts at the character its first
octet belongs to, as MAKE-LLAMA-SERVER-TOKENIZER reports it. \"aéb\" is [97,195] [169] [98],
three tokens starting at 0, 1 and 2, while \"éb\" alone is [195] [169] [98], three tokens
starting at 0, 0 and 1 (#1457's review)."))

(defmethod rt:model-tokenizer-id ((tokenizer %merging-tokenizer)) "merging/1")
(defmethod rt:token-starts ((tokenizer %merging-tokenizer) text)
  ;; OWNER holds, for each octet, the index of the character it belongs to.
  (let* ((octets (sb-ext:string-to-octets text :external-format :utf-8))
         (owner (coerce (loop for char across text
                              for i from 0
                              nconc (make-list (length (sb-ext:string-to-octets
                                                        (string char) :external-format :utf-8))
                                               :initial-element i))
                        'vector)))
    (coerce (loop with j = 0
                  while (< j (length octets))
                  collect (aref owner j)
                  do (incf j (if (and (= 97 (aref octets j)) (< (1+ j) (length octets))
                                      (= 195 (aref octets (1+ j))))
                                 2 1)))
            'vector)))

(defun %structure-chunks (text &rest settings)
  (rt:chunk-section (apply #'make-instance 'rt:structure-chunker
                           :tokenizer (make-instance '%word-tokenizer) settings)
                    (sec "s" text)))

(defun %words (tag count)
  "A paragraph of COUNT words, the first TAG and the others w2, w3 and so on."
  (format nil "~A~{ w~D~}" tag (loop for i from 2 to count collect i)))

(defun %lines (&rest lines)
  (format nil "~{~A~^~%~}" lines))

(test (a-section-within-the-token-budget-is-one-whole-section-chunk :suite chunkers)
  (let* ((text (%lines "# Scope" "" (%words "alpha" 8)))   ; 10 tokens
         (chunks (%structure-chunks text :budget 10 :overlap 2)))
    (is (= 1 (length chunks)))
    (is (eq :whole-section (rt:chunk-boundary (first chunks))))
    (is (null (rt:chunk-sub-locator (first chunks))))
    (is (string= text (rt:chunk-text (first chunks))))))

(test (a-long-section-is-split-at-headings-then-packed-into-whole-paragraphs :suite chunkers)
  ;; Intro 5 tokens; "# Scope" 2, alpha 6, beta 6; "## Exclusions" 2, gamma 3: 24 in all.
  (let* ((alpha (%words "alpha" 6)) (beta (%words "beta" 6)) (gamma (%words "gamma" 3))
         (text (%lines (%words "intro" 5) "" "# Scope" "" alpha "" beta "" "## Exclusions" ""
                       gamma ""))
         (chunks (%structure-chunks text :budget 10 :overlap 2)))
    (is (equal (list nil "Scope, part 1" "Scope, part 2" "Scope > Exclusions")
               (mapcar #'rt:chunk-sub-locator chunks)))
    (is (every (lambda (c) (eq :whole-paragraph (rt:chunk-boundary c))) chunks))
    (is (equal (list (%words "intro" 5) (%lines "# Scope" "" alpha) beta
                     (%lines "## Exclusions" "" gamma))
               (mapcar #'rt:chunk-text chunks))
        "each chunk is whole paragraphs of the section's own text, heading line included")))

(test (a-paragraph-over-the-budget-is-cut-into-overlapping-windows :suite chunkers)
  ;; Budget 10 and overlap 3: the windows of 25 tokens start at tokens 0, 7, 14 and 21.
  (let* ((long (%words "w1" 25))
         (chunks (%structure-chunks (%lines "short one" "" long) :budget 10 :overlap 3)))
    (is (equal '("part 1" "part 2" "part 3" "part 4" "part 5")
               (mapcar #'rt:chunk-sub-locator chunks)))
    (is (equal '(:whole-paragraph :window :window :window :window)
               (mapcar #'rt:chunk-boundary chunks)))
    (is (equal (list "short one"
                     (format nil "w1~{ w~D~}" (loop for i from 2 to 10 collect i))
                     (format nil "~{w~D~^ ~}" (loop for i from 8 to 17 collect i))
                     (format nil "~{w~D~^ ~}" (loop for i from 15 to 24 collect i))
                     (format nil "~{w~D~^ ~}" (loop for i from 22 to 25 collect i)))
               (mapcar #'rt:chunk-text chunks))
        "each window is 10 tokens or fewer, and shares 3 with the one before")))

(test (headings-are-atx-lines-outside-fenced-code :suite chunkers)
  (let ((parts (rc::%heading-parts
                (%lines "# A" "x" "```" "# not a heading" "```" "## B ##" "y" "#tag z"
                        "####### seven" "    # four spaces" "   ### C#" "w"))))
    (is (equal '(("A") ("A" "B") ("A" "B" "C#")) (mapcar #'third parts))
        "a fenced line, #tag, seven #s and four spaces of indent are not headings; a closing ## is not part of the title, and C# keeps its #")
    (is (= 0 (first (first parts))))))

(test (a-fence-closes-only-on-a-fence-of-its-own-character-at-least-as-long :suite chunkers)
  ;; From #1477's review: ``` inside a ```` block, ~~~ inside a ``` block, and ``` followed by
  ;; text close nothing, so the # lines after them are still code.
  (let ((parts (rc::%heading-parts
                (%lines "# A" "````" "```" "# no1" "````" "## B" "```" "~~~" "# no2" "``` x"
                        "# no3" "```" "### C"))))
    (is (equal '(("A") ("A" "B") ("A" "B" "C")) (mapcar #'third parts)))))

(defun %fixed-chunks (text starts budget overlap)
  (rt:chunk-section (make-instance 'rt:structure-chunker
                                   :tokenizer (make-instance '%fixed-tokenizer :starts starts
                                                                               :text text)
                                   :budget budget :overlap overlap)
                    (sec "s" text)))

(test (a-paragraph-that-starts-inside-a-token-keeps-its-first-characters :suite chunkers)
  ;; From #1477's review: the token at 2 holds the blank line and the paragraph's "b".
  (let ((chunks (%fixed-chunks (format nil "a~%~%bcdefghi") #(0 2 4 6 8 10) 2 0)))
    (is (equal '("a" "bcd" "efgh" "i") (mapcar #'rt:chunk-text chunks)))
    (is (equal '(:whole-paragraph :window :window :window) (mapcar #'rt:chunk-boundary chunks)))))

(test (a-window-never-ends-between-tokens-that-start-at-the-same-offset :suite chunkers)
  ;; From #1477's review: the two tokens at offset 1 encode the one character e-acute.
  (let ((text (format nil "a~Cb" (code-char #xE9))))
    (is (equal (list "a" (string (code-char #xE9)) "b")
               (mapcar #'rt:chunk-text (%fixed-chunks text #(0 1 1 2) 2 0)))
        "each window holds whole characters, and at most 2 tokens")
    (signals error (%fixed-chunks text #(0 1 1 2) 1 0)
      "a character that needs more tokens than the budget cannot be cut")))

(test (every-chunk-holds-the-budget-when-tokenized-on-its-own :suite chunkers)
  "From #1457's review. With the merging tokenizer, \"aéb\" is three tokens starting at 0, 1 and
2. At a budget of 2 with an overlap of 1, the section's counts make \"aé\" and \"éb\" two
tokens each, but \"éb\" alone is three, so it is cut again, into \"é\" and \"b\". At a budget
of 1, e-acute alone needs two tokens, and the chunker signals an error. Control: the tokenizer
counts \"aé\" as 2 and \"éb\" as 3, and the section as 3."
  (let* ((tokenizer (make-instance '%merging-tokenizer))
         (e-acute (string (code-char #xE9)))
         (text (format nil "a~Ab" e-acute)))
    (flet ((count-of (string) (length (rt:token-starts tokenizer string)))
           (chunks (budget overlap)
             (rt:chunk-section (make-instance 'rt:structure-chunker :tokenizer tokenizer
                                                                    :budget budget :overlap overlap)
                               (sec "s" text))))
      (is (equal '(3 2 3) (list (count-of text) (count-of (format nil "a~A" e-acute))
                                (count-of (format nil "~Ab" e-acute)))))
      (let ((texts (mapcar #'rt:chunk-text (chunks 2 1))))
        (is (equal (list (format nil "a~A" e-acute) e-acute "b") texts))
        (is (every (lambda (chunk-text) (<= (count-of chunk-text) 2)) texts)))
      (signals error (chunks 1 0)))))

(test (text-before-the-first-heading-has-no-heading-path :suite chunkers)
  (is (equal '(nil ("A")) (mapcar #'third (rc::%heading-parts (%lines "lead" "# A" "x"))))))

(test (a-structure-chunker-refuses-bad-settings-and-names-them-in-its-id :suite chunkers)
  (let ((words (make-instance '%word-tokenizer)))
    (signals error (make-instance 'rt:structure-chunker))
    (signals error (make-instance 'rt:structure-chunker :tokenizer words :budget 0))
    (signals error (make-instance 'rt:structure-chunker :tokenizer words :budget 10 :overlap 10))
    (signals error (make-instance 'rt:structure-chunker :tokenizer words :overlap -1))
    (is (string= "structure/1:words/1:512:64"
                 (rt:chunker-id (make-instance 'rt:structure-chunker :tokenizer words))))
    (is (string/= (rt:chunker-id (make-instance 'rt:structure-chunker :tokenizer words))
                  (rt:chunker-id (make-instance 'rt:structure-chunker :tokenizer words
                                                                      :overlap 32)))
        "a change of setting is a change of id, so the corpus is re-chunked")))

(test (offsets-that-are-not-offsets-into-the-text-are-refused :suite chunkers)
  (flet ((chunk-with (starts)
           (rt:chunk-section (make-instance 'rt:structure-chunker
                                            :tokenizer (make-instance '%fixed-tokenizer
                                                                      :starts starts))
                             (sec "s" "some text"))))
    (signals rt:bad-token-starts (chunk-with #(0 5 3)))
    (signals rt:bad-token-starts (chunk-with #(1 2)))
    (signals rt:bad-token-starts (chunk-with #(0 9)))
    (signals rt:bad-token-starts (chunk-with '(0 2)))
    (is (= 1 (length (chunk-with #(0 5)))) "control: offsets into the text are accepted")))

;;; --- llama-server's /tokenize ----------------------------------------------------------

(defun %tokenize-server (reply)
  "A handler answering every request with REPLY, a JSON string, and a cons whose car collects
the request bodies."
  (let ((seen (list nil)))
    (values (lambda (request stream)
              (push (aion/test-http:request-body-string request) (car seen))
              (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json"))
                                             reply))
            seen)))

(test (llama-server-pieces-give-each-token-its-start-in-the-text :suite chunkers)
  ;; "Hi é!": the model's space prefix on the first piece, and é split into its two octets.
  (multiple-value-bind (handler seen)
      (%tokenize-server "{\"tokens\":[{\"id\":1,\"piece\":\" Hi\"},{\"id\":2,\"piece\":\" \"},
                          {\"id\":3,\"piece\":[195]},{\"id\":4,\"piece\":[169]},
                          {\"id\":5,\"piece\":\"!\"}]}")
    (aion/test-http:with-server (s handler)
      (let ((tokenizer (rt:make-llama-server-tokenizer (aion/test-http:server-url s "/")
                                                       "some-model")))
        (is (equalp #(0 2 3 3 4) (rt:token-starts tokenizer (format nil "Hi ~C!"
                                                                    (code-char #xE9)))))
        (let ((body (com.inuoe.jzon:parse (first (car seen)))))
          (is (string= (format nil "Hi ~C!" (code-char #xE9)) (gethash "content" body)))
          (is (eq t (gethash "with_pieces" body)))
          (is (eq nil (gethash "add_special" body))))
        (is (string= "structure/1:some-model:512:64"
                     (rt:chunker-id (make-instance 'rt:structure-chunker
                                                   :tokenizer tokenizer))))))))

(test (a-llama-server-tokenizer-sends-its-key-only-when-it-has-one :suite chunkers)
  "A llama-server started with --api-key-file answers /tokenize only with a key (#1517)."
  (flet ((authorization (&rest arguments)
           (let ((sent :none))
             (aion/test-http:with-server
                 (s (lambda (request stream)
                      (setf sent (aion/test-http:request-header request "Authorization"))
                      (aion/test-http:write-response
                       stream 200 '(("Content-Type" . "application/json"))
                       "{\"tokens\":[{\"id\":1,\"piece\":\"Hi\"}]}")))
               (rt:token-starts (apply #'rt:make-llama-server-tokenizer
                                       (aion/test-http:server-url s "") "some-model" arguments)
                                "Hi"))
             sent)))
    (is (equal "Bearer the-key" (authorization :api-key "the-key")))
    (is (null (authorization)))))

(test (octets-that-complete-a-character-and-start-the-next-advance-the-offset :suite chunkers)
  ;; From #1477's review: "a" and the first octet of e-acute in one piece, the second octet in
  ;; the next.
  (multiple-value-bind (handler seen)
      (%tokenize-server "{\"tokens\":[{\"id\":1,\"piece\":[97,195]},{\"id\":2,\"piece\":[169]}]}")
    (declare (ignore seen))
    (aion/test-http:with-server (s handler)
      (is (equalp #(0 1) (rt:token-starts (rt:make-llama-server-tokenizer
                                           (aion/test-http:server-url s "") "some-model")
                                          (format nil "a~C" (code-char #xE9))))))))

(test (llama-server-pieces-that-do-not-spell-the-text-are-refused :suite chunkers)
  (multiple-value-bind (handler seen)
      (%tokenize-server "{\"tokens\":[{\"id\":1,\"piece\":\"Qx\"}]}")
    (declare (ignore seen))
    (aion/test-http:with-server (s handler)
      (let ((tokenizer (rt:make-llama-server-tokenizer (aion/test-http:server-url s "")
                                                       "some-model")))
        (handler-case (progn (rt:token-starts tokenizer "Qz") (fail "no condition"))
          (rt:tokenizer-mismatch (c)
            (is (= 1 (rt:tokenizer-mismatch-offset c)))
            (is (null (search "Qz" (princ-to-string c))) "the report does not carry the text")))
        (signals rt:tokenizer-mismatch (rt:token-starts tokenizer "Qx there"))))))
