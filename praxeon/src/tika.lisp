;;;; tika.lisp --- Apache Tika server as a document parser (#1457).
;;;;
;;;; One request per document: PUT /rmeta/html returns the document's metadata and its content
;;;; as XHTML in one JSON reply, so the text and the metadata come from the same parse. The
;;;; XHTML is turned into the text a PARSED-DOCUMENT holds: each h1 to h6 a Markdown heading
;;;; line, each block a paragraph, and each <pre> a fenced code block, so a # line inside code is
;;;; not read as a heading.
;;;;
;;;; Tika's reply lists the container document first and then each embedded document, such as
;;;; an attachment in an email or an image in a Word file. Only the first is used; an app that
;;;; wants the embedded ones parses them as documents of their own.
;;;;
;;;; A scanned page has no text of its own. Tika reads one with Tesseract when its image has
;;;; Tesseract (#1668), and otherwise leaves it out and still answers 200. So a parser is given the
;;;; name of a preset in the server's configuration that asks for OCR, and the reply is checked:
;;;; a page that needed OCR and did not get it is TEXT-RECOGNITION-FAILED, not missing text.

(cl:defpackage #:praxeon/tika
  (:use #:cl)
  (:local-nicknames (#:rc #:praxeon/retrieval/corpus)
                    (#:llm #:praxeon/llm)
                    (#:http #:aion/http-client)
                    (#:cnd #:praxeon/conditions)
                    (#:log #:aion/log)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation "Apache Tika server as a PRAXEON/RETRIEVAL document parser (#1457).")
  (:export #:tika-parser #:make-tika-parser #:tika-base-url #:tika-stay-local #:tika-put
           #:tika-ocr-preset #:ocr-preset-name-p #:pages-not-read
           #:xhtml-text #:*max-reply-octets*))

(in-package #:praxeon/tika)

(defparameter *max-reply-octets* (* 16 1024 1024)
  "The largest reply read from a Tika server. A small compressed document can hold a great deal of
text, and the text is held several times over while it is read, so without a limit one document could
fill the heap. 16 MiB is several thousand pages of prose. A document whose reply is larger is refused as one
that could not be parsed.")

(defclass tika-parser (rc:document-parser)
  ((base-url :initarg :base-url :reader tika-base-url)
   (stay-local :initarg :stay-local :initform nil :reader tika-stay-local)
   (ocr-preset :initarg :ocr-preset :initform nil :reader tika-ocr-preset)
   (reading :initform (sb-thread:make-mutex :name "tika reply") :reader %tika-reading))
  (:documentation "The Tika server at BASE-URL. Tika works on as many documents at once as it is sent, but
only one reply at a time is turned into text, because that takes many times the reply's own size. STAY-LOCAL is passed to each request, as with
an embedding provider's PROVIDER-STAY-LOCAL (#1293). OCR-PRESET is the name of the preset each
document is sent to, or NIL; see MAKE-TIKA-PARSER."))

(defun ocr-preset-name-p (name)
  "Whether NAME can name a preset in Tika's configuration: 1 to 100 ASCII letters, digits, dots,
underscores and hyphens, not starting with \"config\". NAME goes into the request's path."
  (and (stringp name)
       (<= 1 (length name) 100)
       (every (lambda (c) (and (< (char-code c) 128) (or (alphanumericp c) (find c "._-")))) name)
       (not (find name '("." "..") :test #'string=))
       (not (eql 0 (search "config" name)))))

;; Checked when made, while PRAXEON_OFFLINE is on (#1459), as a provider is: a host that is not
;; allowed is refused here instead of at the first document.
(defmethod initialize-instance :after ((parser tika-parser) &key)
  (llm:check-provider-url (tika-base-url parser))
  (let ((preset (tika-ocr-preset parser)))
    (unless (or (null preset) (ocr-preset-name-p preset))
      (error 'cnd:praxeon-error
             :detail "an OCR preset's name is 1 to 100 letters, digits, dots, underscores and hyphens, and does not start with config"))))

(defun make-tika-parser (base-url &key stay-local ocr-preset)
  "A TIKA-PARSER for the server at BASE-URL, for example \"http://127.0.0.1:9998\".

OCR-PRESET names a preset in the server's configuration that reads scanned pages with Tesseract, such
as \"praxeon-ocr\" in deploy/tika/tika-config.json (#1668). Every document is then sent to that preset,
which needs Tika 4.1 or later, and PARSE-DOCUMENT signals TEXT-RECOGNITION-FAILED when a PDF's page or an
image file needed OCR and Tesseract was not called, when a page was left out, and when the server has
no such preset. A picture inside another kind of document, such as a Word file, is read too, but
Tika's reply does not say when one was not.

Without OCR-PRESET, whether scanned pages are read is up to the server. A PDF or an image file that
comes back with no text because nothing read its pages is TEXT-RECOGNITION-FAILED. One that has text
on some pages comes back without the scanned ones, with a warning in the log, and PAGES-NOT-READ says
how many there may be."
  (check-type base-url string)
  (make-instance 'tika-parser :base-url (string-right-trim "/" base-url) :stay-local stay-local
                              :ocr-preset ocr-preset))

(defgeneric tika-put (parser path headers octets)
  (:documentation "PUT OCTETS to PATH on PARSER's server with HEADERS, an alist, and return the
reply's body, as octets or as a string. The transport, as a generic function so a test can answer in its
place."))

(defmethod tika-put ((parser tika-parser) path headers octets)
  ;; The request carries the whole document, so it is made as a provider's is (#1341): at a
  ;; loopback URL it uses no proxy and follows no redirect, and with STAY-LOCAL a redirect off
  ;; the machine signals STAY-LOCAL-REFUSED.
  (let ((url (concatenate 'string (tika-base-url parser) path))
        (stay-local (tika-stay-local parser)))
    (handler-case
        (http:response-bytes
         (http:send-request
          (apply #'http:make-request :method :put :url url :headers headers :content octets
                                     :connect-timeout llm:*connect-timeout*
                                     :read-timeout llm:*read-timeout*
                                     :max-body-bytes *max-reply-octets*
                                     (llm:local-request-arguments url stay-local))
          (list (http:ensure-2xx url) (llm:stay-local-redirect-interceptor url stay-local))))
      ;; Both are signalled as themselves, not as a failed request: the second is the offline
      ;; refusal (#1459), and wrapping it would put the URL it leaves out into the message.
      (http:stay-local-refused (e) (error e))
      (praxeon/conditions:offline-host-refused (e) (error e))
      (http:response-too-large ()
        (error 'praxeon/conditions:provider-request-failed
               :status 200
               :detail "the document holds more text than *MAX-REPLY-OCTETS* allows"))
      (error (e)
        (error (llm:request-failure (format nil "Tika request to ~A failed" url) e))))))

(defun %octets (content)
  (etypecase content
    ((vector (unsigned-byte 8)) content)
    (pathname (with-open-file (in content :element-type '(unsigned-byte 8))
                (let* ((octets (make-array (file-length in) :element-type '(unsigned-byte 8)))
                       (read (read-sequence octets in)))
                  ;; The count READ-SEQUENCE returns is the length; FILE-LENGTH is only a claim.
                  (subseq octets 0 read))))))

(defparameter +content-keys+ '("X-TIKA:content" "tk:content")
  "The keys under which Tika's /rmeta reply holds a document's XHTML: before Tika 4, and from 4.")

(defparameter +container-exception-keys+
  '("X-TIKA:EXCEPTION:container_exception" "tk:exception:container-exception")
  "The keys under which Tika's /rmeta reply records that the document itself could not be
parsed: before Tika 4, and from 4. An exception in an embedded document is not one of these.")

(defparameter +parsed-by-keys+ '("X-TIKA:Parsed-By-Full-Set" "tk:parsed-by-full-set")
  "The keys under which Tika's /rmeta reply lists every parser it called for the document and what is
embedded in it: before Tika 4, and from 4.")

(defparameter +ocr-page-count-keys+ '("pdf:ocrPageCount" "pdf:ocr-page-count")
  "The keys under which Tika's /rmeta reply counts a PDF's pages that needed OCR: before Tika 4, and
from 4. It counts them whether or not anything read them.")

(defparameter +image-types+
  '("image/bmp" "image/gif" "image/jp2" "image/jpeg" "image/jpx" "image/png" "image/tiff"
    "image/x-portable-pixmap")
  "The types of image file Tika's Tesseract parser reads.")

(defun %values (document keys)
  "The values DOCUMENT, a hash table, has under the first of KEYS it holds, as a list of strings. Tika
writes one value as a string and several as an array."
  (let ((value (some (lambda (key) (gethash key document)) keys)))
    (typecase value
      (string (list value))
      (vector (remove-if-not #'stringp (coerce value 'list)))
      (integer (list (princ-to-string value)))
      (t '()))))

(defun %ocr-page-count (document)
  "How many pages of DOCUMENT, a PDF, needed OCR, or 0 when Tika does not say."
  (let ((pages (first (%values document +ocr-page-count-keys+))))
    (max 0 (or (and pages (parse-integer pages :junk-allowed t)) 0))))

(defun %needs-recognition-p (document)
  "Whether the text of DOCUMENT, or of some of its pages, is only in images, as far as Tika tells."
  (or (plusp (%ocr-page-count document))
      (let ((type (first (%values document '("Content-Type")))))
        (and type (member (string-trim " " (subseq type 0 (position #\; type))) +image-types+
                          :test #'string-equal)
             t))))

(defun %called-p (document parser)
  "Whether Tika called a parser with PARSER in its class name for DOCUMENT."
  (some (lambda (name) (search parser name)) (%values document +parsed-by-keys+)))

(defun %pages-left-out-p (document)
  "Whether Tika passed over a page of DOCUMENT that needed OCR: past the configuration's page limit,
too large to render, or after the time for the whole document was used up. None of them is recorded as
an exception in the document."
  (or (member "skipped:max-pages" (%values document '("tk:ocr-warnings")) :test #'string=)
      (%values document '("tk:rendering:failed-page"))
      (let ((reached (gethash "tk:exception:task-deadline-reached" document)))
        (or (eq t reached) (equal "true" reached)))))

(defun %recognition-called-p (document)
  "Whether Tika called an OCR engine, of any kind, for DOCUMENT."
  (some (lambda (package) (%called-p document package)) '(".ocr." ".vlm.")))

(defun pages-not-read (document)
  "At most how many pages of DOCUMENT, a PARSED-DOCUMENT from a TIKA-PARSER, needed OCR and did not get
it, so that their text is missing. It is 0 when an OCR engine read them.

It is not exact. Tika counts a blank page too, and when it read some pages and left others out, it does
not say how many, so all of them are counted. It counts a PDF's pages only. With an OCR preset a
document with such a page is TEXT-RECOGNITION-FAILED, so this is for a parser without one."
  (let ((metadata (rc:parsed-document-metadata document)))
    (if (and (%recognition-called-p metadata) (not (%pages-left-out-p metadata)))
        0
        (%ocr-page-count metadata))))

(defun %check-recognition (document text preset)
  "Signal TEXT-RECOGNITION-FAILED when DOCUMENT, whose text is TEXT, needed OCR and did not get it.
With no PRESET, that is only when TEXT is blank and no OCR engine was called."
  (flet ((failed (reason detail) (error 'rc:text-recognition-failed :reason reason :detail detail)))
    (when (%needs-recognition-p document)
      (cond ((null preset)
             (when (and (every (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return))) text)
                        (not (%recognition-called-p document)))
               (failed :not-run "the document's pages are images, and the Tika server has no OCR")))
            ((not (%called-p document ".TesseractOCRParser"))
             (failed :not-run "the document has pages that are images, and Tika did not call Tesseract for them"))
            ((%pages-left-out-p document)
             (failed :pages-left-out "Tika left out some of the document's pages, so its text is not whole"))))))

(defun %control-code-p (code) (or (< code 32) (= 127 code)))

(defun %refuse-unsendable (value what &key ascii)
  "Signal an error when VALUE holds a control character, or with ASCII anything but ASCII. VALUE goes
into a request header, where a line break would start another header, or another request."
  (when (and value (find-if (lambda (c) (or (%control-code-p (char-code c)) (and ascii (> (char-code c) 126))))
                            value))
    (error 'praxeon/conditions:deliberation-failure
           :detail (format nil "the document's ~A holds a character that cannot be sent, so it was not sent to Tika" what))))

(defun %disposition (name)
  "The Content-Disposition that tells Tika the document's NAME. A name with a character beyond ASCII goes
in filename*, percent-encoded as UTF-8 (RFC 6266), because a header has no encoding of its own."
  (if (every (lambda (c) (< (char-code c) 127)) name)
      ;; Without the two characters that would end or escape the quoted string.
      (format nil "attachment; filename=\"~A\"" (remove-if (lambda (c) (find c "\"\\")) name))
      (with-output-to-string (out)
        (write-string "attachment; filename*=UTF-8''" out)
        (loop for octet across (sb-ext:string-to-octets name :external-format :utf-8)
              for c = (code-char octet)
              do (if (and (< octet 127) (or (alphanumericp c) (find c "-._~")))
                     (write-char c out)
                     (format out "%~2,'0X" octet))))))

(defmethod rc:parse-document ((parser tika-parser) content &key content-type name)
  (%refuse-unsendable name "name")
  (%refuse-unsendable content-type "content type" :ascii t)
  (let* ((headers (append '(("accept" . "application/json"))
                          (list (cons "content-type" (or content-type "application/octet-stream")))
                          (when name
                            ;; Tika reads the file name from this header to help tell the type.
                            (list (cons "content-disposition" (%disposition name))))))
         (preset (tika-ocr-preset parser))
         (reply (if preset
                    (%put-to-preset parser preset headers (%octets content))
                    (tika-put parser "/rmeta/html" headers (%octets content)))))
    (sb-thread:with-mutex ((%tika-reading parser))
      (%read-reply reply preset))))

(defun %put-to-preset (parser preset headers octets)
  (handler-case (tika-put parser (format nil "/rmeta/preset/~A/html" preset) headers octets)
    (cnd:provider-request-failed (c)
      (if (eql 404 (cnd:provider-request-failed-status c))
          (error 'rc:text-recognition-failed
                 :reason :no-preset
                 :detail (format nil "the Tika server answered 404 for the preset ~A. Its configuration file has to define it, and presets need Tika 4.1 or later" preset))
          (error c)))))

(defun %read-reply (octets preset)
  "The PARSED-DOCUMENT in OCTETS, a /rmeta/html reply, PRESET being the OCR preset it was asked of."
  ;; jzon stops at a string of 1,048,576 characters by default, and the whole document's text is
  ;; one string. *MAX-REPLY-OCTETS* is the limit here.
  (let* ((reply (jzon:parse octets :max-string-length nil))
         (first (and (vectorp reply) (plusp (length reply)) (aref reply 0))))
    (unless (hash-table-p first)
      (error 'praxeon/conditions:deliberation-failure
             :detail "the /rmeta/html reply from Tika carried no document"))
    (let ((exception (some (lambda (key) (gethash key first)) +container-exception-keys+)))
      (when exception
        ;; Tika answers 200 for a document it could not read, an encrypted one for instance,
        ;; and records the failure here. The text it returns then is not the document's.
        (error 'praxeon/conditions:provider-request-failed
               :status 200
               :detail "Tika could not parse the document; the reply's body holds its exception"
               :body (princ-to-string exception))))
    (let ((xhtml (some (lambda (key) (gethash key first)) +content-keys+))
          (metadata (make-hash-table :test #'equal)))
      (unless (stringp xhtml)
        (error 'praxeon/conditions:deliberation-failure
               :detail "the /rmeta/html reply from Tika carried no content field"))
      (maphash (lambda (k v)
                 (unless (member k +content-keys+ :test #'string=) (setf (gethash k metadata) v)))
               first)
      (let ((text (xhtml-text xhtml)))
        (%check-recognition first text preset)
        (let* ((document (rc:make-parsed-document :text text :metadata metadata))
               (pages (pages-not-read document)))
          ;; The count and nothing else: a name or a title would be the document's own text.
          (when (plusp pages)
            (log:warn "praxeon/tika: a document has pages that needed OCR and were not read, or are blank"
                      :pages pages))
          document)))))

;;; --- XHTML to text ---------------------------------------------------------------

(defparameter +dropped+ '("head" "script" "style" "title" "meta")
  "Elements whose content is not part of the document's text.")

(defparameter +blocks+
  '("p" "div" "section" "article" "main" "li" "ul" "ol" "dl" "dt" "dd" "tr" "table"
    "blockquote" "figure" "figcaption" "address" "body" "html")
  "Elements that end the paragraph before them and start a new one.")

(defparameter +cell-break+ (code-char 31)
  "The character XHTML-TEXT writes at each edge of a table cell, td or th, and %SQUEEZE turns
into \" | \" between two cells' text.")

(defun %squeeze (text)
  "TEXT with each run of spaces, tabs, carriage returns and newlines made one space, trimmed;
a line break from <br> is kept as a newline.

A +CELL-BREAK+ between two pieces of text on one line becomes \" | \", so the cells of a table
row stay apart: <td>Basic</td><td>10</td> is \"Basic | 10\", not \"Basic10\", which a keyword
search for Basic would not match (#1457's review). One at the start or end of a line is dropped."
  (let ((out (with-output-to-string (o)
               (loop with space = nil and cell = nil and column = 0
                     for c across text
                     do (cond ((member c '(#\Space #\Tab #\Return #\Newline #\No-break_space))
                               (setf space t))
                              ((char= c +cell-break+) (setf cell t))
                              ((char= c #\Page)          ; <br>, kept as a line break
                               (setf space nil cell nil column 0)
                               (write-char #\Newline o))
                              (t (cond ((and cell (plusp column)) (write-string " | " o))
                                       ((and space (plusp column)) (write-char #\Space o)))
                                 (setf space nil cell nil)
                                 (incf column)
                                 (write-char c o)))))))
    (string-trim '(#\Space #\Newline)
                 (format nil "~{~A~^~%~}"
                         (mapcar (lambda (l) (string-trim " " l))
                                 (uiop:split-string out :separator '(#\Newline)))))))

(defun %structural-line-p (line)
  "True when LINE would be read as a Markdown heading or code fence: one to six # then a space
or the end, or three or more backticks or tildes."
  (let ((n (length line)))
    (and (plusp n)
         (case (char line 0)
           (#\# (let ((hashes (or (position #\# line :test-not #'char=) n)))
                  (and (<= hashes 6) (or (= hashes n) (member (char line hashes) '(#\Space #\Tab))))))
           ((#\` #\~) (>= (or (position (char line 0) line :test-not #'char=) n) 3))))))

(defun %escape-structure (text)
  "TEXT with a backslash before each line that would be read as a heading or a code fence, so
that a paragraph which starts with # or ``` stays a paragraph."
  (format nil "~{~A~^~%~}"
          (mapcar (lambda (line) (if (%structural-line-p line) (concatenate 'string "\\" line) line))
                  (uiop:split-string text :separator '(#\Newline)))))

(defun %fence-for (code)
  "A run of backticks longer than any run in CODE, and at least three."
  (let ((longest 0) (run 0))
    (loop for c across code
          do (if (char= c #\`) (setf longest (max longest (incf run))) (setf run 0)))
    (make-string (max 3 (1+ longest)) :initial-element #\`)))

(defun %tag-end (xhtml start)
  "The position of the > that ends the tag at START, past any in a quoted attribute, or NIL. An attribute
holds no <, so a quote that is still open at one was a stray character, and the first > ends the tag."
  (let ((quote nil))
    (loop for i from (1+ start) below (length xhtml)
          for c = (char xhtml i)
          do (cond ((and quote (char= c #\<)) (loop-finish))
                   (quote (when (char= c quote) (setf quote nil)))
                   ((or (char= c #\") (char= c #\')) (setf quote c))
                   ((char= c #\>) (return-from %tag-end i))))
    (and quote (position #\> xhtml :start start))))

(defun %name-end (xhtml start end)
  (or (position-if-not (lambda (c) (or (alphanumericp c) (find c "-_:."))) xhtml :start start :end end) end))

(defun %map-xhtml (xhtml text open close)
  "Call TEXT with the start and end of each run of text in XHTML, OPEN with the name of each start tag and
whether it closes itself, and CLOSE with the name of each end tag, in order. Names are in lower case.
Nothing is built from the markup and nothing recurs, so neither the number of elements nor how deeply they
are nested costs memory. Comments and declarations are passed over. A < that starts no tag is text."
  (let ((n (length xhtml)) (i 0))
    (flet ((past (end-mark from) (let ((at (search end-mark xhtml :start2 from))) (if at (+ at (length end-mark)) n))))
      (loop while (< i n)
            do (let* ((lt (or (position #\< xhtml :start i) n))
                      (next (if (< (1+ lt) n) (char xhtml (1+ lt)) #\Space)))
                 (when (< i lt) (funcall text i lt))
                 (setf i (cond
                           ((= lt n) n)
                           ((eql (mismatch "<!--" xhtml :start2 lt) 4) (past "-->" (+ lt 4)))
                           ((eql (mismatch "<![CDATA[" xhtml :start2 lt) 9)
                            (let ((end (past "]]>" lt)))
                              (funcall text (+ lt 9) (max (+ lt 9) (- end 3)))
                              end))
                           ((find next "!?") (past ">" lt))
                           ((or (alpha-char-p next) (char= next #\/))
                            (let* ((end (or (%tag-end xhtml lt) n))
                                   (from (if (char= next #\/) (+ lt 2) (1+ lt)))
                                   (name (string-downcase (subseq xhtml from (%name-end xhtml from (max from end))))))
                              (cond ((char= next #\/) (funcall close name))
                                    (t (funcall open name (and (< end n) (char= #\/ (char xhtml (1- end)))))))
                              (min n (1+ end))))
                           (t (funcall text lt (1+ lt)) (1+ lt)))))))))

(defun %heading-level (tag)
  (let ((level (and (= 2 (length tag)) (char= #\h (char tag 0)) (digit-char-p (char tag 1)))))
    (and level (<= 1 level 6) level)))

(defun xhtml-text (xhtml)
  "The text of the XHTML string XHTML, as a PARSED-DOCUMENT holds it: each h1 to h6 a Markdown
heading line, each other block a paragraph, blocks separated by one blank line, and each <pre>
a fenced code block whose lines are kept as they are. <head>, <script> and <style> are left out.
A line of ordinary text that would be read as a heading or a fence, such as one starting with
\"# \" or \"```\", gets a backslash in front, so the structure chunker does not split on it."
  (let ((out (make-string-output-stream)) (first t)
        (buffer (make-string-output-stream))
        ;; The element whose text is being kept whole or left out, and how many of its name are open.
        (whole nil) (depth 0))
    (labels ((block-out (text)
               (when (plusp (length text))
                 (unless first (format out "~%~%"))
                 (setf first nil)
                 (write-string text out)))
             (flush () (block-out (%escape-structure (%squeeze (get-output-stream-string buffer)))))
             (whole-end ()
               ;; Text before a dropped element inside a paragraph is still in BUFFER, and stays there.
               (let ((text (if (member whole +dropped+ :test #'string=) "" (get-output-stream-string buffer)))
                     (level (%heading-level whole)))
                 (cond (level (let ((title (%squeeze (substitute #\Space #\Page text))))
                                (when (plusp (length title))
                                  (block-out (format nil "~A ~A" (make-string level :initial-element #\#)
                                                     (substitute #\Space #\Newline title))))))
                       ((string= whole "pre")
                        (let* ((code (string-trim '(#\Newline #\Return) text)) (fence (%fence-for code)))
                          (when (plusp (length code))
                            (block-out (format nil "~A~%~A~%~A" fence code fence)))))))
               (setf whole nil))
             (text (start end)
               (unless (member whole +dropped+ :test #'equal)
                 (if (find #\& xhtml :start start :end end)
                     (write-string (plump:decode-entities (subseq xhtml start end)) buffer)
                     (write-string xhtml buffer :start start :end end))))
             (open-tag (tag closed)
               (cond (whole (when (and (string= tag whole) (not closed)) (incf depth)))
                     ((string= tag "br") (write-char #\Page buffer))
                     ;; HTML's meta has no end tag, and holds nothing.
                     ((string= tag "meta"))
                     ((or (%heading-level tag) (string= tag "pre") (member tag +dropped+ :test #'string=))
                      (unless (member tag +dropped+ :test #'string=) (flush))
                      (unless closed (setf whole tag depth 1)))
                     ((member tag '("td" "th") :test #'string=) (write-char +cell-break+ buffer))
                     ((member tag +blocks+ :test #'string=) (flush))))
             (close-tag (tag)
               (cond (whole (when (and (string= tag whole) (zerop (decf depth))) (whole-end)))
                     ((member tag '("td" "th") :test #'string=) (write-char +cell-break+ buffer))
                     ((member tag +blocks+ :test #'string=) (flush)))))
      (%map-xhtml xhtml #'text #'open-tag #'close-tag)
      (if whole (whole-end) (flush)))
    (get-output-stream-string out)))
