;;; The rules of praxeon/docs/licence-policy.md, as the licence check reads them (#1464).
;;; A ruling by the maintainer changes this file. The check itself is praxeon/licences.
(:licence-policy
 ;; "Code that ships" and "Models": permissive licences, named by SPDX identifier. The
 ;; maintainer allowed zlib, public domain and the Unlicense generally, and the LLGPL with
 ;; notices, on 2026-12-22 (#1464). Public domain and the LLGPL have no SPDX identifier, so they
 ;; are written LicenseRef-Public-Domain and LicenseRef-LLGPL.
 :allowed-licences ("Apache-2.0" "MIT" "BSD-2-Clause" "BSD-3-Clause" "PostgreSQL"
                    "Zlib" "Unlicense" "LicenseRef-Public-Domain" "LicenseRef-LLGPL")
 ;; A component used under one of these needs, in the component table, :source (where its source
 ;; can be obtained) and :notices (the file of its licence text and notices that ships with the
 ;; image).
 :notice-licences ("LicenseRef-LLGPL")
 ;; Components the maintainer approved by name, at one release, under a licence that is otherwise
 ;; not allowed.
 :exceptions ((:name "introspect-environment" :release "20241012-git" :licence "WTFPL"
               :reason "trivia, which spinneret uses, reaches it; WTFPL is not allowed generally"
               :approved-by "the maintainer" :approved-on "2026-12-22"))
 ;; "Models", excluded: matched as whole words in a model's id, source, path and origin, and in
 ;; its origin record's developer, ancestry and training data. A word followed only by digits
 ;; also matches, so "Qwen" matches "Qwen2.5". Gemma 1 models carry no number in their names
 ;; ("gemma-7b"); the check finds them by their licence, the Gemma terms of use, which is not
 ;; allowed.
 :excluded-names (;; of PRC origin, by model and by developer
                  "Qwen" "QwQ" "DeepSeek" "Yi" "GLM" "ChatGLM" "Baichuan" "InternLM" "BGE" "GTE"
                  "Alibaba" "BAAI" "Zhipu" "01.AI" "Shanghai AI Laboratory"
                  ;; built on them
                  "Arctic-Embed-M-v2" "Arctic-Embed-L-v2" "mxbai-rerank-base-v2"
                  "mxbai-rerank-large-v2"
                  ;; under the Llama community licence, and their fine-tunes
                  "Llama"
                  ;; Gemma 1 to 3
                  "Gemma 2" "Gemma 3" "Gemma2" "Gemma3"
                  ;; on licence
                  "Jina")
 :excluded-countries ("China" "CN" "PRC" "People's Republic of China")
 ;; "Programs beside the service"
 :excluded-programs ("ollama" "rapidocr")
 ;; A usage or acceptable-use policy that a model's card binds its use to, besides its licence,
 ;; approved by the maintainer: (:url "..." :sha256 "<the reviewed text's SHA-256>"). None is
 ;; approved yet.
 :approved-usage-policies ())
