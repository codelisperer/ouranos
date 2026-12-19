;;;; packages.lisp --- praxeon/agent-backend: agents whose loop runs in another process (#1534)

(cl:defpackage #:praxeon/agent-backend
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:secret #:aion/secret)
                    (#:cnd #:praxeon/conditions)
                    (#:evt #:praxeon/event))
  (:documentation
   "A protocol for agents whose loop runs in another process, such as a vendor's command-line
    agent, beside PRAXEON/LLM's PROVIDER protocol (#1534).

    A PROVIDER returns one completion, and praxeon runs the loop. An AGENT-BACKEND runs the
    whole turn itself: the model, its tool calls and its context. Praxeon opens a session,
    sends a turn's text, and reads back the turn's events and result. The app's own tools
    reach the backend as MCP servers, such as one PRAXEON/MCP-SERVER serves.

    The generic functions are BACKEND-STATUS, OPEN-SESSION, SEND-TURN, CANCEL-SESSION-TURN,
    SESSION-ID and CLOSE-SESSION. A turn's progress is emitted as PRAXEON/EVENT events, and its
    failures are conditions under BACKEND-ERROR.

    The first backend is CLAUDE-BACKEND, which runs the Claude Code CLI with stream-json input
    and output. It runs on an Anthropic API key the app supplies. Using the user's own
    subscription is not available yet.")
  (:export
   ;; the protocol
   #:agent-backend #:backend-name
   #:backend-status #:status #:status-state #:status-version #:status-note
   #:open-session #:send-turn #:cancel-session-turn #:session-id #:close-session
   #:first-ready-backend
   #:turn-result #:turn-result-text #:turn-result-structured #:turn-result-session-id
   #:turn-result-input #:turn-result-output #:turn-result-cache-read #:turn-result-cache-write
   #:turn-result-cost #:turn-result-steps
   ;; conditions
   #:backend-error #:backend-error-backend
   #:backend-not-installed #:backend-not-logged-in
   #:backend-usage-limit #:backend-usage-limit-resets-at #:backend-usage-limit-window
   #:backend-auth-mismatch #:backend-auth-mismatch-expected #:backend-auth-mismatch-actual
   #:backend-option-unsupported #:backend-option-unsupported-option
   #:backend-turn-failed #:backend-turn-failed-reason
   #:no-backend-ready #:no-backend-ready-statuses
   ;; the Claude Code CLI
   #:claude-backend #:make-claude-backend #:claude-session))
