;;;; packages.lisp --- praxeon/agent-backend: agents whose loop runs in another process (#1534)

(cl:defpackage #:praxeon/agent-backend
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:secret #:aion/secret)
                    (#:cnd #:praxeon/conditions)
                    (#:llm #:praxeon/llm)
                    (#:actor #:praxeon/actor)
                    (#:mcp #:praxeon/mcp)
                    (#:evt #:praxeon/event))
  (:import-from #:praxeon/llm
                #:list-models #:model-choice #:make-model-choice
                #:model-choice-id #:model-choice-label #:model-choice-default-p)
  (:documentation
   "A protocol for agents whose loop runs in another process, such as a vendor's command-line
    agent, beside PRAXEON/LLM's PROVIDER protocol (#1534).

    A PROVIDER returns one completion, and praxeon runs the loop. An AGENT-BACKEND runs the
    whole turn itself: the model, its tool calls and its context. Praxeon opens a session,
    sends a turn's text, and reads back the turn's events and result. The app's own tools
    reach the backend as MCP servers, such as one PRAXEON/MCP-SERVER serves.

    The generic functions are BACKEND-STATUS, OPEN-SESSION, SEND-TURN, CANCEL-SESSION-TURN,
    SESSION-ID and CLOSE-SESSION. PRAXEON/LLM:LIST-MODELS, exported here too, gives the models a
    backend offers. While PRAXEON_OFFLINE is on, only a backend that says it works
    offline is used (BACKEND-WORKS-OFFLINE-P, #1459). A turn's progress is emitted as PRAXEON/EVENT events, and its
    failures are conditions under BACKEND-ERROR.

    Nothing in this package belongs to one vendor. Each backend lives in its own package and
    reads its vendor's output format there: PRAXEON/AGENT-BACKEND/CLAUDE, the Claude Code CLI,
    and PRAXEON/AGENT-BACKEND/CODEX, OpenAI's `codex app-server'. PRAXEON/AGENT-BACKEND/LOCAL runs
    a model on this machine behind the same protocol, with praxeon's own loop in this process.")
  (:export
   ;; the protocol
   #:agent-backend #:backend-name #:backend-vendor #:backend-billed-p
   #:backend-status #:status #:make-status #:status-state #:status-version #:status-note
   #:*status-seconds* #:*kill-seconds*
   #:open-session #:send-turn #:cancel-session-turn #:session-id #:close-session #:session-open-p
   #:first-ready-backend
   ;; the models a backend offers (#1546); PRAXEON/LLM's, for a backend or a provider
   #:list-models #:model-choice #:model-choice-id #:model-choice-label #:model-choice-default-p
   #:*model-list-seconds*
   #:backend-works-offline-p #:session-backend   ; offline mode (#1459)
   #:turn-result #:make-turn-result #:turn-result-text #:turn-result-structured #:turn-result-session-id
   #:turn-result-input #:turn-result-output #:turn-result-cache-read #:turn-result-cache-write
   #:turn-result-cost #:turn-result-steps
   ;; conditions
   #:backend-error #:backend-error-backend
   #:backend-not-installed #:backend-not-logged-in #:backend-offline-refused
   #:backend-usage-limit #:backend-usage-limit-resets-at #:backend-usage-limit-window
   #:backend-auth-mismatch #:backend-auth-mismatch-expected #:backend-auth-mismatch-actual
   #:backend-option-unsupported #:backend-option-unsupported-option
   #:backend-mcp-servers-not-started #:backend-mcp-servers-not-started-servers
   #:backend-turn-failed #:backend-turn-failed-reason
   #:no-backend-ready #:no-backend-ready-statuses)
  ;; Internal helpers the vendor backends share (support.lisp). Interned here so that each
  ;; backend's package can import them.
  (:intern #:%none-ready-detail #:%cannot-start #:%private-directory #:%end-process-tree #:%run-briefly
           #:%object #:%get #:%signal-group #:%ended-within-p #:%stop-process
           #:%start-cli #:%cli-pid #:%cli-alive-p #:%cli-input #:%cli-output #:%cli-close
           #:%kept-models #:%check-server #:%server-client))

(cl:defpackage #:praxeon/agent-backend/claude
  (:use #:cl)
  (:import-from #:praxeon/agent-backend
                #:backend-vendor #:backend-billed-p
                #:agent-backend #:backend-name #:backend-status #:status #:make-status
                #:open-session #:send-turn #:cancel-session-turn #:session-id #:close-session #:session-open-p
                #:session-backend #:make-turn-result #:backend-not-installed #:backend-not-logged-in
                #:backend-usage-limit #:backend-auth-mismatch #:backend-option-unsupported
                #:backend-error #:backend-turn-failed #:*status-seconds* #:*kill-seconds*
                #:%cannot-start #:%private-directory #:%end-process-tree #:%run-briefly
                #:%object #:%get #:%signal-group #:%ended-within-p #:%stop-process #:%kept-models
                #:%start-cli #:%cli-pid #:%cli-alive-p #:%cli-input #:%cli-output #:%cli-close)
  (:import-from #:praxeon/llm #:list-models #:make-model-choice)
  (:local-nicknames (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:secret #:aion/secret)
                    (#:evt #:praxeon/event))
  (:documentation
   "The Claude Code CLI as a PRAXEON/AGENT-BACKEND backend, over stream-json (#1534). It runs on
    the user's own Claude login (:AUTH :SUBSCRIPTION) or on an Anthropic API key the app supplies
    (:AUTH :API-KEY). See claude.lisp's header for what the CLI is given and what is checked.")
  (:export #:claude-backend #:make-claude-backend #:claude-backend-auth #:claude-session
           #:*kill-seconds* #:*list-seconds*))

(cl:defpackage #:praxeon/agent-backend/codex
  (:use #:cl)
  (:import-from #:praxeon/agent-backend
                #:backend-vendor #:backend-billed-p
                #:agent-backend #:backend-name #:backend-status #:status #:make-status
                #:open-session #:send-turn #:cancel-session-turn #:session-id #:close-session #:session-open-p
                #:session-backend #:make-turn-result #:backend-error #:backend-not-installed #:backend-not-logged-in
                #:backend-usage-limit #:backend-auth-mismatch #:backend-option-unsupported
                #:backend-mcp-servers-not-started
                #:backend-turn-failed #:*status-seconds* #:*kill-seconds*
                #:%cannot-start #:%run-briefly #:%object #:%get #:%signal-group
                #:%ended-within-p #:%stop-process #:%kept-models #:%check-server #:%server-client
                #:%start-cli #:%cli-pid #:%cli-alive-p #:%cli-input #:%cli-output #:%cli-close)
  (:import-from #:praxeon/llm #:list-models #:make-model-choice)
  (:local-nicknames (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:mcp #:praxeon/mcp)
                    (#:actor #:praxeon/actor)
                    (#:cnd #:praxeon/conditions)
                    (#:evt #:praxeon/event))
  (:documentation
   "OpenAI's Codex CLI as a PRAXEON/AGENT-BACKEND backend, over `codex app-server' (#1546). It
    runs on the user's own Codex sign-in. See codex.lisp's header for what app-server is given and
    what is checked.")
  (:export #:codex-backend #:make-codex-backend #:codex-session
           #:+disabled-features+ #:*open-seconds* #:*server-start-seconds* #:*turn-silence-seconds* #:*tool-seconds*
           #:codex-not-isolated #:codex-environment-not-off
           #:codex-mcp-servers-not-off #:codex-mcp-servers-not-off-count))

(cl:defpackage #:praxeon/agent-backend/local
  (:use #:cl)
  (:import-from #:praxeon/agent-backend
                #:agent-backend #:backend-name #:backend-status #:status-state #:status-note
                #:make-status #:open-session #:send-turn #:cancel-session-turn #:session-id
                #:close-session #:session-open-p #:make-turn-result #:backend-vendor #:backend-billed-p
                #:backend-error #:backend-mcp-servers-not-started #:backend-not-installed
                #:backend-not-logged-in #:backend-option-unsupported #:backend-turn-failed
                #:backend-works-offline-p #:session-backend
                #:*status-seconds* #:%get #:%check-server #:%server-client)
  (:import-from #:praxeon/llm #:list-models)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:llm #:praxeon/llm)
                    (#:mcp #:praxeon/mcp)
                    (#:http #:aion/http-client)
                    (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:cnd #:praxeon/conditions)
                    (#:evt #:praxeon/event))
  (:documentation
   "A model on this machine, served by llama.cpp's llama-server, as a PRAXEON/AGENT-BACKEND
    backend (#1546). Praxeon runs the agent's loop itself. See local.lisp's header for where the
    model's settings come from and what is refused.")
  (:export #:*history-budget* #:local-backend #:make-local-backend #:local-backend-provider #:local-session
           #:*max-turns*))

(cl:defpackage #:praxeon/agent-backend/choice
  (:use #:cl)
  (:import-from #:praxeon/agent-backend
                #:agent-backend #:backend-vendor #:backend-billed-p
                #:backend-name #:backend-status #:status-state #:status-version #:status-note
                #:backend-error #:no-backend-ready #:%none-ready-detail)
  (:import-from #:praxeon/agent-backend/claude #:make-claude-backend)
  (:import-from #:praxeon/agent-backend/codex #:make-codex-backend)
  (:import-from #:praxeon/agent-backend/local #:make-local-backend)
  (:local-nicknames (#:evt #:praxeon/event)
                    (#:llm #:praxeon/llm))
  (:documentation
   "Which agent backend an app runs on (#1546): one setting names it, DETECT-BACKENDS reports
    which vendor CLIs are installed and signed in, and CHOOSE-BACKEND tries the backends in the
    framework's order and does not start per-token billing without the user's consent. See
    choice.lisp's header.")
  (:export #:+vendors+ #:+setting-variable+ #:backend-setting #:make-backend-for
           #:invalid-backend-setting #:invalid-backend-setting-setting
           #:detection #:detect-backends #:detection-vendor #:detection-title #:detection-state
           #:detection-version #:detection-sentence #:detection-note #:detection-summary
           #:backend-candidates #:choose-backend #:require-move-consent
           #:billing-consent-required #:billing-consent-required-vendor #:give-billing-consent
           #:vendor-change-consent-required #:vendor-change-consent-required-from
           #:vendor-change-consent-required-to #:give-vendor-change-consent
           #:backend-setup-required #:backend-setup-required-vendor #:backend-setup-required-kind
           #:backend-setup-required-status #:pass-over-backend))
