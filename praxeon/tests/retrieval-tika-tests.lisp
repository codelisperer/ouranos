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
