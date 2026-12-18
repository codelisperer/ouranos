;;;; local-model-defaults-tests.lisp --- the llama-cpp backend, no default model, and offline (#1455)
;;;;
;;;; Before #1455 a deployment with a missing setting reached Ollama's port and asked for
;;;; qwen2.5 or text-embedding-3-small by name. Now:
;;;; - an OpenAI-compatible backend with no model of its own signals MISSING-PROVIDER-SETTING;
;;;; - the generic "openai" backend has no default base URL;
;;;; - "llama-cpp" names llama.cpp's llama-server, for chat and embeddings;
;;;; - while PRAXEON_OFFLINE is on, no default model is used, for any backend.
;;;; Nothing here sends a request.

(cl:in-package #:praxeon/tests)

(def-suite llm-local-model-defaults
  :description "praxeon/llm: the llama-cpp backend, no default model, PRAXEON_OFFLINE (#1455)."
  :in praxeon)
(in-suite llm-local-model-defaults)

(defun %praxeon-variables ()
  "The name of every PRAXEON_ variable in this process's environment."
  (loop for entry in (sb-ext:posix-environ)
        for name = (subseq entry 0 (or (position #\= entry) (length entry)))
        when (and (>= (length name) 8) (string= "PRAXEON_" name :end2 8))
          collect name))

(defun %call-with-model-env (bindings thunk)
  "Call THUNK with every PRAXEON_ variable unset except BINDINGS, a list of (NAME VALUE), and
restore the environment after. Every variable is cleared, not a list of the ones these tests
read, so a developer's own configuration cannot change a result (#1476's review). For the same
reason THUNK runs with no proxy: dexador reads HTTPS_PROXY and HTTP_PROXY when it loads, and while
PRAXEON_OFFLINE is on a proxy makes a listed host that is not loopback refused (#1459). A test
about the proxy binds DEXADOR.UTIL:*DEFAULT-PROXY* itself, inside this."
  (if (not (%emb-env-writable-p))
      (skip "this build cannot write the C environment uiop:getenv reads")
      (let ((saved (mapcar (lambda (name) (cons name (uiop:getenv name))) (%praxeon-variables)))
            (set (%emb-env-fn "SETENV"))
            (unset (%emb-env-fn "UNSETENV")))
        (unwind-protect
             (progn
               (dolist (entry saved) (funcall unset (car entry)))
               (loop for (name value) in bindings do (funcall set name value 1))
               (let ((dexador.util:*default-proxy* nil))
                 (funcall thunk)))
          (dolist (name (%praxeon-variables)) (funcall unset name))
          (dolist (entry saved) (funcall set (car entry) (cdr entry) 1))))))

(defmacro with-model-env (bindings &body body)
  "Run BODY with every PRAXEON_ variable unset except BINDINGS, whose values are evaluated."
  `(%call-with-model-env (list ,@(mapcar (lambda (b) `(list ,(first b) ,(second b))) bindings))
                         (lambda () ,@body)))

(defun %missing (thunk)
  "The MISSING-PROVIDER-SETTING THUNK signals, as (IMPL SETTING VARIABLES OFFLINE), or
(:RETURNED VALUE) when it signals nothing."
  (handler-case (list :returned (funcall thunk))
    (cnd:missing-provider-setting (c)
      (list (cnd:missing-provider-setting-impl c) (cnd:missing-provider-setting-setting c)
            (cnd:missing-provider-setting-variables c) (cnd:missing-provider-setting-offline c)))))

;;; --- the llama-cpp backend ---------------------------------------------------

(test llama-cpp-chat-reads-its-model-and-defaults-to-llama-server-s-address
  (with-model-env (("PRAXEON_LLM_IMPL" "llama-cpp") ("PRAXEON_LLAMA_CPP_MODEL" "local-chat"))
    (let ((p (llm:make-provider-from-env)))
      (is (typep p 'llm:openai-compatible))
      (is (string= "llama-cpp" (llm::oai-impl p)))
      (is (string= "local-chat" (llm:model-of p)))
      (is (string= "http://127.0.0.1:8080/v1" (llm::oai-base-url p))
          "llama-server's own address, 127.0.0.1:8080")))
  (with-model-env (("PRAXEON_LLM_IMPL" "llama-cpp") ("PRAXEON_LLAMA_CPP_MODEL" "local-chat")
                   ("PRAXEON_LLAMA_CPP_BASE_URL" "http://127.0.0.1:9090/v1"))
    (is (string= "http://127.0.0.1:9090/v1" (llm::oai-base-url (llm:make-provider-from-env)))
        "PRAXEON_LLAMA_CPP_BASE_URL moves it")))

(test llama-cpp-chat-without-a-model-names-the-variables-that-would-supply-one
  (with-model-env (("PRAXEON_LLM_IMPL" "llama-cpp"))
    (is (equal '("llama-cpp" "model" ("PRAXEON_LLAMA_CPP_MODEL" "PRAXEON_LLM_MODEL") nil)
               (%missing #'llm:make-provider-from-env))
        "the backend's own variable, with its hyphen an underscore, then the shared one")))

(test llama-cpp-embeddings-read-their-own-variables
  (with-model-env (("PRAXEON_EMBED_IMPL" "llama-cpp") ("PRAXEON_LLAMA_CPP_EMBED_MODEL" "local-embed"))
    (let ((p (llm:make-embedding-provider-from-env)))
      (is (typep p 'llm:openai-compatible-embeddings))
      (is (string= "local-embed" (llm:embedding-model-of p))
          "PRAXEON_LLAMA_CPP_EMBED_MODEL, with an underscore where the name has a hyphen")
      (is (string= "http://127.0.0.1:8080/v1" (llm:oai-embed-base-url p))
          "the same llama-server as chat")))
  (with-model-env (("PRAXEON_EMBED_IMPL" "llama-cpp"))
    (is (equal '("llama-cpp" "embedding model"
                 ("PRAXEON_EMBED_MODEL" "PRAXEON_LLAMA_CPP_EMBED_MODEL") nil)
               (%missing #'llm:make-embedding-provider-from-env)))))

;;; --- no default model, and no default URL for "openai" ------------------------

(test no-openai-compatible-backend-defaults-to-qwen
  (dolist (impl '("openai" "ollama" "openrouter" "llama-cpp"))
    (with-model-env (("PRAXEON_LLM_IMPL" impl) ("PRAXEON_LLM_BASE_URL" "http://127.0.0.1:8080/v1")
                     ("PRAXEON_LLM_API_KEY" "k"))
      (let ((got (%missing #'llm:make-provider-from-env)))
        (is (equal (list impl "model") (subseq got 0 2))
            "~A with no model signals for its model: ~S" impl got))))
  ;; Control: a backend with a vendor's own default keeps it outside offline mode.
  (with-model-env (("PRAXEON_LLM_IMPL" "meta") ("PRAXEON_META_API_KEY" "k"))
    (is (string= "muse-wonder-1.0" (llm:model-of (llm:make-provider-from-env))))))

(test no-openai-compatible-embedding-backend-defaults-to-text-embedding-3-small
  (dolist (impl '("openai" "ollama" "openrouter" "llama-cpp"))
    (with-model-env (("PRAXEON_EMBED_IMPL" impl)
                     ("PRAXEON_EMBED_BASE_URL" "http://127.0.0.1:8080/v1")
                     ("PRAXEON_OPENROUTER_API_KEY" "k"))
      (let ((got (%missing #'llm:make-embedding-provider-from-env)))
        (is (equal (list impl "embedding model") (subseq got 0 2))
            "~A with no embedding model signals for it: ~S" impl got))))
  (with-model-env ()
    (is (equal '("openai" "embedding model" (":MODEL" "PRAXEON_EMBED_MODEL") nil)
               (%missing (lambda () (make-instance 'llm:openai-compatible-embeddings
                                                   :base-url "http://127.0.0.1:8080/v1"))))
        "made directly, too")))

(test the-openai-backend-has-no-default-base-url
  (with-model-env (("PRAXEON_LLM_IMPL" "openai") ("PRAXEON_LLM_MODEL" "m"))
    (is (equal '("openai" "base URL" ("PRAXEON_OPENAI_BASE_URL" "PRAXEON_LLM_BASE_URL") nil)
               (%missing #'llm:make-provider-from-env))
        "a missing URL signals rather than reaching Ollama's port")
    (setf (uiop:getenv "PRAXEON_OPENAI_BASE_URL") "http://127.0.0.1:8000/v1")
    (is (string= "http://127.0.0.1:8000/v1" (llm::oai-base-url (llm:make-provider-from-env)))
        "control: with the URL set, as for a vLLM server, the provider is made"))
  (with-model-env (("PRAXEON_EMBED_IMPL" "openai") ("PRAXEON_EMBED_MODEL" "e"))
    (is (equal '("openai" "embedding base URL" ("PRAXEON_EMBED_BASE_URL" "PRAXEON_OPENAI_BASE_URL") nil)
               (%missing #'llm:make-embedding-provider-from-env))))
  ;; "ollama" was asked for by name, so it keeps Ollama's address.
  (with-model-env (("PRAXEON_LLM_IMPL" "ollama") ("PRAXEON_LLM_MODEL" "m"))
    (is (string= "http://localhost:11434/v1" (llm::oai-base-url (llm:make-provider-from-env))))))

;;; --- PRAXEON_OFFLINE --------------------------------------------------------

(defparameter +vendor-hosts+ "api.meta.ai,api.anthropic.com,api.voyageai.com"
  "The hosted vendors' hosts, allowed in PRAXEON_OFFLINE_HOSTS by the tests below that are about
the model rule, so that #1459's host check does not refuse those providers first.")

(test offline-p-reads-praxeon-offline
  (dolist (value '("1" "true" "TRUE" "yes" "on" " On "))
    (with-model-env (("PRAXEON_OFFLINE" value))
      (is-true (llm:offline-p) "~S is on" value)))
  (dolist (value '("0" "false" "no" "off" "2"))
    (with-model-env (("PRAXEON_OFFLINE" value))
      (is-false (llm:offline-p) "~S is off" value)))
  (with-model-env ()
    (is-false (llm:offline-p) "unset is off")))

(test offline-no-default-model-is-used-for-any-backend
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+) ("PRAXEON_LLM_IMPL" "meta") ("PRAXEON_META_API_KEY" "k"))
    (is (equal '("meta" "model" ("PRAXEON_META_MODEL" "PRAXEON_LLM_MODEL") t)
               (%missing #'llm:make-provider-from-env))
        "meta's own default is not used offline")
    (setf (uiop:getenv "PRAXEON_META_MODEL") "named")
    (is (string= "named" (llm:model-of (llm:make-provider-from-env))) "a named model is"))
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+) ("PRAXEON_LLM_IMPL" "anthropic")
                   ("PRAXEON_ANTHROPIC_API_KEY" "k"))
    (is (equal '("anthropic" "model") (subseq (%missing #'llm:make-provider-from-env) 0 2))
        "nor Anthropic's"))
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+) ("PRAXEON_EMBED_IMPL" "voyage")
                   ("PRAXEON_VOYAGE_API_KEY" "k"))
    (is (equal '("voyage" "embedding model"
                 ("PRAXEON_EMBED_MODEL" "PRAXEON_VOYAGE_EMBED_MODEL") t)
               (%missing #'llm:make-embedding-provider-from-env))
        "nor an embedding backend's"))
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+) ("PRAXEON_RERANK_IMPL" "voyage")
                   ("PRAXEON_VOYAGE_API_KEY" "k"))
    (is (equal '("voyage" "rerank model"
                 ("PRAXEON_RERANK_MODEL" "PRAXEON_VOYAGE_RERANK_MODEL") t)
               (%missing #'llm:make-reranker-from-env))
        "nor a reranker's")
    (setf (uiop:getenv "PRAXEON_RERANK_MODEL") "named-rerank")
    (is (string= "named-rerank" (llm:reranker-model (llm:make-reranker-from-env)))))
  ;; Control: the same three without PRAXEON_OFFLINE use their vendors' defaults.
  (with-model-env (("PRAXEON_LLM_IMPL" "anthropic") ("PRAXEON_ANTHROPIC_API_KEY" "k")
                   ("PRAXEON_EMBED_IMPL" "voyage") ("PRAXEON_RERANK_IMPL" "voyage")
                   ("PRAXEON_VOYAGE_API_KEY" "k"))
    (is (eq :returned (first (%missing #'llm:make-provider-from-env))))
    (is (string= "voyage-4" (llm:embedding-model-of (llm:make-embedding-provider-from-env))))
    (is (string= "rerank-2.5" (llm:reranker-model (llm:make-reranker-from-env))))))

(test offline-a-provider-made-directly-uses-no-default-model-either
  "MAKE-INSTANCE without :MODEL is held to the same rule as the -FROM-ENV constructors, for the
three classes that have a model of their own (#1476's review)."
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+))
    ;; With PRAXEON_LLM_IMPL unset the shared backend is anthropic, so PRAXEON_LLM_MODEL applies.
    (is (equal '("anthropic" "model" (":MODEL" "PRAXEON_ANTHROPIC_MODEL" "PRAXEON_LLM_MODEL") t)
               (%missing (lambda () (make-instance 'llm:anthropic :api-key "k")))))
    (is (equal '("voyage" "embedding model" (":MODEL") t)
               (%missing (lambda () (make-instance 'llm:voyage-embeddings :api-key "k")))))
    (is (equal '("voyage" "rerank model" (":MODEL") t)
               (%missing (lambda () (make-instance 'llm:voyage-reranker :api-key "k")))))
    (is (string= "named" (llm:reranker-model (make-instance 'llm:voyage-reranker :api-key "k"
                                                                                :model "named")))
        "a model passed is used"))
  ;; Control: without PRAXEON_OFFLINE, each keeps its vendor's default.
  (with-model-env ()
    (is (eq :returned (first (%missing (lambda () (make-instance 'llm:anthropic :api-key "k"))))))
    (is (string= "voyage-4" (llm:embedding-model-of (make-instance 'llm:voyage-embeddings
                                                                   :api-key "k"))))
    (is (string= "rerank-2.5" (llm:reranker-model (make-instance 'llm:voyage-reranker
                                                                 :api-key "k"))))))

(test the-missing-setting-report-names-the-variables-and-says-why
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" +vendor-hosts+) ("PRAXEON_LLM_IMPL" "meta") ("PRAXEON_META_API_KEY" "k"))
    (let ((text (handler-case (progn (llm:make-provider-from-env) "")
                  (cnd:missing-provider-setting (c) (princ-to-string c)))))
      (is (search "PRAXEON_META_MODEL" text) "~A" text)
      (is (search "PRAXEON_OFFLINE is on" text) "~A" text))))
