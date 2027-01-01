;;;; retrieval-docling-tests.lisp --- Docling Serve as a document parser (#1507).
;;;;
;;;; In the CHUNKERS suite, which needs no database. A local HTTP server answers as Docling Serve
;;;; 1.43.0 did: the keys, the scores that are null and the statuses are from its own replies for a
;;;; typed page, a scanned one, a blank one, a document that ran out of time and a damaged file.

(in-package #:praxeon/retrieval/tests)

(in-suite chunkers)

(defun %docling-object (&rest pairs)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on pairs by #'cddr do (setf (gethash key table) value))
    table))

(defun %docling-capabilities (&rest presets)
  "A /v1/capabilities reply whose OCR presets are PRESETS, each a list of an id and a source."
  (%docling-object
   "stages" (%docling-object
             "ocr" (%docling-object
                    "option" "ocr_preset" "default" "auto"
                    "presets" (map 'vector (lambda (p) (%docling-object "id" (first p) "name" (first p)
                                                                        "description" 'null "source" (second p)))
                                   presets)))))

(defun %docling-reply (html &key (status "success") (pages '((1.0 nil))) errors)
  "A conversion reply. PAGES holds the parse score and the OCR score of each page, NIL for null."
  (flet ((score (n) (or n 'null)))
    (%docling-object
     "document" (%docling-object "filename" "a.pdf" "md_content" 'null "html_content" (or html 'null))
     "status" status "errors" (coerce errors 'vector) "processing_time" 0.8 "timings" (%docling-object)
     "confidence"
     (let ((table (%docling-object)))
       (loop for (parse ocr) in pages and i from 1
             do (setf (gethash (princ-to-string i) table)
                      (%docling-object "parse_score" (score parse) "ocr_score" (score ocr) "table_score" 'null)))
       (%docling-object "parse_score" (score (find-if #'identity (mapcar #'first pages)))
                        "ocr_score" (score (find-if #'identity (mapcar #'second pages)))
                        "pages" table)))))

(defparameter +docling-presets+ '(("default" "default") ("auto" "docling") ("rapidocr" "docling") ("tesseract" "docling")))

(defun %call-with-docling (function reply &key (status 200) (capabilities (apply #'%docling-capabilities +docling-presets+))
                                            (capabilities-status 200) (parser-arguments '()))
  "Call FUNCTION with a parser whose server answers a document with REPLY, and return what it returns
and the requests the server got, the first one first."
  (let ((seen '()))
    (aion/test-http:with-server
        (s (lambda (request stream)
             (push request seen)
             (let ((capabilities-p (string= "/v1/capabilities" (aion/test-http:request-path request))))
               (aion/test-http:write-response
                stream (if capabilities-p capabilities-status status) '(("Content-Type" . "application/json"))
                (let ((answer (if capabilities-p capabilities reply)))
                  (if (stringp answer) answer (com.inuoe.jzon:stringify answer)))))))
      (let ((result (funcall function (apply #'praxeon/docling:make-docling-parser
                                             (aion/test-http:server-url s "/") parser-arguments))))
        (values result (reverse seen))))))

(defparameter +docling-bytes+ (sb-ext:string-to-octets "%PDF-1.7 pretend" :external-format :utf-8))

(defun %docling-result (reply &rest arguments)
  "The text of +DOCLING-BYTES+ answered with REPLY, or the reason or the status of the failure."
  (apply #'%call-with-docling
         (lambda (parser)
           (handler-case (rt:parsed-document-text (rt:parse-document parser +docling-bytes+))
             (rt:text-recognition-failed (c) (rt:text-recognition-failed-reason c))
             (cnd:provider-request-failed (c) (cnd:provider-request-failed-status c))))
         reply arguments))

(defun %html (body) (format nil "<!DOCTYPE html><html><head><style>p { color: red }</style></head><body><div class='page'>~A</div></body></html>" body))

(test (a-docling-parser-sends-the-bytes-and-names-tesseract :suite chunkers)
  (multiple-value-bind (doc requests)
      (%call-with-docling
       (lambda (parser) (rt:parse-document parser +docling-bytes+ :name "a.pdf" :content-type "application/pdf"))
       (%docling-reply (%html "<h1>Plan_a</h1><p># not a heading &lt;b&gt;</p><table><tbody><tr><th>Plan</th><th>Seats</th></tr><tr><td>Basic</td><td>10</td></tr></tbody></table>")
                       :pages '((1.0 nil) (nil 0.96) (nil nil)))
       :parser-arguments '(:api-key "key" :languages ("deu" "eng")))
    (is (string= (format nil "# Plan_a~2%\\# not a heading <b>~2%Plan | Seats~2%Basic | 10")
                 (rt:parsed-document-text doc)))
    (flet ((metadata (key) (gethash key (rt:parsed-document-metadata doc))))
      (is (string= "3" (metadata "pages")))
      (is (string= "1" (metadata "ocr-pages")))
      (is (string= "1" (metadata "pages-without-text"))))
    (is (equal '("/v1/capabilities" "/v1/convert/source") (mapcar #'aion/test-http:request-path requests)))
    (let* ((request (second requests))
           (body (com.inuoe.jzon:parse (aion/test-http:request-body-string request)))
           (options (gethash "options" body))
           (source (elt (gethash "sources" body) 0)))
      (is (string= "POST" (aion/test-http:request-method request)))
      (is (string= "key" (aion/test-http:request-header request "X-Api-Key")))
      (is (= 1 (length (gethash "sources" body))))
      (is (string= "file" (gethash "kind" source)) "the bytes, not a URL for the server to fetch")
      (is (equalp +docling-bytes+ (cl-base64:base64-string-to-usb8-array (gethash "base64_string" source))))
      (is (string= "a.pdf" (gethash "filename" source)))
      (is (string= "tesseract" (gethash "ocr_preset" options)))
      (is (eq t (gethash "do_ocr" options)))
      (is (equalp #("deu" "eng") (gethash "ocr_lang" options)))
      (is (string= "standard" (gethash "pipeline" options)))
      (is (equalp #("html") (gethash "to_formats" options)))
      (is (< 0 (gethash "document_timeout" options) praxeon/llm:*read-timeout*)
          "the server gives up before this end does"))))

(test (a-docling-server-without-docling-s-own-tesseract-gets-no-document :suite chunkers)
  (flet ((check (&rest arguments)
           (multiple-value-bind (result requests)
               (apply #'%docling-result (%docling-reply (%html "<p>x</p>")) arguments)
             (is (eq :no-preset result))
             (is (= 1 (length requests)) "the document was not sent"))))
    (check :capabilities (%docling-capabilities '("auto" "docling") '("rapidocr" "docling")))
    (check :capabilities (%docling-capabilities '("tesseract" "custom")))
    (check :capabilities (%docling-object "stages" (%docling-object)))
    (check :capabilities "[]")
    (check :capabilities-status 404))
  (is (string= "x" (%docling-result (%docling-reply (%html "<p>x</p>")))) "control"))

(test (a-document-docling-read-no-page-of-is-an-error :suite chunkers)
  (is (eq :not-run (%docling-result (%docling-reply (%html "") :pages '((nil nil))))))
  (is (eq :not-run (%docling-result (%docling-reply nil :pages '((nil nil) (nil nil))))) "html_content is null")
  (is (string= "" (%docling-result (%docling-reply (%html "") :pages '((nil 0.4)))))
      "OCR read something, and none of it was text")
  (is (string= "" (%docling-result (%docling-reply (%html "") :pages '()))) "an empty Word file has no pages")
  (is (string= "typed" (%docling-result (%docling-reply (%html "<p>typed</p>") :pages '((1.0 nil)))))
      "a typed page needs no OCR"))

(test (a-document-docling-did-not-convert-whole-is-a-failed-request :suite chunkers)
  "Docling answers 200 for the first two, and says so only in the reply's status."
  (is (eql 200 (%docling-result (%docling-reply (%html "<p>half</p>") :status "partial_success"
                                                :errors (list (%docling-object "error_message" "document timeout exceeded"))))))
  (is (eql 200 (%docling-result (%docling-reply nil :status "failure"))))
  (is (eql 200 (%docling-result (%docling-object "document" 'null))) "no status at all")
  (is (eql 500 (%docling-result "{\"detail\":\"Internal processing error.\"}" :status 500))
      "Tesseract, or a language's data file, is missing")
  (is (eql 422 (%docling-result "{\"detail\":\"not allowed\"}" :status 422)))
  (let ((c (%call-with-docling
            (lambda (parser)
              (handler-case (progn (rt:parse-document parser +docling-bytes+) nil)
                (cnd:provider-request-failed (c) c)))
            (%docling-reply nil :status "failure" :errors (list (%docling-object "error_message" "SECRET"))))))
    (is (search "SECRET" (cnd:provider-request-failed-body c)))
    (is (null (search "SECRET" (princ-to-string c))) "the report leaves the errors out"))
  (signals cnd:deliberation-failure (%docling-result "<html>")))

(test (a-document-or-a-reply-over-the-docling-limits-is-refused :suite chunkers)
  (multiple-value-bind (result requests)
      (%call-with-docling
       (lambda (parser)
         (let ((praxeon/docling:*max-document-octets* 15))
           (flet ((refused-p (content)
                    (handler-case (progn (rt:parse-document parser content) nil)
                      (cnd:deliberation-failure () t))))
             (uiop:with-temporary-file (:pathname path :stream out :element-type '(unsigned-byte 8))
               (write-sequence +docling-bytes+ out)
               (finish-output out)
               (close out)
               (list (refused-p +docling-bytes+) (refused-p path)
                     (let ((praxeon/docling:*max-document-octets* 16)) (refused-p path)))))))
       (%docling-reply (%html "<p>x</p>")))
    (is (equal '(t t nil) result) "16 octets with a limit of 15, as octets and as a file, and with a limit of 16")
    (is (= 2 (length requests)) "nothing was sent for the refused ones"))
  (let ((praxeon/docling:*max-reply-octets* 2000))
    (is (eql 200 (%docling-result (%docling-reply (%html (make-string 3000 :initial-element #\a)))))))
  (let ((long (make-string 1500000 :initial-element #\a)))
    (is (= 1500000 (length (%docling-result (%docling-reply (%html long)))))
        "more than the JSON reader's own limit on one string")))

(test (a-docling-parser-is-checked-when-made :suite chunkers)
  (signals cnd:praxeon-error (praxeon/docling:make-docling-parser "http://127.0.0.1:5001" :languages '()))
  (signals cnd:praxeon-error (praxeon/docling:make-docling-parser "http://127.0.0.1:5001" :languages '("")))
  (%call-with-offline "1"
    (lambda ()
      (is (eq :not-allowed (%offline-refusal-reason
                            (lambda () (praxeon/docling:make-docling-parser "http://docling.example.invalid:5001")))))
      (is (eq :returned (%offline-refusal-reason
                         (lambda () (praxeon/docling:make-docling-parser "http://127.0.0.1:5001"))))))))

(test (a-docling-request-follows-no-redirect-from-a-local-server :suite chunkers)
  "The request carries the whole document, so it is made as Tika's is (#1341)."
  (dolist (stay-local '(nil t))
    (aion/test-http:with-server (s (%redirect-everything "https://elsewhere.example.invalid/x"))
      (let ((condition (handler-case
                           (rt:parse-document (praxeon/docling:make-docling-parser
                                               (aion/test-http:server-url s "") :stay-local stay-local)
                                              +docling-bytes+)
                         (error (e) e))))
        (is (typep condition (if stay-local 'aion/http-client:stay-local-refused 'cnd:provider-request-failed))
            "stay-local ~A: ~S" stay-local condition)
        (is (= 1 (length (aion/test-http:server-requests s))))))))
