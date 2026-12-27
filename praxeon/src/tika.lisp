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

(cl:defpackage #:praxeon/tika
  (:use #:cl)
  (:local-nicknames (#:rc #:praxeon/retrieval/corpus)
                    (#:llm #:praxeon/llm)
                    (#:http #:aion/http-client)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation "Apache Tika server as a PRAXEON/RETRIEVAL document parser (#1457).")
  (:export #:tika-parser #:make-tika-parser #:tika-base-url #:tika-stay-local #:tika-put
           #:xhtml-text #:*max-reply-octets*))

(in-package #:praxeon/tika)

(defparameter *max-reply-octets* (* 32 1024 1024)
  "The largest reply read from a Tika server. A small compressed document can hold a great deal of
text, and the text is held several times over while it is read, so without a limit one document could
fill the heap. 32 MiB is several thousand pages. A document whose reply is larger is refused as one
that could not be parsed.")

(defclass tika-parser (rc:document-parser)
  ((base-url :initarg :base-url :reader tika-base-url)
   (stay-local :initarg :stay-local :initform nil :reader tika-stay-local))
  (:documentation "The Tika server at BASE-URL. STAY-LOCAL is passed to each request, as with
an embedding provider's PROVIDER-STAY-LOCAL (#1293)."))

;; Checked when made, while PRAXEON_OFFLINE is on (#1459), as a provider is: a host that is not
;; allowed is refused here instead of at the first document.
(defmethod initialize-instance :after ((parser tika-parser) &key)
  (llm:check-offline-url (tika-base-url parser)))

(defun make-tika-parser (base-url &key stay-local)
  "A TIKA-PARSER for the server at BASE-URL, for example \"http://127.0.0.1:9998\"."
  (check-type base-url string)
  (make-instance 'tika-parser :base-url (string-right-trim "/" base-url) :stay-local stay-local))

(defgeneric tika-put (parser path headers octets)
  (:documentation "PUT OCTETS to PATH on PARSER's server with HEADERS, an alist, and return the
reply's body as a string. The transport, as a generic function so a test can answer in its
place."))

(defmethod tika-put ((parser tika-parser) path headers octets)
  ;; The request carries the whole document, so it is made as a provider's is (#1341): at a
  ;; loopback URL it uses no proxy and follows no redirect, and with STAY-LOCAL a redirect off
  ;; the machine signals STAY-LOCAL-REFUSED.
  (let ((url (concatenate 'string (tika-base-url parser) path))
        (stay-local (tika-stay-local parser)))
    (handler-case
        (http:response-body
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

(defun %refuse-control-characters (value what)
  "Signal an error when VALUE holds a control character. VALUE goes into a request header, where a
line break would start another header, or another request."
  (when (and value (find-if (lambda (c) (or (< (char-code c) 32) (= 127 (char-code c)))) value))
    (error 'praxeon/conditions:deliberation-failure
           :detail (format nil "the document's ~A holds a control character, so it was not sent to Tika" what))))

(defun %quoted (name)
  "NAME without the two characters that would end or escape the quoted string it goes into."
  (remove-if (lambda (c) (find c "\"\\")) name))

(defun %parse-reply (thunk)
  "What THUNK returns. A reply nested so deeply that reading it exhausts the control stack, which a
document can cause, is a document that could not be parsed."
  (handler-case (funcall thunk)
    (sb-kernel::control-stack-exhausted ()
      (error 'praxeon/conditions:provider-request-failed
             :status 200
             :detail "the document's structure is nested too deeply to read"))))

(defmethod rc:parse-document ((parser tika-parser) content &key content-type name)
  (%refuse-control-characters name "name")
  (%refuse-control-characters content-type "content type")
  (let* ((headers (append '(("accept" . "application/json"))
                          (list (cons "content-type" (or content-type "application/octet-stream")))
                          (when name
                            ;; Tika reads the file name from this header to help tell the type.
                            (list (cons "content-disposition"
                                        (format nil "attachment; filename=\"~A\""
                                                (%quoted name)))))))
         ;; jzon stops at a string of 1,048,576 characters by default, and the whole
         ;; document's text is one string. *MAX-REPLY-OCTETS* is the limit here.
         (reply (jzon:parse (tika-put parser "/rmeta/html" headers (%octets content))
                            :max-string-length nil))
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
      (rc:make-parsed-document :text (%parse-reply (lambda () (xhtml-text xhtml)))
                               :metadata metadata))))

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

(defun xhtml-text (xhtml)
  "The text of the XHTML string XHTML, as a PARSED-DOCUMENT holds it: each h1 to h6 a Markdown
heading line, each other block a paragraph, blocks separated by one blank line, and each <pre>
a fenced code block whose lines are kept as they are. <head>, <script> and <style> are left out.
A line of ordinary text that would be read as a heading or a fence, such as one starting with
\"# \" or \"```\", gets a backslash in front, so the structure chunker does not split on it."
  (let ((blocks '()) (buffer (make-string-output-stream)))
    (labels ((flush ()
               (let ((text (%escape-structure (%squeeze (get-output-stream-string buffer)))))
                 (when (plusp (length text)) (push text blocks))))
             (walk (node)
               (cond ((plump:text-node-p node) (write-string (plump:text node) buffer))
                     ((plump:element-p node)
                      (let* ((tag (string-downcase (plump:tag-name node)))
                             (level (and (= 2 (length tag)) (char= #\h (char tag 0))
                                         (digit-char-p (char tag 1)))))
                        (cond ((member tag +dropped+ :test #'string=))
                              ((string= tag "br") (write-char #\Page buffer))
                              ((and level (<= 1 level 6))
                               (flush)
                               (let ((title (%squeeze (substitute #\Space #\Page
                                                                  (plump:text node)))))
                                 (when (plusp (length title))
                                   (push (format nil "~A ~A"
                                                 (make-string level :initial-element #\#) title)
                                         blocks))))
                              ((string= tag "pre")
                               (flush)
                               (let* ((code (string-trim '(#\Newline #\Return) (plump:text node)))
                                      (fence (%fence-for code)))
                                 (when (plusp (length code))
                                   (push (format nil "~A~%~A~%~A" fence code fence) blocks))))
                              ((member tag '("td" "th") :test #'string=)
                               (write-char +cell-break+ buffer)
                               (loop for child across (plump:children node) do (walk child))
                               (write-char +cell-break+ buffer))
                              ((member tag +blocks+ :test #'string=)
                               (flush)
                               (loop for child across (plump:children node) do (walk child))
                               (flush))
                              (t (loop for child across (plump:children node) do (walk child))))))
                     ((plump:nesting-node-p node)
                      (loop for child across (plump:children node) do (walk child))))))
      (walk (plump:parse xhtml))
      (flush))
    (format nil "~{~A~^~%~%~}" (nreverse blocks))))
