;;;; packages.lisp --- praxeon/mcp-server: an agent's means served to an MCP host (#1536).

(cl:defpackage #:praxeon/mcp-server
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:actor #:praxeon/actor)
                    (#:link #:praxeon/approval-link))
  (:documentation
   "An MCP server, over stdio, that offers some of an agent's means as tools (#1536).

    An MCP host, such as the Claude Code CLI, starts a program that calls SERVE-STDIO and
    talks to it over its stdin and stdout. The host lists the tools and calls them; praxeon
    runs each call through ACTOR:RUN-GUARDED-CALL, so the rules of a praxeon turn apply to
    calls the host's model makes: confirmation for a means registered with :CONFIRM, the
    refusal of a means that requires the user's intent once untrusted content has been read,
    :ALLOW predicates and per-turn limits.

    Both eras of the protocol are answered, as praxeon/mcp's client speaks them: the current
    revision, 2026-07-28, in which every request carries its version in _meta, and the legacy
    revisions 2025-03-26 to 2025-11-25, which open with `initialize'.

    Only the means the app names are offered. The server writes nothing to its output but
    protocol messages, and logs tool names, durations and outcomes, never arguments or
    results.")
  (:export
   #:server #:make-server #:server-agent #:server-tool-names #:server-untrusted-p
   #:new-turn #:serve #:serve-stdio #:ask-the-app
   #:+protocol-version+ #:+legacy-protocol-versions+))
