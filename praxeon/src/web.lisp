;;;; web.lisp --- a Clack-based web + REST surface for Praxeon agents.
;;;;
;;;; Any Praxeon client app can serve an agent over HTTP with one call:
;;;;   - GET  /            an HTMX + Bulma chat page (server renders HTML
;;;;                       fragments; HTMX swaps them -- no SPA, no compile-to-JS)
;;;;   - POST /api/message send a message. For HTMX, the message is published to the
;;;;                       conversation's transcript, the turn runs on a background
;;;;                       thread, and the response is empty with an HX-Trigger that
;;;;                       makes the page poll at once; a JSON client (Accept:
;;;;                       application/json) blocks for a synchronous {"reply": ...}.
;;;;   - GET  /api/progress the live-progress poll: the transcript items after the
;;;;                       page's cursor, the cursor moved past them, and the current
;;;;                       "… thinking / → tool" status (OOB). Same praxeon/event data
;;;;                       the CLI status-observer shows.
;;;;   - GET  /api/events  with :transport :sse, the same updates as a Server-Sent Events
;;;;                       stream, and the page reads that instead of polling (#67).
;;;;   - POST /api/cancel  stop the conversation's running turn: the page's Stop button (#1339).
;;;;
;;;; With :SURFACE :SERVICE or :BOTH, the headless JSON surface for a front end built elsewhere
;;;; (#1338), on the same conversations, turn runner and auth:
;;;;   - POST /api/conversations                 the id of the request's conversation
;;;;   - POST /api/conversations/:id/messages    start a turn; answers at once with a cursor
;;;;   - POST /api/conversations/:id/approvals/:approval   answer a question, with :APPROVALS (#1618)
;;;;   - GET  /api/conversations/:id/events      with ?after=N, the items from N as JSON;
;;;;                                             without it, the same as a stream (:transport :sse)
;;;; :SERVICE serves these, POST /api/message and POST /api/cancel, and with grants the session
;;;; routes, and no page. :UI, the default, serves the page and not these.
;;;;
;;;; Polling or a stream. An SSE stream holds a handler thread for as long as the page is
;;;; open. Hunchentoot runs each connection on its own thread, so it can. Woo runs every
;;;; handler on one event-loop thread that must never block, so it cannot, and the native
;;;; :uv server can only with a worker pool, where each open page takes one of its
;;;; workers. START therefore streams on Hunchentoot and polls elsewhere, unless the app
;;;; says otherwise with :TRANSPORT. Both read the same transcript, so a page shows the
;;;; same thing either way.

(cl:defpackage #:praxeon/web
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:evt #:praxeon/event)
                    (#:llm #:praxeon/llm)
                    (#:chan #:hyperion/channel)  ; the per-conversation transcript
                    (#:ceiling #:praxeon/ceiling)  ; grants: the embed surface's auth (#67)
                    (#:ws #:praxeon/web-session)
                    (#:approvals #:praxeon/approvals)  ; asking the user before a tool runs (#1618)
                    ;; Hyperion provides the generic web machinery (extracted
                    ;; from this file); praxeon/web keeps only the agent/chat UI.
                    (#:srv #:hyperion/server)
                    (#:dev #:hyperion/dev)
                    (#:http #:hyperion/http)
                    (#:hjs #:hyperion/js)
                    (#:hh #:hyperion/html)
                    (#:out #:hyperion/output)   ; dev-pretty / prod-compact knob
                    (#:md #:hyperion/markdown)  ; safe Markdown -> HTML for bubbles
                    (#:i18n #:hyperion/i18n)    ; per-request locale (optional dict)
                    (#:assets #:hyperion/assets)
                    (#:sse #:hyperion/sse)
                    (#:router #:hyperion/router)
                    (#:ui #:praxeon/chat-ui)    ; the widget's parts, shared with the embed panel
                    (#:jzon #:com.inuoe.jzon))
  ;; Re-export the pieces that are now pure Hyperion, so consumers (elise) that
  ;; call praxeon/web:stop/default-server/mark-reloaded/unwatch/reload! are unchanged.
  ;; REQUEST-SHUTDOWN comes with SERVE-FOREVER: it is how the thing that blocked is asked to
  ;; stop, so an app that has one and not the other still has to reach past this layer.
  (:import-from #:hyperion/server #:stop #:default-server #:request-shutdown)
  (:import-from #:hyperion/dev #:mark-reloaded #:unwatch #:reload!)
  ;; Parenscript matches its own macros by symbol identity, so these are the real ones.
  (:import-from #:parenscript #:chain #:@ #:create #:new)
  (:export #:start #:serve-forever #:surface-from-arguments #:stop #:request-shutdown
           #:make-app #:default-server #:*default-port*
           #:mark-reloaded
           #:watch #:unwatch #:reload!))

(cl:in-package #:praxeon/web)

(defparameter *default-port* 8080)
(defparameter *poll-interval-ms* 700
  "How often the browser polls /api/progress for live updates.")

(defparameter *stream-interval-ms* 100
  "How often an open /api/events stream looks for new transcript items and a changed status.
The transcript has no blocking wait, so the stream looks; this costs a lock and a comparison,
and nothing is sent unless something changed.")

(defvar *url-prefix* ""
  "The path MAKE-APP's :PREFIX names, bound around each request and each stream. Every URL a
page, a fragment, a stream or the embed loader writes goes through %URL, so an app served under
a prefix writes no URL outside it (#1544).")

(defun %url (path)
  "PATH, an absolute path of this app's, under the app's prefix (*URL-PREFIX*)."
  (concatenate 'string *url-prefix* path))

(defun %prefix-p (prefix)
  "True for the empty string, and for a path of one or more segments of letters, digits, `-',
`_' and `.', each after a `/', with no `/' at the end and no segment that is only dots."
  (and (stringp prefix)
       (or (string= prefix "")
           (and (char= (char prefix 0) #\/)
                (let ((segments (rest (uiop:split-string prefix :separator "/"))))
                  (every (lambda (seg)
                           (and (plusp (length seg))
                                (every (lambda (c) (or (alphanumericp c) (find c "-_.")))
                                       seg)
                                (notevery (lambda (c) (char= c #\.)) seg)
                                (every (lambda (c) (< (char-code c) 128)) seg)))
                         segments))))))

(defun %strip-prefix (env prefix)
  "ENV with PREFIX taken off its :PATH-INFO, or NIL when the path is not under PREFIX. The prefix
alone is the app's root, as is the prefix followed by `/'."
  (let* ((path (or (getf env :path-info) "/"))
         (n (length prefix)))
    (cond ((string= prefix "") env)
          ((string= path prefix) (list* :path-info "/" env))
          ((and (> (length path) n)
                (string= prefix path :end2 n)
                (char= (char path n) #\/))
           (list* :path-info (subseq path n) env))
          (t nil))))

(defun %authority (origin)
  "The host and port of ORIGIN, an Origin header such as \"https://app.example.com:8443\", or NIL
for one that is not http or https."
  (let ((rest (cond ((eql 0 (search "https://" origin)) (subseq origin 8))
                    ((eql 0 (search "http://" origin)) (subseq origin 7)))))
    (and rest (subseq rest 0 (position #\/ rest)))))

(defun %cross-site-p (env)
  "True when ENV is a browser's request from a page of another origin. Sec-Fetch-Site, which a
page cannot set, decides when the browser sends it; otherwise Origin must name this request's
Host. A request with neither, which no current browser sends for a POST, is from a program, not a
page."
  (let ((site (http:request-header env "sec-fetch-site"))
        (origin (http:request-header env "origin")))
    (cond (site (not (string-equal site "same-origin")))
          (origin (let ((authority (%authority origin))
                        (host (http:request-header env "host")))
                    (not (and authority host (string-equal authority host)))))
          (t nil))))

(defun %refused-cross-site-p (env)
  "Is ENV a write that a page of another origin made with this app's cookie alone? Such a request
is refused (403), because a browser sends the app's session cookie with a form any site posts
here, and the cookie may be all that names the user's conversation. A request that is not a
write (GET, HEAD, OPTIONS) is not refused, and neither is one carrying an `Authorization: Grant'
or `Authorization: Session' credential, which a browser never adds by itself: the embed surface's
loader sends those from the host's page, which is often on another origin."
  (and (not (member (getf env :request-method) '(:get :head :options)))
       (null (%authorization env "Grant"))
       (null (%authorization env "Session"))
       (%cross-site-p env)))

(defun %cross-site-refusal ()
  (list 403 '(:content-type "text/plain; charset=utf-8")
        (list "Forbidden: a request from another site.")))

(defparameter +prefixed-frame-policy+ "frame-ancestors 'self'; base-uri 'self'; object-src 'none'"
  "The Content-Security-Policy of an app served under a prefix: hyperion/security-headers'
default, with frame-ancestors allowing this origin instead of none.")

(defun %frameable-by-this-origin (response)
  "RESPONSE with X-Frame-Options SAMEORIGIN and +PREFIXED-FRAME-POLICY+, unless it set either
itself. hyperion/server sends X-Frame-Options DENY and frame-ancestors 'none' on every response
by default and does not replace a header a response sets, so these let the host's own pages
show the app in an iframe, and no other site's. A response that is not a status, headers and body
list, such as a stream, is returned as it is."
  (flet ((has (headers key) (loop for (k nil) on headers by #'cddr thereis (eq k key))))
    (if (and (consp response) (= (length response) 3) (listp (second response)))
        (destructuring-bind (status headers body) response
          (list status
                (append headers
                        (unless (has headers :x-frame-options)
                          (list :x-frame-options "SAMEORIGIN"))
                        (unless (has headers :content-security-policy)
                          (list :content-security-policy +prefixed-frame-policy+)))
                body))
        response)))

(defparameter *stream-check-seconds* 5
  "How often an open /api/events stream checks that its session is still open, and ends when it
is not.")

;;; Dev hot-reload (*reload-epoch*/mark-reloaded) and backend selection
;;; (default-server) now come from Hyperion (hyperion/dev, hyperion/server) and
;;; are re-exported via the package's :import-from above. A :dev page polls
;;; /api/reload-epoch and reloads itself when the epoch changes.

;;; --------------------------------------------------------------------------
;;; The CONVERSATION: the persistent context an agent deliberates over.
;;;
;;; Two identities, deliberately distinct, and named apart because both are in
;;; scope in this file:
;;;
;;;   conversation id -- the PERSISTENT context: the transcript, its accumulated
;;;                      token cost, and (later) whatever Kairos remembers of it.
;;;                      It outlives any browser, and it is the thing worth
;;;                      persisting. Praxeon's concern; see src/context.lisp.
;;;   session id      -- expressly a WEB APP session: one browser's attachment to
;;;                      a conversation, carried in a cookie. Transient by nature.
;;;                      hyperion/session's concern, not this file's.
;;;
;;; The relation is therefore MANY sessions to ONE conversation -- N browsers
;;; watching the same context, which is what makes per-viewer rendering (each
;;; viewer's own locale) a coherent idea rather than a contradiction.
;;;
;;; MAKE-APP keeps one conversation per KEY. The key comes from the app's
;;; :CONVERSATION-KEY function, which reads it from the request -- normally the
;;; signed-in principal. Without that function there is one conversation, shared
;;; by every browser, as before (#67).
;;;
;;; Each conversation publishes its transcript to a hyperion/channel, and every
;;; reader keeps its own index into it: the page carries it in a hidden field
;;; that each poll sends and each poll response moves on. So two tabs on one
;;; conversation both see every item. The mailbox this replaced gave each bubble
;;; to whichever poll arrived first. Per-viewer state such as a locale is #96.
;;; --------------------------------------------------------------------------
(defun %default-responder (agent message locale)
  "The default turn: the raw agent loop, ignoring LOCALE. A responder is
(agent message locale) -> reply string; LOCALE is the resolved request locale (NIL
when the app has no dictionary) so a client can localize the turn -- e.g. Elise's
translator agent, or a locale-aware guardrail. Overridable via :responder."
  (declare (ignore locale))
  (actor:run-turn agent message))

(defstruct conversation
  (key nil)                         ; what :CONVERSATION-KEY returned for it; NIL when shared
  (agent nil)
  (agent-name "Praxeon")
  (responder #'%default-responder)  ; (agent message locale) -> reply; client-overridable
  ;; MAKE-APP's :TRUSTED-REPLIES. NIL renders the agent's replies as untrusted text: no image is
  ;; fetched and no link is followed (#1119).
  (trusted-replies nil)
  ;; Whether the reply is shown while the model writes it (#1339): MAKE-APP's :STREAM-TEXT,
  ;; resolved to T or NIL.
  (stream-text nil)
  ;; MAKE-APP's :RENDER-ITEM: a function of the agent's name and a transcript item that returns
  ;; the item's HTML, or NIL for the default (#1340). NIL here means no renderer.
  (render-item nil)
  ;; The running turn, set while it holds the turn lock: its id, and the handle POST /api/cancel
  ;; calls `praxeon/actor:cancel-turn' on. Both NIL between turns.
  (running nil)
  (cancel nil)
  ;; The reply as the model writes it (#1339): the text of the running turn's current model call,
  ;; and the step that call is. NIL when nothing is being written. Kept here and not published to
  ;; the transcript, so a long reply does not become hundreds of items.
  (draft nil)
  (draft-step nil)
  (turn-lock (sb-thread:make-mutex :name "praxeon-web-turn"))  ; serialize turns
  (state-lock (sb-thread:make-mutex :name "praxeon-web-state"))
  (events (chan:make-channel))                                  ; the transcript, as items
  (status "")                                                   ; latest status line
  (tokens 0)                                                    ; cumulative conversation cost
  (turn-tokens 0)                                               ; the last turn's cost
  (turns 0)                                                     ; turn ids given out so far
  ;; Which conversation a page's cursor belongs to. A key's conversation can expire and be
  ;; replaced, and an index into the old transcript means nothing in the new one.
  (epoch (aion/random:random-hex 64))
  ;; With grants: the capabilities and caps the agent was made from (%GRANT-TERMS), and how to
  ;; make the principal's agent from another grant.
  (built-with nil)
  (rebuild nil)
  ;; With MAKE-APP's :APPROVALS, the desk that asks this conversation's user before a means
  ;; registered with :CONFIRM runs (#1618); otherwise NIL.
  (desk nil)
  ;; Whether the history the agent started with had, or may have had, content from outside the
  ;; conversation. Kept only with a desk, whose cards say so.
  (started-untrusted nil)
  ;; How many /api/events streams are reading this conversation. One that is being read is not
  ;; idle, though no request reaches it while the stream stays open.
  (streams 0)
  ;; When its last turn ended, by CLOCK, or NIL before the first ends. A conversation's idle time
  ;; counts from this or from its last request, whichever is later, so the reply to a turn that
  ;; ran longer than the idle limit is still there when the page next asks for it.
  (ended-at nil)
  (clock #'get-universal-time))

(defun %next-turn (conv)
  "A new turn id for CONV: 1 for its first turn, then 2, and so on."
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (incf (conversation-turns conv))))

(defun %set-status (conv text)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (setf (conversation-status conv) text)))

(defun %get-status (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (conversation-status conv)))

(defun %add-tokens (conv n turn-total)
  "Add N to the cumulative conversation cost; record TURN-TOTAL as this turn's cost."
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (incf (conversation-tokens conv) n)
    (setf (conversation-turn-tokens conv) turn-total)))

(defun %get-tokens (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (conversation-tokens conv)))

(defun %get-turn-tokens (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (conversation-turn-tokens conv)))

(defun %add-draft (conv text step)
  "Add TEXT, a piece of the reply the model is writing in STEP, to CONV's draft. A piece from a new
step starts the draft again, because the step before it ended in a tool call and its text was not
the reply."
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (let ((draft (conversation-draft conv)))
      (when (or (null draft) (not (eql step (conversation-draft-step conv))))
        (setf draft (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)
              (conversation-draft conv) draft
              (conversation-draft-step conv) step))
      (loop for c across text do (vector-push-extend c draft)))))

(defun %draft-and-running (conv)
  "(values DRAFT RUNNING): a copy of CONV's draft, or NIL, and whether a turn is running, read
together. A draft exists only while its turn runs, so an update built from one read never shows a
draft with the Stop button hidden."
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (let ((draft (conversation-draft conv)))
      (values (and draft (plusp (length draft)) (coerce draft 'simple-string))
              (and (conversation-running conv) t)))))

(defun %draft-length (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (let ((draft (conversation-draft conv)))
      (if draft (length draft) 0))))

(defun %running-p (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (and (conversation-running conv) t)))

(defun %cancel-running (conv)
  "Cancel CONV's running turn, if one is running. Returns T when there was one."
  (multiple-value-bind (cancel turn)
      (sb-thread:with-mutex ((conversation-state-lock conv))
        (values (conversation-cancel conv) (conversation-running conv)))
    (when cancel
      (actor:cancel-turn cancel)
      ;; After the cancel, so a turn whose question is declined by this does not go on to another
      ;; model call.
      (when (conversation-desk conv) (approvals:stop-turn (conversation-desk conv) turn))
      t)))

;;; --------------------------------------------------------------------------
;;; The transcript. A conversation publishes what a viewer sees to its channel as
;;; data, and whoever reads the channel renders it, so the HTML poll here and an
;;; SSE or JSON reader later read the same items. An item is a plist:
;;;
;;;   (:kind :user :turn N :text TEXT)                          a message from the viewer
;;;   (:kind :assistant :turn N :text TEXT)                     the reply, as shown
;;;   (:kind :turn-ended :turn N :outcome :ok)                  the turn finished
;;;   (:kind :turn-ended :turn N :outcome :error :message TEXT) the turn signalled an error
;;;   (:kind :turn-ended :turn N :outcome :cancelled)           the viewer stopped the turn
;;;                                                             (POST /api/cancel), and no reply
;;;                                                             item was published for it
;;;   (:kind :turn-ended :turn N :outcome :halted :message TEXT) a stage of the agent's halted the
;;;                                                             turn, TEXT is its reason, and no
;;;                                                             reply item was published for it
;;;   (:kind :approval :turn N :id ID ...)                      a tool call waits for the viewer's
;;;                                                             answer (praxeon/approvals, #1618)
;;;   (:kind :approval-answered :turn N :id ID :allowed BOOLEAN :choice C :reason R)
;;;
;;; N is the turn the item belongs to, numbered from 1 in each conversation. Every turn
;;; ends with exactly one :TURN-ENDED item, so a reader can tell that a turn is over
;;; without inferring it from the status line, and which turn it was: with two tabs on
;;; one conversation, a second message can be published while the first turn still runs.
;;; The reply and the :TURN-ENDED item are published while the turn holds the turn lock,
;;; so a turn's items come before the next turn's reply.
;;; --------------------------------------------------------------------------
(defun %publish (conv item)
  "Append ITEM to CONV's transcript; return the index just past it."
  (chan:publish (conversation-events conv) item))

(defun %items-since (conv index)
  "Return (values ITEMS NEXT): CONV's transcript items at or after INDEX, and the index just past
them. A negative INDEX reads from the oldest item still held. A reader whose INDEX has left the
channel's window (more than `hyperion/channel:*default-capacity*' items behind) is moved to the
oldest item still held, so a tab that was away that long shows what is left and carries on."
  (handler-bind ((chan:cursor-behind-window
                   (lambda (c) (declare (ignore c)) (invoke-restart 'chan:resync))))
    (chan:since (conversation-events conv) index)))

;;; --------------------------------------------------------------------------
;;; HTML (Spinneret -- Hiccup for CL). Override %PAGE for a domain-specific UI.
;;; --------------------------------------------------------------------------
;;; The hot-reload poller is now hyperion/js:dev-reload-js (Parenscript, generated
;;; per-request; see the :dev branch of %PAGE). It was praxeon's *dev-reload-js*.

(defun %agent-model-label (agent)
  "A provider-neutral \"model · vendor\" label for AGENT, or NIL. The vendor is the
provider's class name; the model id comes from llm:model-of -- so this reads only
the neutral protocol and works for any provider."
  (let ((provider (and agent (actor:agent-provider agent))))
    (when provider
      (let ((model (llm:model-of provider))
            (vendor (string-downcase (symbol-name (class-name (class-of provider))))))
        (format nil "~@[~A · ~]~A" model vendor)))))

(defun %resolve-content (content locale)
  "Content passed to the page is either a plain string (used as-is) or a function
of the request LOCALE -- (locale -> string) -- so an app can localize the title,
intro, and footer without this layer knowing its dictionary. NIL stays NIL."
  (cond ((functionp content) (funcall content locale))
        (t content)))

(defun %negotiate-locale (env dictionary)
  "Resolve the request locale against an app-supplied DICTIONARY, and decide whether
to persist an explicit choice. Returns (values LOCALE SET-COOKIE-or-NIL). Without a
DICTIONARY the app isn't localized: (values NIL NIL) and content strings pass
through unchanged. Mirrors a consuming app's web layer -- ?lang= > cookie >
Accept-Language > default; an explicit ?lang= is written back to the lang cookie, whose
Path is the app's prefix, or / for an app with none."
  (if dictionary
      (let* ((param (http:query-param env "lang"))
             ;; Call the low-level NEGOTIATE-LOCALE directly (?lang= > cookie >
             ;; Accept-Language > default): this web layer manages the lang cookie
             ;; itself, so it does not use the higher-level RESOLVE-LOCALE, whose
             ;; store/read-locale protocol reads the cookie for you (and whose lambda
             ;; list -- (source store request &key param) -- no longer takes :cookie).
             (locale (or (i18n:negotiate-locale
                          (i18n:supported-locales dictionary)
                          :param param
                          :cookie (http:cookie env "lang")
                          :accept-language (http:request-header env "accept-language"))
                         (i18n:default-locale dictionary))))
        ;; An app under a prefix keeps its language to its own paths, so a choice made in it
        ;; does not change the language of the host app or of an app under another prefix.
        (values locale (and param (i18n:lang-cookie locale :path (if (string= *url-prefix* "")
                                                                         "/"
                                                                         *url-prefix*)))))
      (values nil nil)))

(defun %lang-switcher (locale locales)
  "A tiny inline language switcher (`EN · ES`) when more than one locale is on
offer; the current one is bold, the others link to /?lang=xx. Nothing when an app
is single-language (LOCALES is NIL or a singleton)."
  (when (and locale (cdr locales))
    (spinneret:with-html
      (:p :class "is-size-7 mt-1"
        (dolist (loc locales)
          (let ((label (string-upcase (symbol-name loc))))
            (if (eq loc locale)
                (:span :class "has-text-weight-bold mr-2" label)
                (:a :class "mr-2"
                    :href (%url (format nil "/?lang=~(~A~)" (symbol-name loc))) label))))))))

(defun %transport-html (events-url ticket-url)
  "The element that keeps the transcript up to date: with EVENTS-URL, #px-events, which
CHAT-UI:EVENTS-JS opens a stream from (asking TICKET-URL for a ticket first, when given);
without it, the poller."
  (spinneret:with-html-string
    (if events-url
        (:div :id "px-events" :data-px-events events-url :data-px-ticket ticket-url)
        (:div :hx-get (%url "/api/progress")
              :hx-trigger (format nil "~A, px-poll from:body"
                                  (hh:trigger-string (list :every-ms *poll-interval-ms*)))
              :hx-include "#px-cursor" :hx-sync "this:queue last"
              :hx-target "#chat" :hx-swap (hh:swap-string :before-end)))))

(defun %page (title intro footer &optional dev model chat-html theme-css
                                           locale locales gate (cursor "0")
                                           events-url ticket-url)
  "The chat page: a full-height chat window -- fixed header, a transcript that
scrolls and auto-sticks to the bottom, and an input bar pinned at the bottom with
an auto-growing multiline box (Enter sends, Shift+Enter for a newline). Bulma-
styled, HTMX-driven, live progress via a small poller. INTRO shows atop the
transcript; FOOTER (a disclaimer / crisis resources) and MODEL (which model is
answering) show in the footer bar. When DEV, embed the hot-reload poller (see
*RELOAD-EPOCH*). CHAT-HTML is pre-rendered bubbles injected into #chat so a reload
restores the transcript, and CURSOR is the index of the first transcript item they do not
include, which the first poll sends. With EVENTS-URL the page reads its updates from that
Server-Sent Events stream instead of polling (CHAT-UI:EVENTS-JS), and with TICKET-URL it asks there for
a ticket before each stream. THEME-CSS is an app-supplied CSS string appended after
the base stylesheet -- the app's hook to recolor .px-user/.px-assistant etc."
  (spinneret:with-html-string
    (:doctype)
    (:html
     (:head
      (:meta :charset "utf-8")
      (:meta :name "viewport" :content "width=device-width, initial-scale=1")
      (:title title)
      ;; Vendored and embedded in the image (pre-publication issue 123). This is FRAMEWORK code, not an
      ;; example: every app built on praxeon/web inherited the CDN fetch, so the fix
      ;; matters more here than anywhere else it appeared.
      (:link :rel "stylesheet" :href (%url (assets:url :bulma)))
      (:script :src (%url (assets:url :htmx)))
      ;; (:raw ...) is REQUIRED: Spinneret escapes tag content, and entities inside
      ;; <style>/<script> are NOT decoded by the browser -- escaping would break them.
      (:style (:raw ui:*chat-css*))
      (when theme-css (:style (:raw theme-css))))   ; app theme overrides the base
     (:body
      ;; header: title + which model is answering
      (:div :class "px-head"
        (:h1 :class "title is-4" title)
        (when intro (:p :class "is-size-6 has-text-grey mb-1" intro))  ; fixed description
        (:p :class "is-size-7"
            (when model (:span :class "has-text-info has-text-weight-medium"
                               (format nil "🤖 ~A  " model)))
            (:span :id "tokens" :class "has-text-grey-light"))  ; per-turn + conversation cost (OOB)
        (%lang-switcher locale locales))                        ; EN · ES, when localized
      ;; transcript -- scrolls; CHAT-JS keeps it pinned to the bottom
      (:div :id "chat" :class "content"
        (when chat-html (:raw chat-html))    ; rehydrate prior transcript
        (:div :id "px-draft" :class "px-draft"))  ; the reply being written (#1339)
      ;; fixed bottom bar: status, the poller, the multiline input, the footer note
      (:div :class "px-foot"
        (:div :id "status" :class "has-text-grey is-italic is-size-7")
        ;; hx-trigger / hx-swap via Hyperion's typed HTMX vocabulary: the poll
        ;; interval is a real Duration (":every-ms N" -> "every Nms"), the swap a
        ;; checked Swap (:before-end -> "beforeend") -- no hand-rolled strings.
        ;; The poll also runs at once on `px-poll', which POST /api/message asks for
        ;; through HX-Trigger, so the user's own message appears without waiting for
        ;; the interval. `queue last' keeps that poll and the timed one from running
        ;; together: both would send the same cursor and append the same items twice.
        (:raw (%cursor-input cursor))
        (:raw (%transport-html events-url ticket-url))
        (:raw (ui:composer :action (%url "/api/message") :cancel-action (%url "/api/cancel")))
        (when footer
          (:p :class "has-text-grey-dark is-size-7 mt-2" footer)))
      ;; the acknowledgment gate (modal, active by default) -- shown until accepted
      (when gate (:raw (ui:gate-modal gate)))
      ;; scripts at end of body so #chat / #msg exist when they run
      (:script (:raw (ui:chat-js)))
      (when events-url (:script (:raw (ui:events-js))))
      (when dev (:script :type "text/javascript" (:raw (hjs:dev-reload-js))))))))

(defun %embed-panel (title footer theme-css gate origins events-url ticket-url)
  "The embed panel (GET /embed/panel): the chat in a frame on another site's page, served
without a session. The composer is disabled, and the element that keeps the transcript up to
date waits in the <template> #px-live, because both need a session, which the panel gets from
its host (CHAT-UI:EMBED-PANEL-JS). ORIGINS, the origins allowed to frame it, are where it takes
a grant from. The cursor starts at 0, so the first update brings the whole transcript."
  (spinneret:with-html-string
    (:doctype)
    (:html
     (:head
      (:meta :charset "utf-8")
      (:meta :name "viewport" :content "width=device-width, initial-scale=1")
      (:title title)
      (:link :rel "stylesheet" :href (%url (assets:url :bulma)))
      (:script :src (%url (assets:url :htmx)))
      (:style (:raw ui:*chat-css*))
      (when theme-css (:style (:raw theme-css))))
     (:body
      (:div :id "px-embed" :hidden t
            :data-px-origins (jzon:stringify (coerce origins 'vector))
            :data-px-session (%url "/embed/session"))
      (:div :class "px-head"
        (:h1 :class "title is-5" title)
        (:p :class "is-size-7" (:span :id "tokens" :class "has-text-grey-light")))
      (:div :id "chat" :class "content"
        (:div :id "px-draft" :class "px-draft"))
      (:div :class "px-foot"
        (:div :id "status" :class "has-text-grey is-italic is-size-7")
        (:raw (%cursor-input "0"))
        (:template :id "px-live" (:raw (%transport-html events-url ticket-url)))
        (:raw (ui:composer :disabled t :action (%url "/api/message")
                           :cancel-action (%url "/api/cancel")))
        (when footer
          (:p :class "has-text-grey-dark is-size-7 mt-2" footer)))
      (when gate (:raw (ui:gate-modal gate)))
      (:script (:raw (ui:chat-js)))
      (when events-url (:script (:raw (ui:events-js))))
      (:script (:raw (ui:embed-panel-js)))))))

(defun %embed-origin-p (origin)
  "True when ORIGIN is an origin as a browser writes one: http:// or https://, then a host of
lowercase letters, digits, dots and hyphens, then an optional port, and nothing else."
  (let ((rest (cond ((not (stringp origin)) nil)
                    ((eql 0 (search "https://" origin)) (subseq origin 8))
                    ((eql 0 (search "http://" origin)) (subseq origin 7)))))
    (when rest
      (let* ((colon (position #\: rest))
             (host (subseq rest 0 colon))
             (port (and colon (subseq rest (1+ colon)))))
        (and (plusp (length host))
             (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (find c ".-"))) host)
             (or (null colon)
                 (and (<= 1 (length port) 5) (every #'digit-char-p port))))))))

(defun %embed-csp (origins)
  "The panel's Content-Security-Policy: the default's, with frame-ancestors naming ORIGINS."
  (format nil "frame-ancestors ~{~A~^ ~}; base-uri 'self'; object-src 'none'" origins))

(defun %text-of (content)
  "The text of a neutral message CONTENT, a string or a parts list."
  (if (stringp content)
      content
      (with-output-to-string (s)
        (dolist (part content)
          (when (eq (getf part :type) :text)
            (write-string (getf part :text) s))))))

(defun %history-items (agent)
  "AGENT's conversation as transcript items: the user's messages and the assistant's replies,
without the tool calls and results between them, or what the model wrote beside a call, which the page
did not show as a reply when the turn ran (#1667). A reply that was shown as something other than what
the history has (`praxeon/actor:note-shown-reply') is given as it was shown. A new conversation starts its channel with
these, so an agent that arrives with a history shows it. Each user message starts a turn,
numbered from 1; a reply before the first user message is turn 0."
  (when agent
    (let ((turn 0))
      (loop for m in (actor:agent-history agent)
            for role = (llm:role m)
            for content = (llm:content m)
            ;; a real user turn is a plain string; tool-result messages are parts lists
            append (cond ((and (string= role "user") (stringp content))
                          (list (list :kind :user :turn (incf turn) :text content)))
                         ((string= role "assistant")
                          (let ((text (cond ((getf m :shown))
                                            ((and (listp content)
                                                  (some (lambda (p) (eq :tool-use (getf p :type))) content))
                                             "")
                                            (t (%text-of content)))))
                            (when (plusp (length text))
                              (list (list :kind :assistant :turn turn :text text))))))))))

(defun %item-html (conv item)
  "ITEM as the chat page shows it: what CONV's renderer returns for it, or, when there is none or
it returns NIL, the default (%DEFAULT-ITEM-HTML). The renderer gets a copy of the item, so it
cannot change the transcript (#1340)."
  (let* ((render (conversation-render-item conv))
         (html (and render (funcall render (conversation-agent-name conv) (copy-list item)))))
    (cond ((null html) (%default-item-html conv item))
          ((stringp html) html)
          (t (error "praxeon/web: the :RENDER-ITEM function returned ~S for a ~S item; it must return a string of HTML, or NIL for the default."
                    (type-of html) (getf item :kind))))))

(defun %default-item-html (conv item)
  "ITEM as the chat page shows it with no renderer. A turn that ended normally shows nothing,
because its reply is an item of its own. One that ended in an error shows the error in the agent's
bubble, as the page did before items existed."
  (ecase (getf item :kind)
    (:user (ui:user-bubble (getf item :text)))
    (:assistant (%assistant-html conv (getf item :text)))
    (:turn-ended (case (getf item :outcome)
                   (:error (%assistant-html conv (format nil "error: ~A" (getf item :message))))
                   (:halted (%assistant-html conv (getf item :message)))
                   (:cancelled (%stopped-html))
                   (t "")))))

(defun %stopped-html ()
  "What the page shows for a turn the viewer stopped."
  (spinneret:with-html-string
    (:p :class "has-text-grey is-italic is-size-7 px-stopped" "Stopped.")))

(defun %draft-html (conv draft)
  "The #px-draft element: the reply the model is writing, in the agent's bubble and rendered as a
reply is (%ASSISTANT-HTML), or empty when nothing is being written. The page keeps one at the end
of #chat. Each update deletes it out of band and appends the new one after the new items
(%PROGRESS-FRAGMENT), so it stays last."
  (spinneret:with-html-string
    (:div :id "px-draft" :class "px-draft"
      (when draft (:raw (%assistant-html conv draft))))))

(defun %draft-delete-oob ()
  "An out-of-band swap that deletes the page's #px-draft. htmx makes out-of-band swaps before it
appends the rest of a response, so a response that starts with this and ends with a new #px-draft
leaves exactly one, after the new items."
  (spinneret:with-html-string
    (:div :id "px-draft" :hx-swap-oob "delete")))

(defun %assistant-html (conv text)
  "TEXT in CONV's agent's bubble: as untrusted text unless the app was made with
:TRUSTED-REPLIES T (#1119)."
  (apply #'ui:assistant-bubble (conversation-agent-name conv) text (%reply-options conv)))

(defun %reply-options (conv)
  "The :IMAGES and :LINKS a reply of CONV is rendered with: none, for the defaults, which are for
untrusted text, unless the app was made with :TRUSTED-REPLIES T (#1119)."
  (and (conversation-trusted-replies conv) '(:images t :links t)))

(defun %items-html (conv items)
  (with-output-to-string (s)
    (dolist (item items) (write-string (%item-html conv item) s))))

(defun %cursor-value (conv index)
  "The cursor a page holds for CONV: its epoch and INDEX, the first transcript item the page has
not shown, as \"EPOCH:INDEX\"."
  (format nil "~A:~D" (conversation-epoch conv) index))

(defun %cursor-input (value &optional oob)
  "The hidden field the poll sends as `after', holding VALUE (%CURSOR-VALUE). A poll response
replaces it out of band (OOB true) with the cursor past what it returned."
  (spinneret:with-html-string
    (:input :type "hidden" :id "px-cursor" :name "after" :value value
            :hx-swap-oob (when oob (hh:oob)))))

(defun %status-oob (status)
  "An out-of-band swap that replaces #status -- how the poll updates the status
line without disturbing the appended chat bubbles."
  (spinneret:with-html-string
    (:div :id "status" :class "has-text-grey is-italic is-size-7"
          :hx-swap-oob (hh:oob)
          (when (plusp (length status)) status))))

(defun %tokens-oob (turn total)
  "An OOB swap for #tokens -- this turn's cost and TOTAL, the conversation's
cumulative cost (empty until >0). Both are token COUNTS, not a conversation:
making the scarce resource visible is economic calculation over means. (The
total resets if the server is rebuilt, e.g. a dev reload.)"
  (spinneret:with-html-string
    (:span :id "tokens" :class "has-text-grey-light" :hx-swap-oob (hh:oob)
           (when (plusp total)
             (format nil "· ~:D this turn · ~:D total" turn total)))))

;;; --------------------------------------------------------------------------
;;; The progress observer: praxeon/event -> conversation state (status + bubbles)
;;; --------------------------------------------------------------------------
(defun %arg-summary (args)
  "A short one-line rendering of tool ARGS (a hash-table) -- a \"query\" if present,
else the first value -- for a precise status like `-> web-search: \"…\"`."
  (when (hash-table-p args)
    (let ((v (or (gethash "query" args)
                 (block first
                   (maphash (lambda (k val) (declare (ignore k)) (return-from first val))
                            args)
                   nil))))
      (when v
        (let ((s (princ-to-string v)))
          (if (> (length s) 64) (concatenate 'string (subseq s 0 64) "…") s))))))

(defun %progress-observer (conv)
  "An observer (for praxeon/event) that records a *precise* transient status into
CONV as the model works, plus the running token cost (the scarce resource).
Statuses are made **sticky** across the poll interval: a tool call keeps showing
`→ tool: query` during the call, and the *following* deliberation shows
`reviewing <tool> results…` (a long window) -- so a fast tool call is still
visible even if its own window slips between polls. The reply item comes from
the responder's return value (see %TURN), not the :answer event, so a client's
post-processing (Elise's crisis guardrail) is reflected."
  (let ((last-tool nil)   ; most recent tool used this turn, for the review status
        (turn-sum 0))     ; running token total for this turn
    (lambda (event)
      (case (evt:event-type event)
        ;; The reply as the model writes it, when the app shows it (#1339).
        (:text-delta
         (when (conversation-stream-text conv)
           (%add-draft conv (or (evt:event-get event :text) "") (evt:event-get event :step))))
        (:deliberating
         (%set-status conv (if last-tool
                               (format nil "reviewing ~A results…" last-tool)
                               "thinking…")))
        (:tool-call
         (let ((name (evt:event-get event :name))
               ;; The model wrote the arguments, and the agent's stages have not seen them (#1667).
               (detail (and (not (actor:reply-held-back-p))
                            (%arg-summary (evt:event-get event :arguments)))))
           (setf last-tool name)
           (%set-status conv (if detail
                                 (format nil "→ ~A: ~A" name detail)
                                 (format nil "→ using ~A" name)))))
        ;; :tool-result -- leave the `→ tool` status up (the next :deliberating
        ;; switches it to `reviewing …`); a bare "reading…" would be microseconds.
        ;; ALL FOUR COUNTS (part of #161). The display is a token count, not a price, so a
        ;; token the model processed counts whether or not it came from the prompt cache.
        ;; Anthropic reports cached input separately from `input_tokens', so summing only
        ;; :input and :output showed a turn served mostly from the cache as nearly free.
        ;; A count the provider did not report adds nothing, as before.
        (:usage
         (let ((n (+ (or (evt:event-get event :input) 0)
                     (or (evt:event-get event :output) 0)
                     (or (evt:event-get event :cache-read) 0)
                     (or (evt:event-get event :cache-write) 0))))
           (incf turn-sum n)
           (%add-tokens conv n turn-sum)))))))

(defun %shown-reply (reply)
  "REPLY as the page shows it. A blank reply (a translator handoff that came back empty, or a
model that returned no text) would look like \"thinking… then nothing\", so it is shown as a
note instead."
  (if (or (not (stringp reply))
          (zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return) reply))))
      "*(no response — the model returned no text)*"
      reply))

(defun %publish-message (conv message)
  "Give MESSAGE a new turn id, publish it to CONV's transcript, and return the id, and as a second
value the index just past the message."
  (let ((turn (%next-turn conv)))
    (values turn (%publish conv (list :kind :user :turn turn :text message)))))

(defun %grant-terms (grant)
  "What of GRANT an agent is built from: its capabilities, as a sorted list, and its token and
call caps. Two grants with the same terms make the same agent."
  (list (sort (copy-list (ceiling:grant-capabilities grant)) #'string<)
        (ceiling:grant-token-cap grant)
        (ceiling:grant-call-cap grant)))

(defun %apply-grant (conv grant)
  "When GRANT's terms differ from those CONV's agent was made from, make the agent again from
GRANT and move the conversation onto it (`praxeon/actor:move-conversation'), so a grant with fewer
capabilities or a lower cap takes effect at the next turn. Caller holds CONV's turn lock.

Signals `praxeon/ceiling:grant-invalid' when GRANT has expired by CONV's clock, which happens to
a turn that waited behind another for longer than the grant had left. The turn then ends in that
error, and runs on no agent, neither one made from the expired grant nor the one already there."
  (when (and grant (<= (ceiling:grant-expires-at grant) (funcall (conversation-clock conv))))
    (error 'ceiling:grant-invalid :reason "the session's grant has expired"))
  (when (and grant (conversation-rebuild conv))
    (let ((terms (%grant-terms grant)))
      (unless (equal terms (conversation-built-with conv))
        (let ((agent (funcall (conversation-rebuild conv) grant)))
          ;; The new agent may delegate to other agents than the ones whose content is in here.
          ;; One of those may have been made with a history too. The new agent's own is not looked
          ;; at, because CONV's replaces it.
          (when (and (conversation-desk conv)
                     (or (%conversation-untrusted-p conv)
                         (%started-untrusted-p
                          (set-difference (actor:agent-delegates agent)
                                          (actor:agent-delegates (conversation-agent conv))))))
            (setf (conversation-started-untrusted conv) t))
          (actor:move-conversation (conversation-agent conv) agent)
          (setf (conversation-agent conv) agent
                (conversation-built-with conv) terms))))))

(defun %started-untrusted-p (agents)
  "Whether the history that one of AGENTS was made with has content from outside the conversation, or
may have. Only a recorded :CONVERSATION-TAINT of :CLEAN says that a
history has none, whoever wrote its messages, and a call in it whose result may be untrusted outweighs
that."
  (flet ((untrusted-p (agent)
           (let ((history (actor:agent-history agent)))
             (and history
                  (or (not (eq :clean (actor:agent-conversation-taint agent)))
                      (funcall (actor:untrusted-window-predicate agent) history))))))
    (and (some #'untrusted-p agents) t)))

(defun %conversation-untrusted-p (conv)
  "Whether content from outside CONV has entered it, in any turn, for its cards to say. The agent
records that when a call returns such content, whatever its taint scope, so a call that is waiting, or
that was not run, does not count. An agent it can delegate to counts too, because its answers come
back here. For that one :DELEGATED does not: it says only that an agent of CONV wrote its task."
  (let ((agent (conversation-agent conv)))
    (or (conversation-started-untrusted conv)
        (eq :delegated (actor:agent-conversation-taint agent))
        (and (some (lambda (a) (eq :untrusted (actor:agent-conversation-taint a)))
                   (cons agent (actor:agent-delegates agent)))
             t))))

(defun %turn (conv message locale &key turn grant)
  "Run one turn of CONV on this thread and publish how it went: the reply as shown and then a
:TURN-ENDED item. TURN is the id %PUBLISH-MESSAGE gave MESSAGE when the caller published it;
without it, MESSAGE is published here. GRANT is the grant of the session that sent MESSAGE, when
the app takes grants; the turn runs on an agent made from it (%APPLY-GRANT). Returns
(values REPLY NIL), (values NIL ERROR) when the responder signalled ERROR, (values NIL NIL
:CANCELLED) when the turn was stopped, or (values NIL NIL :HALTED REASON) when a stage halted it, which
the responder says with RUN-TURN's values, NIL, :HALTED and the reason.

When the reader is shown something other than what the agent's history then says, the history records
what was shown (`praxeon/actor:note-shown-reply'), for a conversation opened from it later.

Turns are serialized by CONV's turn lock, which is held until the turn's last item is published
and its status line cleared, so a turn queued behind this one neither has its status cleared by
this one nor publishes its reply first. Turns run in the order they take the lock, which is not
always the order their messages were published in, because an SBCL mutex is not first-come,
first-served. TURN says which message each item belongs to; it does not say which turn ran
first. The progress observer records the status, the token count and the draft reply while the
turn runs.

STOPPING A TURN (#1339). Once the turn holds the lock, CONV records it as running with a new
`praxeon/actor:turn-cancel', which POST /api/cancel cancels. The responder is called with
`praxeon/actor:*turn-cancel*' bound to it, which RUN-TURN uses when it is not given :CANCEL, so the
default responder and a custom one that calls RUN-TURN both stop. A turn that was cancelled and
returned no reply, or signalled, ends with :OUTCOME :CANCELLED and no reply item. One that
returned a reply before the cancel took effect publishes it as usual. A turn waiting for the lock
is not running yet, so a cancel does not reach it."
  (let ((turn (or turn (%publish-message conv message)))
        ;; The ledger stamps its usage lines with this clock, and they are written on the turn's
        ;; thread, so it is bound here as well as around the session exchange.
        (ceiling:*clock* (conversation-clock conv))
        (cancel (actor:make-turn-cancel))
        (desk (conversation-desk conv))
        (agent nil)
        (before 0))
    (sb-thread:with-mutex ((conversation-turn-lock conv))
      (sb-thread:with-mutex ((conversation-state-lock conv))
        (setf (conversation-running conv) turn
              (conversation-cancel conv) cancel)
        ;; Under the state lock, so a Stop that finds this turn finds its desk open.
        (when desk (approvals:begin-turn desk turn)))
      (flet ((end (item)
               (when desk (approvals:end-turn desk))
               ;; The draft goes before the item that replaces it is published, so no update shows
               ;; both the draft and the reply.
               (sb-thread:with-mutex ((conversation-state-lock conv))
                 (setf (conversation-draft conv) nil
                       (conversation-draft-step conv) nil))
               (when item (%publish conv item)))
             (shown (text)
               (when agent (actor:note-shown-reply agent before text))))
        (unwind-protect
             (handler-case
                 (multiple-value-bind (reply status reason)
                     (evt:with-observer ((%progress-observer conv))
                                (%apply-grant conv grant)
                                (setf agent (conversation-agent conv)
                                      before (length (and agent (actor:agent-history agent))))
                                (let ((actor:*turn-cancel* cancel))
                                  (flet ((respond ()
                                           (funcall (conversation-responder conv)
                                                    (conversation-agent conv) message locale)))
                                    (if desk
                                        (let ((actor:*principal* (conversation-key conv))
                                              (approvals:*close-turn* (approvals:closer desk turn))
                                              (actor:*on-hold*
                                                (approvals:policy
                                                 desk turn
                                                 :untrusted
                                                 (lambda () (%conversation-untrusted-p conv)))))
                                          (respond))
                                        (respond)))))
                   (cond ((and (null reply) (actor:turn-cancelled-p cancel))
                          (shown nil)
                          (end nil)
                          (%publish conv (list :kind :turn-ended :turn turn :outcome :cancelled))
                          (values nil nil :cancelled))
                         ((and (null reply) (eq status :halted))
                          (let ((reason (if (and (stringp reason) (plusp (length reason)))
                                            reason
                                            actor:+withheld-reply+)))
                            (shown reason)
                            (end nil)
                            (%publish conv (list :kind :turn-ended :turn turn :outcome :halted
                                                 :message reason))
                            (values nil nil :halted reason)))
                         (t
                          (shown (and (stringp reply) reply))
                          (end (list :kind :assistant :turn turn :text (%shown-reply reply)))
                          (%publish conv (list :kind :turn-ended :turn turn :outcome :ok))
                          (values reply nil))))
               (error (e)
                 (shown nil)
                 (end nil)
                 (if (actor:turn-cancelled-p cancel)
                     (progn
                       (%publish conv (list :kind :turn-ended :turn turn :outcome :cancelled))
                       (values nil nil :cancelled))
                     (progn
                       (%publish conv (list :kind :turn-ended :turn turn :outcome :error
                                            :message (princ-to-string e)))
                       (values nil e)))))
          (when desk (approvals:end-turn desk))
          (%set-status conv "")
          ;; Set while the turn lock is still held, so an expiry never sees the turn as neither
          ;; running nor ended.
          (sb-thread:with-mutex ((conversation-state-lock conv))
            (setf (conversation-running conv) nil
                  (conversation-cancel conv) nil
                  (conversation-draft conv) nil
                  (conversation-draft-step conv) nil
                  (conversation-ended-at conv) (funcall (conversation-clock conv)))))))))

(defun %run-turn-async (conv message locale &optional grant)
  "Run one turn on a background thread so the web server's event loop stays free
(critical on Woo). See %TURN. LOCALE is the resolved request locale, handed to the
responder (e.g. for Elise's translator). Returns the thread, and as a second value the index just
past the user's message in CONV's transcript."
  ;; The user's message is published here, on the request thread, and not by the turn
  ;; thread, so the poll that HX-Trigger asks for finds it even if the thread has not run yet.
  (multiple-value-bind (turn next) (%publish-message conv message)
    ;; THREAD-LIFETIME: continues -- this thread runs ONE turn of the request that spawned it,
    ;; so it carries the caller's dynamic context (#158). Without the wrapper every line the
    ;; turn logs -- including the LLM request and response lines -- is missing the request-id
    ;; that hyperion/logging bound around the request, because a LET binding does not cross a
    ;; thread. The field is simply absent and nothing reports it.
    (values
     (sb-thread:make-thread
      (aion/dynamic:inheriting
       (lambda ()
         (aion/dynamic:unblock-interrupts)
         (%turn conv message locale :turn turn :grant grant)
         nil))
      :name "praxeon-web-turn")
     next)))

;;; --------------------------------------------------------------------------
;;; Request parsing -- the raw-Clack utilities (body-string/form-param/wants-json/
;;; json) are now hyperion/http; only the agent-specific "pull the message" stays.
;;; --------------------------------------------------------------------------
(defun %request-field (env name)
  "The field NAME of ENV's body, a JSON object or a form, or NIL."
  (let ((body (http:body-string env))
        (ct (or (getf env :content-type) "")))
    (if (search "application/json" ct)
        (let ((obj (http:json-object body)))
          (and (hash-table-p obj) (values (gethash name obj))))
        (http:form-param body name))))

(defun %request-message (env)
  (%request-field env "message"))

;;; --------------------------------------------------------------------------
;;; The Clack app
;;; --------------------------------------------------------------------------
(defun %parse-cursor (raw)
  "RAW, a cursor value as a page holds it, as (values INDEX EPOCH). INDEX is NIL when RAW is NIL,
or its index is not a non-negative integer. EPOCH is NIL for a bare index, which is what a page
rendered before cursors had epochs sends; %PROGRESS-FRAGMENT treats it as a cursor from an
earlier conversation."
  (let* ((colon (and raw (position #\: raw :from-end t)))
         (n (and raw (ignore-errors (parse-integer raw :start (if colon (1+ colon) 0))))))
    (if (and (integerp n) (>= n 0))
        (values n (and colon (subseq raw 0 colon)))
        (values nil nil))))

(defun %request-cursor (env)
  "The cursor the poll sent as `after', as (values INDEX EPOCH): see %PARSE-CURSOR."
  (%parse-cursor (http:query-param env "after")))

(defun %stream-cursor (env)
  "The cursor an /api/events request starts from, as (values INDEX EPOCH). A browser that
reconnects a stream by itself sends the id of the last event it received as Last-Event-ID, and
that comes before `after' in the URL, which is where the page was when it first opened the stream."
  (%parse-cursor (or (http:request-header env "last-event-id") (http:query-param env "after"))))

(defparameter *conversation-restarted-notice*
  "The earlier conversation ended because it was not used for a while. This is a new conversation."
  "What the page shows at the top of the transcript when its conversation was replaced.")

(defun %progress-fragment (conv after &optional epoch)
  "The poll response: the transcript items from AFTER on, appended to #chat; the cursor moved
past them; and the status line and token count, out of band. With no AFTER, which is what a page
loaded before the cursor existed sends, no items are returned and the cursor is moved to the
newest item, so that page carries on from there instead of repeating the transcript.

Every response also carries the reply being written, if any, as a #px-draft element after the
items, the old one being deleted out of band first, and the Stop button, out of band, shown while a
turn runs (#1339).

When EPOCH is not CONV's, or is NIL because the cursor is a bare index, the page's cursor may
belong to a conversation that has since been replaced, so its index means nothing here. The response then replaces the whole of #chat, out of
band, with a notice that a new conversation has started and CONV's transcript so far.

Returns the HTML, and as a second value the index just past the items it holds."
  (let ((reset (and after (or (null epoch) (string/= epoch (conversation-epoch conv))))))
    (multiple-value-bind (items next)
        (cond (reset (%items-since conv -1))
              (after (%items-since conv after))
              (t (values nil (chan:channel-length (conversation-events conv)))))
      ;; Read after the items. A turn clears its draft before it publishes the reply, so an update
      ;; never shows both the draft and the reply that replaces it.
      (multiple-value-bind (draft running) (%draft-and-running conv)
        (values
         (with-output-to-string (s)
           ;; First, so htmx deletes the old draft before it appends the new one below (#1339).
           (write-string (%draft-delete-oob) s)
           (if reset
               (write-string (spinneret:with-html-string
                               (:div :hx-swap-oob "innerHTML:#chat"
                                 (:div :class "notification is-light px-notice"
                                   *conversation-restarted-notice*)
                                 (:raw (%items-html conv items))
                                 (:raw (%draft-html conv draft))))
                             s)
               (progn
                 (write-string (%items-html conv items) s)
                 (write-string (%draft-html conv draft) s)))
           (write-string (%cursor-input (%cursor-value conv next) t) s)
           (write-string (%status-oob (%get-status conv)) s)
           (write-string (%tokens-oob (%get-turn-tokens conv) (%get-tokens conv)) s)
           (write-string (ui:stop-button :action (%url "/api/cancel") :shown running :oob t) s))
         next)))))

(defun %stream-state (conv)
  "What an open stream compares to decide whether to send: the length of CONV's transcript, its
status line, its token counts, the length of the reply being written and whether a turn runs."
  (list (chan:channel-length (conversation-events conv)) (%get-status conv)
        (%get-turn-tokens conv) (%get-tokens conv) (%draft-length conv) (%running-p conv)))

(defun %add-stream (conv n)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (incf (conversation-streams conv) n)))

(defun %streamed-p (conv)
  (sb-thread:with-mutex ((conversation-state-lock conv))
    (plusp (conversation-streams conv))))

(defun %stream-body (conv after epoch style live-p &optional on-close)
  "The body of an /api/events response, a function of the writer: CONV's updates as Server-Sent
Events, starting from AFTER and EPOCH (%STREAM-CURSOR).

Each event's data is what a poll from the same cursor answers (%PROGRESS-FRAGMENT): the new
items, and the cursor, status line and token count out of band. Its id is the cursor past those
items, so a browser that reconnects by itself sends it back as Last-Event-ID and resumes where it
stopped, with nothing lost or repeated. When events are sent, and how the stream ends: see
%STREAM-UPDATES."
  (%stream-updates conv style live-p on-close
                   (lambda ()
                     (multiple-value-bind (html next) (%progress-fragment conv after epoch)
                       (prog1 (sse:encode-event html :id (%cursor-value conv next))
                         (setf after next
                               epoch (conversation-epoch conv)))))))

(defun %stream-updates (conv style live-p on-close next-event)
  "A stream body, a function of the writer, that writes what NEXT-EVENT returns, an encoded event:
once at once, and then whenever an item is published or the status line, token count, draft or
running turn changes (%STREAM-STATE). A comment is sent when nothing has been for
`hyperion/sse:*keep-alive-seconds*', so a proxy does not close the connection as idle.

The stream ends when LIVE-P, called every *STREAM-CHECK-SECONDS*, returns false, or when the
writer signals because the client has gone. ON-CLOSE is then called. STYLE is the app's output
style, bound here because the body runs after the handler has returned, as is the app's URL
prefix, taken from *URL-PREFIX* when the handler made the body. While the stream is open,
CONV counts it, so it is not dropped as idle."
  (let ((prefix *url-prefix*))
    (lambda (writer)
      (%add-stream conv 1)
      (unwind-protect
           (let ((*url-prefix* prefix))
             (out:with-output-style (style)
               (let ((last nil)
                     (sent-at (get-universal-time))
                     (checked-at (get-universal-time)))
                 (loop
                   (let ((state (%stream-state conv)))
                     (cond ((not (equal state last))
                            (funcall writer (funcall next-event))
                            (setf last state
                                  sent-at (get-universal-time)))
                           ((>= (- (get-universal-time) sent-at) sse:*keep-alive-seconds*)
                            (funcall writer (sse:comment))
                            (setf sent-at (get-universal-time)))))
                   (when (>= (- (get-universal-time) checked-at) *stream-check-seconds*)
                     (unless (funcall live-p) (return))
                     (setf checked-at (get-universal-time)))
                   (sleep (/ *stream-interval-ms* 1000))))))
        (%add-stream conv -1)
        (when on-close (funcall on-close))))))

;;; --------------------------------------------------------------------------
;;; The service surface (#1338): the same conversations, as JSON, for a front end built
;;; elsewhere. A conversation's id is its epoch, and a cursor is a plain index into its
;;; transcript, because the id is already in the path.
;;; --------------------------------------------------------------------------
(defun %json-response (status &rest plist)
  (list status '(:content-type "application/json" :cache-control "no-store")
        (list (http:json plist))))

(defun %no-such-conversation ()
  (%json-response 404 "error" "no such conversation: create one with POST /api/conversations"))

(defun %item-object (conv item html)
  "ITEM, a transcript plist of CONV, as a hash table for jzon: its keys as lowercase strings, and a
keyword value, such as :KIND's or :OUTCOME's, as a lowercase string. With HTML, a reply also has
\"html\", its Markdown as HTML (`praxeon/chat-ui:reply-html')."
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on item by #'cddr
          do (setf (gethash (string-downcase (symbol-name k)) h)
                   (if (keywordp v) (string-downcase (symbol-name v)) v)))
    (when (and html (eq :assistant (getf item :kind)))
      (setf (gethash "html" h) (apply #'ui:reply-html (getf item :text) (%reply-options conv))))
    h))

(defun %service-update (conv after html)
  "What the service's poll answers for CONV from index AFTER, and what each event of its stream
carries, as JSON: the items from AFTER on (\"items\"), the index just past them (\"cursor\"),
whether a turn is running (\"running\"), and the reply being written, or null (\"draft\"). With HTML,
each reply has its HTML too (%ITEM-OBJECT).
Returns the JSON, and as a second value the cursor."
  (multiple-value-bind (items next) (%items-since conv after)
    ;; Read after the items, as %PROGRESS-FRAGMENT does, so an update never has both a draft
    ;; and the reply that replaced it.
    (multiple-value-bind (draft running) (%draft-and-running conv)
      (let ((h (make-hash-table :test #'equal)))
        (setf (gethash "items" h) (map 'vector (lambda (item) (%item-object conv item html)) items)
              (gethash "cursor" h) next
              (gethash "running" h) (and running t)
              (gethash "draft" h) (or draft 'null))
        (values (jzon:stringify h) next)))))

(defun %service-stream-body (conv after html style live-p &optional on-close)
  "The body of a GET /api/conversations/:id/events stream: CONV's updates from AFTER as
Server-Sent Events whose data is %SERVICE-UPDATE's JSON, with HTML as it takes it, and whose id is
its cursor."
  (%stream-updates conv style live-p on-close
                   (lambda ()
                     (multiple-value-bind (json next) (%service-update conv after html)
                       (prog1 (sse:encode-event json :id (princ-to-string next))
                         (setf after next))))))

(defun %service-cursor (raw)
  "RAW, an `after' parameter or a Last-Event-ID, as a non-negative index, or NIL."
  (let ((n (and raw (ignore-errors (parse-integer raw)))))
    (and (integerp n) (>= n 0) n)))

(defun %handle-service-message (env conv dictionary grant)
  "POST /api/conversations/:id/messages: publish the message, start its turn on a thread, and
answer at once with 202 and the cursor just past the message."
  (let ((message (%request-message env))
        (locale (%negotiate-locale env dictionary)))
    (if (or (not (stringp message)) (string= message ""))
        (%json-response 400 "error" "missing 'message'")
        (multiple-value-bind (thread next) (%run-turn-async conv message locale grant)
          (declare (ignore thread))
          (%json-response 202 "cursor" next)))))

(defun %handle-approval (env conv id)
  "POST /api/conversations/:id/approvals/:approval: record the user's answer to the approval ID,
{\"answer\": CHOICE-ID}. Only the first answer is recorded. A later one gets 409 with the answer
that counts."
  (let ((answer (%request-field env "answer"))
        (desk (conversation-desk conv)))
    (flet ((record (status record &rest more)
             (destructuring-bind (&key allowed choice reason) record
               (apply #'%json-response status "allowed" allowed "choice" (or choice 'null)
                      "reason" (string-downcase reason) more))))
      (multiple-value-bind (outcome record)
          (approvals:answer desk id answer)
        (ecase outcome
          (:recorded (record 200 record))
          (:already (record 409 record "error" "this question was already decided"))
          (:not-a-choice
           (%json-response 400 "error" "'answer' must be the id of one of the approval's choices"))
          (:unknown (%json-response 404 "error" "no such approval")))))))

(defun %handle-message (env conv dictionary &optional grant)
  (let ((message (%request-message env))
        ;; The POST carries no ?lang=; the locale rides the lang cookie set on GET
        ;; (or Accept-Language). NIL when the app has no dictionary.
        (locale (%negotiate-locale env dictionary)))
    (cond
      ((or (null message) (string= message ""))
       (list 400 '(:content-type "text/plain") (list "missing 'message'")))
      ;; A question would hold this request, and its server thread, until it is answered. A few of
      ;; them would hold every thread, and then nobody's answer or Stop could be received.
      ((and (http:wants-json env) (conversation-desk conv))
       (%json-response 400 "error" "this service asks the user before some tools run, so a message cannot wait for its reply here: send it to POST /api/conversations/ID/messages and read the reply from /api/conversations/ID/events"))
      ;; REST client: synchronous JSON (blocks this request for the turn). The turn is
      ;; published like any other, so a page open on the same conversation shows it.
      ((http:wants-json env)
       (multiple-value-bind (reply e ended reason) (%turn conv message locale :grant grant)
         (cond ((typep e 'ceiling:grant-invalid)
                ;; The grant expired while the turn waited: a 401, so the client mints a new
                ;; grant rather than taking it for a fault of the server.
                (%unauthenticated (ceiling:grant-invalid-reason e)))
               (e
                (list 500 '(:content-type "application/json")
                      (list (http:json (list "error" (format nil "~A" e))))))
               (t
                (list 200 '(:content-type "application/json")
                      (list (http:json (list* "reply" reply
                                              (when (eq ended :halted) (list "halted" reason))))))))))
      ;; HTMX client: run the turn in the background, and ask the page to poll now. The
      ;; user's message reaches the page through that poll, so every tab gets it the same way.
      (t
       (%run-turn-async conv message locale grant)
       (list 200 '(:content-type "text/html; charset=utf-8" :hx-trigger "px-poll")
             (list ""))))))

(defun %handle-cancel (env conv)
  "POST /api/cancel: stop CONV's running turn (%CANCEL-RUNNING). The turn's end comes back through
the poll or the stream, so an htmx request gets an empty response that asks the page to poll now. A
JSON client gets {\"cancelled\": true} when a turn was running and false when none was."
  (let ((cancelled (%cancel-running conv)))
    (if (http:wants-json env)
        (list 200 '(:content-type "application/json")
              (list (http:json (list "cancelled" (and cancelled t)))))
        (list 200 '(:content-type "text/html; charset=utf-8" :hx-trigger "px-poll")
              (list "")))))

(defun %handle-retrieve (env retrieve caller)
  "RETRIEVE's answer to the search in ENV's body, for CALLER (#1506). Called once the caller is
known, so a refused request's body is not read."
  (handler-case (funcall retrieve (http:body-string env) caller)
    (http:body-too-large ()
      (%json-response 413 "error" "request_too_large" "message" "The request's body is too large."))))

(defun %new-conversation (key agent agent-name responder
                          &key built-with rebuild (clock #'get-universal-time) trusted-replies
                               stream-text render-item make-desk)
  "A conversation over AGENT, for KEY, whose transcript starts with AGENT's history. Its next turn
is numbered after the history's last. BUILT-WITH, REBUILD, CLOCK, TRUSTED-REPLIES, STREAM-TEXT and
RENDER-ITEM: see the CONVERSATION slots. MAKE-DESK, a function of what publishes an item, or NIL,
returns its desk."
  (let ((conv (make-conversation :key key :agent agent :agent-name agent-name
                                 :responder responder :built-with built-with :clock clock
                                 :rebuild rebuild :trusted-replies trusted-replies
                                 :stream-text stream-text :render-item render-item))
        (history (%history-items agent)))
    (dolist (item history) (%publish conv item))
    (when make-desk
      (setf (conversation-desk conv) (funcall make-desk (lambda (item) (%publish conv item)))
            (conversation-started-untrusted conv)
            (%started-untrusted-p (cons agent (actor:agent-delegates agent)))))
    (setf (conversation-turns conv)
          (count :user history :key (lambda (item) (getf item :kind))))
    conv))

(defstruct (%entry (:constructor %make-entry ()))
  "A key's place in MAKE-APP's table of conversations. LOCK is held while the key's agent is
made, so the table's own lock is not; CONVERSATION is NIL until then. USED-AT is when a request
last reached it."
  (lock (sb-thread:make-mutex :name "praxeon-web-conversation-entry"))
  (conversation nil)
  (used-at 0 :type integer))

(defun %entry-stale-p (entry now idle-seconds)
  "Whether, by NOW, IDLE-SECONDS have passed since a request last reached ENTRY and since its
conversation's last turn ended, none of its turns is running, and no /api/events stream is
reading it."
  (let* ((conv (%entry-conversation entry))
         (busy (and conv (or (sb-thread:mutex-owner (conversation-turn-lock conv))
                             (%streamed-p conv))))
         ;; Read after BUSY: a turn sets ENDED-AT before it lets go of the turn lock, so a turn
         ;; that ended between the two reads has its end seen here.
         (ended-at (and conv (sb-thread:with-mutex ((conversation-state-lock conv))
                               (conversation-ended-at conv)))))
    (and (not busy)
         (>= (- now (max (%entry-used-at entry) (or ended-at 0))) idle-seconds))))

(defun %expire-conversations (table now idle-seconds)
  "Remove from TABLE, MAKE-APP's table of entries by key, every stale entry (%ENTRY-STALE-P).
Caller holds the table's lock."
  (loop for key being the hash-keys of table using (hash-value entry)
        when (%entry-stale-p entry now idle-seconds)
          collect key into gone
        finally (dolist (k gone) (remhash k table))))

(defun %no-conversation ()
  (list 403 '(:content-type "text/plain; charset=utf-8")
        (list "praxeon/web: this request has no conversation.")))

(defun %unauthenticated (reason)
  (list 401 '(:content-type "application/json" :www-authenticate "Session")
        (list (http:json (list "error" reason)))))

(defun %authorization (env scheme)
  "The credential after SCHEME (\"Grant\" or \"Session\", compared without case) in ENV's
Authorization header, or NIL."
  (let* ((value (http:request-header env "authorization"))
         (space (and value (position #\Space value))))
    (when (and space (string-equal scheme (subseq value 0 space)))
      (let ((credential (string-trim " " (subseq value space))))
        (and (plusp (length credential)) credential)))))

(defun %open-session (env verifier audience sessions)
  "POST /embed/session: verify the grant in ENV's `Authorization: Grant <token>' header and
answer a session id for it, or 401 with the reason. The session ends when the grant expires, if
not before, and max_seconds says how long it can last at most."
  (let ((token (%authorization env "Grant")))
    (if (null token)
        (%unauthenticated "send the grant as: Authorization: Grant <token>")
        (handler-case
            (let ((grant (multiple-value-bind (payload signature)
                             (ceiling:decode-grant-token token)
                           (ceiling:verify-grant verifier payload signature))))
              ;; The audience is checked here as well as by the verifier, because a verifier an
              ;; app supplies need not check it, and a grant for another service must not open
              ;; a session on this one.
              (cond ((string/= audience (ceiling:grant-audience grant))
                     (%unauthenticated (format nil "the grant is for audience ~S, not ~S"
                                               (ceiling:grant-audience grant) audience)))
                    ((zerop (length (ceiling:grant-principal grant)))
                     (%unauthenticated "the grant names no principal"))
                    (t
                     (let ((expires-at (ceiling:grant-expires-at grant)))
                       (list 200 '(:content-type "application/json" :cache-control "no-store")
                             (list (http:json
                                    (list "session" (ws:open-session sessions grant
                                                                     :expires-at expires-at)
                                          "idle_seconds" (ws:session-table-idle-seconds sessions)
                                          "max_seconds"
                                          (min (ws:session-table-max-seconds sessions)
                                               (- expires-at
                                                  (funcall (ws:session-table-clock sessions))))))))))))
          (ceiling:grant-invalid (e)
            (%unauthenticated (ceiling:grant-invalid-reason e)))))))

(defun make-app (&key agent (agent-name "Praxeon") (title "Praxeon")
                      (responder #'%default-responder) intro footer dev theme-css
                      dictionary gate conversation-key make-agent
                      grant-verifier audience sessions
                      (conversation-idle-seconds 1800) (clock #'get-universal-time)
                      (transport :poll) embed-origins trusted-replies (stream-text :auto)
                      render-item (surface :ui) (prefix "")
                      approvals on-approval
                      (approval-seconds approvals:*default-approval-seconds*) retrieve)
  "A Clack app exposing an agent: GET / (chat page), POST /api/message (HTMX or JSON),
GET /api/progress (live-progress poll). One agent holds one conversation, so turns
are serialized; the HTMX turn runs on a background thread so no handler blocks.
RESPONDER is how a turn is run -- (agent message locale) -> reply string -- defaulting
to the raw agent loop (LOCALE ignored); a client overrides it to wrap the turn (e.g. a
guardrail, or Elise's translator that converses in the request LOCALE).
INTRO/FOOTER (and TITLE) are either plain strings or functions of the request
locale -- (locale -> string) -- for i18n. DICTIONARY, when supplied (a
hyperion/i18n dictionary), turns on per-request locale negotiation (?lang= > cookie
> Accept-Language) + a language switcher; without it the app is single-language.

WHICH CONVERSATION A REQUEST BELONGS TO (#67). Without CONVERSATION-KEY there is one
conversation, over AGENT, shared by every request. With it, CONVERSATION-KEY is a function
of the Clack env that returns the request's key, normally the signed-in principal's id, and
MAKE-AGENT is a function of a key that returns a fresh agent for it. The first request with a
key makes that key's conversation; later requests with an EQUAL key share it. A request whose
key is NIL is answered 403. A key's conversation, and its agent, are dropped once no request
has reached them for CONVERSATION-IDLE-SECONDS (30 minutes by default, the same as a session's
idle limit), no turn of theirs is running, and their last turn ended at least that long ago.
The key's next request finds it stale and starts a new one, and every request sweeps out all
stale conversations if a minute (or the idle limit, if that is shorter) has passed since the
last sweep. A page still open on a dropped conversation
holds a cursor from it; its next poll replaces the page's transcript with the new conversation's
and a notice that a new conversation has started. CLOCK returns the time in seconds; a test
passes its own. It is also the clock of the session table that MAKE-APP makes when SESSIONS is not
given. MAKE-APP binds `praxeon/ceiling:*clock*' to it around the session exchange and around each
turn, so a grant's expiry is checked against it and the ledger's usage lines are stamped with it.
A SESSIONS table passed in must have been made with the same CLOCK (EQ), or MAKE-APP signals an
error: a session's expiry and its max_seconds are computed from both. Pass AGENT or
CONVERSATION-KEY with MAKE-AGENT, not both: an agent holds one conversation's history, so one
agent cannot serve several keys.

SIGNED GRANTS (#67, #90). With GRANT-VERIFIER (a `praxeon/ceiling' verifier) and AUDIENCE (the
name this service is minted for), a request is authenticated by a session:
  - POST /embed/session with `Authorization: Grant <token>' verifies the grant (see
    `praxeon/ceiling:decode-grant-token') and answers {\"session\": ID, \"idle_seconds\": N,
    \"max_seconds\": N}. The grant must be for AUDIENCE and name a principal.
  - A session ends when its grant expires, when it has not been used for idle_seconds, or when
    the session table's limit has passed since it opened, whichever comes first; max_seconds is
    the earlier of the table's limit and the time the grant has left. A session gives no more access than its grant, for no longer.
  - A turn whose session's grant has expired by the time it runs ends in an error, without
    running.
  - Every other route needs `Authorization: Session <ID>', and is answered 401 without a
    session that is open in SESSIONS (a `praxeon/web-session' table).
  - The conversation is the session's principal's. MAKE-AGENT is called with the principal and
    a grant, so the agent's means can be built from the grant's capabilities. A turn runs on an
    agent made from the grant of the session that sent the message: when that grant's
    capabilities, token cap or call cap differ from those of the grant the agent was made from,
    MAKE-AGENT is called again and the conversation is moved onto the new agent
    (`praxeon/actor:move-conversation'). So a grant with fewer capabilities takes effect at the
    next turn, and the transcript goes on.
  - A grant can be exchanged for sessions any number of times until it expires: nothing records
    that a grant has been used. Keep grants short-lived for that reason.
AUDIENCE is required, because a grant minted for another service must not open a session on
this one. GRANT-VERIFIER goes with MAKE-AGENT, and not with AGENT or CONVERSATION-KEY.

GET /api/reload-epoch and GET /api/dev-error, which the hot-reload poller reads, exist only when
DEV is true, and need no session.

TRANSPORT is how the page gets its updates: :POLL (the default), from GET /api/progress, or :SSE,
from GET /api/events, a Server-Sent Events stream that the server keeps open while the page is.
The stream sends what the poll would answer, whenever it changes, with the cursor as each event's
id, so a browser that reconnects resumes where it stopped. A conversation with an open stream is
not dropped as idle. Serve :SSE only from a server that can hold a handler for as long as a page is
open: see START, which chooses. With grants, an EventSource cannot send the session header, so the
page first calls POST /embed/stream-ticket with it, and opens the stream with the ticket it gets
(`praxeon/web-session:issue-ticket'): a ticket can be used once, within 30 seconds, while its
session is open. The stream ends when its session does, and an open stream does not count as
using the session, so a page left open ends its session after the idle limit like any other.

EMBEDDING (#67). With EMBED-ORIGINS, a list of origins such as \"https://app.example.com\", other
sites' pages can show the chat in a frame, and two more routes exist:
  - GET /embed.js, the loader a host page includes with a <script src> tag (see
    `praxeon/chat-ui:embed-loader-js' for its data attributes).
  - GET /embed/panel, the chat for the frame. It needs no session, and its only content before
    it has one is the empty chat and a disabled composer. It may be framed by EMBED-ORIGINS and by
    nothing else: its Content-Security-Policy names them in frame-ancestors, and it sends no
    X-Frame-Options, which cannot name another origin. It takes a grant only from a page on one
    of them, exchanges it at POST /embed/session, and sends the session on every request.
Every other route keeps the default headers, so it still cannot be framed. EMBED-ORIGINS needs
GRANT-VERIFIER, and each origin is written as a browser writes one: lowercase, with no path.

Returns the Clack app, and as a second value a function of no arguments that returns how many
conversations the app holds.

THE AGENT'S REPLIES ARE RENDERED AS UNTRUSTED TEXT (#1119): an image in a reply shows as its alt
text and is not fetched, and a link shows as its text and has no href. A reply can repeat text
the agent read elsewhere, and an image is fetched as soon as it is shown, which can send data to
its host. TRUSTED-REPLIES T renders images and links in replies, as before #1119. The user's own
messages render images and links either way.

THE SERVICE SURFACE (#1338). SURFACE is :UI, the default, for the page; :SERVICE for a headless
JSON surface, for a front end built elsewhere; or :BOTH. The service's routes are
POST /api/conversations, which answers {\"id\": ID, \"cursor\": N}: the id of the conversation the
request holds, the one the page would show it, and the index just past its transcript so far;
POST /api/conversations/ID/messages, which takes {\"message\": TEXT}, starts the turn and answers
202 with {\"cursor\": N}, the index just past the message; and GET /api/conversations/ID/events.
With ?after=N, that answers the items from index N on as JSON at once:
{\"items\": [...], \"cursor\": N, \"running\": BOOLEAN, \"draft\": TEXT-OR-NULL}, each item an object
with the keys of a transcript item (\"kind\", \"turn\", \"text\", \"outcome\", \"message\"). With html=1
as well, in either form, each reply, an item whose \"kind\" is \"assistant\", also has \"html\": its
Markdown as HTML, rendered as the page renders replies, so as untrusted text unless
TRUSTED-REPLIES is true. Without
?after, and with :TRANSPORT :SSE, it is a Server-Sent Events stream of those objects from index 0,
or from the Last-Event-ID a reconnecting client sends, each event's id its cursor. With
:TRANSPORT :POLL the stream form answers 400. An ID that is not the request's conversation, for
example one replaced after it was idle, answers 404, and the client creates it again. With grants,
every service route needs `Authorization: Session ID' from POST /embed/session; the stream also
takes ?ticket= from POST /embed/stream-ticket, for a browser's EventSource. POST /api/message and
POST /api/cancel are served on every surface.

AN APP'S OWN BUBBLES (#1340). RENDER-ITEM, a function or a function's name, is called with the
agent's name and a copy of each transcript item, a plist: (:KIND :USER :TURN N :TEXT T),
(:KIND :ASSISTANT :TURN N :TEXT T), or (:KIND :TURN-ENDED :TURN N :OUTCOME O), with :MESSAGE when
O is :ERROR or :HALTED. It returns the item's HTML as a string, or NIL to use the default, which is what the
page shows with no renderer. The page, a poll and an event stream all render items through it.
`praxeon/chat-ui:user-bubble' and `assistant-bubble' are there for a renderer to call. ITS OUTPUT
GOES INTO THE PAGE AS IT IS: a renderer that puts a message's text into its HTML itself escapes
it, and one that calls `assistant-bubble' passes :IMAGES and :LINKS as #1119 describes, because
:TRUSTED-REPLIES applies only to the default rendering. The reply shown while the model writes it
(STREAM-TEXT) is not an item and keeps the default bubble.

THE REPLY AS IT IS WRITTEN, AND STOPPING A TURN (#1339). With STREAM-TEXT true, the page shows the
reply in the agent's bubble while the model writes it, from the provider's stream
(`praxeon/llm:*on-text*'), and replaces it with the reply when the turn ends. Only the text of the
current model call is shown: a call that ends in a tool call is followed by another, whose text
replaces it. STREAM-TEXT is :AUTO by default, which is T when RESPONDER is the default, the raw
agent loop, and NIL for any other responder. A responder can change the reply after
the model wrote it, for example a guardrail that replaces it, or a translator that runs a second
agent, and the page would then show text the responder did not return. Pass T to show it anyway.
An agent that checks its replies with a stage of its own (`praxeon/actor:agent-checks-replies-p') shows
none whatever STREAM-TEXT is (#1667).
A provider that does not stream shows nothing until the reply.

While a turn runs, the composer has a Stop button, which posts to POST /api/cancel. That route
takes the same session or key as POST /api/message, and calls `praxeon/actor:cancel-turn' on the
running turn of the request's conversation: a model call in progress on a streaming provider has
its connection closed, so the provider stops generating, and a tool call in progress finishes
first. The turn ends with a :TURN-ENDED item whose outcome is :CANCELLED, shown as \"Stopped.\",
and no reply. See %TURN for how a custom responder is stopped.

ASKING BEFORE A TOOL RUNS (#1618). With APPROVALS, a call of a means registered with :CONFIRM
waits while the conversation's user is asked. Without it, the default, such a call is not run. It
needs :CONVERSATION-KEY and :SURFACE :SERVICE. The question is a transcript item, so
GET /api/conversations/ID/events carries it: \"kind\" is \"approval\", with \"id\", \"turn\", \"name\"
(the means), \"title\", \"text\", \"arguments\" (the JSON object), \"arguments_text\" (the same as text
to show, complete, with each invisible or text-reordering character written as its escape),
\"estimate\", \"untrusted\" (whether content from outside the conversation has entered it,
in any turn, or may have been in the history its agent was made with; the string \"unknown\" for a
call from a CLI backend that praxeon cannot say it of, see `praxeon/assistant:make-assistant'), \"choices\" (objects with
\"id\", \"label\" and \"allow\") and \"expires_at\" in Unix time. The title, the text and the labels are
null when the app gave none. POST /api/conversations/ID/approvals/APPROVAL-ID with
{\"answer\": CHOICE-ID} answers it: 200 when that was recorded, 409 with what was recorded when it
was already decided, 400 for something that is not a choice, and 404 for an approval this
conversation does not have. An \"approval-answered\" item says how it was decided: \"allowed\",
\"choice\" (null when nobody answered) and \"reason\", one of \"user\", \"timeout\", \"stopped\" and
\"closed\". Only a yes runs the call: no answer in APPROVAL-SECONDS, 120 by default, POST
/api/cancel, the end of the turn, and an error in one of the functions below all decline it.

APPROVALS is T, or a function of the conversation's key and the call, the plist RUN-TURN's :ON-HOLD
gets, called on the turn's thread. It returns NIL for a card with no words of the app's; a plist of
:TITLE, :TEXT and :CHOICES, a list of plists of :ID, :LABEL and :ALLOW with at least one that does
not allow; or a standing answer the app has stored, :APPROVE, :DECLINE or (:DECLINE text), and then
nobody is asked. The default choices are \"allow\" and \"decline\". ON-APPROVAL, if given, is a
function of the key, the call and the id of the choice the user made, called before the call runs,
so the app can store an answer such as \"always\".

While a turn runs, `praxeon/actor:*principal*' is bound to the conversation's key and
`praxeon/actor:*on-hold*' to the function that asks. A RESPONDER that calls RUN-TURN with its own
:ON-HOLD decides for itself, and nobody is asked here.

The JSON form of POST /api/message, which waits for the reply, is refused with 400 while APPROVALS is
given, because a question would hold its server thread. Use POST /api/conversations/ID/messages.

SEARCHING A CORPUS (#1506). RETRIEVE, a handler from `praxeon/retrieval-http:make-retrieval-handler',
adds POST /api/retrieve on every SURFACE: a search of a corpus the app serves, answered as JSON with
each chunk's score from every stage. It gives out the corpus's text, so it needs GRANT-VERIFIER or
CONVERSATION-KEY, and is refused as the other routes are, 401 without an open session and 403
without a key. The handler is called with the request's body and its caller, the session's grant or
the key, so the app can decide which corpora each caller may search. The request makes no
conversation and no agent.

SERVED UNDER A PREFIX (#1544). PREFIX, \"\" by default, is a path such as \"/assistant/helper\" that
the app answers under: every route above, and the vendored assets, are then at PREFIX followed by
the route, a request outside PREFIX is answered 404, and every URL the page, its fragments, its
stream and the embed loader write starts with PREFIX. So several apps can be served on one
origin, each under its own prefix, with no request of one reaching another. Each app keeps its
own conversations, sessions and stream tickets, so a session or ticket from one is refused by the
others, and Stop in one cancels only its own turn. With a :DICTIONARY, the lang cookie a ?lang=
link sets has PREFIX as its Path, so a language chosen in one app does not change another's or
the host app's. An app under a prefix is usually shown in an iframe on the host's pages, so its
responses tell the browser that pages of this origin may frame it and no other site's
(%FRAMEABLE-BY-THIS-ORIGIN), unless a response sets X-Frame-Options or Content-Security-Policy
itself. PREFIX starts with `/', does not end with one, and its segments are letters, digits, `-',
`_' and `.'. :DEV cannot be used with a prefix, because the hot-reload poller reads fixed paths.

REQUESTS FROM OTHER SITES. A request that writes (anything but GET, HEAD and OPTIONS) from a page
of another origin, by its Sec-Fetch-Site or Origin header, is refused with 403 unless it carries
an `Authorization: Grant' or `Authorization: Session' credential (%REFUSED-CROSS-SITE-P). With a
prefix or without, a browser sends this app's cookies with a form any site posts here, so a turn
could otherwise be started or stopped in the user's conversation from another site."
  (cond ((not (%prefix-p prefix))
         (error "praxeon/web: :PREFIX must be \"\" or a path such as \"/assistant/helper\": a `/' before each segment, none at the end, and segments of letters, digits, `-', `_' and `.'. Not ~S." prefix))
        ((and dev (string/= prefix ""))
         (error "praxeon/web: :DEV cannot be used with :PREFIX ~S. The hot-reload poller reads /api/reload-epoch and /api/dev-error, which are outside the prefix." prefix))
        ((and approvals (not (and conversation-key (eq surface :service))))
         (error "praxeon/web: :APPROVALS needs :CONVERSATION-KEY, which says whose answer counts, and :SURFACE :SERVICE."))
        ((not (typep approvals '(or boolean function symbol)))
         (error "praxeon/web: :APPROVALS must be T, NIL or a function of a conversation's key and a call, not ~S." approvals))
        ((and on-approval (not approvals))
         (error "praxeon/web: :ON-APPROVAL is used only with :APPROVALS."))
        ((not (typep on-approval '(or function symbol)))
         (error "praxeon/web: :ON-APPROVAL must be a function of a conversation's key, a call and a choice's id, not ~S." on-approval))
        ((not (typep retrieve '(or null function symbol)))
         (error "praxeon/web: :RETRIEVE must be a handler from praxeon/retrieval-http:make-retrieval-handler, not ~S." retrieve))
        ((and retrieve (not (or grant-verifier conversation-key)))
         (error "praxeon/web: :RETRIEVE needs :GRANT-VERIFIER or :CONVERSATION-KEY. It answers with a corpus's text, and without one of them every request that reached the server would be answered."))
        ((not (typep approval-seconds '(integer 1)))
         (error "praxeon/web: :APPROVAL-SECONDS must be a whole number of seconds, at least 1, not ~S." approval-seconds))
        ((and conversation-key (not make-agent))
         (error "praxeon/web: :CONVERSATION-KEY needs :MAKE-AGENT, a function of a key that returns that conversation's agent."))
        ((and make-agent (not conversation-key) (not grant-verifier))
         (error "praxeon/web: :MAKE-AGENT is used only with :CONVERSATION-KEY or :GRANT-VERIFIER, which say which conversation a request belongs to."))
        ((and conversation-key agent)
         (error "praxeon/web: pass :AGENT or :CONVERSATION-KEY with :MAKE-AGENT, not both. An agent holds one conversation's history, so it cannot serve several keys."))
        ((and grant-verifier (not (and (stringp audience) (plusp (length audience)))))
         (error "praxeon/web: :GRANT-VERIFIER needs :AUDIENCE, the name grants for this service are minted with. Without it a grant minted for another service would open a session here."))
        ((not (typep conversation-idle-seconds '(integer 1)))
         (error "praxeon/web: :CONVERSATION-IDLE-SECONDS must be a whole number of seconds, at least 1, not ~S." conversation-idle-seconds))
        ((not (member surface '(:ui :service :both)))
         (error "praxeon/web: :SURFACE must be :UI, :SERVICE or :BOTH, not ~S." surface))
        ((and embed-origins (eq surface :service))
         (error "praxeon/web: :EMBED-ORIGINS needs the page, so :SURFACE :SERVICE cannot take it. Use :SURFACE :BOTH."))
        ((not (typep render-item '(or null function symbol)))
         (error "praxeon/web: :RENDER-ITEM must be a function or a function's name, not ~S." render-item))
        ((not (member stream-text '(:auto t nil)))
         (error "praxeon/web: :STREAM-TEXT must be :AUTO, T or NIL, not ~S." stream-text))
        ((not (member transport '(:poll :sse)))
         (error "praxeon/web: :TRANSPORT must be :POLL or :SSE, not ~S." transport))
        ((and embed-origins (not grant-verifier))
         (error "praxeon/web: :EMBED-ORIGINS needs :GRANT-VERIFIER. The embed panel gets its session from a grant its host page passes it."))
        ((and embed-origins
              (not (and (listp embed-origins) (every #'%embed-origin-p embed-origins))))
         (error "praxeon/web: :EMBED-ORIGINS must be a list of origins written as a browser writes them, such as \"https://app.example.com\" (lowercase, with no path), not ~S." embed-origins))
        ((and (typep grant-verifier 'ceiling:ed25519-verifier)
              (null (ceiling:ed25519-verifier-public-key grant-verifier)))
         (error "praxeon/web: :GRANT-VERIFIER has no public key. A verifier with no key would refuse every grant as forged."))
        ((and grant-verifier (or agent conversation-key (not make-agent)))
         (error "praxeon/web: :GRANT-VERIFIER takes :MAKE-AGENT, a function of a principal and its grant, and not :AGENT or :CONVERSATION-KEY: the conversation is the session's principal's."))
        ((and sessions (not (eq clock (ws:session-table-clock sessions))))
         (error "praxeon/web: the :SESSIONS table was made with a different clock from :CLOCK; make it with (praxeon/web-session:make-session-table :clock <the same function>).")))
  ;; dev renders pretty (readable view-source); prod compacts. The style is bound around each
  ;; request below and never assigned globally (pre-publication issue 469): praxeon/web can be
  ;; started as a second server inside a host app's image, and assigning
  ;; `hyperion/output:*output-style*' there would change how the host renders. The turn thread
  ;; does not render; it publishes items, and the poll that reads them renders them here.
  (let* ((style (if dev :pretty :compact))
         (page-p (member surface '(:ui :both)))
         (service-p (member surface '(:service :both)))
         (sessions (or sessions (ws:make-session-table :clock clock)))
         (stream-text (if (eq stream-text :auto)
                          (eq responder #'%default-responder)
                          stream-text))
         (new-conversation
           (lambda (key agent) (%new-conversation key agent agent-name responder :clock clock
                                                   :trusted-replies trusted-replies
                                                   :stream-text stream-text
                                                   :render-item render-item
                                                   :make-desk
                                                   (and approvals
                                                        (lambda (publish)
                                                          (approvals:make-desk
                                                           :publish publish :key key
                                                           :ask approvals :on-approval on-approval
                                                           :seconds approval-seconds))))))
         (shared (unless (or conversation-key grant-verifier) (funcall new-conversation nil agent)))
         (table (make-hash-table :test 'equal))  ; key -> %ENTRY
         (table-lock (sb-thread:make-mutex :name "praxeon-web-conversations"))
         ;; Stale entries are swept at most once in this many seconds, on whichever request
         ;; comes, so memory is reclaimed without waiting for a new key.
         (sweep-seconds (min 60 conversation-idle-seconds))
         (swept-at nil)
         (keyed
           (lambda (key make)
             ;; The table's lock is held only to find or add KEY's entry, and to sweep. MAKE,
             ;; which returns KEY's new conversation, runs under the entry's own lock, so a slow
             ;; MAKE-AGENT holds up only the requests with its key: they wait for it and then
             ;; share the conversation it made, so two first requests make one agent.
             (let ((entry (sb-thread:with-mutex (table-lock)
                            (let ((now (funcall clock)))
                              (when (or (null swept-at) (>= (- now swept-at) sweep-seconds))
                                (%expire-conversations table now conversation-idle-seconds)
                                ;; Sessions are swept with conversations, so an ended session
                                ;; does not stay in memory until the next one opens.
                                (when grant-verifier (ws:prune-sessions sessions))
                                (setf swept-at now))
                              (let ((e (gethash key table)))
                                ;; A returning key's stale entry is replaced here, whether or not
                                ;; the sweep has run since it went stale.
                                (when (or (null e) (%entry-stale-p e now conversation-idle-seconds))
                                  (setf e (setf (gethash key table) (%make-entry))))
                                ;; Set under the table's lock, so an expiry cannot remove an
                                ;; entry between this request finding it and using it.
                                (setf (%entry-used-at e) now)
                                e)))))
               (sb-thread:with-mutex ((%entry-lock entry))
                 (or (%entry-conversation entry)
                     (setf (%entry-conversation entry) (funcall make)))))))
         (conversation-count
           (lambda ()
             (if shared
                 1
                 (sb-thread:with-mutex (table-lock) (hash-table-count table)))))
         ;; A stream that ends counts as a request reaching its conversation, so a page that
         ;; reconnects at once finds the same one.
         (touch
           (lambda (conv)
             (unless shared
               (sb-thread:with-mutex (table-lock)
                 (let ((e (gethash (conversation-key conv) table)))
                   (when (and e (eq (%entry-conversation e) conv))
                     (setf (%entry-used-at e) (funcall clock))))))))
         ;; With grants: session ID's principal's conversation and the session's grant, or the
         ;; response that refuses it.
         (session-conversation
           (lambda (id)
             (let ((grant (ws:session-grant sessions id)))
               (if (null grant)
                   (%unauthenticated "send an open session as: Authorization: Session <id>")
                   (let* ((principal (ceiling:grant-principal grant))
                          (rebuild (lambda (g) (funcall make-agent principal g))))
                     (values (funcall keyed principal
                                      (lambda ()
                                        (%new-conversation principal (funcall rebuild grant)
                                                           agent-name responder
                                                           :built-with (%grant-terms grant)
                                                           :rebuild rebuild
                                                           :clock clock
                                                           :trusted-replies trusted-replies
                                                           :stream-text stream-text
                                                           :render-item render-item)))
                             grant))))))
         ;; CONVERSATION-FOR returns the request's conversation, or the response that refuses it,
         ;; and with grants the session's grant as a second value.
         (conversation-for
           (cond
             (grant-verifier
              (lambda (env) (funcall session-conversation (%authorization env "Session"))))
             (conversation-key
              (lambda (env)
                (let ((key (funcall conversation-key env)))
                  (if (null key)
                      (%no-conversation)
                      (funcall keyed key
                               (lambda ()
                                 (funcall new-conversation key (funcall make-agent key))))))))
             (t (lambda (env) (declare (ignore env)) shared))))
         ;; SERVICE-CONVERSATION: of what CONVERSATION-FOR returned for ENV, the conversation and
         ;; grant when it is the one the path's :id names, the refusal when it was refused, and
         ;; 404 when it is another conversation.
         (service-conversation
           (lambda (env conv &optional grant)
             (cond ((not (conversation-p conv)) conv)
                   ((string/= (or (router:path-param env "id") "") (conversation-epoch conv))
                    (%no-such-conversation))
                   (t (values conv grant)))))
         ;; The route table -- DATA, built once. `(hyperion/router:describe-routes …)`
         ;; prints what this surface answers; the `cond` this replaces could not be
         ;; enumerated by anything, including its author. The vendored assets arrive
         ;; as a MOUNT, so praxeon never names their paths.
         (routes
           (apply
            #'router:router
            (remove
             nil
             (list
              ;; The session exchange exists only on a service that takes grants.
              (when grant-verifier
                (router:route :post "/embed/session"
                              (lambda (env)
                                (let ((ceiling:*clock* clock))
                                  (%open-session env grant-verifier audience sessions)))
                              :name :embed-session))
              (when page-p (assets:mount))
              (when embed-origins
                (router:route :get "/embed/panel"
                              (lambda (env)
                                (let ((locale (%negotiate-locale env dictionary)))
                                  (list 200
                                        (list :content-type "text/html; charset=utf-8"
                                              :cache-control "no-store"
                                              :x-frame-options nil
                                              :content-security-policy (%embed-csp embed-origins))
                                        (list (%embed-panel
                                               (%resolve-content title locale)
                                               (%resolve-content footer locale)
                                               theme-css
                                               (and gate (if (functionp gate) (funcall gate locale) gate))
                                               embed-origins
                                               (and (eq transport :sse) (%url "/api/events"))
                                               (and (eq transport :sse) (%url "/embed/stream-ticket")))))))
                              :name :embed-panel))
              (when embed-origins
                (router:route :get "/embed.js"
                              (lambda (env)
                                (declare (ignore env))
                                (list 200 '(:content-type "text/javascript; charset=utf-8")
                                      (list (ui:embed-loader-js :prefix *url-prefix*))))
                              :name :embed-loader))
              (when page-p
                (router:route :get "/"
                              (lambda (env)
                                (let ((conv (funcall conversation-for env)))
                                  (if (not (conversation-p conv))
                                      conv
                                      (multiple-value-bind (locale set-cookie)
                                          (%negotiate-locale env dictionary)
                                        ;; The bubbles and the cursor come from one read of the
                                        ;; channel, so an item published while the page renders is
                                        ;; either in the page or after its cursor, never both.
                                        (multiple-value-bind (items next) (%items-since conv -1)
                                          (list 200
                                                (append '(:content-type "text/html; charset=utf-8")
                                                        (when set-cookie (list :set-cookie set-cookie)))
                                                (list (%page (%resolve-content title locale)
                                                             (%resolve-content intro locale)
                                                             (%resolve-content footer locale)
                                                             dev
                                                             (%agent-model-label (conversation-agent conv))
                                                             (%items-html conv items)
                                                             theme-css
                                                             locale
                                                             (and dictionary (i18n:supported-locales dictionary))
                                                             (and gate (if (functionp gate)
                                                                           (funcall gate locale)
                                                                           gate))
                                                             (%cursor-value conv next)
                                                             (and (eq transport :sse) (%url "/api/events"))
                                                             (and (eq transport :sse) grant-verifier
                                                                  (%url "/embed/stream-ticket"))))))))))
                              :name :chat))
              (when page-p
                (router:route :get "/api/progress"
                              (lambda (env)
                                (let ((conv (funcall conversation-for env)))
                                  (if (not (conversation-p conv))
                                      conv
                                      (multiple-value-bind (after epoch) (%request-cursor env)
                                        (list 200 '(:content-type "text/html; charset=utf-8")
                                              (list (%progress-fragment conv after epoch)))))))
                              :name :progress))
              ;; The stream, for a page that does not poll. With grants it is opened with a ticket,
              ;; because an EventSource cannot send the session header.
              (when (and page-p (eq transport :sse))
                (router:route :get "/api/events"
                              (lambda (env)
                                (multiple-value-bind (conv live-p)
                                    (if grant-verifier
                                        (let ((id (ws:redeem-ticket sessions
                                                                    (http:query-param env "ticket"))))
                                          (if (null id)
                                              (%unauthenticated "open the stream with a ticket from POST /embed/stream-ticket")
                                              (values (funcall session-conversation id)
                                                      ;; Checking does not count as a use, so
                                                      ;; a page left open with its stream still
                                                      ;; ends when the session is idle.
                                                      (lambda () (ws:session-open-p sessions id)))))
                                        (values (funcall conversation-for env) (constantly t)))
                                  (if (not (conversation-p conv))
                                      conv
                                      (multiple-value-bind (after epoch) (%stream-cursor env)
                                        (list 200 (copy-list sse:*headers*)
                                              (%stream-body conv after epoch style live-p
                                                            (lambda () (funcall touch conv))))))))
                              :name :events))
              (when (and (eq transport :sse) grant-verifier)
                (router:route :post "/embed/stream-ticket"
                              (lambda (env)
                                (let ((ticket (ws:issue-ticket sessions
                                                               (%authorization env "Session"))))
                                  (if (null ticket)
                                      (%unauthenticated "send an open session as: Authorization: Session <id>")
                                      (list 200 '(:content-type "application/json"
                                                  :cache-control "no-store")
                                            (list (http:json
                                                   (list "ticket" ticket
                                                         "ticket_seconds"
                                                         (ws:session-table-ticket-seconds sessions))))))))
                              :name :stream-ticket))
              ;; The dev page's poller reads these two, and only a dev app has them.
              (when (and page-p dev)
                (router:route :get "/api/reload-epoch"
                              (lambda (env)
                                (declare (ignore env))
                                (list 200 '(:content-type "text/plain" :cache-control "no-store")
                                      (list (princ-to-string dev:*reload-epoch*))))
                              :name :reload-epoch))
              (when (and page-p dev)
                (router:route :get "/api/dev-error"
                              (lambda (env)
                                (declare (ignore env))
                                (list 200 '(:content-type "text/plain" :cache-control "no-store")
                                      (list (or (dev:dev-error) ""))))
                              :name :dev-error))
              (when service-p
                (router:route :post "/api/conversations"
                              (lambda (env)
                                (let ((conv (funcall conversation-for env)))
                                  (if (not (conversation-p conv))
                                      conv
                                      (%json-response 200 "id" (conversation-epoch conv)
                                                      "cursor" (chan:channel-length
                                                                (conversation-events conv))))))
                              :name :conversations))
              (when service-p
                (router:route :post "/api/conversations/:id/messages"
                              (lambda (env)
                                (multiple-value-bind (conv grant)
                                    (multiple-value-call service-conversation env
                                      (funcall conversation-for env))
                                  (if (not (conversation-p conv))
                                      conv
                                      (%handle-service-message env conv dictionary grant))))
                              :name :conversation-messages))
              (when approvals
                (router:route :post "/api/conversations/:id/approvals/:approval"
                              (lambda (env)
                                (let ((conv (funcall service-conversation env
                                                     (funcall conversation-for env))))
                                  (if (not (conversation-p conv))
                                      conv
                                      (%handle-approval env conv
                                                        (router:path-param env "approval")))))
                              :name :conversation-approvals))
              (when service-p
                (router:route :get "/api/conversations/:id/events"
                              (lambda (env)
                                (let ((raw-after (http:query-param env "after"))
                                      (html (equal "1" (http:query-param env "html"))))
                                  (cond
                                    (raw-after
                                     (let ((conv (funcall service-conversation env
                                                          (funcall conversation-for env)))
                                           (after (%service-cursor raw-after)))
                                       (cond ((not (conversation-p conv)) conv)
                                             ((null after)
                                              (%json-response 400 "error" "'after' must be a whole number, at least 0"))
                                             (t (list 200 '(:content-type "application/json"
                                                            :cache-control "no-store")
                                                      (list (%service-update conv after html)))))))
                                    ((not (eq transport :sse))
                                     (%json-response 400 "error" "this server does not stream; poll with ?after=N"))
                                    (t
                                     ;; With grants, the session header, or a ticket for a
                                     ;; browser's EventSource, which cannot send headers.
                                     (let* ((ticket (http:query-param env "ticket"))
                                            (ticket-session (and grant-verifier ticket
                                                                 (ws:redeem-ticket sessions ticket)))
                                            (session-id (or ticket-session
                                                            (and grant-verifier
                                                                 (%authorization env "Session"))))
                                            (conv (funcall service-conversation env
                                                           (cond ((and ticket (null ticket-session))
                                                                  (%unauthenticated "the ticket is not valid; get one from POST /embed/stream-ticket"))
                                                                 (grant-verifier
                                                                  (funcall session-conversation session-id))
                                                                 (t (funcall conversation-for env)))))
                                            (start (%service-cursor (http:request-header env "last-event-id"))))
                                       (if (not (conversation-p conv))
                                           conv
                                           (list 200 (copy-list sse:*headers*)
                                                 (%service-stream-body
                                                  conv (or start 0) html style
                                                  (if grant-verifier
                                                      (lambda () (ws:session-open-p sessions session-id))
                                                      (constantly t))
                                                  (lambda () (funcall touch conv))))))))))
                              :name :conversation-events))
              (when retrieve
                (router:route :post "/api/retrieve"
                              (lambda (env)
                                (let ((caller (if grant-verifier
                                                  (ws:session-grant sessions
                                                                    (%authorization env "Session"))
                                                  (funcall conversation-key env))))
                                  (cond (caller (%handle-retrieve env retrieve caller))
                                        (grant-verifier
                                         (%unauthenticated "send an open session as: Authorization: Session <id>"))
                                        (t (%no-conversation)))))
                              :name :retrieve))
              (router:route :post "/api/message"
                            (lambda (env)
                              (multiple-value-bind (conv grant) (funcall conversation-for env)
                                (if (not (conversation-p conv))
                                    conv
                                    (%handle-message env conv dictionary grant))))
                          :name :message)
              (router:route :post "/api/cancel"
                            (lambda (env)
                              (let ((conv (funcall conversation-for env)))
                                (if (not (conversation-p conv))
                                    conv
                                    (%handle-cancel env conv))))
                            :name :cancel))))))
    (values
     (lambda (env)
       ;; Render every response within the app's output style: dev = pretty HTML+JS
       ;; for readable "view source"; prod = compact/minified. Binds the Spinneret
       ;; and Parenscript formatting vars for the whole request (see hyperion/output).
       (let ((env (%strip-prefix env prefix))
             (*url-prefix* prefix))
         (cond ((null env)
                (list 404 '(:content-type "text/plain; charset=utf-8") (list "Not Found")))
               ((%refused-cross-site-p env) (%cross-site-refusal))
               (t (let ((response (out:with-output-style (style)
                                    (router:dispatch routes env))))
                    (if (string= prefix "")
                        response
                        (%frameable-by-this-origin response)))))))
     conversation-count)))

;;; --------------------------------------------------------------------------
;;; Lifecycle
;;; --------------------------------------------------------------------------
(defun %resolve-transport (transport server)
  "The transport MAKE-APP is given, from START's TRANSPORT and SERVER. :AUTO streams on
:HUNCHENTOOT, which runs each connection on its own thread, and polls on every other server. :SSE
is refused on :WOO, whose handlers run on its one event-loop thread, so a stream would stop every
other request; it is allowed on :UV, where each open page holds one of the server's workers."
  (ecase transport
    (:auto (if (eq server :hunchentoot) :sse :poll))
    (:poll :poll)
    (:sse (when (eq server :woo)
            (error "praxeon/web: :TRANSPORT :SSE cannot be served by Woo, which runs every handler on its one event-loop thread, so an open stream would hold up every other request. Use :SERVER :HUNCHENTOOT, or :TRANSPORT :POLL."))
          :sse)))

(defun surface-from-arguments (arguments)
  "The :SURFACE that ARGUMENTS, a list of command-line strings, select (#1338): :SERVICE for
--service, :UI for --server, :BOTH for both, and :UI for neither. SERVE-FOREVER calls it with the
process's arguments unless it is given :SURFACE."
  (let ((server (member "--server" arguments :test #'string=))
        (service (member "--service" arguments :test #'string=)))
    (cond ((and server service) :both)
          (service :service)
          (t :ui))))

(defun %build-app (agent agent-name title responder intro footer dev theme-css
                   dictionary gate conversation-key make-agent
                   grant-verifier audience sessions conversation-idle-seconds transport
                   embed-origins trusted-replies stream-text render-item surface retrieve)
  "The app START and SERVE-FOREVER serve: MAKE-APP, called with the arguments they share.

BOTH ENTRY POINTS GO THROUGH HERE. START and SERVE-FOREVER differ in how they BLOCK, not
in what they serve, and the argument list that defines the surface is long enough that two
copies of it would drift -- silently, and in whichever copy nobody drives interactively.

Positional rather than keyword on purpose: the only callers are the two entry points below,
both of which must pass all of it, so keywords here would buy nothing but the chance to
forget one."
  (make-app :agent agent :agent-name agent-name :title title
            :responder responder :intro intro :footer footer
            :dev dev :theme-css theme-css :dictionary dictionary :gate gate
            :conversation-key conversation-key :make-agent make-agent
            :grant-verifier grant-verifier :audience audience
            :sessions sessions
            :conversation-idle-seconds (or conversation-idle-seconds 1800)
            :transport transport :embed-origins embed-origins
            :trusted-replies trusted-replies :stream-text stream-text
            :render-item render-item :surface surface :retrieve retrieve))

(defun start (&key agent (agent-name "Praxeon") (title "Praxeon")
                   (responder #'%default-responder) intro footer dev theme-css
                   dictionary gate conversation-key make-agent
                   grant-verifier audience sessions conversation-idle-seconds embed-origins
                   trusted-replies (stream-text :auto) render-item (surface :ui) retrieve
                   (transport :auto)
                   (server (default-server)) (port *default-port*) (host "127.0.0.1") debug)
  "Start a web server exposing AGENT and return a handler; stop it with STOP.
Builds the agent/chat Clack app and hands it to hyperion/server:start. SERVER is
the Clack backend (DEFAULT-SERVER, re-exported from Hyperion). RESPONDER, INTRO,
FOOTER, THEME-CSS, DICTIONARY, CONVERSATION-KEY, MAKE-AGENT, GRANT-VERIFIER, AUDIENCE,
SESSIONS, CONVERSATION-IDLE-SECONDS, EMBED-ORIGINS, TRUSTED-REPLIES, STREAM-TEXT, RENDER-ITEM,
SURFACE, RETRIEVE and DEV pass
through to MAKE-APP -- DICTIONARY turns
on per-request locale negotiation (title/intro/footer may be locale functions); DEV
t embeds the hot-reload poller so the page auto-refreshes on (MARK-RELOADED). TRANSPORT is
:AUTO, :POLL or :SSE: :AUTO streams the page's updates on :HUNCHENTOOT and polls on the
others, and :SSE is refused on :WOO (%RESOLVE-TRANSPORT).

RESPONDER defaults to the raw agent loop, as MAKE-APP's does. Before #1339 it defaulted to
`praxeon/actor:run-turn' itself, which a responder's third argument, the locale, reaches as a
keyword argument with no value, so every turn of an app that gave no responder failed.

RETURNS IMMEDIATELY, which is what makes it the REPL entry. A binary's `main' wants
SERVE-FOREVER instead."
  (srv:start (%build-app agent agent-name title responder intro footer dev theme-css
                         dictionary gate conversation-key make-agent
                         grant-verifier audience sessions conversation-idle-seconds
                         (%resolve-transport transport server) embed-origins
                         trusted-replies stream-text render-item surface retrieve)
             :server server :port port :host host :debug debug))

(defun serve-forever (&key agent (agent-name "Praxeon") (title "Praxeon")
                           (responder #'%default-responder) intro footer dev theme-css
                           dictionary gate conversation-key make-agent
                           grant-verifier audience sessions conversation-idle-seconds embed-origins
                           trusted-replies (stream-text :auto) render-item
                           (surface :command-line) retrieve (transport :auto)
                           (server (default-server)) (port *default-port*)
                           (host "127.0.0.1") debug (log t)
                           (name agent-name) (banner :derive) (signals t) on-ready)
  "Start a web server exposing AGENT and BLOCK until interrupted. Returns NIL.

The blocking counterpart to START, and what a binary's `main' should call. Everything that
makes a foreground server behave -- the banner, Ctrl-C, the shutdown hooks, restoring the
previous signal handlers -- belongs to `hyperion/server:serve-forever' and is simply
delegated to. NAME titles the derived banner and defaults to AGENT-NAME, since that is the
name the app already answers to. TRANSPORT is as for START.

SURFACE is as for MAKE-APP, or :COMMAND-LINE, the default, which reads it from the process's
arguments with SURFACE-FROM-ARGUMENTS: --service selects :SERVICE, --server :UI, both :BOTH, and
neither :UI (#1338).

WHY IT LIVES HERE RATHER THAN IN EACH APP (pre-publication issue 151). A praxeon app that wants to block used to
have to reach past praxeon/web into hyperion/server, build the Clack app itself with
MAKE-APP, and then remember the output-style knob -- which START set at the time, and which
therefore was not part of the app but part of the entry point. That is three things to get right in
order to do the ordinary thing.

Elise did not reach past it. It hand-rolled `(loop (sleep 3600))' guarded by an
interactive-interrupt handler, which answers Ctrl-C and nothing else: no shutdown hooks, no
restored handlers, and a supervisor's stop signal could only be answered by killing the
process. The gap was one layer above where it showed, which is the argument for closing it
here rather than porting the symptom."
  (srv:serve-forever (%build-app agent agent-name title responder intro footer dev
                                 theme-css dictionary gate conversation-key make-agent
                                 grant-verifier audience sessions conversation-idle-seconds
                                 (%resolve-transport transport server) embed-origins
                                 trusted-replies stream-text render-item
                                 (if (eq surface :command-line)
                                     (surface-from-arguments (uiop:command-line-arguments))
                                     surface)
                                 retrieve)
                     :server server :port port :host host :debug debug :log log
                     :name name :banner banner :signals signals :on-ready on-ready))

;;; STOP is re-exported straight from hyperion/server (see :import-from above).

;;; --------------------------------------------------------------------------
;;; Hot-reload dev loop -- now hyperion/dev ("Figwheel for CL"). The whole
;;; watcher (snapshot/recompile/restart-around-persistent-state + the compile-
;;; error overlay) lives in Hyperion; UNWATCH / RELOAD! / MARK-RELOADED are
;;; re-exported straight from there (see the package :import-from). WATCH stays a
;;; thin wrapper only to preserve Praxeon's historical convenience of defaulting
;;; to Praxeon's src/.
;;; --------------------------------------------------------------------------
(defun watch (builder &key paths systems (interval 0.5))
  "Start a hot-reload dev server (see hyperion/dev:watch). BUILDER is a thunk
returning a fresh Clack handler, reusing a *persistent* agent so the conversation
survives reloads. PATHS default to Praxeon's src/; SYSTEMS lists extra ASDF systems
whose src/ to also watch (e.g. '(\"hyperion\") to co-develop the framework).
Returns the dev handle; stop with UNWATCH."
  (dev:watch builder :paths paths
                     :system (unless (or paths systems) "praxeon")
                     :systems systems
                     :interval interval))
