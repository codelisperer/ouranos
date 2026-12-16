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

(defun %tika-server (status reply)
  "A handler answering every request with STATUS and REPLY, and a cons whose car collects the
requests."
  (let ((seen (list nil)))
    (values (lambda (request stream)
              (push request (car seen))
              (aion/test-http:write-response stream status '(("Content-Type" . "application/json"))
                                             reply))
            seen)))

(defun %tika-reply (xhtml)
  (com.inuoe.jzon:stringify
   (vector (let ((h (make-hash-table :test #'equal)))
             (setf (gethash "Content-Type" h) "application/pdf"
                   (gethash "dc:title" h) "T"
                   (gethash "X-TIKA:content" h) xhtml)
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
