;;;; markdown-blocks.lisp --- Finds the blocks of a Markdown document, for hyperion/markdown.
;;;;
;;;; 3bmd's grammar misreads block structure that models usually write (#1611): a list right
;;;; after a sentence stayed in the paragraph, a list nested by 2 or 3 spaces was flattened,
;;;; `#145' became a heading, and a table stayed as raw bars. So the blocks are found here, line
;;;; by line, following CommonMark and, for tables, GitHub's Markdown. Only the text of a
;;;; paragraph, a heading or a table cell is given to 3bmd to parse, and a link definition. The
;;;; result is a 3bmd document, which 3bmd prints.
;;;;
;;;; WHERE THIS FOLLOWS 3BMD AND NOT COMMONMARK, so that documents written for 3bmd keep their
;;;; meaning: content of a list item may be indented by 4 spaces whatever the marker's width; a `>'
;;;; marks a quote only at the start of its line; quotes with only blank lines between them are one
;;;; quote; a ``` that nothing closes is text; and ~~~ is text too. klio removes the HTML comments
;;;; its pages do not show as code, so making ~~~ a fence would publish the ones inside it.
;;;;
;;;; WHAT 3BMD GETS IS LIMITED. It parses by recursion, one level at most for each mark that can open
;;;; something, so a paragraph with hundreds of marks could use up the control stack; and the time it
;;;; takes can grow with the square of the text's length. So no piece of text given to it is longer
;;;; than +LONGEST-PIECE+ or holds more than +MOST-MARKS+ marks. Longer text is cut into pieces, at a
;;;; space outside any emphasis, link or code when there is one (%INLINE). %SPANS, which finds those,
;;;; reads marks much as Markdown does, and need not agree with 3bmd: where it is wrong a mark is
;;;; shown as typed, and the piece is no larger. Lists and quotes are limited by +DEEPEST-BLOCK+.

(in-package #:hyperion/markdown)

(defparameter +deepest-block+ 24
  "How many lists and quotes may be inside each other. Text nested deeper is shown as typed.")

(defparameter +most-marks+ 100
  "The most marks in one piece of text given to 3bmd, counting each * _ [ ( and <. Measured with the
2 MB stack of a new thread, 768 was the lowest number that used it up.")

(defparameter +longest-piece+ 2000
  "The most characters in one piece of text given to 3bmd. Text of this length takes at most about
0.05 seconds.")

(defparameter +most-added-cells+ 5000
  "How many empty cells a document's tables may have added to rows shorter than the first one. Rows
after that are left short, because a short row under a wide one would otherwise write thousands of
cells for two characters of Markdown.")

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
        ((consp tree) (mapcar #'%restore tree))
        (t tree)))

;;; --- emphasis, links, code and tags in a line ---------------------------------------------

(defun %mark-p (char)
  "Whether CHAR can open something in 3bmd. In the safe mode no < is left when this is asked."
  (find char "*_[(<"))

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

(defun %spans (text)
  "What TEXT holds that should not be cut in two, as a list of (KIND START END), END being after its
last character: :MARKS for emphasis, a link's text or its address, :CODE for a code span, and, in a
trusted document, :HTML for a tag or a comment."
  (let ((n (length text)) (stack '()) (counts (make-hash-table)) (spans '()) (no-code '())
        (no-comment nil) (i 0))
    (labels ((space-at-p (p) (or (< p 0) (>= p n) (member (char text p) '(#\Space #\Newline))))
             (word-at-p (p) (and (<= 0 p) (< p n) (alphanumericp (char text p))))
             (push-mark (c p) (push (cons c p) stack) (incf (gethash c counts 0)))
             (close-mark (c p)
               ;; True when C was open. The marks opened after it are not closed by anything.
               (when (plusp (gethash c counts 0))
                 (loop for (d . q) = (pop stack)
                       do (decf (gethash d counts))
                       until (char= c d)
                       finally (push (list :marks q (1+ p)) spans))
                 t))
             (html-end (p)
               ;; After the tag or comment at P, or NIL.
               (cond ((eql p (search "<!--" text :start2 p :end2 (min n (+ p 4))))
                      (let ((end (unless no-comment (search "-->" text :start2 (+ p 4)))))
                        (if end (+ end 3) (progn (setf no-comment t) nil))))
                     ((and (< (1+ p) n) (find (char text (1+ p)) "/?ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                              :test #'char-equal))
                      (let ((end (position-if (lambda (c) (find c "<>")) text :start (1+ p))))
                        (and end (char= #\> (char text end)) (1+ end)))))))
      (loop while (< i n)
            do (let ((c (char text i)))
                 (case c
                   (#\\ (incf i 2))
                   (#\` (let* ((open (or (position #\` text :start i :test #'char/=) n))
                               (ticks (- open i))
                               ;; 3bmd reads a code span of up to 5 backticks.
                               (end (unless (or (> ticks 5) (member ticks no-code))
                                      (%code-span-end text i))))
                          (if end (push (list :code i end) spans) (pushnew ticks no-code))
                          (setf i (or end open))))
                   (#\< (let ((end (and *trusted* (html-end i))))
                          (when end (push (list :html i end) spans))
                          (setf i (or end (1+ i)))))
                   (#\[ (push-mark c i) (incf i))
                   (#\] (let ((link (close-mark #\[ i))
                              (next (position-if-not (lambda (c) (find c '(#\Space #\Newline)))
                                                     text :start (1+ i))))
                          (incf i)
                          ;; A link's address, or the name of its definition, goes with its text.
                          (when (and link next (find (char text next) "(["))
                            (push (list :marks i (1+ next)) spans)
                            (when (char= #\( (char text next))
                              (push-mark #\( next)
                              (setf i (1+ next))))))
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
    spans))

(defun %forward (from to)
  "TO, the position to read on at after FROM. An error when it is not further on, because the loop that
asks would read the same text again until the heap is full, which ends the process."
  (if (> to from)
      to
      (error "hyperion/markdown: reading stopped moving forward at position ~D." from)))

(defun %pieces (text)
  "TEXT, which is too much for 3bmd, in pieces. Each is a string no larger than the limits allow, for
3bmd to parse, or a list of nodes: white space between two others, or a code span, tag or comment
larger than the limits. Emphasis and links larger than the limits are shown as typed."
  (let* ((n (length text))
         (marks (make-array (1+ n) :initial-element 0)) ; how many marks are before each position
         (inside (make-array (1+ n) :initial-element 0))
         (whole '()) (hidden '()) (pieces '()) (p 0))
    (loop for i from 0 below n
          do (setf (aref marks (1+ i)) (+ (aref marks i) (if (%mark-p (char text i)) 1 0))))
    (loop for (kind start end) in (%spans text)
          for fits = (and (<= (- end start) +longest-piece+)
                          (<= (- (aref marks end) (aref marks start)) +most-marks+))
          do (cond (fits (incf (aref inside (1+ start))) (decf (aref inside end)))
                   ((eq kind :marks)
                    (dolist (at (list start (1- end)))
                      (when (%mark-p (char text at)) (push at hidden))))
                   (t (push (list kind start end) whole))))
    ;; Now above 0 where a cut would be inside something.
    (loop for i from 1 to n do (incf (aref inside i) (aref inside (1- i))))
    ;; %SPANS gives the last one first, so WHOLE now has the first one first.
    (setf text (%hide-at text hidden))
    (flet ((space-p (i) (find (char text i) '(#\Space #\Newline))))
      (loop while (< p n)
            do (let ((limit (if whole (second (first whole)) n)) (from p))
                 (cond
                   ((= p limit)
                    (destructuring-bind (kind start end) (pop whole)
                      (push (list (if (eq kind :html)
                                      (list :raw-html (subseq text start end))
                                      (list :code (string-trim '(#\Space #\Newline #\`)
                                                               (subseq text start end)))))
                            pieces)
                      (setf p end)))
                   ((space-p p)
                    (let* ((end (or (position-if-not (lambda (c) (find c '(#\Space #\Newline)))
                                                     text :start p :end limit)
                                    limit))
                           (space (subseq text p end))
                           (newline (position #\Newline space)))
                      (push (list (if (and newline (>= newline 2)) (list :line-break) space)) pieces)
                      (setf p end)))
                   (t
                    (let* ((last (loop for e from (1+ p) to (min limit (+ p +longest-piece+))
                                       while (<= (- (aref marks e) (aref marks p)) +most-marks+)
                                       finally (return (1- e))))
                           (end (cond ((= last limit) last)
                                      ((loop for e from last above p
                                             when (and (zerop (aref inside e)) (space-p e)
                                                       (not (space-p (1- e))))
                                               return e))
                                      ((loop for e from last above p
                                             when (zerop (aref inside e)) return e))
                                      (t last))))
                      (push (subseq text p end) pieces)
                      (setf p end))))
                 (setf p (%forward from p)))))
    (nreverse pieces)))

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

(defvar *no-fence* nil
  "The shortest fence that the lines being read have been searched for and do not close, or NIL. One
at least as long, further down, has nothing to close it either, so the lines are not searched again.
%BLOCKS binds it for the lines it reads.")

(defun %fence-end (lines start &optional (line (aref lines start)))
  "When LINE, at START, opens a fence that a later line closes, the position of that later line."
  (let ((count (%fence line)))
    (when (and count (not (and *no-fence* (>= count *no-fence*))))
      (or (position-if (lambda (line)
                         (let ((text (string-trim " " line)))
                           (and (>= (length text) count) (every (lambda (c) (char= c #\`)) text))))
                       lines :start (1+ start))
          (progn (setf *no-fence* count) nil)))))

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

(defun %hide-html (text)
  "TEXT with the < and > that 3bmd must not read hidden from it, in the safe mode."
  (if *trusted*
      text
      (map 'string (lambda (c) (if (find c "<>") (%stand-in c) c)) text)))

(defun %hide-line-start (line)
  "LINE, of a paragraph, with a first # hidden, so that 3bmd does not read a heading there."
  (let ((indent (%shallow-indent line)))
    (if (and indent (char= #\# (char line indent)))
        (%hide-at line (list indent))
        line)))

(defun %fits-p (text)
  "Whether TEXT is small enough for 3bmd."
  (and (<= (length text) +longest-piece+) (<= (count-if #'%mark-p text) +most-marks+)))

(defun %parse-piece (text)
  "TEXT, which is within the limits, as a list of 3bmd nodes."
  (let ((nodes '()) (p 0)
        ;; The fenced blocks are found here, so 3bmd is not to look for any.
        (3bmd-code-blocks:*code-blocks* nil))
    (loop while (< p (length text))
          do (multiple-value-bind (new end)
                 (esrap:parse '3bmd-grammar::inlines text :start p :junk-allowed t)
               (setf nodes (revappend new nodes)
                     p (or end (length text)))
               ;; A place where 3bmd would start another block. Here it is text.
               (when (< p (length text))
                 (push (string (char text p)) nodes)
                 (incf p))))
    (nreverse nodes)))

(defun %inline (text)
  "TEXT, of a paragraph, a heading or a table cell, as a list of 3bmd nodes."
  (let ((text (%hide-html (string-trim '(#\Space #\Newline) text))))
    (%restore (if (%fits-p text)
                  (%parse-piece text)
                  (loop for piece in (%pieces text)
                        append (if (stringp piece) (%parse-piece piece) piece))))))

(defun %paragraph-text (lines)
  (format nil "~{~A~^~%~}" (mapcar #'%hide-line-start lines)))

(defun %definition (lines i)
  "When a link definition, such as [name]: address \"title\", starts at line I: its node, and the
position after its last line, which is at most the third. With other text after it on its line, it is
no definition."
  (let* ((line (aref lines i)) (indent (%shallow-indent line)))
    (when (and indent (char= #\[ (char line indent)) (search "]:" line))
      (loop with after = (or (position-if-not #'%indent lines :start i :end (min (length lines) (+ i 3)))
                             (min (length lines) (+ i 3)))
            for end from after above i
            for text = (%hide-html (format nil "~{~A~%~}" (coerce (subseq lines i end) 'list)))
            do (when (%fits-p text)
                 (multiple-value-bind (node stop)
                     (esrap:parse '3bmd-grammar::reference text :junk-allowed t)
                   ;; 3bmd also accepts one with a label after it, as in `[a]: /x [b]', and stops
                   ;; before the label, in the middle of the line.
                   (when (and node (or (null stop)
                                       (and (plusp stop) (char= #\Newline (char text (1- stop))))))
                     (return (values (%restore node)
                                     (+ i (count #\Newline text :end (or stop (length text)))))))))))))

;;; --- raw HTML, in trusted documents --------------------------------------------------------

(defparameter +html-blocks+
  '("address" "blockquote" "center" "dd" "dir" "div" "dl" "dt" "fieldset" "form" "frameset" "h1" "h2"
    "h3" "h4" "h5" "h6" "hr" "isindex" "li" "menu" "noframes" "noscript" "ol" "p" "pre" "script"
    "table" "tbody" "td" "tfoot" "th" "thead" "tr" "ul")
  "The tags that 3bmd reads as the start of a block of raw HTML.")

(defun %html-tag (line)
  "The name of the tag in +HTML-BLOCKS+ that LINE starts with, or \"!--\" for a comment."
  (when (and (> (length line) 1) (char= #\< (char line 0)))
    (if (eql 0 (search "<!--" line))
        "!--"
        (let ((end (or (position-if-not #'alphanumericp line :start 1) (length line))))
          (find (subseq line 1 end) +html-blocks+ :test #'string-equal)))))

(defun %html-ends (lines tag)
  "For each line of LINES, the position of the line that closes the TAG opened on it, or NIL."
  (let* ((n (length lines)) (ends (make-array n :initial-element nil)))
    (if (string= tag "!--")
        (loop with end = nil
              for i from (1- n) downto 0
              do (when (search "-->" (aref lines i)) (setf end i))
                 (setf (aref ends i) end))
        (let ((open (make-array (1+ n) :initial-element 0))) ; how many are open before each line
          (flet ((count-of (needle line)
                   (loop for p = (search needle line :test #'char-equal)
                           then (search needle line :test #'char-equal :start2 (1+ p))
                         while p
                         count (let ((after (+ p (length needle))))
                                 (not (and (< after (length line))
                                           (alphanumericp (char line after))))))))
            (loop with opening = (concatenate 'string "<" tag)
                  with closing = (concatenate 'string "</" tag)
                  for i from 0 below n
                  for line = (aref lines i)
                  do (setf (aref open (1+ i))
                           (+ (aref open i) (count-of opening line) (- (count-of closing line))))))
          ;; The first later line before which no more are open than before this one.
          (loop with later = '()
                for i from n downto 0
                do (loop while (and later (> (aref open (first later)) (aref open i)))
                         do (pop later))
                   (when (and later (< i n)) (setf (aref ends i) (1- (first later))))
                   (push i later))))
    ends))

(defun %html-block (lines start ends)
  "When a block of raw HTML starts at START, its node and the position after it. ENDS is %HTML-ENDS's
answer for the tag that opens it. The line that closes the tag must end with it, and so must a line
with a tag that needs no closing. Any other tag is part of a paragraph."
  (flet ((ends-with-p (i end)
           (let* ((line (string-right-trim " " (aref lines i))) (p (- (length line) (length end))))
             (and (>= p 0) (string= end line :start2 p)))))
    (let* ((line (aref lines start))
           (close (cond ((not (eql 0 (search "<!--" line)))
                         (if (and (or (ends-with-p start "/>") (string= "hr" (%html-tag line)))
                                  (eql (position #\> line)
                                       (position #\Space line :test #'char/= :from-end t)))
                             start
                             (let ((end (aref ends start)))
                               (and end (ends-with-p end ">") end))))
                        ((aref ends start)
                         (and (ends-with-p (aref ends start) "-->") (aref ends start))))))
      (when close
        (values (list :html (string-right-trim " " (format nil "~{~A~^~%~}"
                                                           (coerce (subseq lines start (1+ close))
                                                                   'list))))
                (1+ close))))))

;;; --- fenced code --------------------------------------------------------------------------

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
               (push (%strip line count) inner)))
        (let ((end (%fence-end lines start first-line)))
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
                          (let* ((count (+ marker margin))
                                 (end (%fence-end lines i (%strip line count))))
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

(defvar *cells-left* 0
  "How many empty cells may still be added to the document's tables. %PARSE-DOCUMENT binds it.")

(defun %parse-cell (text)
  "TEXT, a table cell, as a node."
  (cons :plain (%inline text)))

(defun %parse-table (lines start)
  "The table at START as a node, and the position after it. Every row gets as many cells as the first
one, as on GitHub, until +MOST-ADDED-CELLS+ were added."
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
                   while (or cells (>= (decf *cells-left*) 0))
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
  (let ((nodes '()) (text '()) (blank nil) (spaced nil) (*no-fence* nil)
        (html-ends (make-hash-table :test #'equal)) ; tag -> %HTML-ENDS's answer
        (i 0) (n (length lines)))
    (labels ((add (new)
               (when new
                 (when (and blank nodes) (setf spaced t))
                 (setf blank nil nodes (revappend new nodes))))
             (end-text ()
               (when text
                 (let ((lines (nreverse text)))
                   (setf text '())
                   (add (list (cons :paragraph (%inline (%paragraph-text lines))))))))
             (add-block (node next)
               (end-text) (add (list node)) (setf i next)))
      (when (>= depth +deepest-block+)
        (return-from %blocks
          (when (some #'%indent lines)
            (list (list :paragraph (format nil "~{~A~^~%~}" (coerce lines 'list)))))))
      (loop while (< i n)
            do (let* ((line (aref lines i))
                      (indent (%indent line))
                      (from i))
                 (cond
                   ((null indent) (end-text) (setf blank t) (incf i))
                   ((let ((tag (and *trusted* (null text) (%html-tag line))))
                      (when tag
                        (multiple-value-bind (node end)
                            (%html-block lines i (or (gethash tag html-ends)
                                                     (setf (gethash tag html-ends)
                                                           (%html-ends lines tag))))
                          (when node (add-block node end) t)))))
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
                   ((let ((end (%fence-end lines i)))
                      (when end (add-block (%code-node lines i end) (1+ end)) t)))
                   ;; Dashes or equals signs under text make it a heading.
                   ((and text (or (%underline-p line #\=) (%underline-p line #\-)))
                    (let ((lines (nreverse text)))
                      (setf text '())
                      (add-block (list :heading :level (if (char= #\= (char line 0)) 1 2)
                                                :contents (%inline (%paragraph-text lines)))
                                 (1+ i))))
                   ((and (null text)
                         (multiple-value-bind (node end) (%definition lines i)
                           (when node (add-block node end) t))))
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
                   (t (push line text) (incf i)))
                 (setf i (%forward from i))))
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
    (list :heading :level level :contents (%inline text))))

(defun %parse-document (markdown)
  "MARKDOWN as a 3bmd document."
  (let* ((*cells-left* +most-added-cells+)
         (text (3bmd::expand-tabs (%without-stand-ins (remove #\Return markdown))))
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
