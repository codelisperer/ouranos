;;;; docling.lisp --- Docling Serve as a document parser (#1507).
;;;;
;;;; For documents whose layout Apache Tika flattens: pages with several columns, and tables, also in
;;;; scanned pages. A document is sent as bytes in one POST /v1/convert/source, and comes back as HTML,
;;;; which XHTML-TEXT turns into the text a PARSED-DOCUMENT holds, as it does for Tika.
;;;;
;;;; THE OFFLINE SERVICE CANNOT USE THIS. Docling finds a page's layout with a model whose ancestry
;;;; fails praxeon/docs/licence-policy.md, and it cannot read a PDF without one. praxeon/service reads
;;;; scanned pages with Tesseract through Tika instead (#1668). This is for other applications.
;;;;
;;;; Docling chooses an OCR engine by itself unless it is told which, and the one it chooses can be one
;;;; whose models the policy excludes. So every request names Tesseract, and the server is asked first
;;;; whether that name means Docling's own Tesseract.

(cl:defpackage #:praxeon/docling
  (:use #:cl)
  (:local-nicknames (#:rc #:praxeon/retrieval/corpus)
                    (#:llm #:praxeon/llm)
                    (#:http #:aion/http-client)
                    (#:cnd #:praxeon/conditions)
                    (#:tika #:praxeon/tika)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation "Docling Serve as a PRAXEON/RETRIEVAL document parser (#1507).")
  (:export #:docling-parser #:make-docling-parser #:docling-base-url #:docling-stay-local
           #:docling-languages #:docling-request
           #:*max-document-octets* #:*max-reply-octets*))

(in-package #:praxeon/docling)

(defparameter *max-document-octets* (* 50 1024 1024)
  "The largest document sent to a Docling server. A larger one is refused before anything is sent.")

(defparameter *max-reply-octets* (* 16 1024 1024)
  "The largest reply read from a Docling server, as PRAXEON/TIKA:*MAX-REPLY-OCTETS* is for Tika. A
document whose reply is larger is refused.")

(defclass docling-parser (rc:document-parser)
  ((base-url :initarg :base-url :reader docling-base-url)
   (api-key :initarg :api-key :initform nil :reader %docling-api-key)
   (stay-local :initarg :stay-local :initform nil :reader docling-stay-local)
   (languages :initarg :languages :reader docling-languages)
   (reading :initform (sb-thread:make-mutex :name "docling reply") :reader %docling-reading))
  (:documentation "The Docling server at BASE-URL. One reply at a time is turned into text, as for a
TIKA-PARSER. STAY-LOCAL is passed to each request. LANGUAGES are those Tesseract reads scanned pages
in."))

(defmethod initialize-instance :after ((parser docling-parser) &key)
  (llm:check-provider-url (docling-base-url parser)))

(defun make-docling-parser (base-url &key api-key stay-local (languages '("eng")))
  "A DOCLING-PARSER for the Docling Serve at BASE-URL, for example \"http://127.0.0.1:5001\".

The server needs Tesseract, with the data file of each of LANGUAGES, which are Tesseract's own names,
such as \"eng\" and \"deu\". API-KEY is sent as X-Api-Key. It needs a server that answers
/v1/capabilities; 1.43.0 was tried.

PARSE-DOCUMENT takes any kind of document the server does, and Docling tells the kind from the name and
the bytes. It can take email, sound and video too. An application that wants only some kinds checks
before it calls, because Docling Serve 1.43.0 ignores its own option for that, from_formats.

It sends the file's bytes, never a URL, and allows LLM:*READ-TIMEOUT* seconds for the
document. Docling Serve itself stops waiting after DOCLING_SERVE_MAX_SYNC_WAIT, 120 by default, so a
longer document needs both raised.

It signals PRAXEON/RETRIEVAL:TEXT-RECOGNITION-FAILED, with the reason :NO-PRESET, when the server does
not offer Docling's own Tesseract, and :NOT-RUN when the document's pages gave no text and nothing in
the reply shows that OCR read one. A scan with only blank pages is one of those. It signals
PROVIDER-REQUEST-FAILED when the server could not convert every page, and, with status 500 and no
reason in it, when Tesseract or a language's data file is missing; the server's log has the reason.

Two things come back without an error. A scanned page that gave no text, beside pages that have some,
looks the same as a blank one; the metadata's \"pages-without-text\" counts both. The text in a picture in a Word, PowerPoint or HTML file is not read.

praxeon/service cannot use this: a model Docling needs fails praxeon/docs/licence-policy.md."
  (check-type base-url string)
  (check-type api-key (or null string))
  (unless (and (consp languages)
               (every (lambda (l) (and (stringp l) (plusp (length l)))) languages))
    (error 'cnd:praxeon-error :detail "a Docling parser needs at least one language, as Tesseract names it, such as eng"))
  (make-instance 'docling-parser :base-url (string-right-trim "/" base-url) :api-key api-key
                                 :stay-local stay-local :languages languages))

(defgeneric docling-request (parser method path body)
  (:documentation "Make a METHOD request for PATH on PARSER's server with BODY, a JSON string or NIL,
and return the reply's body, as octets or as a string. The transport, as a generic function so a test
can answer in its place."))

(defmethod docling-request ((parser docling-parser) method path body)
  ;; As for Tika: at a loopback URL it uses no proxy and follows no redirect (#1341).
  (let ((url (concatenate 'string (docling-base-url parser) path))
        (stay-local (docling-stay-local parser)))
    (handler-case
        (http:response-bytes
         (http:send-request
          (apply #'http:make-request
                 :method method :url url
                 :headers (append '(("accept" . "application/json"))
                                  (when body '(("content-type" . "application/json")))
                                  (when (%docling-api-key parser)
                                    (list (cons "x-api-key" (%docling-api-key parser)))))
                 :connect-timeout llm:*connect-timeout* :read-timeout llm:*read-timeout*
                 :max-body-bytes *max-reply-octets*
                 (append (when body (list :content body))
                         (llm:local-request-arguments url stay-local)))
          (list (http:ensure-2xx url) (llm:stay-local-redirect-interceptor url stay-local))))
      (http:stay-local-refused (e) (error e))
      (cnd:offline-host-refused (e) (error e))
      (http:response-too-large ()
        (error 'cnd:provider-request-failed
               :status 200 :detail "the document holds more text than *MAX-REPLY-OCTETS* allows"))
      (error (e) (error (llm:request-failure (format nil "Docling request to ~A failed" url) e))))))

;;; --- the request ------------------------------------------------------------------------

(defun %object (&rest pairs)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on pairs by #'cddr do (setf (gethash key table) value))
    table))

(defun %octets (content)
  "CONTENT's octets. One larger than *MAX-DOCUMENT-OCTETS* is refused, a file by the octets read."
  (flet ((too-large ()
           (error 'cnd:deliberation-failure
                  :detail "the document is larger than *MAX-DOCUMENT-OCTETS* allows, so it was not sent to Docling")))
    (etypecase content
      ((vector (unsigned-byte 8))
       (when (> (length content) *max-document-octets*) (too-large))
       content)
      (pathname
       (with-open-file (in content :element-type '(unsigned-byte 8))
         (let* ((octets (make-array (min (file-length in) (1+ *max-document-octets*))
                                    :element-type '(unsigned-byte 8)))
                (read (read-sequence octets in)))
           (when (or (> read *max-document-octets*) (read-byte in nil nil)) (too-large))
           (subseq octets 0 read)))))))

(defun %request-body (parser octets name)
  (jzon:stringify
   (%object
    "options" (%object "to_formats" (vector "html")
                       "pipeline" "standard"       ; not a vision model
                       "do_ocr" t
                       "ocr_preset" "tesseract"
                       "ocr_lang" (coerce (docling-languages parser) 'vector)
                       "do_table_structure" t
                       "do_pdf_heading_hierarchy" t
                       "include_images" nil
                       ;; So that the server stops too, and a little before this end stops listening.
                       "document_timeout" (max 1 (- (or llm:*read-timeout* 120) 5)))
    "sources" (vector (%object "kind" "file"
                               "base64_string" (cl-base64:usb8-array-to-base64-string octets)
                               ;; Docling requires a name, and looks at the bytes when it has no
                               ;; extension to tell the kind from.
                               "filename" (or name "document")))
    "target" (%object "kind" "inbody"))))

;;; --- what the server offers -------------------------------------------------------------

(defun %get (object &rest keys)
  "The value under KEYS, each inside the last, or NIL where there is none or it is null."
  (dolist (key keys (if (eq 'null object) nil object))
    (setf object (and (hash-table-p object) (gethash key object)))))

(defun %parse-json (octets)
  (handler-case (jzon:parse octets :max-string-length nil)
    (jzon:json-error ()
      (error 'cnd:deliberation-failure :detail "the reply from Docling is not JSON"))))

(defun %check-tesseract (parser)
  "Signal TEXT-RECOGNITION-FAILED unless PARSER's server offers Docling's own preset named tesseract.
A deployment can give that name to a preset of its own, for another engine, and a server too old to
know the option ignores it. Neither shows in the reply to a document."
  (let ((presets (%get (%parse-json
                        (handler-case (docling-request parser :get "/v1/capabilities" nil)
                          (cnd:provider-request-failed (c)
                            (if (eql 404 (cnd:provider-request-failed-status c))
                                (error 'rc:text-recognition-failed
                                       :reason :no-preset
                                       :detail "the Docling server does not say which OCR engines it offers, at /v1/capabilities, so the document was not sent")
                                (error c)))))
                       "stages" "ocr" "presets")))
    (unless (and (vectorp presets)
                 (some (lambda (preset)
                         (and (equal "tesseract" (%get preset "id")) (equal "docling" (%get preset "source"))))
                       presets))
      (error 'rc:text-recognition-failed
             :reason :no-preset
             :detail "the Docling server does not offer Docling's own Tesseract, so the document was not sent"))))

;;; --- the reply --------------------------------------------------------------------------

(defun %blank-p (text)
  (every (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return))) text))

(defun %read-reply (octets)
  "The PARSED-DOCUMENT in OCTETS, a /v1/convert/source reply."
  (let* ((reply (%parse-json octets))
         (status (%get reply "status"))
         (html (%get reply "document" "html_content"))
         (pages (%get reply "confidence" "pages"))
         (metadata (make-hash-table :test #'equal)))
    ;; A page that failed or ran out of time is partial_success, and the status of the reply is 200.
    (unless (equal "success" status)
      (error 'cnd:provider-request-failed
             :status 200
             :detail (if (equal "partial_success" status)
                         "Docling converted only part of the document; the reply's body holds its errors"
                         "Docling could not convert the document; the reply's body holds its errors")
             :body (jzon:stringify (or (%get reply "errors") (vector)))))
    (let ((text (if (stringp html) (tika:xhtml-text html) "")))
      (when (and (%blank-p text) (hash-table-p pages) (plusp (hash-table-count pages))
                 (null (%get reply "confidence" "ocr_score")))
        (error 'rc:text-recognition-failed
               :reason :not-run
               :detail "the document's pages gave no text, and nothing in Docling's reply shows that OCR read one"))
      (when (stringp status) (setf (gethash "status" metadata) status))
      (when (hash-table-p pages)
        (setf (gethash "pages" metadata) (princ-to-string (hash-table-count pages))
              (gethash "ocr-pages" metadata)
              (princ-to-string (loop for page being the hash-values of pages
                                     count (%get page "ocr_score")))
              (gethash "pages-without-text" metadata)
              (princ-to-string (loop for page being the hash-values of pages
                                     count (not (or (%get page "ocr_score") (%get page "parse_score")))))))
      (rc:make-parsed-document :text text :metadata metadata))))

(defmethod rc:parse-document ((parser docling-parser) content &key content-type name)
  ;; Docling tells the type from the name and the bytes, and takes no content type.
  (declare (ignore content-type))
  (let ((body (%request-body parser (%octets content) name)))
    (%check-tesseract parser)
    (let ((reply (docling-request parser :post "/v1/convert/source" body)))
      (sb-thread:with-mutex ((%docling-reading parser))
        (%read-reply reply)))))
