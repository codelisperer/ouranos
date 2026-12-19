;;;; ollama-location-tests.lisp --- where an Ollama model runs (#1171)
;;;;
;;;; A stub on 127.0.0.1 answers /api/version, /api/show and /api/tags as Ollama does. The JSON
;;;; uses the field names of Ollama's structs: ShowResponse, ListResponse, ListModelResponse and
;;;; ModelDetails in api/types.go, with remote_host and remote_model as commit 8b894933 ("engine:
;;;; add remote proxy", 2025-09-17, first released in v0.12.0) added them, and as server/routes.go
;;;; (GetModelInfo) and server/model_list.go (describeModelFromManifest) fill them on main. The
;;;; values are illustrative. No Ollama server was run: these are shaped from its source.

(cl:in-package #:praxeon/tests)

(def-suite ollama-location
  :description "praxeon/llm: whether an Ollama model runs locally or elsewhere (#1171)."
  :in praxeon)
(in-suite ollama-location)

(defparameter +ollama-details+
  "{\"parent_model\":\"\",\"format\":\"gguf\",\"family\":\"llama\",\"families\":[\"llama\"],\"parameter_size\":\"3.2B\",\"quantization_level\":\"Q4_K_M\"}")

(defparameter +ollama-show-local+
  (format nil "{\"license\":\"x\",\"modelfile\":\"FROM x\",\"parameters\":\"\",\"template\":\"{{ .Prompt }}\",\"details\":~A,\"model_info\":{\"general.architecture\":\"llama\"},\"capabilities\":[\"completion\",\"tools\"],\"modified_at\":\"2025-10-01T12:00:00Z\"}"
          +ollama-details+)
  "/api/show for a model on the server's disk: no remote_host or remote_model (omitempty).")

(defparameter +ollama-show-remote+
  (format nil "{\"details\":~A,\"remote_model\":\"gpt-oss:120b\",\"remote_host\":\"https://ollama.com:443\",\"model_info\":{},\"capabilities\":[\"completion\"]}"
          +ollama-details+)
  "/api/show for a cloud model: remote_host is the normalised cloud address.")

(defun %ollama-tags (&rest entries)
  (format nil "{\"models\":[~{~A~^,~}]}" entries))

(defun %ollama-tag (name &optional remote-host)
  (format nil "{\"name\":~S,\"model\":~S,~@[\"remote_model\":\"gpt-oss:120b\",\"remote_host\":~S,~]\"modified_at\":\"2025-10-01T12:00:00Z\",\"size\":2019393189,\"digest\":\"a80c4f17acd5\",\"details\":~A}"
          name name remote-host +ollama-details+))

(defun %ollama-stub (&key (version "{\"version\":\"0.12.3\"}") (show +ollama-show-local+)
                          (tags (%ollama-tags (%ollama-tag "llama3.2:latest"))))
  "A handler answering as Ollama does. VERSION, SHOW and TAGS are each a JSON string, or a status
integer to answer with no JSON."
  (lambda (request stream)
    (let* ((path (aion/test-http:request-path request))
           (reply (cond ((search "/api/version" path) version)
                        ((search "/api/show" path) show)
                        ((search "/api/tags" path) tags)
                        (t 404))))
      (if (integerp reply)
          (aion/test-http:write-response stream reply '(("Content-Type" . "text/plain")) "no")
          (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json")) reply)))))

(defun %location (model &rest stub)
  "OLLAMA-MODEL-LOCATION for MODEL against a stub made with STUB: its three values, as a list."
  (aion/test-http:with-server (s (apply #'%ollama-stub stub))
    (multiple-value-list
     (llm:ollama-model-location
      (make-instance 'llm:openai-compatible :impl "ollama" :model model
                                            :base-url (aion/test-http:server-url s "/v1"))))))

(test a-model-on-the-servers-disk-is-local
  (destructuring-bind (where host why) (%location "llama3.2")
    (is (eq :local where) "~S ~S" where why)
    (is (null host))))

(test a-remote-host-in-show-or-tags-is-remote-with-the-host
  (destructuring-bind (where host why) (%location "gpt-oss:120b" :show +ollama-show-remote+)
    (is (eq :remote where) "~S" why)
    (is (equal "https://ollama.com:443" host)))
  (destructuring-bind (where host why)
      (%location "gpt-oss:120b" :tags (%ollama-tags (%ollama-tag "gpt-oss:120b" "https://ollama.com:443")))
    (is (eq :remote where) "/api/tags alone reports it: ~S" why)
    (is (equal "https://ollama.com:443" host))))

(test a-cloud-name-is-remote-from-the-name-with-no-host
  "A -cloud name the server lists with no remote_host, and one on a server too old to report,
are :REMOTE from the name, never :LOCAL; the host is NIL."
  (destructuring-bind (where host why)
      (%location "gpt-oss:120b-cloud" :tags (%ollama-tags (%ollama-tag "gpt-oss:120b-cloud")))
    (is (eq :remote where) "~S" why)
    (is (null host))
    (is (search "name" why)))
  (is (eq :remote (first (%location "gpt-oss:120b-cloud" :version "{\"version\":\"0.11.10\"}")))))

(test every-other-case-is-unknown-never-local
  "Each case where the server cannot say, or says too little, is :UNKNOWN."
  (flet ((unknown (label &rest args)
           (destructuring-bind (where host why) (apply #'%location args)
             (is (eq :unknown where) "~A: ~S ~S" label where why)
             (is (null host) "~A" label))))
    (unknown "a server older than v0.12.0" "llama3.2" :version "{\"version\":\"0.11.10\"}")
    (unknown "a server reporting no version" "llama3.2" :version "{}")
    (unknown "a version that is not a number" "llama3.2" :version "{\"version\":\"dev\"}")
    (unknown "/api/version failing" "llama3.2" :version 404)
    (unknown "a model the server does not know" "llama3.2" :show 404)
    (unknown "a reply that is not JSON" "llama3.2" :show "not json")
    (unknown "a model /api/show answers but /api/tags does not list (a proxied cloud reference)"
             "qwen3:8b")
    (unknown "/api/tags failing" "llama3.2" :tags 500)))

(test a-local-model-on-a-server-elsewhere-is-unknown
  "The stub is on 127.0.0.1, so ENDPOINT-LOOPBACK-P is replaced to answer NIL: this tests the
decision, that a model local to a server elsewhere is not :LOCAL. Which addresses count as this
machine is ENDPOINT-LOOPBACK-P's, tested where it is defined."
  (let ((real (fdefinition 'llm::endpoint-loopback-p)))
    (unwind-protect
         (progn
           (setf (fdefinition 'llm::endpoint-loopback-p) (constantly nil))
           (is (eq :unknown (first (%location "llama3.2")))))
      (setf (fdefinition 'llm::endpoint-loopback-p) real))))

(test the-version-rule-and-the-names
  (is-true (praxeon/llm::%version-at-least-p "0.12.0" '(0 12 0)))
  (is-true (praxeon/llm::%version-at-least-p "0.12.0-rc1" '(0 12 0)))
  (is-true (praxeon/llm::%version-at-least-p "1.0.0" '(0 12 0)))
  (is-false (praxeon/llm::%version-at-least-p "0.11.99" '(0 12 0)))
  (is-false (praxeon/llm::%version-at-least-p "0.12" '(0 12 0)))
  (is (equal "http://localhost:11434" (praxeon/llm::%ollama-api-root "http://localhost:11434/v1/")))
  (is (equal "llama3.2:latest" (praxeon/llm::%ollama-tag-name "llama3.2")))
  (is-true (praxeon/llm::%cloud-name-p "gpt-oss:120b-cloud"))
  (is-true (praxeon/llm::%cloud-name-p "glm-4.6:cloud"))
  (is-false (praxeon/llm::%cloud-name-p "cloud-model:7b")))

(test no-model-and-unreadable-settings-are-unknown-and-nothing-is-signalled
  "OLLAMA-MODEL-LOCATION never signals: a provider with no model, an empty model name, and a base
URL that cannot be read are each :UNKNOWN."
  (let ((p (make-instance 'llm:openai-compatible :impl "ollama" :model "m"
                                                 :base-url "http://127.0.0.1:1/v1")))
    ;; A provider cannot be made without a model since #1455, so the model is taken away after.
    (setf (slot-value p 'llm::model) nil)
    (destructuring-bind (where host why)
        (handler-case (multiple-value-list (llm:ollama-model-location p))
          (error (e) (list :signalled nil (type-of e))))
      (is (eq :unknown where) "no model: ~S ~S" where why)
      (is (null host))
      (is (equal "no model was given" why))))
  (is (eq :unknown (first (multiple-value-list
                           (llm:ollama-model-location
                            (make-instance 'llm:openai-compatible :impl "ollama" :model ""
                                                                  :base-url "http://127.0.0.1:1/v1")))))
      "an empty model name")
  (let ((p (make-instance 'llm:openai-compatible :impl "ollama" :model "llama3.2"
                                                 :base-url "http://127.0.0.1:1/v1")))
    (setf (slot-value p 'llm::base-url) 42)
    (destructuring-bind (where host why)
        (handler-case (multiple-value-list (llm:ollama-model-location p))
          (error (e) (list :signalled nil (type-of e))))
      (is (eq :unknown where) "a base URL that is not a string: ~S ~S" where why)
      (is (null host)))))
