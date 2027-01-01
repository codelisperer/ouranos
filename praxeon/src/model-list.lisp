;;;; model-list.lisp --- which models a provider or an agent backend offers (#1546)
;;;;
;;;; LIST-MODELS is for an app that lets its user choose a model from a list. This file has the
;;;; generic function, its result, and the methods for the providers. The agent backends' methods are
;;;; in their own files, src/agent-backend/.
;;;;
;;;; Each service has its own way to ask, and none of them runs a model:
;;;;
;;;;   Anthropic          GET /v1/models, in pages (data, has_more, last_id)
;;;;   OpenAI-compatible  GET /models under the base URL (data, each with an id)
;;;;   Ollama             GET /api/tags, the models on the server's disk
;;;;
;;;; The fields read here were checked against OpenRouter's own answer and Ollama's source
;;;; (api/types.go) and Anthropic's API reference on 2026-12-29.

(cl:in-package #:praxeon/llm)

(defstruct (model-choice (:constructor make-model-choice (id &key (label id) default-p)))
  "One model LIST-MODELS found. ID is what to pass as :MODEL, to the same kind of provider or to
OPEN-SESSION. LABEL is the name to show the user: the service's own, or ID when it gives none.
DEFAULT-P is true for the one the service says it uses when no model is named; a list may have
none."
  (id "" :type string :read-only t)
  (label "" :type string :read-only t)
  (default-p nil :read-only t))

(defgeneric list-models (source &key refresh)
  (:documentation "The models SOURCE, a PROVIDER or a PRAXEON/AGENT-BACKEND:AGENT-BACKEND, offers,
as a list of MODEL-CHOICE in the service's own order, or :UNKNOWN when SOURCE has no way to say. It
runs no model and spends nothing.

THE LIST IS WHAT IS OFFERED, NOT WHAT THIS USER MAY USE. A plan or a key can refuse a model that is
in it, and the refusal comes when the model is used: PROVIDER-REQUEST-FAILED from a provider, and
from a backend BACKEND-TURN-FAILED with the reason :MODEL-REFUSED. A model the service itself marks
as one that cannot answer in text, such as an embedding model on Ollama, is left out. A service that
does not say, such as OpenAI's own, gives every model it has, embedding and speech models included.

The empty list means the service answered and has no model, such as an Ollama with nothing pulled.

Two backends start a program to ask, which can take seconds, and keep the answer for a while
(PRAXEON/AGENT-BACKEND:*MODEL-LIST-SECONDS*). REFRESH true asks again. Everything else asks each time.

A service that cannot be reached or refuses the request signals: a provider what it signals for a
completion, such as PROVIDER-REQUEST-FAILED or, while PRAXEON_OFFLINE is on, OFFLINE-HOST-REFUSED;
a backend a BACKEND-ERROR, such as BACKEND-NOT-INSTALLED or BACKEND-OFFLINE-REFUSED.

A provider can be asked before a model is chosen: make it with :MODEL NIL, and make another with the
model the user picks.")
  (:method ((source provider) &key refresh)
    (declare (ignore refresh))
    :unknown))

(defun %model-list-json (p url headers label)
  "The parsed JSON at URL, for provider P, or NIL when there is no such list: the server answers
404, 405 or 501, or its answer is not JSON. Any other failure signals as a completion's does."
  (let ((body (handler-case
                  (http:response-body
                   (http:send-request
                    (apply #'http:make-request :method :get :url url :headers headers
                                               :connect-timeout *connect-timeout*
                                               :read-timeout *read-timeout*
                                               (local-request-arguments url (provider-stay-local p)))
                    (list (http:ensure-2xx url)
                          (stay-local-redirect-interceptor url (provider-stay-local p)))))
                (http:stay-local-refused (e) (error e))
                (praxeon/conditions:offline-host-refused (e) (error e))
                (error (e)
                  (if (and (typep e 'http:http-error)
                           (member (http:http-error-status e) '(404 405 501)))
                      nil
                      (error (%request-failure label e)))))))
    (and body (ignore-errors (jzon:parse body)))))

(defun %member (object &rest path)
  (loop for key in path
        do (setf object (and (hash-table-p object) (gethash key object))))
  object)

(defun %says-no-p (kinds wanted)
  "Whether KINDS, a JSON array of names, was given and lacks WANTED."
  (and (vectorp kinds) (not (stringp kinds)) (plusp (length kinds))
       (not (find wanted kinds :test #'equal))))

(defun %model-file-name (id)
  "The last part of ID when it is a file's full path, as llama-server can name its model."
  (if (or (uiop:string-prefix-p "/" id) (search ":\\" id))
      (let ((name (subseq id (1+ (position-if (lambda (c) (find c "/\\")) id :from-end t)))))
        (if (plusp (length name)) name id))
      id))

(defun %model-choices (entries id-key label-key)
  "ENTRIES, a JSON array of models, as MODEL-CHOICEs, or :UNKNOWN when it is no array. ID-KEY and
LABEL-KEY name the members to read. An entry with no id is skipped, as is one marked as unable to
answer in text: by architecture.output_modalities, as OpenRouter gives it, or by capabilities, as
Ollama does when that is an array."
  (if (or (not (vectorp entries)) (stringp entries))
      :unknown
      (loop for entry across entries
            for id = (%member entry id-key)
            for label = (%member entry label-key)
            when (and (stringp id) (plusp (length id))
                      (not (%says-no-p (%member entry "architecture" "output_modalities") "text"))
                      (not (%says-no-p (%member entry "capabilities") "completion")))
              collect (make-model-choice id :label (if (and (stringp label) (plusp (length label)))
                                                       label
                                                       (%model-file-name id))))))

(defmethod list-models ((p openai-connection) &key refresh)
  (declare (ignore refresh))
  (flet ((ask (url) (%model-list-json p url (%oai-headers p) "listing the models failed")))
    (let ((ollama (if (%ollama-endpoint-p p)
                      (%model-choices (%member (ask (concatenate 'string (%ollama-api-root (oai-base-url p))
                                                                 "/api/tags"))
                                               "models")
                                      "model" "name")
                      :unknown)))
      ;; A server on Ollama's port that is not Ollama has no /api/tags.
      (if (eq ollama :unknown)
          (%model-choices (%member (ask (concatenate 'string (string-right-trim "/" (oai-base-url p))
                                                     "/models"))
                                   "data")
                          "id" "name")
          ollama))))

(defun %anthropic-models-url (p)
  "The Models API's URL beside P's endpoint, or NIL when the endpoint does not end in /messages."
  (let ((endpoint (string-right-trim "/" (anthropic-endpoint p)))
        (suffix "/messages"))
    (and (uiop:string-suffix-p endpoint suffix)
         (concatenate 'string (subseq endpoint 0 (- (length endpoint) (length suffix))) "/models"))))

(defun %cursor (page)
  "The id the page after PAGE starts from, or NIL when PAGE is the last one. An id that would need
escaping in a URL is not followed; Anthropic's model ids are letters, digits, - and . only."
  (let ((id (%member page "last_id")))
    (and (eq t (%member page "has_more")) (stringp id) (plusp (length id))
         (every #'%identifier-char-p id)
         id)))

(defmethod list-models ((p anthropic) &key refresh)
  (declare (ignore refresh))
  (let ((url (%anthropic-models-url p))
        (cursor nil) (seen '()) (models '()))
    (loop
      (let* ((page (and url (%model-list-json p (format nil "~A?limit=1000~@[&after_id=~A~]" url
                                                        cursor)
                                              (%auth-headers p) "listing the models failed")))
             (choices (%model-choices (%member page "data") "id" "display_name")))
        (when (eq choices :unknown) (return :unknown))
        (setf models (append models choices)
              cursor (%cursor page))
        (when (or (null cursor) (member cursor seen :test #'equal))
          (return models))
        (push cursor seen)))))
