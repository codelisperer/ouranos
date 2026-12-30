;;;; markdown-blocks.lisp --- Finds the blocks of a Markdown document, for hyperion/markdown.
;;;;
;;;; 3bmd's grammar misreads block structure that models usually write (#1611): a list right
;;;; after a sentence stayed in the paragraph, a list nested by 2 or 3 spaces was flattened,
;;;; `#145' became a heading, and a table stayed as raw bars. So the blocks are found here, line
;;;; by line, following CommonMark and, for tables, GitHub's Markdown. Only the text of a
;;;; paragraph, a heading or a table cell is given to 3bmd to parse. The result is a 3bmd
;;;; document, which 3bmd prints.
;;;;
;;;; WHERE THIS FOLLOWS 3BMD AND NOT COMMONMARK, so that documents written for 3bmd keep their
;;;; meaning: content of a list item may be indented by 4 spaces whatever the marker's width; a `>'
;;;; marks a quote only at the start of its line; quotes with only blank lines between them are one
;;;; quote; a ``` that nothing closes is text; and ~~~ is text too. klio removes the HTML comments
;;;; its pages do not show as code, so making ~~~ a fence would publish the ones inside it.
;;;;
;;;; NESTING IS LIMITED. 3bmd parses by recursion, so text with hundreds of unclosed marks used
;;;; up the control stack. See +DEEPEST-BLOCK+ and +MOST-OPEN-MARKS+.

(in-package #:hyperion/markdown)

(defparameter +deepest-block+ 24
  "How many lists and quotes may be inside each other. Text nested deeper is shown as typed.")

(defparameter +most-open-marks+ 24
  "How many marks that nothing closes one paragraph, heading or table cell may hold, and how deep
the closed ones may be inside each other. Past it, the marks that are not closed, and those nested
too deep, are shown as typed.")

(defvar *trusted* nil
  "Whether the document being rendered may hold raw HTML. Bound by RENDER from :ALLOW-HTML.")

;;; --- characters 3bmd must not read as marks -----------------------------------------

(defparameter +stand-ins+
  (loop for (char . code) in '((#\< . #xFDD0) (#\> . #xFDD1) (#\# . #xFDD6) (#\* . #xFDD7)
                               (#\_ . #xFDD8) (#\[ . #xFDD9) (#\( . #xFDDA))
        collect (cons char (code-char code)))
  "Each character that is hidden from 3bmd in some place, and the one that stands for it while 3bmd
parses. These are Unicode noncharacters, so text does not use them. klio's src/comments.lisp puts
U+FDD2 to U+FDD5 and U+FDE0 to U+FDEF in text it renders here, so those are not used.")

(defun %stand-in (char) (cdr (assoc char +stand-ins+)))

(defun %stand-in-p (char)
  (and (<= #xFDD0 (char-code char) #xFDEF) (rassoc char +stand-ins+) t))

(defun %without-stand-ins (string)
  "STRING with each stand-in character already in it replaced by U+FFFD, so that only the ones put
in here are turned back."
  (map 'string (lambda (c) (if (%stand-in-p c) (code-char #xFFFD) c)) string))

(defun %hide-at (string positions)
  "STRING with the characters at POSITIONS replaced by their stand-ins. A new string, because STRING
may be one that holds only base characters."
  (let ((out (replace (make-string (length string)) string)))
    (dolist (p positions out)
      (setf (char out p) (%stand-in (char string p))))))

(defun %restore (tree)
  "TREE, a 3bmd document or part of one, with each stand-in turned back into its character. 3bmd's
printer escapes < and > with all other text."
  (cond ((stringp tree)
         (if (find-if #'%stand-in-p tree)
             (map 'string (lambda (c) (if (%stand-in-p c) (car (rassoc c +stand-ins+)) c)) tree)
             tree))
        ((consp tree) (cons (%restore (car tree)) (%restore (cdr tree))))
        (t tree)))

;;; --- marks that nothing closes ------------------------------------------------------

(defun %code-span-end (text start)
  "The position after the code span that starts with the backticks at START in TEXT, and the
position after those backticks. The first is NIL when nothing closes them."
  (let* ((n (length text))
         (open (or (position #\` text :start start :test #'char/=) n))
         (i open))
    (loop
      (let ((tick (position #\` text :start i)))
        (unless tick (return (values nil open)))
        (let ((end (or (position #\` text :start tick :test #'char/=) n)))
          (when (= (- end tick) (- open start)) (return (values end open)))
          (setf i end))))))

(defun %marks (text)
  "The marks in TEXT that open something: a list of the positions nothing closes, and a list of
\(OPEN CLOSE DEPTH) for the others. This reads *, _, [ and ( much as Markdown does. It need not
agree with 3bmd on each one, only bound how deep 3bmd can go."
  (let ((n (length text)) (stack '()) (counts (make-hash-table)) (depth 0)
        (unclosed '()) (closed '()) (no-span '()) (i 0))
    (labels ((space-at-p (p) (or (< p 0) (>= p n) (member (char text p) '(#\Space #\Newline))))
             (word-at-p (p) (and (<= 0 p) (< p n) (alphanumericp (char text p))))
             (push-mark (c p)
               (push (cons c p) stack) (incf depth) (incf (gethash c counts 0)))
             (close-mark (c p)
               ;; True when C was open. The marks opened after it are not closed by anything.
               (when (plusp (gethash c counts 0))
                 (loop for (d . q) = (pop stack)
                       do (decf depth) (decf (gethash d counts))
                       until (char= c d)
                       do (push q unclosed)
                       finally (push (list q p (1+ depth)) closed))
                 t)))
      (loop while (< i n)
            do (let ((c (char text i)))
                 (case c
                   (#\\ (incf i 2))
                   (#\` (let* ((open (or (position #\` text :start i :test #'char/=) n))
                               (ticks (- open i))
                               (end (unless (member ticks no-span) (%code-span-end text i))))
                          (unless end (pushnew ticks no-span))
                          (setf i (or end open))))
                   ((#\[ #\() (push-mark c i) (incf i))
                   (#\] (close-mark #\[ i) (incf i))
                   (#\) (close-mark #\( i) (incf i))
                   ((#\* #\_)
                    (let* ((end (or (position c text :start i :test #'char/=) n))
                           (inside-word (and (char= c #\_) (word-at-p (1- i)) (word-at-p end)))
                           (closes (not (or inside-word (space-at-p (1- i)))))
                           (opens (not (or inside-word (space-at-p end)))))
                      (loop for p from i below end
                            do (or (and closes (close-mark c p))
                                   (and opens (push-mark c p))))
                      (setf i end)))
                   (t (incf i))))))
    (values (append (mapcar #'cdr stack) unclosed) closed)))

(defun %limit-marks (text)
  "TEXT with marks hidden from 3bmd when there are more open ones than +MOST-OPEN-MARKS+ allows.
Other text is returned as it is."
  (if (<= (count-if (lambda (c) (find c "*_[(")) text) +most-open-marks+)
      text
      (multiple-value-bind (unclosed closed) (%marks text)
        (let ((hidden (append (when (> (length unclosed) +most-open-marks+) unclosed)
                              (loop for (open close depth) in closed
                                    when (> depth +most-open-marks+)
                                      collect open
                                      and when (find (char text close) "*_") collect close))))
          (if hidden (%hide-at text hidden) text)))))

;;; --- lines ----------------------------------------------------------------------------

(defun %indent (line)
  "How many spaces LINE starts with, or NIL when it is blank. Tabs are already spaces."
  (position #\Space line :test #'char/=))

(defun %strip (line count)
  "LINE without its first COUNT characters, as far as they are spaces."
  (subseq line (min count (or (%indent line) (length line)))))

(defun %shallow-indent (line)
  "LINE's indent when it is 3 or less, so that LINE can start a block other than code."
  (let ((indent (%indent line)))
    (and indent (<= indent 3) indent)))

(defun %fence (line)
  "When LINE opens a fenced code block: how many ` there are, and the text after them."
  (let ((indent (%shallow-indent line)))
    (when (and indent (char= #\` (char line indent)))
      (let* ((end (or (position #\` line :start indent :test #'char/=) (length line)))
             (info (string-trim " " (subseq line end))))
        ;; ```a``` on one line is a code span.
        (when (and (>= (- end indent) 3) (not (find #\` info)))
          (values (- end indent) info))))))

(defun %fence-end (lines start)
  "When the line at START opens a fence that a later one closes, the position of that later line."
  (let ((count (%fence (aref lines start))))
    (when count
      (position-if (lambda (line)
                     (let ((text (string-trim " " line)))
                       (and (>= (length text) count) (every (lambda (c) (char= c #\`)) text))))
                   lines :start (1+ start)))))

(defun %rule-p (line)
  "Whether LINE is a horizontal rule: three or more of one of - * _, with spaces or none."
  (let ((indent (%shallow-indent line)))
    (and indent
         (find (char line indent) "-*_")
         (every (lambda (c) (or (char= c #\Space) (char= c (char line indent)))) line)
         (>= (count (char line indent) line) 3))))

(defun %heading-p (line)
  "Whether LINE is a heading: 1 to 6 # and then a space. `#145' is text."
  (let* ((indent (%shallow-indent line))
         (end (and indent (position #\# line :start indent :test #'char/=))))
    (and end (<= 1 (- end indent) 6) (char= #\Space (char line end))
         (position #\Space line :start end :test #'char/=)
         t)))

(defun %underline-p (line char)
  "Whether LINE is three or more CHAR and nothing else, which makes the text above it a heading."
  (let ((text (string-right-trim " " line)))
    (and (>= (length text) 3) (every (lambda (c) (char= c char)) text))))

(defun %marker (line)
  "When LINE starts a list item: :BULLET-LIST or :COUNTED-LIST, the marker's indent, the position of
the item's text, and the item's number."
  (let ((indent (%indent line)) (n (length line)))
    (when (and indent (not (%rule-p line)))
      (let* ((digits (or (position-if-not (lambda (c) (char<= #\0 c #\9)) line :start indent) n))
             (end (cond ((find (char line indent) "-+*") (1+ indent))
                        ((and (< 0 (- digits indent) 10) (< digits n) (char= #\. (char line digits)))
                         (1+ digits)))))
        (when (and end (or (= end n) (char= #\Space (char line end))))
          (let ((text (position #\Space line :start end :test #'char/=)))
            (values (if (= end (1+ indent)) :bullet-list :counted-list)
                    indent
                    ;; Five or more spaces: the text is indented code, one space after the marker.
                    (cond ((null text) (min n (1+ end)))
                          ((> (- text end) 4) (1+ end))
                          (t text))
                    (when (> end (1+ indent)) (parse-integer line :start indent :end digits)))))))))

(defun %empty-item-p (line)
  (let ((text (nth-value 2 (%marker line))))
    (and text (null (%indent (subseq line text))))))

;;; --- tables -----------------------------------------------------------------------------

(defun %cells (line)
  "The cells of LINE, a table row. A \\| is a | in the cell's text."
  (let ((cells '()) (cell (make-string-output-stream))
        (text (string-trim " " line)))
    (flet ((end-cell () (push (string-trim " " (get-output-stream-string cell)) cells)))
      (loop with n = (length text)
            with i = (if (and (plusp n) (char= #\| (char text 0))) 1 0)
            while (< i n)
            do (let ((c (char text i)))
                 (cond ((and (char= c #\\) (< (1+ i) n))
                        (unless (char= #\| (char text (1+ i))) (write-char c cell))
                        (write-char (char text (1+ i)) cell)
                        (incf i))
                       ((char= c #\|) (end-cell))
                       (t (write-char c cell)))
                 (incf i))
            finally (unless (and (plusp n) cells (char= #\| (char text (1- n)))
                                 (not (and (> n 1) (char= #\\ (char text (- n 2))))))
                      (end-cell))))
    (nreverse cells)))

(defun %alignments (line)
  "When LINE is the line of dashes under a table's first row: a list with \"left\", \"right\",
\"center\" or NIL for each column."
  (when (and (find #\- line) (%shallow-indent line)
             (every (lambda (c) (find c "|-: ")) line))
    (loop for cell in (%cells line)
          for left = (and (plusp (length cell)) (char= #\: (char cell 0)))
          for right = (and (> (length cell) 1) (char= #\: (char cell (1- (length cell)))))
          for dashes = (string-trim ":" cell)
          if (and (plusp (length dashes)) (every (lambda (c) (char= c #\-)) dashes))
            collect (cond ((and left right) "center") (left "left") (right "right"))
          else do (return nil))))

(defun %table-p (lines i)
  "Whether a table starts at line I: a row with a |, and under it dashes for as many columns."
  (and (< (1+ i) (length lines))
       (find #\| (aref lines i))
       (%shallow-indent (aref lines i))
       (find #\- (aref lines (1+ i)))
       (find #\| (aref lines (1+ i)))
       ;; The columns are counted, because an alignment is NIL when the dashes name none.
       (let ((dashes (aref lines (1+ i))))
         (and (%shallow-indent dashes)
              (every (lambda (cell)
                       (let ((middle (string-trim ":" cell)))
                         (and (plusp (length middle)) (every (lambda (c) (char= c #\-)) middle))))
                     (%cells dashes))
              (= (length (%cells dashes)) (length (%cells (aref lines i))))))))

;;; --- text, parsed by 3bmd -----------------------------------------------------------------

(defun %hide (text)
  "TEXT with what 3bmd must not read hidden from it: raw HTML and autolinks in the safe mode, and
marks past the limit."
  (let ((text (%limit-marks text)))
    (if *trusted*
        text
        (map 'string (lambda (c) (if (find c "<>") (%stand-in c) c)) text))))

(defun %hide-line-start (line)
  "LINE, of a paragraph, with a first # hidden, so that 3bmd does not read a heading there."
  (let ((indent (%shallow-indent line)))
    (if (and indent (char= #\# (char line indent)))
        (%hide-at line (list indent))
        line)))

(defun %parse-text (lines &key as-is)
  "LINES, a paragraph, a heading or link definitions, as a list of 3bmd nodes. With AS-IS they are
raw HTML, and nothing in them is hidden."
  (let* ((text (format nil "~{~A~%~}~%" (if as-is lines (mapcar #'%hide-line-start lines))))
         ;; The fenced blocks are found here, so 3bmd is not to look for any.
         (3bmd-code-blocks:*code-blocks* nil))
    (%restore (3bmd-grammar::parse-doc (if as-is text (%hide text))))))

(defun %parse-cell (text)
  "TEXT, a table cell, as a node."
  (cons :plain
        (when (plusp (length text))
          (%restore (3bmd-grammar::parse '3bmd-grammar::inlines (%hide text))))))

;;; --- raw HTML, in trusted documents --------------------------------------------------------

(defun %html-tag (line)
  "The name of the tag LINE starts with, or \"!--\" for a comment."
  (when (and (> (length line) 1) (char= #\< (char line 0)))
    (if (eql 0 (search "<!--" line))
        "!--"
        (let ((end (position-if-not #'alphanumericp line :start 1)))
          (when (and end (> end 1)) (subseq line 1 end))))))

(defun %html-end (lines start tag)
  "The position after the raw HTML block that starts at START with TAG: the first blank line, or end
of LINES, after its closing tag, or after START when nothing closes it."
  (flet ((count-of (needle line)
           (loop for p = (search needle line :test #'char-equal)
                   then (search needle line :test #'char-equal :start2 (1+ p))
                 while p count t))
         (blank-from (i) (or (position-if-not #'%indent lines :start i) (length lines))))
    (loop with open = 0
          for i from start below (length lines)
          for line = (aref lines i)
          do (if (string= tag "!--")
                 (when (search "-->" line) (return (blank-from i)))
                 (progn (incf open (- (count-of (concatenate 'string "<" tag) line)
                                      (count-of (concatenate 'string "</" tag) line)))
                        (when (<= open 0) (return (blank-from i)))))
          finally (return (blank-from start)))))

;;; --- fenced code ----------------------------------------------------------------------

(defun %language-name-p (lang)
  "Whether LANG, a fenced block's info string, is a language name: letters, digits and
+ - _ . # only, and not empty. 3bmd writes a fenced block's language into a class attribute
without escaping it under some renderers, so any other info string is dropped (#559)."
  (and (stringp lang) (plusp (length lang))
       (every (lambda (c) (or (alphanumericp c) (find c "+-_.#"))) lang)))

(defun %escaping-renderer-p (lang)
  "Whether the current 3bmd code-block renderer escapes `&' in a fenced block named LANG.
:NOHIGHLIGHT does not: it uses 3bmd's ESCAPE-PRE-STRING, which escapes only < and >. :COLORIZE
escapes a block it colours, and sends any other block through ESCAPE-PRE-STRING. :PYGMENTS and
:CHROMA hand the code to an external program that writes escaped HTML, so they do. A renderer an
app defines is assumed to escape its output, as those two do. This follows RENDER-CODE-BLOCK's
own choice, and the markdown suite checks each case."
  (case 3bmd-code-blocks::*renderer*
    (:nohighlight nil)
    (:colorize (and (or (and lang (3bmd-code-blocks::find-coloring-type lang))
                        (and (zerop (length (or lang "")))
                             3bmd-code-blocks:*code-blocks-default-colorize*))
                    t))
    (t t)))

(defun %safe-code-block (rest)
  "A fenced block's plist REST for the safe mode: its language dropped unless it is a language name,
and its content escaped for `&' when the renderer will not do that itself."
  (destructuring-bind (&key lang params content) rest
    (let ((lang (and (%language-name-p lang) lang)))
      (list :lang lang :params params
            :content (if (%escaping-renderer-p lang)
                         content
                         (with-output-to-string (out)
                           (loop for c across content
                                 do (if (char= c #\&)
                                        (write-string "&amp;" out)
                                        (write-char c out)))))))))

;;; --- blocks -----------------------------------------------------------------------------

(defun %text-line-p (line)
  "Whether LINE can be a paragraph's line, which the next line may go on with."
  (and (%indent line) (not (%heading-p line)) (not (%rule-p line)) (not (%fence line))))

(defun %block-start-p (lines i)
  "Whether line I starts a block of its own, so that it does not go on with the paragraph of the
item or quote before it."
  (let ((line (aref lines i)))
    (or (%heading-p line) (%rule-p line) (%fence line) (%marker line)
        (eql 0 (position #\> line))
        (%table-p lines i))))

(defun %quote-lines (lines start)
  "The lines of the quote at START without their >, and the position after it."
  (let ((inner '()) (i start) (n (length lines)))
    (loop while (< i n)
          do (let ((line (aref lines i)))
               (cond ((eql 0 (position #\> line))
                      (push (%strip (subseq line 1) 1) inner)
                      (incf i))
                     ((and (%indent line) (%text-line-p (first inner))
                           (not (%block-start-p lines i)))
                      (push line inner)
                      (incf i))
                     ((%indent line) (return))
                     (t
                      ;; A blank line: the quote goes on when the next text is marked too.
                      (let ((next (position-if #'%indent lines :start i)))
                        (unless (and next (eql 0 (position #\> (aref lines next)))) (return))
                        (push "" inner)
                        (setf i next))))))
    (values (coerce (nreverse inner) 'vector) i)))

(defun %item-lines (lines start)
  "The lines of the list item at START, without its marker and their common indent, and the position
after its last line."
  (multiple-value-bind (kind marker text) (%marker (aref lines start))
    (declare (ignore kind))
    (let* ((n (length lines))
           (first-line (subseq (aref lines start) text))
           (inner (list first-line))
           (needed (min 4 (- text marker)))  ; how far in the item's own text is, from the marker
           (margin nil)                      ; how much is taken off each line
           (blanks 0)
           (i (1+ start)))
      ;; The item's first line can open a fence itself.
      (flet ((take (line count)
               (loop repeat blanks do (push "" inner))
               (setf blanks 0)
               (push (%strip line count) inner))
             (fence-end (from line)
               (let ((rest (concatenate 'vector (list line) (subseq lines (1+ from)))))
                 (let ((end (%fence-end rest 0)))
                   (and end (+ from end))))))
        (let ((end (and (%fence first-line) (fence-end start first-line))))
          (when end
            (loop while (<= i end) do (take (aref lines i) text) (incf i))))
        (loop while (< i n)
              do (let* ((line (aref lines i))
                        (indent (%indent line))
                        (in (and indent (- indent marker))))
                   (cond ((null indent) (incf blanks) (incf i))
                         ((or (>= in needed) (and (>= in 2) (%marker line)))
                          ;; 4 spaces are the usual indent in 3bmd's documents, so a line that far
                          ;; in is at the item's edge even when the marker is narrower.
                          (setf margin (min (or margin (if (>= in 4) 4 needed)) in))
                          (let ((end (and (%fence (%strip line (+ marker margin)))
                                          (fence-end i (%strip line (+ marker margin)))))
                                (count (+ marker margin)))
                            (take line count)
                            (incf i)
                            (when end
                              (loop while (<= i end) do (take (aref lines i) count) (incf i)))))
                         ;; A line that is not indented goes on with the paragraph above it.
                         ((and (zerop blanks) (%text-line-p (first inner))
                               (not (%block-start-p lines i)))
                          (take line 0)
                          (incf i))
                         (t (return))))))
      (values (coerce (nreverse inner) 'vector) (- i blanks)))))

(defun %parse-list (lines start depth)
  "The list at START as a node, and the position after it. Its items are paragraphs when a blank line
is between two items, or between two blocks of one."
  (let ((kind (%marker (aref lines start))) (items '()) (loose nil) (i start) (n (length lines)))
    (loop
      (multiple-value-bind (inner end) (%item-lines lines i)
        (multiple-value-bind (nodes spaced) (%blocks inner (1+ depth))
          (push nodes items)
          (when spaced (setf loose t)))
        (let ((next (position-if #'%indent lines :start end)))
          (setf i end)
          (unless (and next (eq kind (%marker (aref lines next)))
                       (%shallow-indent (aref lines next)))
            (return))
          (when (> next end) (setf loose t))
          (setf i next))))
    (values (cons kind
                  (loop for nodes in (nreverse items)
                        collect (cons :list-item
                                      (if loose
                                          nodes
                                          (loop for node in nodes
                                                collect (if (eq :paragraph (car node))
                                                            (cons :plain (cdr node))
                                                            node))))))
            (min i n))))

(defun %parse-table (lines start)
  "The table at START as a node, and the position after it. Every row gets as many cells as the first
one, as on GitHub."
  (let* ((aligns (%alignments (aref lines (1+ start))))
         (columns (length (%cells (aref lines start))))
         (end (or (position-if-not (lambda (line)
                                     (and (%shallow-indent line) (find #\| line)
                                          (not (eql 0 (position #\> line)))
                                          (not (%fence line)) (not (%heading-p line))))
                                   lines :start (+ start 2))
                  (length lines))))
    (flet ((row (line)
             (loop with cells = (%cells line)
                   repeat columns
                   collect (%parse-cell (or (pop cells) "")))))
      (values (list 'table
                    (or aligns (make-list columns :initial-element nil))
                    (row (aref lines start))
                    (loop for i from (+ start 2) below end collect (row (aref lines i))))
              end))))

(defun %code-node (lines start end)
  "The fenced block between the fences at START and END."
  (let* ((info (nth-value 1 (%fence (aref lines start))))
         (margin (%indent (aref lines start)))
         (bar (position #\| info))
         (plist (list :lang (string-trim " " (subseq info 0 bar))
                      :params (and bar (< (1+ bar) (length info)) (subseq info (1+ bar)))
                      :content (format nil "~{~A~^~%~}"
                                       (loop for i from (1+ start) below end
                                             collect (%strip (aref lines i) margin))))))
    (cons '3bmd-code-blocks::code-block (if *trusted* plist (%safe-code-block plist)))))

(defun %blocks (lines depth)
  "LINES, a vector, as a list of 3bmd nodes. The second value is true when a blank line is between two
of them."
  (let ((nodes '()) (text '()) (blank nil) (spaced nil) (no-fence nil)
        (i 0) (n (length lines)))
    (labels ((add (new)
               (when new
                 (when (and blank nodes) (setf spaced t))
                 (setf blank nil nodes (revappend new nodes))))
             (end-text ()
               (when text
                 (let ((lines (nreverse text)))
                   (setf text '())
                   (add (%parse-text lines)))))
             (add-block (node next)
               (end-text) (add (list node)) (setf i next)))
      (when (>= depth +deepest-block+)
        (return-from %blocks
          (when (some #'%indent lines)
            (list (list :paragraph (format nil "~{~A~^~%~}" (coerce lines 'list)))))))
      (loop while (< i n)
            do (let* ((line (aref lines i))
                      (indent (%indent line)))
                 (cond
                   ((null indent) (end-text) (setf blank t) (incf i))
                   ((and *trusted* (null text) (%html-tag line))
                    (let ((end (%html-end lines i (%html-tag line))))
                      (add (%parse-text (coerce (subseq lines i end) 'list) :as-is t))
                      (setf i end)))
                   ((and (> indent 3) (null text))
                    (let* ((end (or (position-if (lambda (l) (and (%indent l) (<= (%indent l) 3)))
                                                 lines :start i)
                                    n))
                           (last (1+ (position-if #'%indent lines :end end :from-end t))))
                      (add (list (list :verbatim
                                       (format nil "~{~A~%~}"
                                               (loop for j from i below last
                                                     collect (%strip (aref lines j) 4))))))
                      (setf i last)))
                   ((> indent 3) (push line text) (incf i))
                   ;; Once a search for a closing fence finds none, a longer one has none either.
                   ((and (%fence line)
                         (let ((end (unless (and no-fence (>= (%fence line) no-fence))
                                      (%fence-end lines i))))
                           (if end
                               (progn (add-block (%code-node lines i end) (1+ end)) t)
                               (progn (setf no-fence (%fence line)) nil)))))
                   ;; Dashes or equals signs under text make it a heading; 3bmd reads those.
                   ((and text (or (%underline-p line #\=) (%underline-p line #\-)))
                    (push line text) (end-text) (incf i))
                   ((%rule-p line) (add-block (list :horizontal-rule) (1+ i)))
                   ((%heading-p line) (add-block (%heading (%strip line 3)) (1+ i)))
                   ((eql 0 (position #\> line))
                    (multiple-value-bind (inner end) (%quote-lines lines i)
                      (add-block (cons :block-quote (%blocks inner (1+ depth))) end)))
                   ;; In a paragraph, only a list that starts at 1 and has text begins one, so that
                   ;; a line that happens to start with `2026.' stays in it.
                   ((multiple-value-bind (kind marker start number) (%marker line)
                      (declare (ignore marker start))
                      (and kind
                           (or (null text)
                               (and (not (%empty-item-p line)) (member number '(nil 1))))))
                    (multiple-value-bind (node end) (%parse-list lines i depth)
                      (add-block node end)))
                   ((%table-p lines i)
                    (multiple-value-bind (node end) (%parse-table lines i)
                      (add-block node end)))
                   (t (push line text) (incf i)))))
      (end-text)
      (values (nreverse nodes) spaced))))

(defun %heading (line)
  "The heading in LINE, as a node."
  (let* ((level (position #\# line :test #'char/=))
         (text (string-trim " " (subseq line level)))
         ;; Closing #s, when a space is before them.
         (end (position #\# text :test #'char/= :from-end t))
         (text (cond ((null end) "")
                     ((and (< (1+ end) (length text)) (char= #\Space (char text end)))
                      (string-right-trim " " (subseq text 0 end)))
                     (t text))))
    (list :heading :level level :contents (cdr (%parse-cell text)))))

(defun %parse-document (markdown)
  "MARKDOWN as a 3bmd document."
  (let* ((text (3bmd::expand-tabs (%without-stand-ins (remove #\Return markdown))))
         (lines (loop with start = 0
                      for end = (position #\Newline text :start start)
                      collect (subseq text start end)
                      while end do (setf start (1+ end)))))
    (values (%blocks (coerce lines 'vector) 0))))

;;; --- printing -----------------------------------------------------------------------------

(defmethod 3bmd::print-tagged-element ((tag (eql 'table)) stream rest)
  (destructuring-bind (aligns head body) rest
    (flet ((row (cells element)
             (write-string "<tr>" stream)
             (loop for cell in cells
                   for align in aligns
                   do (format stream "<~A~@[ align=\"~A\"~]>" element align)
                      (dolist (e (cdr cell)) (3bmd::print-element e stream))
                      (format stream "</~A>" element))
             (format stream "</tr>~%")))
      (3bmd::padded (2 stream)
        (format stream "<table>~%<thead>~%")
        (row head "th")
        (format stream "</thead>~%")
        (when body
          (format stream "<tbody>~%")
          (dolist (cells body) (row cells "td"))
          (format stream "</tbody>~%"))
        (write-string "</table>" stream)))))
