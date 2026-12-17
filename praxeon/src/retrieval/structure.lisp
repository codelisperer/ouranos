;;;; retrieval/structure.lisp --- a chunker that splits at headings and by a token budget (#1457).
;;;;
;;;; STRUCTURE-CHUNKER cuts a section in two steps. It first splits the section at its
;;;; Markdown heading lines, the form a document parser's output is put into before it is
;;;; synced. It then packs each heading's text into chunks of whole paragraphs that fit a token
;;;; budget, and cuts a paragraph longer than the budget into overlapping windows.
;;;;
;;;; Tokens are counted by a MODEL-TOKENIZER, so that the budget is measured in the embedding
;;;; model's own tokens. The tokenizer reports where each token starts in the text, and the
;;;; chunker cuts at those offsets, so every chunk is a piece of the section's own text.

(in-package #:praxeon/retrieval/corpus)

;;; --- the tokenizer protocol ----------------------------------------------------

(defclass model-tokenizer () ()
  (:documentation "Something that splits text into a model's tokens. A method on TOKEN-STARTS
says where each token starts; MODEL-TOKENIZER-ID names the tokenizer."))

(defgeneric token-starts (tokenizer text)
  (:documentation "The character offset in TEXT at which each of its tokens starts, in order, as
a vector of integers. Its length is the number of tokens. The offsets never decrease, the first
is 0 when TEXT is not empty, and each is below (LENGTH TEXT). Two tokens may start at the same
offset when they encode parts of one character."))

(defgeneric model-tokenizer-id (tokenizer)
  (:documentation "A string naming the tokenizer, for example the model it belongs to. It is
part of STRUCTURE-CHUNKER's id, so a corpus is re-chunked when the tokenizer changes."))

(define-condition bad-token-starts (retrieval-error)
  ((tokenizer :initarg :tokenizer :reader bad-token-starts-tokenizer)
   (problem :initarg :problem :reader bad-token-starts-problem))
  (:report (lambda (c s)
             (format s "Tokenizer ~A returned token offsets the chunker cannot use: ~A"
                     (model-tokenizer-id (bad-token-starts-tokenizer c))
                     (bad-token-starts-problem c))))
  (:documentation "TOKEN-STARTS returned something other than offsets into the text. The report
gives the offsets' problem, never the text."))

(defun %checked-token-starts (tokenizer text)
  (let ((starts (token-starts tokenizer text))
        (n (length text)))
    (flet ((bad (problem) (error 'bad-token-starts :tokenizer tokenizer :problem problem)))
      (unless (vectorp starts) (bad (format nil "not a vector but a ~(~A~)" (type-of starts))))
      (when (and (plusp n) (zerop (length starts))) (bad "no tokens for a non-empty text"))
      (loop for previous = 0 then start
            for start across starts
            for i from 0
            do (unless (and (integerp start) (<= previous start) (< start n))
                 (bad (format nil "offset ~D is ~S, which is not an integer from ~D to ~D"
                              i start previous (1- n)))))
      (unless (or (zerop (length starts)) (zerop (aref starts 0)))
        (bad (format nil "the first token starts at ~D, not 0" (aref starts 0))))
      starts)))

(defun %lower-bound (starts offset)
  "The index of the first element of the sorted vector STARTS that is not below OFFSET."
  (let ((lo 0) (hi (length starts)))
    (loop while (< lo hi)
          do (let ((mid (floor (+ lo hi) 2)))
               (if (< (aref starts mid) offset) (setf lo (1+ mid)) (setf hi mid))))
    lo))

(defun %group-start (starts index)
  "INDEX, moved back to the first of the tokens that start at the same offset as it. Tokens that
share an offset encode one character between them, so a cut between them is not a cut."
  (%lower-bound starts (aref starts index)))

(defun %token-at (starts offset)
  "The index of the first token that holds the character at OFFSET: of the tokens starting at or
before it, the first of those that start at the last such offset. A paragraph can start inside a
token, when the token also holds the separator before it."
  (%group-start starts (max 0 (1- (%lower-bound starts (1+ offset))))))

(defun %tokens-between (starts start end)
  "The number of tokens that the text from START to END needs: the one holding START, and every
one that starts after it and before END."
  (- (%lower-bound starts end) (%token-at starts start)))

;;; --- headings ------------------------------------------------------------------

(defun %line-heading (text start end)
  "When the line from START to END is a Markdown ATX heading, its level (1 to 6) and its title
as two values; otherwise NIL. A heading is one to six #, then a space or the end of the line,
after at most three spaces of indentation. A closing run of # is not part of the title."
  (let* ((pos (or (position #\Space text :start start :end end :test-not #'char=) end))
         (hashes (or (position #\# text :start pos :end end :test-not #'char=) end))
         (level (- hashes pos)))
    (when (and (<= (- pos start) 3) (<= 1 level 6)
               (or (= hashes end) (member (char text hashes) '(#\Space #\Tab))))
      (let* ((title (string-trim '(#\Space #\Tab #\Return) (subseq text hashes end)))
             (last-other (position #\# title :from-end t :test-not #'char=)))
        ;; "## Title ##" has the title "Title" and "## ##" an empty one; "## C#" keeps its #.
        (cond ((null last-other) (setf title ""))
              ((and (< (1+ last-other) (length title))
                    (member (char title last-other) '(#\Space #\Tab)))
               (setf title (string-right-trim '(#\Space #\Tab) (subseq title 0 last-other)))))
        (values level title)))))

(defun %fence (text start end)
  "When the line from START to END is a code fence, its character, #\\` or #\\~, its length and
whether anything follows the run, as three values; otherwise NIL. A fence is three or more of
one of them after at most three spaces of indentation."
  (let ((pos (or (position #\Space text :start start :end end :test-not #'char=) end)))
    (when (and (<= (- pos start) 3) (< pos end) (member (char text pos) '(#\` #\~)))
      (let* ((char (char text pos))
             (run-end (or (position char text :start pos :end end :test-not #'char=) end)))
        (when (>= (- run-end pos) 3)
          (values char (- run-end pos)
                  (and (position-if-not (lambda (c) (member c '(#\Space #\Tab #\Return)))
                                        text :start run-end :end end)
                       t)))))))

(defun %heading-parts (text)
  "TEXT split at its heading lines, as a list of (start end path), in order. Each part runs
from a heading line to the next heading line, or to the end; a part before the first heading
has the path NIL. PATH is the list of titles from the outermost heading to this part's own. A
line inside a fenced code block is never a heading."
  ;; FENCE is NIL outside a code block, and inside one the (char . length) of its opening line.
  ;; Only a run of the same character, at least as long, with nothing after it, closes it.
  (let ((parts '()) (stack '()) (part-start 0) (part-path nil) (fence nil) (pos 0)
        (n (length text)))
    (loop while (< pos n) do
      (let ((eol (or (position #\Newline text :start pos) n)))
        (multiple-value-bind (char length trailing) (%fence text pos eol)
          (cond (fence
                 (when (and char (char= char (car fence)) (>= length (cdr fence)) (not trailing))
                   (setf fence nil)))
                (char (setf fence (cons char length)))
                (t
                 (multiple-value-bind (level title) (%line-heading text pos eol)
                   (when level
                     (when (< part-start pos) (push (list part-start pos part-path) parts))
                     ;; STACK holds (level . title), innermost first.
                     (setf stack (cons (cons level title)
                                       (remove-if (lambda (entry) (>= (car entry) level)) stack))
                           part-start pos
                           part-path (reverse (mapcar #'cdr stack))))))))
        (setf pos (1+ eol))))
    (when (< part-start n) (push (list part-start n part-path) parts))
    (nreverse parts)))

;;; --- the chunker ---------------------------------------------------------------

(defclass structure-chunker ()
  ((tokenizer :initarg :tokenizer :initform nil :reader chunker-tokenizer)
   (budget :initarg :budget :initform 512 :reader chunker-budget)
   (overlap :initarg :overlap :initform 64 :reader chunker-overlap))
  (:documentation "Chunks of at most BUDGET tokens, as TOKENIZER counts them, cut at the
section's headings and paragraphs (#1457).

A section of BUDGET tokens or fewer is one chunk, claiming :WHOLE-SECTION, as with
SECTION-CHUNKER, because it already fits the model's input. A longer section is split at its
Markdown heading lines (# to ######, not inside a fenced code block). Each heading's text,
heading line included, is packed into runs of whole paragraphs of at most BUDGET tokens, claiming
:WHOLE-PARAGRAPH. A paragraph longer than BUDGET is cut into windows of at most BUDGET tokens, each
starting BUDGET - OVERLAP tokens after the one before, claiming :WINDOW.

The sub-locator is the path of headings, joined by \" > \", and \", part N\" when that heading's
text is in more than one chunk, for example \"Scope > Exclusions, part 2\". Text before the first
heading has no path, so its sub-locators are \"part 1\", \"part 2\" and so on, or NIL when it is
one chunk. Each chunk's text is a piece of the section's own text, with trailing whitespace removed.

Every chunk's text is tokenized again on its own and holds at most BUDGET tokens that way, because
a tokenizer can count a piece of a text differently from the whole; a chunk over the budget alone
is cut again into windows (%FITTING-PIECES). A single character that needs more than BUDGET tokens
signals an error.

The defaults, 512 and 64, are a starting point; #1460 measures them."))

(defmethod initialize-instance :after ((c structure-chunker) &key)
  (flet ((bad (format-control &rest arguments)
           (error "praxeon/retrieval: a structure-chunker's ~?" format-control arguments)))
    (unless (typep (chunker-tokenizer c) 'model-tokenizer)
      (bad "tokenizer must be a MODEL-TOKENIZER, not ~S" (chunker-tokenizer c)))
    (unless (and (integerp (chunker-budget c)) (plusp (chunker-budget c)))
      (bad "budget must be a positive integer, not ~S" (chunker-budget c)))
    (unless (and (integerp (chunker-overlap c)) (<= 0 (chunker-overlap c))
                 (< (chunker-overlap c) (chunker-budget c)))
      (bad "overlap must be an integer from 0 to below the budget (~D), not ~S"
           (chunker-budget c) (chunker-overlap c)))))

(defmethod chunker-id ((c structure-chunker))
  ;; The tokenizer and the settings are part of the id, so changing any of them re-chunks the
  ;; corpus on its next sync.
  (format nil "structure/1:~A:~D:~D"
          (model-tokenizer-id (chunker-tokenizer c)) (chunker-budget c) (chunker-overlap c)))

(defun %windows (starts start end budget overlap &optional (base 0))
  "The (start . end) spans of the windows that cut the paragraph from START to END: at most
BUDGET tokens each, each starting BUDGET - OVERLAP tokens after the one before, the last ending
at END. A window never ends between tokens that start at the same offset; it ends before them.
BASE is added to an offset in an error's report, when STARTS are a piece's and not the section's."
  (let ((last (%lower-bound starts end))
        (spans '()))
    (loop with i = (%token-at starts start)
          do (let ((stop (if (< (+ i budget) last) (%group-start starts (+ i budget)) last)))
               (when (<= stop i)
                 (error "praxeon/retrieval: the character at offset ~D needs more than ~D tokens"
                        (+ base (aref starts i)) budget))
               (push (cons (max start (aref starts i)) (if (< stop last) (aref starts stop) end))
                     spans)
               (when (>= stop last) (return))
               ;; The next window starts OVERLAP tokens before this one's end, at the start of a
               ;; character, and always after this one's start.
               (let ((next (%group-start starts (max (1+ i) (- stop overlap)))))
                 (setf i (if (> next i) next stop)))))
    (nreverse spans)))

(defun %part-pieces (text starts start end budget overlap)
  "The (start end boundary) pieces of the part of TEXT from START to END: runs of whole
paragraphs of at most BUDGET tokens, and windows for a paragraph longer than that."
  (let ((pieces '()) (run-start nil) (run-end nil))
    (flet ((close-run ()
             (when run-start
               (push (list run-start run-end :whole-paragraph) pieces)
               (setf run-start nil))))
      (dolist (span (%paragraph-spans (subseq text start end)))
        (let ((p-start (+ start (car span))) (p-end (+ start (cdr span))))
          (cond ((> (%tokens-between starts p-start p-end) budget)
                 (close-run)
                 (loop for (w-start . w-end) in (%windows starts p-start p-end budget overlap)
                       do (push (list w-start w-end :window) pieces)))
                ((and run-start (<= (%tokens-between starts run-start p-end) budget))
                 (setf run-end p-end))
                (t (close-run)
                   (setf run-start p-start run-end p-end)))))
      (close-run))
    (nreverse pieces)))

(defun %trimmed-end (text start end)
  "END, moved back over the whitespace that ends the text from START to END. A chunk's text is
trimmed this way, so it is the text that is embedded and that the budget has to hold for."
  (let ((last (position-if-not (lambda (c) (member c '(#\Space #\Tab #\Return #\Newline)))
                               text :start start :end end :from-end t)))
    (if last (1+ last) start)))

(defun %fitting-pieces (tokenizer text piece budget overlap)
  "PIECE, a (start end boundary) of TEXT, as a list of pieces whose text, trimmed, has at most
BUDGET tokens when tokenized on its own.

THE SECTION'S TOKEN COUNTS DO NOT ALWAYS HOLD FOR A PIECE OF IT (#1457's review). A tokenizer can
merge across the place where a piece starts or ends, so the same characters can take more tokens
alone than they took inside the section. Take a byte-fallback tokenizer whose only merge joins the
octet of \"a\" with the first octet of e-acute. Inside \"aéb\" the characters \"éb\" take two
tokens, because the first octet of e-acute is in the token with the \"a\"; alone they take three.
So each piece is tokenized again on its own,
and a piece over the budget is cut into windows by its own tokens, :WINDOW, and each of those
checked the same way. A window is always shorter than the piece it was cut from, so this ends; a
single character that needs more tokens than BUDGET signals an error from %WINDOWS."
  (destructuring-bind (start end boundary) piece
    (let* ((end (%trimmed-end text start end))
           (starts (%checked-token-starts tokenizer (subseq text start end))))
      (if (<= (length starts) budget)
          (list (list start end boundary))
          (loop for (w-start . w-end) in (%windows starts 0 (- end start) budget overlap start)
                nconc (%fitting-pieces tokenizer text
                                       (list (+ start w-start) (+ start w-end) :window)
                                       budget overlap))))))

(defun %sub-locator (path index count)
  (let ((heading (and path (format nil "~{~A~^ > ~}" path))))
    (cond ((= count 1) heading)
          (heading (format nil "~A, part ~D" heading index))
          (t (format nil "part ~D" index)))))

(defmethod chunk-section ((c structure-chunker) section)
  (let* ((text (section-text section))
         (starts (%checked-token-starts (chunker-tokenizer c) text))
         (budget (chunker-budget c)))
    (if (<= (length starts) budget)
        (list (make-chunk :text text :sub-locator nil :boundary :whole-section))
        (loop for (start end path) in (%heading-parts text)
              for pieces = (loop for piece in (%part-pieces text starts start end budget
                                                            (chunker-overlap c))
                                 nconc (%fitting-pieces (chunker-tokenizer c) text piece budget
                                                        (chunker-overlap c)))
              nconc (loop for (p-start p-end boundary) in pieces
                          for i from 1
                          ;; %FITTING-PIECES has already trimmed P-END.
                          collect (make-chunk :text (subseq text p-start p-end)
                                              :sub-locator (%sub-locator path i (length pieces))
                                              :boundary boundary))))))
