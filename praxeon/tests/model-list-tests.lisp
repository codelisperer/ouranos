;;;; model-list-tests.lisp --- the models a provider offers (#1546)
;;;;
;;;; A stub on 127.0.0.1 answers as each service does: OpenRouter's /models as it answered on
;;;; 2026-12-29, Ollama's /api/tags from ListModelResponse in its api/types.go, and Anthropic's
;;;; /v1/models from its API reference. The values are made up.

(cl:in-package #:praxeon/tests)

(def-suite model-list :description "praxeon/llm:list-models (#1546)." :in praxeon)
(in-suite model-list)

(defun %list-stub (replies)
  "A handler that answers each request with the reply for its path and query in REPLIES, an alist: a
JSON string, or a status to answer with no JSON. 404 for any other."
  (lambda (request stream)
    (let ((reply (or (cdr (assoc (aion/test-http:request-path request) replies :test #'string=)) 404)))
      (if (integerp reply)
          (aion/test-http:write-response stream reply '(("Content-Type" . "text/plain")) "no")
          (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json")) reply)))))

(defun %listed (server impl &rest options)
  (apply #'%listed-as server 'llm:openai-compatible :impl impl options))

(defun %listed-as (server class &rest options)
  "What LIST-MODELS gives for a CLASS made with no model at SERVER, as (id . label) pairs."
  (let ((models (llm:list-models
                 (apply #'make-instance class :model nil :base-url (aion/test-http:server-url server "/v1")
                        options))))
    (if (listp models)
        (mapcar (lambda (m) (cons (llm:model-choice-id m) (llm:model-choice-label m))) models)
        models)))

(defparameter +openrouter-models+
  "{\"data\":[{\"id\":\"a/one\",\"name\":\"A: One\",\"architecture\":{\"output_modalities\":[\"text\"]}},
             {\"id\":\"b/pictures\",\"name\":\"B: Pictures\",\"architecture\":{\"output_modalities\":[\"image\"]}},
             {\"id\":\"c/both\",\"name\":\"C: Both\",\"architecture\":{\"output_modalities\":[\"image\",\"text\"]}},
             {\"name\":\"no id\"}]}")

(test an-openai-compatible-provider-lists-its-models
  (aion/test-http:with-server (s (%list-stub (list (cons "/v1/models" +openrouter-models+))))
    (is (equal '(("a/one" . "A: One") ("c/both" . "C: Both")) (%listed s "openrouter" :api-key "k"))
        "without the one that gives no text")
    (is (equal '(("a/one" . "A: One") ("c/both" . "C: Both"))
               (%listed-as s 'llm:openai-responses :api-key "k")))
    (let ((request (first (aion/test-http:server-requests s))))
      (is (equal "GET" (aion/test-http:request-method request)))))
  (aion/test-http:with-server (s (%list-stub '(("/v1/models" . "{\"data\":[{\"id\":\"m\",\"object\":\"model\"}]}"))))
    (is (equal '(("m" . "m")) (%listed s "openai")) "no name, so the id")))

(test ollama-lists-what-is-on-its-disk
  (aion/test-http:with-server
      (s (%list-stub '(("/api/tags" . "{\"models\":[{\"name\":\"llama3.2:latest\",\"model\":\"llama3.2:latest\",\"capabilities\":[\"completion\",\"tools\"]},{\"name\":\"embed:latest\",\"model\":\"embed:latest\",\"capabilities\":[\"embedding\"]},{\"name\":\"old:7b\",\"model\":\"old:7b\"}]}")
                       ("/v1/models" . "{\"data\":[{\"id\":\"from-the-other-list\"}]}"))))
    (is (equal '(("llama3.2:latest" . "llama3.2:latest") ("old:7b" . "old:7b")) (%listed s "ollama"))
        "without the embedding model, and with one whose server gives no capabilities"))
  (aion/test-http:with-server (s (%list-stub '(("/api/tags" . "{\"models\":[]}"))))
    (is (null (%listed s "ollama")) "nothing pulled is the empty list, not :UNKNOWN"))
  (aion/test-http:with-server (s (%list-stub '(("/v1/models" . "{\"data\":[{\"id\":\"m\"}]}"))))
    (is (equal '(("m" . "m")) (%listed s "ollama")) "a server without /api/tags")))

(defun %anthropic-listed (server &optional (path "/v1/messages"))
  (let ((models (llm:list-models (make-instance 'llm:anthropic
                                                :model nil :api-key "k"
                                                :endpoint (aion/test-http:server-url server path)))))
    (if (listp models)
        (mapcar (lambda (m) (cons (llm:model-choice-id m) (llm:model-choice-label m))) models)
        models)))

(test anthropic-lists-every-page
  (aion/test-http:with-server
      (s (%list-stub '(("/v1/models?limit=1000" . "{\"data\":[{\"id\":\"claude-a\",\"display_name\":\"Claude A\",\"capabilities\":{}}],\"has_more\":true,\"last_id\":\"claude-a\"}")
                       ("/v1/models?limit=1000&after_id=claude-a" . "{\"data\":[{\"id\":\"claude-b\",\"display_name\":\"Claude B\"}],\"has_more\":false,\"last_id\":\"claude-b\"}"))))
    (is (equal '(("claude-a" . "Claude A") ("claude-b" . "Claude B")) (%anthropic-listed s)))
    (is (eq :unknown (%anthropic-listed s "/custom")) "an endpoint whose list has no known address")
    (is (= 2 (length (aion/test-http:server-requests s)))))
  ;; A service that always names the same next page ends the list.
  (aion/test-http:with-server
      (s (let ((page "{\"data\":[{\"id\":\"claude-a\"}],\"has_more\":true,\"last_id\":\"claude-a\"}"))
           (%list-stub (list (cons "/v1/models?limit=1000" page)
                             (cons "/v1/models?limit=1000&after_id=claude-a" page)))))
    (is (= 2 (length (%anthropic-listed s))))
    (is (= 2 (length (aion/test-http:server-requests s))))))

(test a-service-with-no-list-is-unknown-and-a-failure-signals
  (dolist (reply '(404 405 501 "not json" "{}" "{\"data\":\"text\"}" "{\"data\":null}"))
    (aion/test-http:with-server (s (%list-stub (list (cons "/v1/models" reply))))
      (is (eq :unknown (%listed s "openai")) "~S" reply)))
  (dolist (status '(401 500))
    (aion/test-http:with-server (s (%list-stub (list (cons "/v1/models" status))))
      (let ((condition (handler-case (%listed s "openai")
                         (praxeon/conditions:provider-request-failed (c) c))))
        (is (typep condition 'praxeon/conditions:provider-request-failed))
        (is (eql status (praxeon/conditions:provider-request-failed-status condition))))))
  (is (eq :unknown (llm:list-models (make-instance 'llm:provider)))
      "a provider class that says nothing"))
