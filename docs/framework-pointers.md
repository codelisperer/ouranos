# Framework pointers

The one-line summary of each framework's central convention, moved here from
[`AGENTS.md`](../AGENTS.md). Read it when you first work in a framework you have not touched in
this session.

- **mnemosyne** — queries are data (`(:select … :from … :where (:= …))`); `defschema` +
  `schema-ddl` feed migrations; external input flows `cast → validate → insert!`.
  [`docs/migrations.md`](migrations.md).
- **hyperion** — server-rendered HTMX + Spinneret; Parenscript for JS; generic components
  only; sessions behind a `store` protocol; desktop = out-of-process native webview.
- **hermes** — all app messaging behind one `deliver`/`send` protocol; new channels are new
  backends, not new APIs. Payments is a separate module under the same rule.
- **build** — `sbcl --dynamic-space-size 4096 --script bootstrap.lisp`, then
  `(ql:quickload :NAME)`; per-project `cons.lisp` (`cons build|test|repl`); tests are fiveam.
  New `:depends-on` → update [`docs/dependencies.md`](dependencies.md).
