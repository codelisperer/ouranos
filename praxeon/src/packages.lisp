;;;; packages.lisp --- package definitions for Praxeon
;;;;
;;;; Layering:
;;;;   praxeon/praxeology  -- the *typed* core ontology, written in Coalton.
;;;;                         Describes what agents ARE (ends, means, actions).
;;;;   praxeon/conditions  -- the recoverable-failure protocol (CL condition system).
;;;;   praxeon/context     -- budgeted, bitemporal context assembly (seed of Kairos).
;;;;   praxeon/llm         -- LLM provider protocol + an Anthropic implementation.
;;;;   praxeon/prompt      -- what is SENT: history trimmed to a budget, facts placed (pre-publication issue 402).
;;;;   praxeon/actor       -- the dynamic shell: deliberate -> select -> act loop.
;;;;   praxeon             -- umbrella package re-exporting the common surface.

(cl:in-package #:cl-user)

;;; ----------------------------------------------------------------------------
;;; The typed core. Coalton packages use Coalton's own prelude, not CL's.
;;; ----------------------------------------------------------------------------
(defpackage #:praxeon/praxeology
  (:use #:coalton #:coalton-prelude)
  (:export
   ;; types
   #:End #:Means #:Action #:Plan #:Actor
   ;; accessors / helpers
   #:end-description
   #:means-name #:means-description
   #:action-means #:action-end #:action-argument
   #:plan-actions #:plan-length
   #:actor-name #:actor-means
   ;; preference
   #:Valued #:value))

;;; ----------------------------------------------------------------------------
;;; The dynamic shell. Ordinary CL packages.
;;; ----------------------------------------------------------------------------
(defpackage #:praxeon/config
  (:use #:cl)
  (:export #:load-dotenv))

;;; The client<->framework progress contract: the actor loop emits neutral
;;; EVENTS (plain plists -- data, not behavior) that any UX layer renders. The
;;; same events drive a CLI status line or a web SSE stream, unchanged.
(defpackage #:praxeon/event
  (:use #:cl)
  (:export #:*observer* #:emit #:with-observer
           #:event-type #:event-get #:event-plist
           #:*withhold-content* #:*fields* #:+content-keys+ #:unless-withheld
           #:*withhold-from-logs* #:unless-withheld-from-logs))

(defpackage #:praxeon/conditions
  (:use #:cl)
  (:export
   #:praxeon-error #:praxeon-error-detail
   #:means-failure #:means-failure-means #:means-failure-cause
   #:tool-error-result #:tool-error-result-text #:tool-error-result-outcome
   #:deliberation-failure
   #:provider-request-failed #:provider-request-failed-status
   #:provider-request-failed-error-type #:provider-request-failed-error-code
   #:provider-request-failed-body #:provider-request-failed-retry-after #:provider-request-failed-phase
   #:unknown-tool-choice #:unknown-tool-choice-value #:value-shape
   #:completion-cancelled #:completion-cancelled-input-tokens #:completion-cancelled-output-tokens
   #:completion-cancelled-cache-read-tokens #:completion-cancelled-cache-write-tokens
   #:completion-cancelled-estimated-output #:completion-cancelled-text
   #:completion-cancelled-estimated-input
   #:output-limit-reached #:output-limit-reached-max-tokens
   #:output-truncated #:output-truncated-step #:output-truncated-max-tokens
   #:translation-truncated #:translation-truncated-text
   #:output-truncated-text #:output-truncated-tool-calls
   #:tool-choice-unsupported #:tool-choice-unsupported-provider
   #:tool-choice-unsupported-requested
   #:invalid-extra-body #:invalid-extra-body-source #:invalid-extra-body-reason
   #:invalid-provider-setting #:invalid-provider-setting-setting #:invalid-provider-setting-reason
   #:extra-body-unsupported #:extra-body-unsupported-provider #:extra-body-unsupported-fields
   #:image-part-invalid #:image-part-invalid-limit
   #:image-input-unsupported #:image-input-unsupported-provider #:image-input-unsupported-model
   #:reply-check-failed #:reply-check-failed-cause
   #:missing-provenance #:missing-provenance-operation #:missing-provenance-subject
   #:embedding-dimension-mismatch #:embedding-dimension-mismatch-provider
   #:embedding-dimension-mismatch-expected #:embedding-dimension-mismatch-actual
   #:embedding-dimension-mismatch-source
   #:no-embedding-provider #:no-embedding-provider-role
   #:no-reranker #:no-reranker-role
   #:vector-extension-missing #:vector-extension-missing-database
   #:missing-provider-key #:missing-provider-key-impl #:missing-provider-key-role
   #:missing-provider-key-variables
   #:missing-provider-setting #:missing-provider-setting-impl #:missing-provider-setting-role
   #:missing-provider-setting-setting #:missing-provider-setting-variables
   #:missing-provider-setting-offline
   #:offline-host-refused #:offline-host-refused-host #:offline-host-refused-url
   #:offline-host-refused-reason
   #:parallel-child-failure #:parallel-child-failure-failures
   #:parallel-child-failure-completed
   #:budget-exceeded #:budget-exceeded-requested #:budget-exceeded-available
   ;; restarts (as function-style invokers)
   #:retry-action #:substitute-result #:abandon-action
   #:retry-with-max-tokens #:accept-truncated #:abandon-turn
   #:decision-required #:continue-over-budget #:refuse-turn))

(defpackage #:praxeon/source
  (:use #:cl)
  (:documentation
   "Text from outside a conversation -- a fetched page, a retrieved document -- marked for a
    model as quoted source material, between markers it cannot forge (#757).")
  (:export #:quote-source))

(defpackage #:praxeon/context
  (:use #:cl)
  (:local-nicknames (#:a #:alexandria))
  (:export
   #:ctx-item #:make-ctx-item #:ctx-item-source #:ctx-item-untrusted #:ctx-item-content #:ctx-item-tokens
   #:ctx-item-valid-time #:ctx-item-tx-time #:ctx-item-role #:ctx-item-value
   #:context #:make-context #:context-budget #:context-items
   #:add-item #:assemble #:context-tokens #:now))

(defpackage #:praxeon/memory
  (:use #:cl)
  (:local-nicknames (#:bt #:bordeaux-threads))
  (:documentation
   "Observational memory: what an agent has learned about someone, across sessions.

    The surface is remember / supersede / recall. A correction replaces what was believed
    rather than adding to it, so supersession is an explicit relation rather than something
    a ranking is left to infer from timestamps. Scoped by subject rather than by agent, so
    several personas share what one of them was told. The storage seam is a set of generics
    with one in-memory implementation; Kairos or pgvector implement the same generics later.")
  (:export #:memory-store #:in-memory-store #:make-in-memory-store
           #:provenance #:make-provenance #:provenance-conversation #:provenance-turn
           #:provenance-at #:provenance-through #:observation-provenance #:check-provenance
           #:provenance-p #:observation-thread #:observation-condensed-from
           #:observation-untrusted-p #:inherit-taint #:provenance-untrusted #:condense #:condensed-kind #:condensed-value #:observations-from-conversation
           #:observation #:observation-id #:observation-subject #:observation-content
           #:observation-kind #:observation-value #:observation-tokens
           #:observation-valid-from #:observation-recorded-at
           #:observation-supersedes #:observation-superseded-by #:observation-superseded-at
           #:observation-current-p
           #:remember #:supersede #:recall #:recall-similar #:observation->ctx-item
   #:observations-of #:forget #:forget-subject #:thread-progress #:record-thread-progress
   ;; a window's writes and its progress in one transaction (#529)
   #:store-transactions-p #:call-with-store-transaction #:with-store-transaction))

(defpackage #:praxeon/results
  (:use #:cl)
  (:local-nicknames (#:bt #:bordeaux-threads))
  (:documentation
   "Tool results kept outside the prompt and read back by handle (#319). A RESULT-STORE keeps
    each result per conversation; the pure functions here read it back exactly, by lines, by
    characters, or by the lines that contain a string. PRAXEON/ACTOR decides when a result is
    stored, replaced in the conversation by a stand-in, or cleared.")
  (:export #:result-store #:memory-result-store #:make-memory-result-store
           #:put-result #:find-result #:forget-conversation-results #:new-handle
           #:stored-result #:make-stored-result #:stored-result-p #:stored-result-handle
           #:stored-result-conversation #:stored-result-name #:stored-result-arguments
           #:stored-result-text #:stored-result-created-at
           #:line-starts #:line-count #:lines-of #:characters-of #:search-lines))

(defpackage #:praxeon/llm
  (:use #:cl)
  (:local-nicknames (#:http #:aion/http-client)
                    (#:jzon #:com.inuoe.jzon)
                    (#:a #:alexandria)
                    (#:log #:aion/log))
  (:export
   ;; protocol
   #:provider #:complete
   ;; streaming and cancelling a completion (#984)
   #:*on-text* #:*cancel* #:supports-streaming-p
   ;; where a provider sends its requests (#1034)
   #:endpoint #:endpoint-p #:endpoint-scheme #:endpoint-host #:endpoint-port
   #:parse-endpoint #:provider-endpoint #:endpoint-loopback-p #:provider-on-this-machine-p #:ollama-provider-p #:local-request-arguments
   #:stay-local-redirect-interceptor
   ;; a provider whose requests must stay on this machine (#1293)
   #:provider-stay-local
   ;; the embedding seam (#138, #150) -- a SEPARATE hierarchy, not a capability on PROVIDER
   #:embedding-provider #:embed #:embed-batch #:embed-documents #:embed-query
   #:embedding-dimensions #:embedding-model-of
   #:set-model-file-digests #:model-file-digest
   #:embedding-max-texts #:embedding-max-tokens
   #:remote-embedding-provider #:embedding-base-url #:embedding-api-key
   #:embedding-request-body #:embedding-post
   #:openai-compatible-embeddings #:oai-embed-model #:oai-embed-base-url
   #:oai-embed-api-key
   #:voyage-embeddings
   #:register-embedding-impl #:make-embedding-provider-from-env
   #:check-embedding-dimensions
   ;; a vector as text, for a store with no vector type (#425)
   #:vector-text #:parse-vector-text #:cosine-distance
   #:vector-octets #:decode-vector-octets #:stored-vector #:vector-text-octets #:stored-distance
   #:make-nearest #:nearest-offer #:nearest-items
   ;; the rerank seam (#316) -- also a separate hierarchy
   #:reranker #:rerank #:reranker-model-of #:rerank-request-body #:rerank-post
   #:voyage-reranker #:reranker-model #:reranker-base-url #:reranker-api-key
   #:tei-reranker #:tei-reranker-max-documents
   #:register-reranker-impl #:make-reranker-from-env
   ;; neutral messages + content parts
   #:msg #:role #:content
   #:text-part #:tool-use-part #:tool-result-part
   #:image-part #:image-part-p #:image-part-description
   #:*max-image-part-bytes* #:*image-part-tokens*
   ;; neutral tools + completions
   #:tool-choice #:supports-tool-choice-p #:honours-tool-choice-none-p #:check-tool-choice
   #:supports-image-input-p #:check-image-input
   #:supports-response-format-p #:complete-with-schema
   #:anthropic-request-body #:openai-request-body #:responses-request-body
   #:generate-structured #:validate-arguments #:validate-against-schema
   #:unenforced-declarations #:check-schema-enforceable
   #:unenforceable-schema #:unenforceable-schema-tool
   #:unenforceable-schema-declarations
   #:check-schema-sendable #:response-format-schema-problem #:schema-recursion
   #:unsendable-schema #:unsendable-schema-tool
   #:unsendable-schema-reason
   #:*default-structured-attempts*
   #:structured-result-rejected #:structured-result-rejected-tool
   #:structured-result-rejected-problems #:structured-result-rejected-attempt
   #:structured-result-truncated
   #:structured-result-invalid #:structured-result-invalid-tool
   #:structured-result-invalid-problems #:structured-result-invalid-attempt
   #:structured-result-invalid-arguments
   #:structured-result-not-called #:structured-result-not-called-tool
   #:tool-spec #:make-tool-spec #:tool-spec-validators #:tool-spec-check
   #:tool-spec-name #:tool-spec-description #:tool-spec-schema #:tool-spec-cache
   #:tool-call #:make-tool-call
   #:tool-call-id #:tool-call-name #:tool-call-arguments #:tool-call-extra-content #:tool-call-provider-items
   #:completion #:make-completion
   #:completion-text #:completion-tool-calls #:completion-stop-reason
   #:completion-input-tokens #:completion-output-tokens
   #:completion-cache-read-tokens #:completion-cache-write-tokens
   #:cache-boundary-p
   ;; providers
   #:anthropic #:anthropic-model #:anthropic-api-key
   #:openai-compatible #:openai-responses #:openai-connection #:model-of
   #:ollama-model-location
   ;; which models a provider or an agent backend offers (#1546)
   #:list-models #:model-choice #:make-model-choice #:model-choice-p
   #:model-choice-id #:model-choice-label #:model-choice-default-p
   #:*default-model* #:*default-max-tokens*
   #:*connect-timeout* #:*read-timeout* #:*retry*
   ;; environment-driven provider selection
   #:make-provider-from-env #:register-provider-impl #:env-setting #:offline-p
   #:offline-hosts #:check-offline-url #:check-provider-url #:provider-url
   ;; vendor-specific fields in a provider's request body (#1172)
   #:*extra-body* #:supports-extra-body-p #:provider-extra-body
   ;; #758: the #719 mapping of a failed HTTP request, for a module that calls a service itself
   #:request-failure))

(defpackage #:praxeon/distil
  (:use #:cl)
  (:local-nicknames (#:llm #:praxeon/llm)
                    (#:mem #:praxeon/memory))
  (:documentation
   "Turning a window of a transcript into observations.

    praxeon/memory answers where an observation lives; this answers where one comes from
    when nobody wrote it by hand. It is ONE CALLER of `remember', never a gate in front of
    it -- the reliable observations are the ones someone stated outright, and putting a
    salience judgement ahead of those is worse than recording them as corrections.

    Extraction is applied; supersession is only PROPOSED. Reading a window is a claim about
    content the window can be checked against. Saying a new observation replaces an existing
    one is a claim about identity, and the existing one is not in the window. A wrong
    `remember' adds a bad fact; a wrong `supersede' also removes a good one, which is the
    half nobody sees.")
  (:export #:distil #:apply-distillation #:without-images
           #:distillation #:make-distillation #:distillation-subject #:distillation-proposals
           #:distillation-replacements
           #:proposal #:proposal-content #:proposal-kind #:proposal-replaces
           #:proposal-because #:proposal-applies-from #:parse-date #:date-string
           #:observation-tool #:*system-prompt*))

(defpackage #:praxeon/prompt
  (:use #:cl)
  (:documentation
   "What is SENT, as distinct from what is remembered (pre-publication issue 402, ADR-0001). History is
    TRIMMED -- whole exchanges, oldest first, never through the cacheable prefix (pre-publication issue 401);
    retrieved facts are RANKED by praxeon/context and placed after it. Nothing here
    mutates an agent.")
  (:local-nicknames (#:ctx #:praxeon/context)
                    (#:llm #:praxeon/llm)
                    (#:evt #:praxeon/event))
  (:export
   ;; estimating -- a claim about tokens, not a measurement of them
   #:estimate-tokens #:part-tokens #:message-tokens #:messages-tokens
   #:*chars-per-token* #:*message-overhead-tokens*
   ;; the unit of trimming
   #:exchanges #:tool-result-message-p #:cache-boundary-message-p
   #:pinned-exchange-count
   ;; the two operations the turn loop calls
   #:trim-history #:render-items #:attach-context
   #:*context-open* #:*context-close*))

(defpackage #:praxeon/observe
  (:use #:cl)
  (:local-nicknames (#:llm #:praxeon/llm)
                    (#:mem #:praxeon/memory)
                    (#:distil #:praxeon/distil)
                    (#:prompt #:praxeon/prompt)
                    (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "Running distil automatically over a thread (#317). An observer keeps a thread's observed
    mark, and once the messages past it pass a step it distils them off the request path into
    the thread's observations, then moves the mark. Supersession needs the app's ACCEPT, and a
    thread observation becomes a fact about the subject only through the app's PROMOTE.")
  (:export #:observer #:make-observer #:observe-turn #:await-observer #:stop-observer
           #:observer-busy-p #:observer-stuck-p #:observer-mark #:observer-skipped
           #:observer-failures #:observer-last-error #:observer-thread #:observer-subject
           #:unobserved #:stored-mark #:running-observer #:supported-proposals #:window-not-distilled
           #:*step-tokens* #:observer-running #:observer-running-subject #:observer-running-thread
           #:reflect #:*reflect-tokens* #:condensable-tokens #:window-holds-a-tool-call-p))

(defpackage #:praxeon/turn
  (:use #:coalton #:coalton-prelude)
  (:documentation
   "One agent turn as a VALUE a pipeline can operate on (pre-publication issue 130). aion/interceptor threads
    a context :c through enter/leave stages; praxeon had no :c, so the flagship example
    hand-composed translate -> turn -> guardrail in a let* and said so in its docstring --
    stages that cannot be reordered, inspected, or short-circuited. TURN is that context:
    input, locale, reply, note, halted, all promised representations so the CL shell can
    read them through accessors without touching a define-type's insides. RUN-CHAIN is the
    monomorphic runner; the LLM round trip is the single effect at the edge.")
  (:export #:Turn #:make-turn
           #:turn-input #:turn-locale #:turn-reply #:turn-note #:turn-halted
           #:with-input #:with-reply #:with-note #:halt-with
           #:enter-stage #:leave-stage #:guard-stage
           #:run-chain))

(defpackage #:praxeon/ceiling
  (:use #:cl)
  (:local-nicknames (#:cnd #:praxeon/conditions)
                    (#:turn #:praxeon/turn)
                    (#:jzon #:com.inuoe.jzon)
                    (#:sig #:aion/signature)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "What a caller may spend, and refusing before it is spent (pre-publication issue 172). Two ceilings, not
    one: this is the per-session RUNAWAY cap -- the `curl` in a loop -- carried as a claim
    in a grant the application signs. The monthly billing quota stays with the application,
    at mint time, where the ledger already lives; separating them dissolves the trade
    between a budget that can go stale and one that needs a database credential.

    The grant is Ed25519-signed: this side holds a PUBLIC key and can verify but not mint,
    so compromising the agent host does not yield unlimited-budget grants. Usage is
    returned IN-BAND for the application to write, which is what actually keeps the agent
    free of a credential. Enforcement is an ENTER stage over a turn, so a refusal skips the
    model call rather than being appended to an answer already paid for.")
  (:export #:grant #:grant-p #:grant-principal #:grant-group #:grant-capabilities
           #:grant-token-cap #:grant-call-cap #:grant-expires-at #:grant-audience
           #:grant-permits-p #:grant-permit-fn #:local-grant
           #:verify-grant #:ed25519-verifier #:make-ed25519-verifier #:ed25519-verifier-public-key
           #:*clock*
           #:encode-grant-token #:decode-grant-token
           #:grant-invalid #:grant-invalid-reason
           #:budget-exhausted #:budget-exhausted-principal
           #:budget-exhausted-requested #:budget-exhausted-remaining
           #:budget-exhausted-limit #:check-budget
           #:ledger #:make-ledger #:ledger-grant #:ledger-tokens #:ledger-calls
           #:remaining-tokens #:remaining-calls #:affordable-p
           #:record-usage #:record-usage-event #:usage-report
           #:chargeable-tokens #:*token-weights*
           #:budget-guard #:capability-guard #:meter))

(defpackage #:praxeon/actor
  (:use #:cl)
  (:local-nicknames (#:px #:praxeon/praxeology)
                    (#:mem #:praxeon/memory)
                    (#:obs #:praxeon/observe)
                    (#:dst #:praxeon/distil)
                    (#:log #:aion/log)
                    (#:boundary #:aion/boundary)
                    (#:cnd #:praxeon/conditions)
                    (#:ctx #:praxeon/context)
                    (#:llm #:praxeon/llm)
                    (#:prompt #:praxeon/prompt)
                    (#:evt #:praxeon/event)
                    (#:http #:aion/http-client)
                    (#:turn #:praxeon/turn)
                    (#:res #:praxeon/results)
                    (#:jzon #:com.inuoe.jzon)
                    (#:a #:alexandria))
  (:export
   ;; tool results outside the prompt (#319)
   #:*read-result-means* #:offload-tool-results #:forget-agent-results #:*read-result-max-characters*
   #:agent-result-store #:agent-conversation #:agent-offload-threshold #:agent-clear-budget
   #:agent-clear-target #:agent-keep-recent #:agent-never-clear
   #:agent #:make-agent #:agent-name #:agent-provider #:agent-means
   #:agent-context #:agent-history #:agent-history-budget #:agent-system-prompt
   #:move-conversation
   #:agent-cache-system #:agent-cache-messages #:agent-trim-from
   #:agent-system-parts #:agent-max-tokens #:agent-private
   ;; rules an agent carries on every path that runs it (ADR-0004)
   #:agent-stages #:agent-permit #:agent-data-policy #:agent-before-model-call
   #:agent-after-model-call #:agent-event-fields #:agent-locale
   #:labelled-result #:labelled-result-p #:labelled-result-text #:labelled-result-labels
   #:request-messages #:prompt-breakdown
   #:means-entry #:means-entry-source #:means-entry-fn #:make-means-entry
   #:register-means #:replace-means-schema #:means-entry-check-arguments
   #:means-permitted-p #:agent-means-for
   ;; untrusted content in a turn (#827)
   #:means-entry-untrusted #:means-entry-requires-user-intent #:means-entry-allow
   #:means-entry-max-per-turn
   #:user-texts #:turn-untrusted-p #:turn-urls #:note-turn-urls #:mark-untrusted
   #:untrusted-window-predicate
   ;; a thread's observations in the prompt in place of its observed messages (#317, step C)
   #:thread-memory #:attach-thread-memory #:agent-thread-memory #:thread-memory-observer
   #:thread-memory-replace-at #:*read-observed-messages-means* #:thread-observations-text
   #:agent-taint-scope
   ;; the recorded taint of a conversation, for an app that stores text transcripts (#948)
   #:agent-conversation-taint #:agent-delegates #:conversation-taint-unrecorded
   #:conversation-taint-unrecorded-agent
   ;; The accessors of what AGENT-MEANS-FOR returns. NAME and DESCRIPTION were missing, so an
   ;; app could enumerate the means it may use and not read them -- which is the
   ;; knowable-blast-radius property of ADR-0002 being exported in a form nobody can consume.
   #:means-entry-name #:means-entry-description #:means-entry-capability #:means-entry-schema
   #:agent-tool-specs #:register-agent-as-means
   #:deliberate #:act #:run-turn #:converse-repl
   #:run-turn-through #:*principal* #:*on-hold*
   ;; an agent's own check of its replies (#1667)
   #:agent-checks-replies-p #:reply-held-back-p #:run-with-stages #:note-shown-reply #:+withheld-reply+
   ;; cancelling a turn (#984)
   #:turn-cancel #:make-turn-cancel #:turn-cancel-request #:cancel-turn #:turn-cancelled-p #:*turn-cancel*
   #:on-cancel #:remove-on-cancel   ; for work a closed connection does not stop (#1562)
   ;; work that finishes after the call that started it (#532)
   #:started-result #:started-result-p #:started-result-text #:*tool-call-id*
   ;; holding a call until the user decides (#531)
   #:held-turn #:held-turn-id #:held-turn-principal #:held-turn-agent #:held-turn-calls
   #:held-turn-expires-at #:held-turn-to-json #:held-turn-from-json
   #:held-call-to-json #:held-call-from-json
   #:continue-turn #:abandon-held-turn
   #:wrong-principal #:held-turn-mismatch #:held-turn-mismatch-reason
   #:held-turn-required #:held-turn-required-ids
   ;; calls that arrive one at a time outside a model turn, such as an MCP host's (#1536)
   #:call-guard #:make-call-guard #:call-guard-untrusted-p #:run-guarded-call))

;;; ----------------------------------------------------------------------------
;;; Workflow: deterministic multi-agent coordination (the code-driven counterpart
;;; to praxeon/actor:register-agent-as-means). Drives the ontology's Plan.
;;; ----------------------------------------------------------------------------
(defpackage #:praxeon/workflow
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:evt #:praxeon/event)
                    (#:cnd #:praxeon/conditions)
                    (#:bt #:bordeaux-threads)   ; fan-out really fans out (pre-publication issue 418)
                    (#:px #:praxeon/praxeology))
  (:shadow #:step)                         ; STEP is our step-builder here
  (:export
   #:workflow #:make-workflow #:step #:parallel #:run-workflow
   #:blackboard #:bb-result #:bb-final #:bb-end #:bb-outputs #:bb-order))

;;; ----------------------------------------------------------------------------
;;; Studio: REPL introspection over the live agent (all provider-neutral).
;;; ----------------------------------------------------------------------------
(defpackage #:praxeon/studio
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:llm #:praxeon/llm)
                    (#:ctx #:praxeon/context)
                    (#:prompt #:praxeon/prompt)
                    (#:evt #:praxeon/event))
  (:export #:agent-summary #:describe-agent
           #:show-transcript #:render-message #:trace-turn
           #:status-observer))

;;; ----------------------------------------------------------------------------
;;; Umbrella.
;;; ----------------------------------------------------------------------------
(defpackage #:praxeon
  (:use #:cl)
  (:import-from #:praxeon/actor
                #:agent #:make-agent #:register-means #:register-agent-as-means
                #:run-turn #:converse-repl)
  (:import-from #:praxeon/llm
                #:anthropic #:*default-model*)
  (:export
   #:agent #:make-agent #:register-means #:register-agent-as-means
   #:run-turn #:converse-repl
   #:anthropic #:*default-model*))
