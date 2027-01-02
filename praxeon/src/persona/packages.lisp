;;;; persona/packages.lisp --- the two packages of praxeon/persona (#1547, ADR-0004).
;;;;
;;;; PRAXEON/PERSONA/CORE is Coalton: findings, the structural rules and the canonical text a
;;;; version is taken over. It does no IO. PRAXEON/PERSONA is the CL shell: it reads definition
;;;; files, holds the record, takes the version's digest, and keeps local definitions in a store.

(cl:defpackage #:praxeon/persona/core
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames (#:list #:coalton-library/list))
  (:documentation "The typed core of praxeon/persona (#1547): findings, the structural rules,
and the canonical text of a definition. Pure.")
  (:export
   #:finding-blocking? #:finding-code #:finding-field #:finding-message
   #:normalize-text #:canonical-list #:accent-ok?
   #:canonical-text #:check-structure
   #:check-text #:check-offered #:check-excluded #:check-name #:check-length #:check-team-structure #:check-members
   #:check-lines #:check-names #:check-bodies #:check-locales))

(cl:defpackage #:praxeon/persona
  (:use #:cl)
  (:local-nicknames (#:core #:praxeon/persona/core)
                    (#:boundary #:aion/boundary)
                    (#:prompt #:praxeon/prompt)
                    (#:actor #:praxeon/actor)
                    (#:ceiling #:praxeon/ceiling)
                    (#:llm #:praxeon/llm)
                    (#:cnd #:praxeon/conditions)
                    (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:rnd #:aion/random)
                    (#:bt #:bordeaux-threads))
  (:documentation "Personas as versioned definitions an agent is built from (#1547, ADR-0004).

A persona is read from a text file an app ships, or written locally and kept in a
PERSONA-STORE. A LIBRARY holds an app's shipped definitions and its store, and resolves an id
to the definition that applies: a local edit of a shipped definition, the shipped one, or one
authored locally. See praxeon/docs/user-guide.md, \"Personas\".")
  (:export
   ;; the record
   #:persona #:persona-p #:make-persona #:copy-persona
   #:persona-id #:persona-format #:persona-locale #:persona-name #:persona-title
   #:persona-summary #:persona-accent #:persona-icon #:persona-visibility #:persona-owner
   #:persona-model #:persona-means #:persona-corpora #:persona-role #:persona-expertise
   #:persona-tone #:persona-must-not #:persona-brief #:persona-samples
   #:persona-origin #:persona-base-version
   #:localized
   ;; the file and the version
   #:parse-persona #:persona-text #:persona-version #:load-persona-file
   #:load-persona-directory #:persona-file-invalid #:persona-file-invalid-field
   #:persona-file-invalid-reason #:persona-file-invalid-source #:persona-file-invalid-line
   ;; teams
   #:team #:team-p #:make-team #:copy-team #:team-id #:team-format #:team-locale #:team-name
   #:team-title #:team-summary #:team-accent #:team-icon #:team-members #:team-lead #:team-brief
   #:team-origin #:team-base-version
   #:parse-team #:team-text #:team-version #:load-team-file #:validate-team #:check-team
   ;; findings
   #:validate-persona #:check-persona #:persona-instructions #:finding #:finding-severity #:finding-code #:finding-field
   #:finding-message #:persona-invalid #:persona-invalid-id #:persona-invalid-findings
   ;; stores
   #:persona-store #:persona-get #:persona-put #:persona-list #:persona-delete
   #:memory-persona-store #:make-memory-persona-store #:new-persona-id #:new-team-id
   #:definition-id #:definition-text #:definition-origin #:definition-base-version
   ;; the library
   #:library #:library-p #:make-library #:library-store #:library-shipped
   #:library-teams #:library-team-store #:resolve-team #:list-teams #:edit-team #:author-team #:update-team
   #:team-diff #:team-revert #:delete-team
   #:resolve-persona #:list-personas #:edit-persona #:author-persona #:update-persona #:persona-diff
   #:persona-revert #:delete-persona #:no-shipped-definition #:no-shipped-definition-id
   ;; choosing one
   #:select-persona #:persona-choices #:visible-p
   ;; an agent from one
   #:persona-agent #:persona-unavailable #:persona-unavailable-id #:persona-unavailable-team
   #:provider-not-local #:provider-not-local-id #:provider-not-local-reason
   ;; trying one
   #:plan-trial #:run-trial #:trial #:trial-p #:trial-persona #:trial-samples #:trial-skipped #:trial-calls
   #:trial-token-cap #:trial-charges #:trial-checks-rules-p #:trial-model #:trial-local-p #:*trial-not-run-text*
   #:trial-reply #:trial-reply-sample #:trial-reply-text #:trial-reply-outcome #:trial-reply-tools
   #:trial-reply-tokens
   #:trial-result #:trial-result-replies #:trial-result-conflicts #:trial-result-rules-check
   #:trial-result-tokens))
