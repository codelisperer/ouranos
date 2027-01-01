;;;; retrieval-tika-tests.lisp --- Apache Tika server as a document parser (#1457).
;;;;
;;;; In the CHUNKERS suite, which needs no database. The parser tests run a local HTTP server
;;;; that answers PUT /rmeta/html as Tika server does.

(in-package #:praxeon/retrieval/tests)

(in-suite chunkers)

(defparameter +tika-xhtml+
  "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><meta name=\"dc:title\" content=\"T\"/><title>T</title></head><body><h1>Scope</h1><p>First   para
continues.</p><h2>Exclusions</h2><ul><li>one</li><li>two</li></ul><p>a<br/>b</p><pre># not a heading
  indented</pre><script>bad()</script><div class=\"page\"><p>Page two.</p></div></body></html>")

(test (tika-xhtml-becomes-markdown-headings-and-paragraphs :suite chunkers)
  (is (string= (format nil "# Scope~%~%First para continues.~%~%## Exclusions~%~%one~%~%two~%~%a~%b~%~%```~%# not a heading~%  indented~%```~%~%Page two.")
               (praxeon/tika:xhtml-text +tika-xhtml+))
      "headings, paragraphs, a line break, code kept as written in a fence; head and script left out"))

(test (a-pre-holding-a-fence-gets-a-longer-fence :suite chunkers)
  (is (string= (format nil "````~%```~%x~%```~%````")
               (praxeon/tika:xhtml-text (format nil "<html><body><pre>```~%x~%```</pre></body></html>")))))

(test (table-cells-are-kept-apart-in-a-row :suite chunkers)
  "From #1457's review. Each row is one paragraph and its cells are separated by \" | \", so
\"Basic\" is a word of its own. An empty cell adds no separator, and a cell's own spaces stay as
one space."
  (let ((text (praxeon/tika:xhtml-text
               "<html><body><table><tr><th>Plan</th><th>Seats</th></tr><tr><td>Basic</td><td>10</td></tr><tr><td>Pro plan</td><td></td><td> 50 </td></tr></table></body></html>")))
    (is (string= (format nil "Plan | Seats~%~%Basic | 10~%~%Pro plan | 50") text))
    (is (search "Basic " text) "Basic is followed by a space, not by 10")))

(defun %tika-server (status reply)
  "A handler answering every request with STATUS and REPLY, and a cons whose car collects the
requests."
  (let ((seen (list nil)))
    (values (lambda (request stream)
              (push request (car seen))
              (aion/test-http:write-response stream status '(("Content-Type" . "application/json"))
                                             reply))
            seen)))

(defun %tika-reply (xhtml &key (content-key "X-TIKA:content") extra)
  "A /rmeta/html reply: the container document, with XHTML under CONTENT-KEY (none when XHTML
is NIL) and the key-value pairs in EXTRA, then an embedded document."
  (com.inuoe.jzon:stringify
   (vector (let ((h (make-hash-table :test #'equal)))
             (setf (gethash "Content-Type" h) "application/pdf"
                   (gethash "dc:title" h) "T")
             (when xhtml (setf (gethash content-key h) xhtml))
             (loop for (k v) on extra by #'cddr do (setf (gethash k h) v))
             h)
           (let ((h (make-hash-table :test #'equal)))
             (setf (gethash "X-TIKA:content" h) "<html><body><p>embedded</p></body></html>")
             h))))

(test (a-tika-parser-puts-the-bytes-and-reads-text-and-metadata-from-one-reply :suite chunkers)
  (let ((octets (sb-ext:string-to-octets "%PDF-1.7 pretend" :external-format :utf-8)))
    (multiple-value-bind (handler seen) (%tika-server 200 (%tika-reply +tika-xhtml+))
      (aion/test-http:with-server (s handler)
        (let* ((parser (praxeon/tika:make-tika-parser (aion/test-http:server-url s "/")))
               (doc (rt:parse-document parser octets :content-type "application/pdf"
                                                     :name "a \"b\".pdf"))
               (request (first (car seen))))
          (is (= 1 (length (car seen))) "one request for the text and the metadata")
          (is (string= "PUT" (aion/test-http:request-method request)))
          (is (string= "/rmeta/html" (aion/test-http:request-path request)))
          (is (string= "application/pdf" (aion/test-http:request-header request "Content-Type")))
          (is (string= "attachment; filename=\"a b.pdf\""
                       (aion/test-http:request-header request "Content-Disposition")))
          (is (equalp octets (aion/test-http:request-body request)))
          (is (string= (praxeon/tika:xhtml-text +tika-xhtml+) (rt:parsed-document-text doc)))
          (is (null (search "embedded" (rt:parsed-document-text doc)))
              "only the container document, not the embedded one")
          (is (string= "T" (gethash "dc:title" (rt:parsed-document-metadata doc))))
          (is (null (nth-value 1 (gethash "X-TIKA:content" (rt:parsed-document-metadata doc))))
              "the content is the text, not a metadata field"))))))

(test (a-document-name-cannot-add-a-header-or-a-request :suite chunkers)
  "The name is the caller's own text and goes into a header sent to Tika."
  (multiple-value-bind (handler seen) (%tika-server 200 (%tika-reply +tika-xhtml+))
    (aion/test-http:with-server (s handler)
      (let ((parser (praxeon/tika:make-tika-parser (aion/test-http:server-url s "/")))
            (octets (make-array 1 :element-type '(unsigned-byte 8)))
            (bad (format nil "a.pdf~C~CX-Tika-Skip: 1" #\Return #\Newline)))
        (signals cnd:deliberation-failure (rt:parse-document parser octets :name bad))
        (signals cnd:deliberation-failure (rt:parse-document parser octets :content-type bad))
        (is (null (car seen)) "nothing was sent")
        (rt:parse-document parser octets :name "a\\\".pdf")
        (is (string= "attachment; filename=\"a.pdf\""
                     (aion/test-http:request-header (first (car seen)) "Content-Disposition"))
            "a backslash or a quote cannot end the quoted string")
        (rt:parse-document parser octets
                           :name (format nil "~C~C a.pdf" (code-char #x4E0A) (code-char #x6D77)))
        (is (string= "attachment; filename*=UTF-8''%E4%B8%8A%E6%B5%B7%20a.pdf"
                     (aion/test-http:request-header (first (car seen)) "Content-Disposition"))
            "a name beyond ASCII is percent-encoded, so none of its characters is written as a line break")
        (signals cnd:deliberation-failure
          (rt:parse-document parser octets :content-type (format nil "a~Cb" (code-char #x10A))))))))

(test (a-long-document-is-read-and-one-over-the-limit-is-refused :suite chunkers)
  "The JSON reader's own limit on a string, 1,048,576 characters, refused any document of more."
  (let ((long (format nil "<html><body><p>~A</p></body></html>" (make-string 1500000 :initial-element #\a))))
    (multiple-value-bind (handler seen) (%tika-server 200 (%tika-reply long))
      (declare (ignore seen))
      (aion/test-http:with-server (s handler)
        (flet ((parse () (rt:parse-document (praxeon/tika:make-tika-parser (aion/test-http:server-url s "/"))
                                            (make-array 1 :element-type '(unsigned-byte 8)))))
          (is (= 1500000 (length (rt:parsed-document-text (parse)))))
          (let ((praxeon/tika:*max-reply-octets* 1000000))
            (signals cnd:provider-request-failed (parse))))))))

(test (a-deeply-nested-document-is-read :suite chunkers)
  "Nothing recurs over the markup. Reading it as a tree exhausted the control stack."
  (let ((deep (format nil "<html><body>~{~A~}x" (loop repeat 300000 collect "<div>"))))
    (multiple-value-bind (handler seen) (%tika-server 200 (%tika-reply deep))
      (declare (ignore seen))
      (aion/test-http:with-server (s handler)
        (is (string= "x" (rt:parsed-document-text
                          (rt:parse-document (praxeon/tika:make-tika-parser (aion/test-http:server-url s "/"))
                                             (make-array 1 :element-type '(unsigned-byte 8))))))))))

(test (reading-dense-markup-allocates-little-for-each-character :suite chunkers)
  "Four replies of ten megabytes of <p>a</p>, each read as a tree, filled a heap of 4 GB."
  (let* ((n 200000)
         (xhtml (with-output-to-string (s)
                  (write-string "<html><body>" s)
                  (dotimes (i n) (write-string "<p>a</p>" s))
                  (write-string "</body></html>" s)))
         (before (sb-ext:get-bytes-consed)))
    (is (= (- (* 3 n) 2) (length (praxeon/tika:xhtml-text xhtml))))
    (let ((each (floor (- (sb-ext:get-bytes-consed) before) (length xhtml))))
      (is (< each 200) "~D octets allocated for each character of markup" each))))

(test (xhtml-the-reader-passes-over-or-takes-as-text :suite chunkers)
  (flet ((text (body) (praxeon/tika:xhtml-text (format nil "<html><head><title>no</title></head><body>~A</body></html>" body))))
    (is (string= "ab" (text "a<!-- <p>no</p> -->b")))
    (is (string= "a < b" (text "a &lt; b")))
    (is (string= "a < b" (text "a < b")) "a < that starts no tag")
    (is (string= "ab" (text "a<span title=\"x > y\">b</span>")) "a > in an attribute")
    (is (string= "a<p>b" (text "a<![CDATA[<p>]]>b")))
    (is (string= "ab" (text "a<script>if (1 < 2) { \"<p>\" }</script>b")))
    (is (string= "ab" (text "a<style/>b")) "an element that closes itself")
    (is (string= (format nil "a~%~%b") (text "<P>a</P><DIV>b</DIV>")) "names in any case")
    (is (string= (format nil "# a b~%~%c") (text "<h1>a <b>b</b></h1>c")))
    (is (string= "a" (praxeon/tika:xhtml-text "a<p")) "a document that ends inside a tag")
    (is (string= (format nil "one~2%two~2%three") (text "<p>one</p><p class=\"x\"\">two</p><p title='a > b'>three</p>"))
        "a stray quote in a tag drops nothing")
    (is (string= "a" (text "a</p></p></div>")) "end tags with nothing open")))

(test (a-tika-parser-reads-a-pathname-and-sends-its-bytes :suite chunkers)
  (multiple-value-bind (handler seen) (%tika-server 200 (%tika-reply "<html><body><p>x</p></body></html>"))
    (aion/test-http:with-server (s handler)
      (uiop:with-temporary-file (:pathname path :stream out :element-type '(unsigned-byte 8))
        (write-sequence #(1 2 3 250) out)
        (finish-output out)
        (close out)
        (let ((doc (rt:parse-document (praxeon/tika:make-tika-parser
                                       (aion/test-http:server-url s ""))
                                      path)))
          (is (equalp #(1 2 3 250) (aion/test-http:request-body (first (car seen)))))
          (is (string= "application/octet-stream"
                       (aion/test-http:request-header (first (car seen)) "Content-Type"))
              "with no content type given, Tika is told it is unknown")
          (is (string= "x" (rt:parsed-document-text doc))))))))

(test (a-tika-refusal-or-an-empty-reply-is-a-condition :suite chunkers)
  (multiple-value-bind (handler seen) (%tika-server 422 "{\"error\":\"encrypted\"}")
    (declare (ignore seen))
    (aion/test-http:with-server (s handler)
      (signals cnd:provider-request-failed
        (rt:parse-document (praxeon/tika:make-tika-parser (aion/test-http:server-url s ""))
                           (make-array 1 :element-type '(unsigned-byte 8))))))
  (multiple-value-bind (handler seen) (%tika-server 200 "[]")
    (declare (ignore seen))
    (aion/test-http:with-server (s handler)
      (signals cnd:deliberation-failure
        (rt:parse-document (praxeon/tika:make-tika-parser (aion/test-http:server-url s ""))
                           (make-array 1 :element-type '(unsigned-byte 8)))))))

(defun %parse-reply (reply)
  "What a TIKA-PARSER makes of a 200 answer carrying REPLY."
  (multiple-value-bind (handler seen) (%tika-server 200 reply)
    (declare (ignore seen))
    (aion/test-http:with-server (s handler)
      (rt:parse-document (praxeon/tika:make-tika-parser (aion/test-http:server-url s ""))
                         (make-array 1 :element-type '(unsigned-byte 8))))))

(test (a-tika-4-reply-is-read-from-tk-content :suite chunkers)
  (let ((doc (%parse-reply (%tika-reply "<html><body><p>four</p></body></html>"
                                        :content-key "tk:content"))))
    (is (string= "four" (rt:parsed-document-text doc)))
    (is (null (nth-value 1 (gethash "tk:content" (rt:parsed-document-metadata doc))))
        "the content is the text, not a metadata field"))
  (is (string= "" (rt:parsed-document-text (%parse-reply (%tika-reply ""))))
      "an empty content field is an empty document")
  (signals cnd:deliberation-failure (%parse-reply (%tika-reply nil))
    "a reply with no content field is not taken for an empty document"))

(test (a-200-reply-recording-a-container-exception-is-a-failed-request :suite chunkers)
  (dolist (key '("X-TIKA:EXCEPTION:container_exception" "tk:exception:container-exception"))
    (let ((c (handler-case
                 (progn (%parse-reply (%tika-reply "<html><body><p>partial</p></body></html>"
                                                   :extra (list key "org.apache.tika.exception.EncryptedDocumentException")))
                        nil)
               (cnd:provider-request-failed (c) c))))
      (is (typep c 'cnd:provider-request-failed) "~A is a failure, though the status is 200" key)
      (when c
        (is (search "EncryptedDocumentException" (cnd:provider-request-failed-body c))))))
  (is (string= "fine"
               (rt:parsed-document-text
                (%parse-reply (%tika-reply "<html><body><p>fine</p></body></html>"
                                           :extra '("X-TIKA:EXCEPTION:embedded_exception" "x")))))
      "control: an embedded document's exception does not fail the container"))

(test (paragraph-text-that-looks-like-a-heading-or-fence-is-escaped :suite chunkers)
  (let ((text (praxeon/tika:xhtml-text
               (format nil "<html><body><p>```</p><h1>Scope</h1><p># example</p><p>#hashtag and ~~~~x</p><p>a<br/>## b</p><pre>```~%# kept~%```</pre></body></html>"))))
    (is (string= (format nil "\\```~%~%# Scope~%~%\\# example~%~%#hashtag and ~~~~x~%~%a~%\\## b~%~%````~%```~%# kept~%```~%````")
                 text)
        "text lines are escaped; the generated heading and the code block are not")))

(test (escaped-paragraph-text-does-not-change-the-structure-chunker-s-headings :suite chunkers)
  ;; Words are tokens, so with budget 4 the section is split at its headings.
  (let* ((text (praxeon/tika:xhtml-text
                "<html><body><p>```</p><h1>Scope</h1><p># example</p><p>one two three</p><h2>Rest</h2><p>four five</p></body></html>"))
         (chunks (%structure-chunks text :budget 4 :overlap 1)))
    (is (equal '("Scope" "Scope > Rest")
               (remove nil (remove-duplicates
                            (mapcar (lambda (c)
                                      (let ((l (rt:chunk-sub-locator c)))
                                        (and l (subseq l 0 (or (search ", part" l) (length l))))))
                                    chunks)
                            :test #'equal)))
        "the paragraph's ``` opens no fence and its # makes no heading")))

(defun %redirect-everything (location)
  "A handler answering every request with a 307 to LOCATION."
  (lambda (request stream)
    (declare (ignore request))
    (aion/test-http:write-response stream 307 `(("Location" . ,location)) "")))

(test (the-tokenizer-and-tika-follow-no-redirect-from-a-local-server :suite chunkers)
  "llama-server's /tokenize and Tika each receive the text, so each request is made as a
provider's is (#1341, train 113's review). A local server answers every request with a 307: to a
host off the machine, to a second local server, and to a path on itself whose query names a host
off the machine. For the tokenizer and for Tika, with :STAY-LOCAL off and on, the server receives
one request and the second local server none. The 307 is PROVIDER-REQUEST-FAILED, except that the
redirect off the machine with :STAY-LOCAL T is STAY-LOCAL-REFUSED.

Control: before the change both made the request with only :STAY-LOCAL, and the same-origin 307
was followed until the client stopped, so the server received 6 requests per call, with
:STAY-LOCAL off and on; those 4 checks failed and the others passed."
  (aion/test-http:with-server (target (lambda (request stream)
                                        (declare (ignore request))
                                        (aion/test-http:write-response
                                         stream 200 '(("Content-Type" . "application/json"))
                                         "{\"tokens\":[]}")))
    (loop for (where location) in `(("a host off the machine" "https://elsewhere.example.invalid/x")
                                    ("a second local server" ,(aion/test-http:server-url target "/x"))
                                    ("a path on the same server"
                                     "/x?next=https://elsewhere.example.invalid/"))
          do (dolist (stay-local '(nil t))
               (aion/test-http:with-server (s (%redirect-everything location))
                 (let ((url (aion/test-http:server-url s "")))
                   (loop for (name . call)
                           in (list (cons "the tokenizer"
                                          (lambda ()
                                            (rt:token-starts (rt:make-llama-server-tokenizer
                                                              url "some-model" :stay-local stay-local)
                                                             "Hi")))
                                    (cons "Tika"
                                          (lambda ()
                                            (rt:parse-document
                                             (praxeon/tika:make-tika-parser url :stay-local stay-local)
                                             (make-array 1 :element-type '(unsigned-byte 8))))))
                         do (let* ((before (length (aion/test-http:server-requests s)))
                                   (condition (handler-case (progn (funcall call) nil)
                                                (error (e) e)))
                                   (received (- (length (aion/test-http:server-requests s)) before)))
                              (if (and stay-local (string= where "a host off the machine"))
                                  (is (typep condition 'aion/http-client:stay-local-refused)
                                      "~A, 307 to ~A, stay-local T: refused: ~S" name where condition)
                                  (is (typep condition 'cnd:provider-request-failed)
                                      "~A, 307 to ~A, stay-local ~A: the 307 is the answer: ~S"
                                      name where stay-local condition))
                              (is (= 1 received)
                                  "~A, 307 to ~A, stay-local ~A: the server received ~D requests"
                                  name where stay-local received)))))))
    (is (= 0 (length (aion/test-http:server-requests target)))
        "the second local server received ~D requests"
        (length (aion/test-http:server-requests target)))))

;;; --- while PRAXEON_OFFLINE is on (#1459) ----------------------------------------------------

(defun %call-with-offline (value thunk)
  "Call THUNK with PRAXEON_OFFLINE set to VALUE, or unset for NIL, and PRAXEON_OFFLINE_HOSTS unset,
restoring both after. Skips where SB-POSIX cannot write the C environment UIOP:GETENV reads."
  (let* ((package (find-package "SB-POSIX"))
         (set (and package (find-symbol "SETENV" package)))
         (unset (and package (find-symbol "UNSETENV" package)))
         (names '("PRAXEON_OFFLINE" "PRAXEON_OFFLINE_HOSTS")))
    (if (not (and set unset (fboundp set) (fboundp unset)))
        (skip "this build cannot write the C environment uiop:getenv reads")
        (let ((saved (mapcar (lambda (name) (cons name (uiop:getenv name))) names)))
          (unwind-protect
               (progn (dolist (name names) (funcall unset name))
                      (when value (funcall set "PRAXEON_OFFLINE" value 1))
                      (funcall thunk))
            (loop for (name . old) in saved
                  do (if old (funcall set name old 1) (funcall unset name))))))))

(defun %offline-refusal-reason (thunk)
  "The REASON of the OFFLINE-HOST-REFUSED THUNK signals, (:OTHER condition) for any other error,
or :RETURNED."
  (handler-case (progn (funcall thunk) :returned)
    (cnd:offline-host-refused (c) (cnd:offline-host-refused-reason c))
    (error (e) (list :other e))))

(test (a-tika-parser-and-a-tokenizer-are-checked-when-made-while-offline :suite chunkers)
  "While PRAXEON_OFFLINE is on, MAKE-TIKA-PARSER and MAKE-LLAMA-SERVER-TOKENIZER refuse a host that
is not allowed when they are called, as a provider's constructor does, and accept a loopback one
(#1459, #1500's review). Control: with PRAXEON_OFFLINE off both are made at the same host."
  (let ((makers (list (cons "Tika" (lambda (url) (praxeon/tika:make-tika-parser url)))
                      (cons "the tokenizer" (lambda (url) (rt:make-llama-server-tokenizer url "m"))))))
    (%call-with-offline "1"
      (lambda ()
        (loop for (name . make) in makers
              do (is (eq :not-allowed
                         (%offline-refusal-reason (lambda () (funcall make "http://parse.example.invalid:9998"))))
                     "~A at a host that is not allowed" name)
                 (is (eq :returned (%offline-refusal-reason (lambda () (funcall make "http://127.0.0.1:9998"))))
                     "~A at a loopback host" name))))
    (%call-with-offline nil
      (lambda ()
        (loop for (name . make) in makers
              do (is (eq :returned
                         (%offline-refusal-reason (lambda () (funcall make "http://parse.example.invalid:9998"))))
                     "control: ~A is made with offline off" name)
                 ;; A host that cannot be told is refused with offline off too (#1600's re-review).
                 (is (eq :other (first (uiop:ensure-list
                                        (%offline-refusal-reason
                                         (lambda () (funcall make "http://::1:9998"))))))
                     "~A at an IPv6 address without brackets" name))))))

(test (an-offline-refusal-at-a-tika-or-tokenizer-request-is-signalled-as-itself :suite chunkers)
  "A Tika parser or a tokenizer made before PRAXEON_OFFLINE was turned on, at a host that is not
allowed, is refused at its request with OFFLINE-HOST-REFUSED itself, not wrapped as a
PROVIDER-REQUEST-FAILED, whose message would carry the URL the refusal leaves out (#1500's
review). The host is under .invalid, so nothing is connected to."
  (let ((parser nil) (tokenizer nil))
    (%call-with-offline nil
      (lambda ()
        (setf parser (praxeon/tika:make-tika-parser "http://parse.example.invalid:9998")
              tokenizer (rt:make-llama-server-tokenizer "http://tokens.example.invalid:8080" "m"))))
    (%call-with-offline "1"
      (lambda ()
        (is (eq :not-allowed
                (%offline-refusal-reason
                 (lambda () (rt:parse-document parser (make-array 1 :element-type '(unsigned-byte 8)))))))
        (is (eq :not-allowed
                (%offline-refusal-reason (lambda () (rt:token-starts tokenizer "Hi")))))))))

;;; --- text recognition (#1668) ---------------------------------------------------------------
;;;
;;; The keys and values are those of apache/tika:4.3.0's replies for a one-page scan, for a PDF of
;;; one typed and one scanned page, and for a PNG, with and without Tesseract in its image.

(defparameter +called+ "org.apache.tika.parser.ocr.TesseractOCRParser")

(defun %scan-reply (&key (text "") (type "application/pdf") (pages "1") parsers extra old-keys)
  "A reply for a document of TYPE with TEXT, of which PAGES pages needed OCR, for which Tika called
PARSERS beside its own. OLD-KEYS writes the keys Tika used before version 4."
  (%tika-reply (format nil "<html><body><div class=\"page\"><div class=\"ocr\">~A</div></div></body></html>" text)
               :content-key (if old-keys "X-TIKA:content" "tk:content")
               :extra (append (list "Content-Type" type
                                    (if old-keys "X-TIKA:Parsed-By-Full-Set" "tk:parsed-by-full-set")
                                    (coerce (list* "org.apache.tika.parser.DefaultParser"
                                                   "org.apache.tika.parser.pdf.PDFParser" parsers)
                                            'vector))
                              (when pages
                                (list (if old-keys "pdf:ocrPageCount" "pdf:ocr-page-count") pages))
                              extra)))

(defun %recognition (reply &key (ocr-preset "praxeon-ocr") (status 200))
  "The text a parser with OCR-PRESET makes of REPLY, or the reason of the TEXT-RECOGNITION-FAILED it
signals, and the path it asked for."
  (multiple-value-bind (handler seen) (%tika-server status reply)
    (aion/test-http:with-server (s handler)
      (let ((parser (praxeon/tika:make-tika-parser (aion/test-http:server-url s "") :ocr-preset ocr-preset)))
        (values (handler-case (rt:parsed-document-text
                               (rt:parse-document parser (make-array 1 :element-type '(unsigned-byte 8))))
                  (rt:text-recognition-failed (c)
                    (rt:text-recognition-failed-reason c)))
                (aion/test-http:request-path (first (car seen))))))))

(test (a-parser-with-an-ocr-preset-asks-for-it-by-name :suite chunkers)
  (multiple-value-bind (text path) (%recognition (%scan-reply :text "Payouts" :parsers (list +called+)))
    (is (string= "Payouts" text))
    (is (string= "/rmeta/preset/praxeon-ocr/html" path)))
  (is (string= "/rmeta/html" (nth-value 1 (%recognition (%scan-reply :text "x") :ocr-preset nil)))
      "control: without a preset the request is the plain one"))

(test (a-scan-tesseract-did-not-read-is-an-error-with-an-ocr-preset :suite chunkers)
  (is (eq :not-run (%recognition (%scan-reply))) "no text, and Tesseract was not called")
  (is (eq :not-run (%recognition (%scan-reply :text "the typed page")))
      "text from a typed page does not hide a scanned page that was not read")
  (is (eq :not-run (%recognition (%scan-reply :text "x" :parsers '("org.apache.tika.parser.vlm.OpenAIVLMParser"))))
      "another engine is not Tesseract")
  (is (eq :not-run (%recognition (%scan-reply :type "image/png" :pages nil))) "an image file")
  (is (eq :not-run (%recognition (%scan-reply :type "image/png; x=y" :pages nil))) "a type with a parameter")
  (is (string= "" (%recognition (%scan-reply :parsers (list +called+))))
      "control: a blank page Tesseract was called for is an empty document")
  (is (string= "typed" (%recognition (%scan-reply :text "typed" :pages "0"))) "control: no page needed it")
  (is (string= "typed" (%recognition (%scan-reply :text "typed" :pages nil :type "text/html")))
      "control: a document without pages"))

(test (a-page-that-was-left-out-is-an-error-with-an-ocr-preset :suite chunkers)
  "Tika answers 200 for each of these, and records no exception in the document."
  (flet ((result (&rest extra)
           (%recognition (%scan-reply :text "page one" :pages "2" :parsers (list +called+) :extra extra))))
    (is (eq :pages-left-out (result "tk:ocr-warnings" "skipped:max-pages")))
    (is (eq :pages-left-out (result "tk:ocr-warnings" (vector "empty" "skipped:max-pages"))))
    (is (eq :pages-left-out (result "tk:rendering:failed-page" "2")))
    (is (eq :pages-left-out (result "tk:exception:task-deadline-reached" "true")))
    (is (string= "page one" (result "tk:ocr-warnings" "skipped:blank" "tk:exception:task-deadline-reached" "false"))
        "control: a page skipped because it is blank holds no text")))

(test (a-server-without-the-preset-is-named-as-the-cause :suite chunkers)
  (is (eq :no-preset (%recognition "" :status 404)))
  (signals cnd:provider-request-failed (%recognition "" :status 500)
    "another status is a failed request"))

(test (without-an-ocr-preset-a-scan-with-no-text-is-an-error :suite chunkers)
  (is (eq :not-run (%recognition (%scan-reply) :ocr-preset nil)))
  (is (eq :not-run (%recognition (%scan-reply :old-keys t) :ocr-preset nil)) "from a server before Tika 4")
  (is (string= "" (%recognition (%scan-reply :parsers (list +called+)) :ocr-preset nil))
      "the server read the page itself and found nothing")
  (is (string= "" (%recognition (%scan-reply :parsers (list +called+) :old-keys t) :ocr-preset nil)))
  (is (string= "typed" (%recognition (%scan-reply :text "typed") :ocr-preset nil))
      "a document with some text is returned")
  (is (string= "" (%recognition (%scan-reply :pages "0") :ocr-preset nil)) "an empty typed page"))

(test (pages-nothing-read-are-counted-and-logged-without-an-ocr-preset :suite chunkers)
  (flet ((check (expected reply what &key ocr-preset)
           (let ((out (make-string-output-stream)) document)
             (unwind-protect
                  (progn
                    (aion/log:setup :env :dev :level :warn :stream out)
                    (aion/test-http:with-server (s (%tika-server 200 reply))
                      (setf document (rt:parse-document
                                      (praxeon/tika:make-tika-parser (aion/test-http:server-url s "")
                                                                     :ocr-preset ocr-preset)
                                      (make-array 1 :element-type '(unsigned-byte 8))))))
               (aion/log:setup :env :dev :level :warn :stream *standard-output*))
             (let ((logged (get-output-stream-string out)))
               (is (eql expected (praxeon/tika:pages-not-read document)) "~A" what)
               (is (eq (plusp expected)
                       (and (search "needed OCR and were not read" logged)
                            (search (format nil "pages=~D" expected) logged)
                            t))
                   "~A: logged ~S" what logged)
               (is (null (search "typed" logged)) "~A: no text from the document in the log" what)))))
    (check 2 (%scan-reply :text "typed" :pages "2") "typed and scanned pages")
    (check 2 (%scan-reply :text "typed" :pages "2" :old-keys t) "from a server before Tika 4")
    (check 0 (%scan-reply :text "typed" :pages "0") "control: typed pages only")
    (check 0 (%scan-reply :text "typed" :pages nil :type "text/html") "control: not a PDF")
    (check 0 (%scan-reply :text "typed" :pages "2" :parsers (list +called+)) "control: the server read them itself")
    (check 0 (%scan-reply :text "typed" :pages "2" :parsers (list +called+)) "control: with a preset"
           :ocr-preset "praxeon-ocr")
    (check 2 (%scan-reply :text "typed" :pages "2" :parsers (list +called+)
                          :extra '("tk:ocr-warnings" "skipped:max-pages"))
           "the server read some of them and left others out")))

(test (an-ocr-preset-s-name-cannot-change-the-request-s-path :suite chunkers)
  (dolist (name (list "" "a/b" "a?b" "a b" ".." "config-x" (format nil "a~Cb" #\Newline)
                      (string (code-char #xE9)) (make-string 101 :initial-element #\a)))
    (signals cnd:praxeon-error (praxeon/tika:make-tika-parser "http://127.0.0.1:9998" :ocr-preset name)))
  (is (string= "praxeon-ocr" (praxeon/tika:tika-ocr-preset
                              (praxeon/tika:make-tika-parser "http://127.0.0.1:9998" :ocr-preset "praxeon-ocr")))))
