;;;; chat-ui.lisp --- the chat widget's parts, shared by the full page and the embed panel (#67).
;;;;
;;;; praxeon/web serves a conversation as a full page (GET /) and, for another site's page, as a
;;;; panel in an iframe (GET /embed/panel), opened by the loader script it serves at /embed.js.
;;;; Both are made of the parts here: the stylesheet, the transcript bubbles, the composer, the
;;;; acknowledgment gate, and the scripts that keep the transcript up to date. praxeon/web keeps
;;;; the routes, the conversations and the turns, and composes the pages from these.
;;;;
;;;; THE EMBED HAND-OFF. The panel is served without a session, because a page in an iframe
;;;; cannot send a header on its own navigation and a third-party cookie is not sent. It holds
;;;; the composer, disabled, and the transport element in a <template>. Then:
;;;;   1. The panel posts {type: "praxeon:grant-needed"} to its parent. The message carries
;;;;      nothing secret, so it is posted to any origin.
;;;;   2. The loader, in the host page, checks that the message came from its own iframe and from
;;;;      the service's origin. It POSTs to the host's own grant URL (data-grant-url), which
;;;;      answers {"grant": TOKEN} for the signed-in viewer, and posts {type: "praxeon:grant",
;;;;      grant: TOKEN} to the iframe, addressed to the service's origin only.
;;;;   3. The panel accepts a grant only from its parent and only from an origin the app allows
;;;;      (:EMBED-ORIGINS). It exchanges it at POST /embed/session, keeps the session id in
;;;;      memory, sends it on every htmx request through the body's hx-headers, starts the
;;;;      transport and enables the composer.
;;;;   4. When a request is refused with 401, because the session ended, the panel asks for a new
;;;;      grant as in step 1, and the next session replaces the old one.
;;;; The grant never appears in a URL, so it cannot reach a log or a Referer header.
;;;;
;;;; Nothing here loads an AMD or UMD loader or assigns window.htmx: a host page whose htmx is
;;;; set by the time an AMD loader runs would lose it (the embedding requirement on #67).

(cl:defpackage #:praxeon/chat-ui
  (:use #:cl)
  (:local-nicknames (#:hjs #:hyperion/js)
                    (#:md #:hyperion/markdown)  ; safe Markdown -> HTML for bubbles
                    (#:out #:hyperion/output))
  ;; Parenscript matches its own macros by symbol identity, so these are the real ones.
  (:import-from #:parenscript #:chain #:@ #:create #:new)
  (:export #:*chat-css* #:chat-js #:events-js #:gate-modal #:user-bubble #:assistant-bubble #:reply-html
           #:composer #:stop-button #:embed-panel-js #:embed-loader-js
           #:chat-fragment #:chat-fragment-css #:chat-fragment-js))

(cl:in-package #:praxeon/chat-ui)

(defparameter *chat-css*
  "[hidden]{display:none!important}html,body{height:100%;margin:0}body{display:flex;flex-direction:column;background:#fff}.px-head{flex:0 0 auto;padding:.55rem 1rem;border-bottom:1px solid #e3e8ee;background:#f6f8fa}.px-head .title{margin-bottom:.1rem}#chat{flex:1 1 auto;overflow-y:auto;padding:1rem 1rem .35rem;background:#fff}.px-foot{flex:0 0 auto;padding:.6rem 1rem .8rem;border-top:1px solid #d7dee6;background:#e9edf2;box-shadow:0 -1px 5px rgba(12,22,44,.07)}#status{min-height:1.15em;margin:.15rem 0 .45rem}#msg{resize:vertical;min-height:2.6em;max-height:40vh}.message.px-user .message-header{background-color:#4a72b0}.message.px-user .message-body{background-color:#eef3fb;border-color:#c3d5ef}.message.px-assistant .message-header{background-color:#7a8699}.message.px-assistant .message-body{background-color:#f5f6f8;border-color:#d5dae2}"
  "Full-height chat layout: fixed header, scrolling transcript, fixed bottom input. Its first rule
hides every element with the hidden attribute: Bulma's .button sets display, which otherwise
beats the browser's own rule for the attribute, and the Stop button showed with no turn running
(#1565). This stylesheet owns the whole page, the chat page's and the embed panel's.")

(defun chat-js ()
  "The chat interaction JS, composed at render time from Hyperion's generic,
selector-parametrized Parenscript helpers (the CL->JS dogfood): keep #chat pinned
to the bottom, and make #msg an auto-growing box where Enter sends and Shift+Enter
inserts a newline. Generated per render (not baked at load) so it honors the
current output style -- pretty in dev, compact in prod. Each helper is its own
IIFE, joined with ';' so they run as separate statements."
  (format nil "~A;~%~A;~%~A;"
          (hjs:stick-to-bottom-js "#chat")
          (hjs:autogrow-textarea-js "#msg")
          (hjs:enter-submits-js "#msg")))

(defparameter *gate-js*
  "(function(){var g=document.getElementById('px-gate');if(!g)return;try{if(sessionStorage.getItem('px-gate-ack')==='1'){g.classList.remove('is-active');return;}}catch(e){}var b=document.getElementById('px-gate-accept');if(b)b.addEventListener('click',function(){try{sessionStorage.setItem('px-gate-ack','1');}catch(e){}g.classList.remove('is-active');var m=document.getElementById('msg');if(m)m.focus();});})();"
  "Entry-gate dismissal: on accept, remember in sessionStorage (per browser session)
and hide; on load, if already acknowledged this session, hide immediately.")

(defun gate-modal (gate)
  "An acknowledgment gate: a Bulma modal, active by default, the visitor must accept
before using the app. GATE is a plist (:title :body :accept). Active-by-default is
fail-safe -- with JS disabled it stays up, so the app is never used un-acknowledged."
  (spinneret:with-html-string
    (:div :id "px-gate" :class "modal is-active"
      (:div :class "modal-background")
      (:div :class "modal-card"
        (:header :class "modal-card-head"
          (:p :class "modal-card-title" (getf gate :title)))
        (:section :class "modal-card-body"
          (:p (getf gate :body)))
        (:footer :class "modal-card-foot is-justify-content-flex-end"
          (:button :id "px-gate-accept" :class "button is-primary"
                   (getf gate :accept)))))
    (:script :type "text/javascript" (:raw *gate-js*))))

(defun user-bubble (msg &key (images t) (links t))
  "The viewer's own message, rendered as Markdown. Raw HTML is escaped. IMAGES and LINKS are
passed to `hyperion/markdown:render'; by default images and links render, as they always have,
because the text is what this viewer typed. An app that shows other people's messages in this
bubble passes :IMAGES NIL :LINKS :TEXT."
  (spinneret:with-html-string
    (:article :class "message px-user"
      (:div :class "message-header" (:p "you"))
      ;; Render as Markdown so paragraphs/blank lines and formatting are preserved
      ;; faithfully. Safe by default -- md:render escapes raw HTML in user input.
      (:div :class "message-body content" (:raw (md:render msg :images images :links links))))))

(defun reply-html (text &key (images nil) (links :text))
  "TEXT, a model's reply, as HTML from its Markdown, with no bubble around it. IMAGES and LINKS are
ASSISTANT-BUBBLE's, and so are their defaults: no image and no link to follow. Raw HTML is escaped."
  (md:render text :images images :links links))

(defun assistant-bubble (name msg &key (images nil) (links :text))
  "A model's reply from NAME, rendered as Markdown in `hyperion/markdown:render''s mode for
untrusted text by default (#1119): an image renders as its alt text, with no IMG element, and a
link as its text, with no HREF. A model's reply can contain text it was given by someone else,
such as a web page or a document, and an image in it is fetched as soon as it is shown, with no
click, which can send data to the image's host. In a desktop webview, following a link replaces
the app's own page.

An app whose replies are trusted passes :IMAGES T :LINKS T, as praxeon/web does when it is
started with :TRUSTED-REPLIES T. Raw HTML is escaped either way."
  ;; px-user / px-assistant are *neutral* style hooks with default colors in
  ;; *CHAT-CSS*; an app recolors them via its own :theme-css (see START), so
  ;; app-specific look stays at the app level -- this layer is app-agnostic.
  (spinneret:with-html-string
    (:article :class "message px-assistant"
      (:div :class "message-header" (:p name))
      ;; LLM replies are Markdown (lists, code fences, emphasis); render them.
      (:div :class "message-body content" (:raw (reply-html msg :images images :links links))))))

(defun events-js ()
  "The page's stream client, for a page with a #px-events element. It opens an EventSource on the
element's data-px-events URL, from the cursor in #px-cursor, and gives each event's data to
htmx.swap, which appends the items to #chat and makes the out-of-band swaps.

The browser reconnects a dropped stream by itself, sending Last-Event-ID. When the server refuses
the stream instead, which is what a spent ticket gets, the EventSource closes, and this opens a new
one after two seconds, from the cursor the page has reached. With data-px-ticket, the URL a stream
ticket is asked for, each stream first gets a ticket there, sending the hx-headers of the nearest
element that has them, and passes it as `ticket'; a ticket refused with 401 dispatches
`px-unauthorized' on the body.

It runs at load, and is also window.pxStartEvents, which the embed panel calls once it has a
session and has put #px-events in the page."
  (out:js-string
   '(funcall
     (lambda ()
      (let ((start
             (lambda ()
               (let ((el (chain document (get-element-by-id "px-events"))))
                 (when el
                   ;; LET* because the later bindings call the earlier ones: Parenscript renames a
                   ;; parallel LET's bindings.
                   (let* ((url (chain el (get-attribute "data-px-events")))
                          (ticket-url (chain el (get-attribute "data-px-ticket")))
                          (cursor (lambda ()
                                    (let ((c (chain document (get-element-by-id "px-cursor"))))
                                      (if c (@ c value) ""))))
                          (session-headers
                            (lambda ()
                              (let ((h (chain el (closest "[hx-headers]"))))
                                (if h
                                    (chain *json* (parse (chain h (get-attribute "hx-headers"))))
                                    (create)))))
                          (begin nil)
                          (connect
                            (lambda (ticket)
                              (let ((source (new (*event-source
                                                  (+ url "?after=" (encode-u-r-i-component (funcall cursor))
                                                     (if ticket
                                                         (+ "&ticket=" (encode-u-r-i-component ticket))
                                                         ""))))))
                                (setf (@ source onmessage)
                                      (lambda (e)
                                        (chain htmx (swap "#chat" (@ e data)
                                                          (create swap-style "beforeend")))))
                                (setf (@ source onerror)
                                      (lambda ()
                                        ;; 2 is CLOSED: the server refused the stream, so the browser
                                        ;; will not retry it.
                                        (when (= (@ source ready-state) 2)
                                          (set-timeout begin 2000))))))))
                     (setf begin
                           (lambda ()
                             (if ticket-url
                                 (chain (fetch ticket-url (create method "POST"
                                                                  headers (funcall session-headers)))
                                        (then (lambda (r)
                                                (if (@ r ok)
                                                    (chain r (json))
                                                    (chain *promise (reject r)))))
                                        (then (lambda (j) (funcall connect (@ j ticket))))
                                        (catch (lambda (r)
                                                 ;; A refused session: the embed panel asks its host
                                                 ;; for a new grant when it hears this.
                                                 (when (and r (= (@ r status) 401))
                                                   (chain document body
                                                          (dispatch-event
                                                           (new (*custom-event "px-unauthorized")))))
                                                 (set-timeout begin 5000))))
                                 (funcall connect nil))))
                     (funcall begin)))))))
        (setf (@ window px-start-events) start)
        (funcall start))))))

(defparameter +composer-placeholder+
  "Say something…  (Enter to send · Shift+Enter for a newline)"
  "The composer's placeholder text when the host gives none.")

(defparameter +composer-reset-js+
  "if(event.detail.successful)if(event.detail.elt===this)this.reset()"
  "The form's htmx:afterRequest handler: clear the form after its own post succeeded. A refused
post (a 4xx or 5xx response, or no response) leaves the message in the box. The check on
event.detail.elt skips requests from elements inside the form, such as the Stop button.")

(defun %check-hidden-fields (fields)
  (unless (and (listp fields)
               (every (lambda (f)
                        (and (consp f) (stringp (car f)) (plusp (length (car f)))
                             (stringp (cdr f)) (string/= (car f) "message")))
                      fields))
    (error "praxeon/chat-ui:composer: :hidden-fields must be a list of (NAME . VALUE) pairs of strings, and no NAME may be \"message\", which is the box itself: ~S"
           fields)))

(defun composer (&key disabled (action "/api/message") cancel-action label
                      (placeholder +composer-placeholder+) (autofocus (not disabled)) maxlength
                      hidden-fields hx-target (hx-swap "none") hx-include)
  "The message form: a multiline box and a Send button, posting to ACTION, /api/message by
default, which is the route praxeon/web serves. A host app that renders the chat parts in its
own page passes its own route, for example one under a prefix or one per conversation. The
message comes back through the poll or the stream, like every other item, so the POST's own
response has nothing to swap. DISABLED renders both disabled, for the embed panel until it has a
session.

The form is cleared after its post succeeds, not when it is submitted, so a message the host
refuses stays in the box (#1335).

With CANCEL-ACTION, the form also has a Stop button (STOP-BUTTON), hidden until an update shows
it, which posts to CANCEL-ACTION. praxeon/web passes /api/cancel (#1339).

A host that uses the composer in place of its own form can set (#1335):
- LABEL, a string shown as a visible <label> for the box, #msg. With none, there is no label.
- PLACEHOLDER, the box's placeholder text, or NIL for none.
- AUTOFOCUS, true unless DISABLED, and MAXLENGTH, a positive integer, NIL for no limit.
- HIDDEN-FIELDS, a list of (NAME . VALUE) strings sent as hidden inputs with each message. NAME
  may not be \"message\".
- HX-TARGET, HX-SWAP and HX-INCLUDE, the form's htmx attributes. HX-SWAP is \"none\" by default,
  because praxeon/web's response has nothing to show; a host whose response is the rendered
  message sets HX-TARGET and HX-SWAP to append it."
  (check-type action string)
  (check-type cancel-action (or null string))
  (check-type label (or null string))
  (check-type placeholder (or null string))
  (check-type maxlength (or null (integer 1)))
  (check-type hx-target (or null string))
  (check-type hx-swap string)
  (check-type hx-include (or null string))
  (%check-hidden-fields hidden-fields)
  (spinneret:with-html-string
    (:form :hx-post action :hx-swap hx-swap :hx-target hx-target :hx-include hx-include
           :|hx-on::after-request| +composer-reset-js+
      (dolist (f hidden-fields)
        (:input :type "hidden" :name (car f) :value (cdr f)))
      (when label
        (:label :class "label" :for "msg" label))
      (:div :class "field has-addons"
        (:div :class "control is-expanded"
          (:textarea :id "msg" :class "textarea" :name "message" :rows "1"
                     :placeholder placeholder :maxlength maxlength
                     :autofocus (and autofocus t) :disabled disabled))
        (:div :class "control"
          (:button :id "px-send" :class "button is-primary" :disabled disabled "Send"))
        (when cancel-action
          (:div :class "control"
            (:raw (stop-button :action cancel-action :disabled disabled))))))))

(defun stop-button (&key (action "/api/cancel") shown disabled oob)
  "The Stop button, #px-stop, which posts to ACTION to stop the turn that is running. It is hidden
unless SHOWN. praxeon/web sends it with each update, out of band (OOB true), shown while a turn
runs, so it appears when a turn starts and goes when it ends. The POST's response has nothing to
swap: the turn's end comes back through the poll or the stream."
  (check-type action string)
  (spinneret:with-html-string
    (:button :id "px-stop" :type "button" :class "button is-light"
             :hx-post action :hx-swap "none"
             :hidden (not shown) :disabled disabled
             :hx-swap-oob (when oob "true")
             "Stop")))

(defun embed-panel-js ()
  "The embed panel's side of the hand-off in this file's header. It reads the allowed origins
(a JSON array) and the session URL from #px-embed's data-px-origins and data-px-session. On a
session it puts the contents of the <template> #px-live into the page, processes them with htmx,
starts the stream client if the page streams (window.pxStartEvents), and enables #msg,
#px-send and #px-stop."
  (out:js-string
   '(funcall
     (lambda ()
       (let ((cfg (chain document (get-element-by-id "px-embed"))))
         (when cfg
           (let* ((origins (chain *json* (parse (chain cfg (get-attribute "data-px-origins")))))
                  (session-url (chain cfg (get-attribute "data-px-session")))
                  (asking false)
                  (started false)
                  (ask (lambda ()
                         (unless asking
                           (setf asking true)
                           (chain window parent
                                  (post-message (create type "praxeon:grant-needed") "*")))))
                  (start (lambda ()
                           (let ((live (chain document (get-element-by-id "px-live"))))
                             (when live
                               (let ((box (@ live parent-node)))
                                 (chain box (append-child (chain live content (clone-node t))))
                                 (chain live (remove))
                                 (chain htmx (process box)))))
                           (when (@ window px-start-events)
                             (chain window (px-start-events)))
                           (dolist (id (list "msg" "px-send" "px-stop"))
                             (let ((el (chain document (get-element-by-id id))))
                               (when el (setf (@ el disabled) false))))))
                  (exchange
                    (lambda (grant)
                      (chain (fetch session-url
                                    (create method "POST"
                                            headers (create "Authorization" (+ "Grant " grant))))
                             (then (lambda (r)
                                     (if (@ r ok)
                                         (chain r (json))
                                         (chain *promise (reject r)))))
                             (then (lambda (j)
                                     (setf asking false)
                                     (chain document body
                                            (set-attribute "hx-headers"
                                                           (chain *json*
                                                                  (stringify
                                                                   (create "Authorization"
                                                                           (+ "Session "
                                                                              (@ j session)))))))
                                     (unless started
                                       (setf started true)
                                       (funcall start))))
                             (catch (lambda ()
                               ;; A grant that did not open a session: ask again later rather
                               ;; than at once, so a host that keeps sending a bad grant is not
                               ;; asked in a loop.
                               (set-timeout (lambda () (setf asking false) (funcall ask))
                                            5000)))))))
             (chain window
                    (add-event-listener
                     "message"
                     (lambda (e)
                       (let ((d (@ e data)))
                         (when (and (eql (@ e source) (@ window parent))
                                    (>= (chain origins (index-of (@ e origin))) 0)
                                    d
                                    (eql (@ d type) "praxeon:grant")
                                    (eql (typeof (@ d grant)) "string"))
                           (funcall exchange (@ d grant)))))))
             (chain document body
                    (add-event-listener "htmx:responseError"
                                        (lambda (e)
                                          (when (= (@ e detail xhr status) 401)
                                            (funcall ask)))))
             (chain document body (add-event-listener "px-unauthorized" ask))
             (funcall ask))))))))

(defparameter *embed-loader-css*
  ".praxeon-embed-launcher{position:fixed;bottom:1rem;z-index:2147483001;padding:.6rem 1.1rem;border:0;border-radius:999px;background:#3b5b8c;color:#fff;font:inherit;cursor:pointer;box-shadow:0 2px 8px rgba(0,0,0,.25)}.praxeon-embed-panel{position:fixed;bottom:4.5rem;z-index:2147483000;width:380px;max-width:calc(100vw - 2rem);height:min(640px,75vh);background:#fff;border-radius:.5rem;box-shadow:0 4px 24px rgba(0,0,0,.25);overflow:hidden}.praxeon-embed-panel[hidden]{display:none}.praxeon-embed-right{right:1rem}.praxeon-embed-left{left:1rem}.praxeon-embed-frame{display:block;border:0;width:100%;height:100%}@media (max-width:600px){.praxeon-embed-panel{top:0;right:0;bottom:0;left:0;width:auto;max-width:none;height:auto;border-radius:0}.praxeon-embed-launcher.praxeon-embed-open{top:.5rem;bottom:auto}}"
  "The loader's styles in the host page. Every class starts with praxeon-embed-, so none can
match the host's own elements. On a screen 600px wide or less the open panel fills it.")

(defun embed-loader-js (&key (prefix ""))
  "The script served at /embed.js, or at PREFIX/embed.js for an app served under PREFIX, which a
host page on another origin includes with one <script src> tag. It reads the tag's data attributes:
  data-grant-url  required: a URL on the host's own origin that answers a POST with
                  {\"grant\": TOKEN}, a grant for the signed-in viewer minted for this service
                  (`praxeon/ceiling:grant-token'). The request carries the host's cookies.
  data-container  a CSS selector of an element the host page already has: the panel's iframe
                  fills it, with no launcher and nothing laid over the page.
  data-position   without data-container, `left' or `right' (the default): the side of the
                  window where a launcher button and the panel it opens are docked.
  data-label      the launcher's text and the iframe's title, `Chat' by default.
The iframe shows /embed/panel, under PREFIX, from the origin the script was loaded from, and the
script answers its requests for a grant: see the hand-off in this file's header."
  (out:js-string
   `(funcall
     (lambda ()
       (let ((me (@ document current-script)))
         (when me
           (let* ((origin (@ (new (*u-r-l (@ me src))) origin))
                  (grant-url (chain me (get-attribute "data-grant-url")))
                  (container (chain me (get-attribute "data-container")))
                  (side (if (eql (chain me (get-attribute "data-position")) "left") "left" "right"))
                  (label (or (chain me (get-attribute "data-label")) "Chat"))
                  (frame nil)
                  (make-frame
                    (lambda ()
                      (setf frame (chain document (create-element "iframe")))
                      (setf (@ frame src) (+ origin ,(concatenate 'string prefix "/embed/panel")))
                      (setf (@ frame title) label)
                      (setf (@ frame class-name) "praxeon-embed-frame")
                      frame))
                  (send-grant
                    (lambda ()
                      (chain (fetch grant-url (create method "POST" credentials "same-origin"
                                                      headers (create "Accept" "application/json")))
                             (then (lambda (r)
                                     (if (@ r ok)
                                         (chain r (json))
                                         (chain *promise (reject r)))))
                             (then (lambda (j)
                                     (when (and frame (eql (typeof (@ j grant)) "string"))
                                       (chain frame content-window
                                              (post-message (create type "praxeon:grant"
                                                                    grant (@ j grant))
                                                            origin)))))
                             (catch (lambda (e)
                                      (chain console (error "praxeon embed: no grant from data-grant-url" e))))))))
             (if (not grant-url)
                 (chain console (error "praxeon embed: the script tag needs data-grant-url"))
                 (progn
                   (chain window
                          (add-event-listener
                           "message"
                           (lambda (e)
                             (when (and frame
                                        (eql (@ e source) (@ frame content-window))
                                        (eql (@ e origin) origin)
                                        (@ e data)
                                        (eql (@ e data type) "praxeon:grant-needed"))
                               (funcall send-grant)))))
                   (if container
                       (let ((host (chain document (query-selector container))))
                         (if host
                             (chain host (append-child (funcall make-frame)))
                             (chain console (error "praxeon embed: no element matches data-container"))))
                       (let ((css (chain document (create-element "style")))
                             (button (chain document (create-element "button")))
                             (panel (chain document (create-element "div"))))
                         (setf (@ css text-content) ,*embed-loader-css*)
                         (chain document head (append-child css))
                         (setf (@ panel id) "praxeon-embed-panel")
                         (setf (@ panel class-name) (+ "praxeon-embed-panel praxeon-embed-" side))
                         (setf (@ panel hidden) t)
                         (setf (@ button type) "button")
                         (setf (@ button class-name) (+ "praxeon-embed-launcher praxeon-embed-" side))
                         (setf (@ button text-content) label)
                         (chain button (set-attribute "aria-controls" "praxeon-embed-panel"))
                         (chain button (set-attribute "aria-expanded" "false"))
                         (chain button
                                (add-event-listener
                                 "click"
                                 (lambda ()
                                   ;; The iframe is made on first open, so a page whose viewer
                                   ;; never opens the panel costs the service nothing.
                                   (unless frame (chain panel (append-child (funcall make-frame))))
                                   (setf (@ panel hidden) (not (@ panel hidden)))
                                   (chain button (set-attribute "aria-expanded"
                                                                (if (@ panel hidden) "false" "true")))
                                   (chain button class-list
                                          (toggle "praxeon-embed-open" (not (@ panel hidden)))))))
                         (chain document body (append-child panel))
                         (chain document body (append-child button)))))))))))))

;;; --- the chat fragment, for a host app's own page (#1544) -------------------------------------
;;;
;;; CHAT-FRAGMENT is a chat that a host app puts in its own page, with no iframe: a transcript, a
;;; status line and a composer, driven by CHAT-FRAGMENT-JS against a praxeon/web app served with
;;; :SURFACE :SERVICE (#1338), such as one persona's app under `praxeon/assistant'. It uses no
;;; Bulma class and its stylesheet, CHAT-FRAGMENT-CSS, has no rule for html, body or :root: every
;;; selector starts with .px-chat. The host themes it with custom properties, set on the fragment
;;; or on any element around it, and each falls back to Bulma's variable when the page has Bulma:
;;;   --px-chat-font, --px-chat-font-size   the font; the host's own by default
;;;   --px-chat-text, --px-chat-bg          the text and the background (--bulma-text,
;;;                                         --bulma-scheme-main)
;;;   --px-chat-accent, --px-chat-accent-text  the user's messages and the Send button
;;;                                         (--bulma-link, --bulma-link-invert)
;;;   --px-chat-reply-bg                    the replies (--bulma-background)
;;;   --px-chat-border                      the composer's borders (--bulma-border)
;;;   --px-chat-radius                      the corners (--bulma-radius)
;;; The rules are not in a cascade layer, because an unlayered rule, such as each of Bulma's,
;;; wins over a layered one whatever its specificity. The element's hidden attribute always hides
;;; it, because a rule that sets display would otherwise win over the browser's own [hidden] rule.

(defparameter +fragment-labels+
  '(:send "Send" :stop "Stop" :placeholder "Write a message" :input "Message"
    :error "The reply could not be finished." :stopped "Stopped."
    :unavailable "The assistant could not be reached."
    ;; The question before a tool runs (#1618).
    :approval-title "Allow this action?" :approval-allow "Allow" :approval-decline "Don't allow"
    :approval-untrusted "The assistant has read content from outside this conversation, and that content may have asked for this. Check the details before you allow it."
    :approval-untrusted-unknown "The assistant may have read content from outside this conversation. Check the details before you allow it."
    :approval-hidden "{n} more characters are not shown." :approval-show-all "Show all"
    :approval-allowed "Allowed." :approval-declined "Not allowed."
    :approval-timeout "There was no answer in time, so it was not done."
    :approval-stopped "The turn ended before an answer, so it was not done.")
  "The fragment's words, as a plist. A host passes :LABELS to CHAT-FRAGMENT with any of these keys
to replace them, for its own wording or language. :APPROVAL-HIDDEN has {n} where the number goes.")

(defun %fragment-api-p (api)
  "True when API is a path on the page's own site that the script can put its own paths after. It
starts with one `/', not with `//' or `/\\', which a browser reads as another host. It is not
`/' alone and does not end with `/', because the script adds `/api/...' and `//api/...' names a
host called api. It has no control character, because a browser's URL parser removes a tab or a
newline, so `/<tab>/x' is read as `//x'."
  (and (stringp api) (> (length api) 1) (char= (char api 0) #\/)
       (not (member (char api 1) '(#\/ #\\)))
       (char/= (char api (1- (length api))) #\/)
       (notany (lambda (c) (or (< (char-code c) 32) (= (char-code c) 127))) api)))

(defun chat-fragment (&key api (id nil) labels markdown (csrf-token (hyperion/csrf:current-token)))
  "A chat for a host app's own page: HTML for a transcript, a status line and a composer, which
CHAT-FRAGMENT-JS connects to API, the path of a praxeon/web app served with :SURFACE :SERVICE,
such as \"/assistant/p/lead\", with no `/' at the end. API must be a path on the page's own site,
so it starts with `/' and not with `//', it is not `/' alone, and it has no control
character. The script sends the requests from the host's page, so
they carry its cookies, and the app's :CONVERSATION-KEY picks the user's conversation. ID, if given,
is the root element's id. LABELS replaces any of +FRAGMENT-LABELS+.

MARKDOWN, when true, shows each finished reply formatted, as ASSISTANT-BUBBLE does: the app at API
renders its Markdown as HTML (REPLY-HTML), with an image as its alt text and a link as its text,
unless that app was made with :TRUSTED-REPLIES. The reply still being written, and the user's own
messages, are shown as text. The default, NIL, shows every message as text.

CSRF-TOKEN is sent as the X-CSRF-Token header of every POST the script makes, for a host whose
routes are wrapped in hyperion/csrf:wrap-csrf. It defaults to hyperion/csrf:current-token, which is
the token of the request being answered when the page is rendered inside WRAP-CSRF, and NIL
otherwise, in which case no token is sent.

The page also needs CHAT-FRAGMENT-CSS and CHAT-FRAGMENT-JS. The fragment fills the height of the
element it is put in, so the host sizes that element."
  (unless (%fragment-api-p api)
    (error "praxeon/chat-ui:chat-fragment: :API must be a path on the page's own site, starting with / and not with // or /\\, not / alone, not ending with /, and with no control character, not ~S." api))
  (check-type id (or null string))
  (check-type csrf-token (or null string))
  (unless (and (listp labels) (evenp (length labels))
               (loop for (k v) on labels by #'cddr
                     always (and (getf +fragment-labels+ k) (stringp v))))
    (error "praxeon/chat-ui:chat-fragment: :LABELS must be a plist of strings with keys from ~S, not ~S."
           (loop for k in +fragment-labels+ by #'cddr collect k) labels))
  ;; The user must be told how much of the call is not shown.
  (unless (search "{n}" (getf labels :approval-hidden "{n}"))
    (error "praxeon/chat-ui:chat-fragment: the label :APPROVAL-HIDDEN must have {n} where the number of hidden characters goes."))
  (flet ((label (k) (or (getf labels k) (getf +fragment-labels+ k))))
    (spinneret:with-html-string
      (:div :class "px-chat" :id id
            :data-px-chat-api api
            :data-px-chat-csrf csrf-token
            :data-px-chat-markdown (when markdown "true")
            :data-px-chat-error (label :error)
            :data-px-chat-stopped (label :stopped)
            :data-px-chat-unavailable (label :unavailable)
            :data-px-chat-approval-title (label :approval-title)
            :data-px-chat-approval-allow (label :approval-allow)
            :data-px-chat-approval-decline (label :approval-decline)
            :data-px-chat-approval-untrusted (label :approval-untrusted)
            :data-px-chat-approval-untrusted-unknown (label :approval-untrusted-unknown)
            :data-px-chat-approval-hidden (label :approval-hidden)
            :data-px-chat-approval-show-all (label :approval-show-all)
            :data-px-chat-approval-allowed (label :approval-allowed)
            :data-px-chat-approval-declined (label :approval-declined)
            :data-px-chat-approval-timeout (label :approval-timeout)
            :data-px-chat-approval-stopped (label :approval-stopped)
        (:div :class "px-chat-log" :role "log" :aria-live "polite"
          (:div :class "px-chat-msg px-chat-reply px-chat-draft" :hidden t))
        (:p :class "px-chat-status" :role "status" :hidden t)
        (:form :class "px-chat-form"
          (:textarea :class "px-chat-input" :rows "1" :aria-label (label :input)
                     :placeholder (label :placeholder))
          (:button :type "submit" :class "px-chat-send" (label :send))
          (:button :type "button" :class "px-chat-stop" :hidden t (label :stop)))))))

(defparameter +fragment-radius+ "var(--px-chat-radius,var(--bulma-radius,.375rem))")
(defparameter +fragment-border+ "var(--px-chat-border,var(--bulma-border,#dbdbdb))")
(defparameter +fragment-accent+ "var(--px-chat-accent,var(--bulma-link,#485fc7))")
(defparameter +fragment-accent-text+ "var(--px-chat-accent-text,var(--bulma-link-invert,#fff))")

(defun chat-fragment-css ()
  "The fragment's stylesheet, for a <style> element or a stylesheet the host serves. Every selector
starts with .px-chat; see the custom properties above CHAT-FRAGMENT."
  (format nil "~{~A~}"
          (list
           ".px-chat{display:flex;flex-direction:column;box-sizing:border-box;height:100%;min-height:12rem;"
           "font-family:var(--px-chat-font,inherit);font-size:var(--px-chat-font-size,inherit);"
           "color:var(--px-chat-text,var(--bulma-text,inherit));"
           "background:var(--px-chat-bg,var(--bulma-scheme-main,transparent))}"
           ".px-chat *,.px-chat *::before,.px-chat *::after{box-sizing:border-box}"
           ".px-chat [hidden]{display:none!important}"
           ".px-chat .px-chat-log{flex:1 1 auto;min-height:0;overflow-y:auto;padding:.75rem;"
           "display:flex;flex-direction:column;gap:.5rem}"
           ".px-chat .px-chat-msg{max-width:85%;margin:0 .75rem;padding:.5rem .75rem;line-height:1.45;"
           "white-space:pre-wrap;overflow-wrap:anywhere;border-radius:" +fragment-radius+ "}"
           ;; Clipped, because combining marks can be stacked to draw over the card below or above.
           ".px-chat .px-chat-log .px-chat-msg{flex:none;margin:0;overflow:hidden}"
           ".px-chat .px-chat-user{align-self:flex-end;background:" +fragment-accent+ ";color:"
           +fragment-accent-text+ "}"
           ".px-chat .px-chat-reply{align-self:flex-start;color:inherit;"
           "background:var(--px-chat-reply-bg,var(--bulma-background,#f5f5f5))}"
           ".px-chat .px-chat-draft{opacity:.8}"
           ;; A reply shown from its Markdown. Each rule sets what Bulma's reset of the same element
           ;; takes away, or what its rule for it adds.
           ".px-chat .px-chat-log .px-chat-md{white-space:normal}"
           ".px-chat .px-chat-md p,.px-chat .px-chat-md ul,.px-chat .px-chat-md ol,"
           ".px-chat .px-chat-md pre,.px-chat .px-chat-md table,.px-chat .px-chat-md blockquote,"
           ".px-chat .px-chat-md hr{margin:0 0 .6em;padding:0}"
           ".px-chat .px-chat-md h1,.px-chat .px-chat-md h2,.px-chat .px-chat-md h3,"
           ".px-chat .px-chat-md h4,.px-chat .px-chat-md h5,.px-chat .px-chat-md h6{"
           "margin:0 0 .4em;padding:0;font-size:1em;font-weight:600;line-height:1.3;color:inherit}"
           ".px-chat .px-chat-md h1{font-size:1.25em}.px-chat .px-chat-md h2{font-size:1.15em}"
           ".px-chat .px-chat-md strong{font-weight:600;color:inherit}"
           ".px-chat .px-chat-md ul{list-style:disc outside;padding-left:1.5em}"
           ".px-chat .px-chat-md ol{list-style:decimal outside;padding-left:1.8em}"
           ".px-chat .px-chat-md li ul,.px-chat .px-chat-md li ol{margin:0}"
           ".px-chat .px-chat-md code{padding:.1em .3em;font-family:ui-monospace,monospace;font-size:.9em;"
           "color:inherit;background:rgba(127,127,127,.18);border-radius:.2em}"
           ;; Long lines and wide tables scroll in their own box.
           ".px-chat .px-chat-md pre{padding:.5em .7em;overflow-x:auto;white-space:pre;color:inherit;"
           "background:rgba(127,127,127,.18);border-radius:" +fragment-radius+ "}"
           ".px-chat .px-chat-md pre code{padding:0;white-space:inherit;background:transparent}"
           ".px-chat .px-chat-md table{display:block;max-width:100%;overflow-x:auto;"
           "border-collapse:collapse;color:inherit;background:transparent}"
           ".px-chat .px-chat-md th,.px-chat .px-chat-md td{padding:.25em .6em;color:inherit;"
           "overflow-wrap:normal;border:1px solid " +fragment-border+ "}"
           ".px-chat .px-chat-md th{font-weight:600}"
           ".px-chat .px-chat-md blockquote{padding-left:.8em;border-left:3px solid " +fragment-border+ "}"
           ".px-chat .px-chat-md hr{height:0;border:0;border-top:1px solid " +fragment-border+ "}"
           ".px-chat .px-chat-md a{color:inherit;text-decoration:underline}"
           ".px-chat .px-chat-md img{max-width:100%;height:auto}"
           ".px-chat .px-chat-md > :last-child{margin-bottom:0}"
           ".px-chat .px-chat-note{align-self:center;font-size:.875em;opacity:.75}"
           ".px-chat .px-chat-approval{align-self:stretch;display:flex;flex-direction:column;gap:.4rem;"
           "flex:none;padding:.6rem .75rem;overflow-wrap:anywhere;border:1px solid " +fragment-border+ ";"
           "border-radius:" +fragment-radius+ "}"
           ;; Combining marks can be stacked to draw over what is above and below the text, so each
           ;; part clips what leaves its own box. The box is as tall as its lines, so no line is cut.
           ".px-chat .px-chat-approval p,.px-chat .px-chat-approval pre{flex:none;margin:0;overflow:hidden}"
           ".px-chat .px-chat-approval-title{font-weight:600}"
           ".px-chat .px-chat-approval-name,.px-chat .px-chat-approval-args{"
           "font-family:ui-monospace,monospace;font-size:.875em}"
           ;; Every property that Bulma's rule for pre sets, so that nothing of the text is cut off or
           ;; scrolled out of sight.
           ".px-chat .px-chat-approval .px-chat-approval-args{margin:0;padding:0;white-space:pre-wrap;"
           "overflow-wrap:anywhere;color:inherit;background:transparent;direction:ltr}"
           ".px-chat .px-chat-approval-warning{font-weight:600}"
           ".px-chat .px-chat-approval-choices{display:flex;flex-wrap:wrap;gap:.5rem}"
           ".px-chat .px-chat-approval button{margin:0;padding:.4rem .9rem;font:inherit;line-height:1.5;"
           "cursor:pointer;background:transparent;color:inherit;border:1px solid " +fragment-border+ ";"
           ;; A host's rule that takes the pointer from every [aria-disabled=true] would keep a choice
           ;; from ever being what a click hits, so from ever becoming usable.
           "pointer-events:auto;border-radius:" +fragment-radius+ "}"
           ".px-chat .px-chat-approval button.px-chat-approval-allow{background:" +fragment-accent+ ";color:"
           +fragment-accent-text+ "}"
           ".px-chat .px-chat-approval button[aria-disabled=true]{opacity:.5;cursor:default}"
           ".px-chat .px-chat-status{margin:0;padding:.25rem .75rem;font-size:.875em}"
           ".px-chat .px-chat-form{display:flex;gap:.5rem;align-items:flex-end;margin:0;"
           "padding:.5rem .75rem .75rem;border-top:1px solid " +fragment-border+ "}"
           ".px-chat .px-chat-input{flex:1 1 auto;min-width:0;min-height:2.5em;max-height:10em;"
           "resize:vertical;margin:0;padding:.4rem .6rem;font:inherit;color:inherit;"
           "background:var(--px-chat-bg,var(--bulma-scheme-main,#fff));"
           "border:1px solid " +fragment-border+ ";border-radius:" +fragment-radius+ "}"
           ".px-chat .px-chat-send,.px-chat .px-chat-stop{flex:0 0 auto;margin:0;padding:.4rem .9rem;"
           "font:inherit;line-height:1.5;cursor:pointer;border:1px solid transparent;"
           "border-radius:" +fragment-radius+ "}"
           ".px-chat .px-chat-send{background:" +fragment-accent+ ";color:" +fragment-accent-text+ "}"
           ".px-chat .px-chat-stop{background:transparent;color:inherit;border-color:"
           +fragment-border+ "}")))

(defun chat-fragment-js ()
  "The fragment's script. At load it connects every .px-chat element with data-px-chat-api in the
page; window.pxChatStart(ELEMENT) connects one put in the page later. Connecting is done once per
element, and not at all when data-px-chat-api is not a path on the page's own origin. Before each
request the script checks that API followed by the request's path is a URL on the page's own
origin, and makes no request when it is not.

For a fragment it: posts API/api/conversations for the user's conversation and shows its
transcript; posts each message to API/api/conversations/ID/messages, as JSON; polls
API/api/conversations/ID/events from its cursor while a turn runs or a message is waiting for
its turn, and only then; shows the Stop button while a turn runs, which posts API/api/cancel; and
shows the reply as the model writes it, at the end of the transcript. Every POST carries
data-px-chat-csrf, when the element has it, as the X-CSRF-Token header. Enter sends and
Shift+Enter starts a new line.

When the conversation could not be opened, the next message opens it first. A poll that fails
is tried again after 2, 4, 8, 16 and then 30 seconds, six times at most; it is not tried again
after a 4xx answer other than 404, or once the fragment is no longer in the page. A poll answered
with 404 means the app no longer has the conversation, and the fragment opens a new one after the
same waits, counted with the failures: a successful poll resets the count, and opening a
conversation does not. Sending a message starts the polls again. Messages
are shown as text, never as HTML, except a finished reply in an element with data-px-chat-markdown
(CHAT-FRAGMENT's :MARKDOWN): the script then asks for each reply's HTML with html=1, and puts in the
page what the app at API rendered. A turn that failed shows the fragment's error label, not the
error's text.

When the app asks before a tool runs (:APPROVALS, #1618), the transcript gets a card with the
question, the tool's name, its arguments and a button for each choice, which posts
API/api/conversations/ID/approvals/AID. More than 600 characters or 10 lines of arguments are cut,
with the number of characters not shown and a button that shows all of them. The buttons for the
choices are aria-disabled, and do nothing, until they have been in view in the same place for a
second, with nothing over them, so a click meant for something else is not an answer. An open card stays below the reply that
is being written. The buttons are replaced by what
was decided. The card has the class px-chat-approval-open while it waits, so a host page can look
for one. An answer that could not be sent says so in the card, and the user can answer again."
  (out:js-string
   '(funcall
     (lambda ()
       (let ((same-origin-p
               (lambda (api)
                 (and api
                      (= (chain api (char-at 0)) "/")
                      (not (= (chain api (char-at 1)) "/"))
                      (not (= (chain api (char-at 1)) "\\"))
                      (let ((a (chain document (create-element "a"))))
                        (setf (@ a href) api)
                        (= (@ a origin) (@ location origin))))))
             (ok-json
               (lambda (r)
                 (if (@ r ok) (chain r (json)) (chain *promise (reject r))))))
         (let ((start
                 (lambda (root)
                   (when (and root (not (@ root px-chat-started))
                              (funcall same-origin-p (chain root (get-attribute "data-px-chat-api"))))
                     (setf (@ root px-chat-started) t)
                     (let* ((api (chain root (get-attribute "data-px-chat-api")))
                            (token (chain root (get-attribute "data-px-chat-csrf")))
                            (markdown (chain root (has-attribute "data-px-chat-markdown")))
                            (log (chain root (query-selector ".px-chat-log")))
                            (draft (chain root (query-selector ".px-chat-draft")))
                            (status (chain root (query-selector ".px-chat-status")))
                            (form (chain root (query-selector ".px-chat-form")))
                            (input (chain root (query-selector ".px-chat-input")))
                            (stop (chain root (query-selector ".px-chat-stop")))
                            (conv nil)
                            (cursor 0)
                            (awaiting -1)
                            (busy nil)
                            (again nil)
                            (failures 0)
                            (halted nil)
                            (watching nil)
                            (cards (create)))
                       (labels ((label (name) (chain root (get-attribute (+ "data-px-chat-" name))))
                                (alive () (and (not halted) (@ root is-connected)))
                                (say (text)
                                  (setf (@ status text-content) (or text "")
                                        (@ status hidden) (not text)))
                                (open-cards ()
                                  (chain *array (from (chain log (query-selector-all ".px-chat-approval-open")))))
                                (to-end ()
                                  ;; A question taller than the pane is shown from its start, so its
                                  ;; buttons are not seen before what they are about.
                                  (let ((card (aref (open-cards) 0)))
                                    (setf (@ log scroll-top)
                                          (if (and card (> (@ card offset-height) (@ log client-height)))
                                              (+ (@ log scroll-top)
                                                 (- (@ (chain card (get-bounding-client-rect)) top)
                                                    (@ (chain log (get-bounding-client-rect)) top)))
                                              (@ log scroll-height)))))
                                (settle ()
                                  ;; The draft goes after what has been decided, and before a question
                                  ;; that is open, so that text cannot push the question out of sight.
                                  ;; The draft moves, not the card, because a moved element loses the focus.
                                  (chain log (insert-before draft (or (aref (open-cards) 0) null))))
                                (request (method path body)
                                  (let ((url (+ api path))
                                        (headers (create "Accept" "application/json"
                                                         "Content-Type" "application/json")))
                                    (when (and token (not (= method "GET")))
                                      (setf (aref headers "X-CSRF-Token") token))
                                    (if (funcall same-origin-p url)
                                        (fetch url
                                               (create method method
                                                       credentials "same-origin"
                                                       headers headers
                                                       body (if body (chain *json* (stringify body)) undefined)))
                                        (progn (setf halted t)
                                               (chain *promise (reject nil))))))
                                (add (kind text html)
                                  ;; HTML is what the service rendered from a reply, or not given.
                                  (let ((el (chain document (create-element "div"))))
                                    (setf (@ el class-name) (+ "px-chat-msg px-chat-" kind))
                                    (if (and markdown (= (typeof html) "string"))
                                        (progn (chain el class-list (add "px-chat-md"))
                                               (setf (@ el inner-h-t-m-l) html))
                                        (setf (@ el text-content) text))
                                    (settle)
                                    (chain log (insert-before el draft))
                                    (to-end)))
                                (make (parent tag kind text)
                                  (let ((el (chain document (create-element tag))))
                                    (setf (@ el class-name) (+ "px-chat-approval-" kind))
                                    (when text (setf (@ el text-content) text))
                                    (chain parent (append-child el))
                                    el))
                                (show-arguments (card text)
                                  ;; Cut by characters and by lines. Characters, not UTF-16 units, so
                                  ;; none is cut in two.
                                  (let* ((chars (chain *array (from text)))
                                         (first (chain chars (slice 0 600) (join "") (split #\Newline)
                                                       (slice 0 10) (join #\Newline)))
                                         (hidden (- (@ chars length)
                                                    (@ (chain *array (from first)) length)))
                                         (pre (make card "pre" "args" first)))
                                    (when (> hidden 0)
                                      (let ((note (make card "p" "hidden"
                                                        (chain (label "approval-hidden")
                                                               (split "{n}") (join (+ "" hidden)))))
                                            (all (make card "button" "show-all" (label "approval-show-all"))))
                                        (setf (@ all type) "button")
                                        (chain all (add-event-listener
                                                    "click"
                                                    (lambda ()
                                                      (let ((focused (= (@ document active-element) all)))
                                                        (setf (@ pre text-content) text)
                                                        (chain note (remove))
                                                        (chain all (remove))
                                                        (when focused (focus-on pre))))))))))
                                (focus-on (el)
                                  ;; Where the focus goes when the button that had it is removed.
                                  (setf (@ el tab-index) -1)
                                  (chain el (focus (create prevent-scroll t))))
                                (shown-p (card button part)
                                  ;; Whether the user can see PART, a list of the edges of what of
                                  ;; BUTTON is inside the transcript and the window. 20 pixels of its
                                  ;; height are enough, or all that a very low transcript can show.
                                  (let* ((left (aref part 0)) (top (aref part 1))
                                         (width (- (aref part 2) left)) (height (- (aref part 3) top))
                                         (whole (chain button (get-bounding-client-rect)))
                                         (opacity 1))
                                    (and (= (@ document visibility-state) "visible")
                                         (> height 0)
                                         (>= height (- (min (@ whole height) (@ log client-height) 20) 1))
                                         (>= width (/ (@ whole width) 2))
                                         ;; From the card up, because a button that waits is faded itself.
                                         (progn
                                           (do ((el (@ card el) (or (@ el parent-element)
                                                                    (@ (chain el (get-root-node)) host))))
                                               ((not el))
                                             (setf opacity (* opacity (@ (get-computed-style el) opacity))))
                                           (>= opacity 0.5))
                                         ;; Nothing is over it, and it is not hidden: its middle, four points near its edges, and
                                         ;; four between. None is in a corner, which can be round.
                                         (chain (array (array .5 .5) (array .02 .5) (array .98 .5)
                                                       (array .5 .06) (array .5 .94) (array .25 .25)
                                                       (array .75 .25) (array .25 .75) (array .75 .75))
                                                (every (lambda (at)
                                                         (chain button (contains
                                                                        (top-at (+ left (* width (aref at 0)))
                                                                                (+ top (* height (aref at 1))))))))))))
                                (top-at (x y)
                                  ;; The element a click at X and Y would hit, inside shadow roots too.
                                  (let ((el (chain document (element-from-point x y))) (inner nil))
                                    (loop while (and el (@ el shadow-root)
                                                     (setf inner (chain el shadow-root (element-from-point x y)))
                                                     (not (eql inner el)))
                                          do (setf el inner))
                                    el))
                                (ready-p (card button &optional event)
                                  ;; Whether BUTTON, one of CARD's choices, can be used: the user has had
                                  ;; it in view, in one place, for a second. A click meant for what was
                                  ;; there before, such as the button of the last question or of a dialog
                                  ;; over the chat, is not an answer. EVENT, if given, is the press or
                                  ;; click: it counts from when the user made it, which is earlier than
                                  ;; now when the page was busy.
                                  (let* ((r (chain button (get-bounding-client-rect)))
                                         (l (chain log (get-bounding-client-rect)))
                                         ;; Not the window's inner size, which a phone's browser may
                                         ;; make smaller while the user has zoomed in.
                                         (page (@ document document-element))
                                         (part (array (max (@ r left) (@ l left) 0) (max (@ r top) (@ l top) 0)
                                                      (min (@ r right) (@ l right) (@ page client-width))
                                                      (min (@ r bottom) (@ l bottom) (@ page client-height))))
                                         (where (if (shown-p card button part)
                                                    (chain (array (@ r left) (@ r top) (@ r width))
                                                           (map (lambda (n) (chain *math (round n)))) (join " "))
                                                    nil))
                                         (now (chain performance (now))))
                                    ;; WATCH looks every 100 ms. After a longer gap, such as in a tab that
                                    ;; was in the background, nobody knows what was there meanwhile.
                                    (when (or (not where) (not (= where (@ button where)))
                                              (> (- now (@ button looked)) 500))
                                      (setf (@ button since) now))
                                    (setf (@ button where) where (@ button looked) now)
                                    (let ((ready (and where
                                                      (>= (- (if event (chain *math (min now (@ event time-stamp))) now)
                                                             (@ button since))
                                                          1000)
                                                      (not (@ card sending)))))
                                      (chain button (set-attribute "aria-disabled" (if ready "false" "true")))
                                      ready)))
                                (check-card (card)
                                  (chain (@ card choices) (query-selector-all "button")
                                         (for-each (lambda (b) (ready-p card b)))))
                                (watch ()
                                  (let ((asked (chain *object (values cards) (filter (lambda (c) (@ c choices))))))
                                    (setf watching (and (@ root is-connected) (> (@ asked length) 0)))
                                    (when watching
                                      (chain asked (for-each check-card))
                                      (set-timeout watch 100))))
                                (answer (id card choice)
                                  (setf (@ card sending) t)
                                  (check-card card)
                                  (setf (@ card note hidden) t halted nil failures 0)
                                  (chain (request "POST" (+ "/api/conversations/" conv "/approvals/"
                                                            (encode-u-r-i-component id))
                                                  (create answer (@ choice id)))
                                         (then (lambda (r)
                                                 ;; 409 is an answer too: it was decided before,
                                                 ;; and the next poll brings how.
                                                 (if (or (@ r ok) (= (@ r status) 409))
                                                     (poll)
                                                     (chain *promise (reject r)))))
                                         (catch (lambda ()
                                                  (setf (@ card sending) nil
                                                        (@ card note text-content) (label "unavailable")
                                                        (@ card note hidden) false)))))
                                (choice-button (id card choice)
                                  (let ((b (make (@ card choices) "button"
                                                 (if (@ choice allow) "allow" "decline")
                                                 (or (@ choice label)
                                                     (label (if (@ choice allow)
                                                                "approval-allow"
                                                                "approval-decline")))))
                                        ;; Whether the press that a click ends began when the button
                                        ;; could be used. UNDEFINED for a click with no press, such as
                                        ;; a screen reader's.
                                        (pressed undefined))
                                    (setf (@ b type) "button")
                                    ;; Not the disabled attribute, which would take the focus away.
                                    (chain b (set-attribute "aria-disabled" "true"))
                                    (chain b (add-event-listener
                                              "pointerdown" (lambda (e) (setf pressed (ready-p card b e)))))
                                    (chain b (add-event-listener
                                              "keydown"
                                              (lambda (e)
                                                (if (@ e repeat)
                                                    ;; A key held since another button had the focus.
                                                    (chain e (prevent-default))
                                                    (setf pressed (ready-p card b e))))))
                                    (chain b (add-event-listener
                                              "click"
                                              (lambda (e)
                                                (let ((began pressed))
                                                  (setf pressed undefined)
                                                  (if (and (ready-p card b e) (not (eql began false)))
                                                      (answer id card choice)
                                                      (unless watching (watch)))))))))
                                (ask (item)
                                  (let* ((el (chain document (create-element "div")))
                                         (title (or (@ item title) (label "approval-title")))
                                         (card (create el el choice-list (@ item choices))))
                                    (setf (@ el class-name) "px-chat-approval px-chat-approval-open")
                                    (chain el (set-attribute "role" "group"))
                                    (chain el (set-attribute "aria-label" title))
                                    (make el "p" "title" title)
                                    (make el "p" "name" (@ item name))
                                    (when (@ item text) (make el "p" "text" (@ item text)))
                                    (when (@ item untrusted)
                                      (make el "p" "warning"
                                            (label (if (= (@ item untrusted) "unknown")
                                                       "approval-untrusted-unknown"
                                                       "approval-untrusted"))))
                                    (let ((estimate (or (@ item estimate) (create))))
                                      (chain *object (keys estimate)
                                             (for-each (lambda (k)
                                                         (make el "p" "estimate"
                                                               (+ k ": " (aref estimate k)))))))
                                    ;; {} is a call with no arguments. Any other value is shown.
                                    (unless (= (or (@ item arguments_text) "{}") "{}")
                                      (show-arguments el (@ item arguments_text)))
                                    (setf (@ card choices) (make el "div" "choices" nil)
                                          (@ card note) (make el "p" "note" nil)
                                          (@ card note hidden) t
                                          (aref cards (@ item id)) card)
                                    (chain (@ item choices)
                                           (for-each (lambda (choice)
                                                       (choice-button (@ item id) card choice))))
                                    (settle)
                                    (chain log (append-child el))
                                    (to-end)
                                    (unless watching (watch))))
                                (decided (item)
                                  (let ((card (aref cards (@ item id))))
                                    (when card
                                      (let ((choice (chain (@ card choice-list)
                                                           (find (lambda (c) (= (@ c id) (@ item choice))))))
                                            (reason (@ item reason))
                                            (focused (chain (@ card el) (contains (@ document active-element)))))
                                        (chain (@ card choices) (remove))
                                        (setf (@ card choices) nil)
                                        (chain (@ card el) class-list (remove "px-chat-approval-open"))
                                        (setf (@ card note text-content)
                                              (+ (label (cond ((= reason "timeout") "approval-timeout")
                                                              ((not (= reason "user")) "approval-stopped")
                                                              ((@ item allowed) "approval-allowed")
                                                              (t "approval-declined")))
                                                 (if (and choice (@ choice label))
                                                     (+ " (" (@ choice label) ")")
                                                     ""))
                                              (@ card note hidden) false)
                                        (when focused (focus-on (@ card note)))))))
                                (render (item)
                                  (let ((kind (@ item kind)))
                                    (cond ((= kind "user") (add "user" (@ item text)))
                                          ((= kind "assistant") (add "reply" (@ item text) (@ item html)))
                                          ((= kind "approval") (ask item))
                                          ((= kind "approval-answered") (decided item))
                                          ((= kind "turn-ended")
                                           (cond ((= (@ item outcome) "error") (add "note" (label "error")))
                                                 ((= (@ item outcome) "halted")
                                                  (add "reply" (@ item message)))
                                                 ((= (@ item outcome) "cancelled")
                                                  (add "note" (label "stopped"))))))))
                                (show (running text)
                                  (let ((changed (not (= (@ draft text-content) (or text "")))))
                                    (when changed (settle))
                                    (setf (@ stop hidden) (not running)
                                          (@ draft text-content) (or text "")
                                          (@ draft hidden) (not text))
                                    ;; Only for new text, so the user can scroll up to read what a
                                    ;; card asks while the turn waits for the answer.
                                    (when (and text changed) (to-end))))
                                (retry (next)
                                  (setf failures (+ failures 1))
                                  (if (> failures 6)
                                      (progn (setf halted t)
                                             (say (label "unavailable")))
                                      (set-timeout (lambda () (when (alive) (funcall next)))
                                                   (min 30000 (* 1000 (expt 2 failures))))))
                                (poll ()
                                  (cond (busy (setf again t))
                                        ((and conv (alive))
                                         (setf busy t)
                                         (chain (request "GET" (+ "/api/conversations/" conv
                                                                  "/events?after=" cursor
                                                                  (if markdown "&html=1" ""))
                                                         nil)
                                                (then (lambda (r)
                                                        (if (= (@ r status) 404)
                                                            (progn (setf conv nil) nil)
                                                            (funcall ok-json r))))
                                                (then (lambda (j)
                                                        (setf busy nil)
                                                        (if j
                                                            (progn
                                                              (chain (@ j items) (for-each render))
                                                              (setf cursor (@ j cursor)
                                                                    failures 0)
                                                              (show (@ j running) (@ j draft))
                                                              (say nil)
                                                              (when (and (alive)
                                                                         (or again (@ j running) (<= cursor awaiting)))
                                                                (setf again nil)
                                                                (set-timeout poll 500)))
                                                            (retry open))))
                                                (catch (lambda (r)
                                                         (setf busy nil)
                                                         (say (label "unavailable"))
                                                         (if (and r (>= (@ r status) 400) (< (@ r status) 500))
                                                             (setf halted t)
                                                             (retry poll))))))))
                                (open ()
                                  (chain (request "POST" "/api/conversations" (create))
                                         (then ok-json)
                                         (then (lambda (j)
                                                 (setf conv (@ j id)
                                                       cursor 0
                                                       awaiting -1
                                                       halted nil
                                                       cards (create)
                                                       (@ log text-content) "")
                                                 (chain log (append-child draft))
                                                 (say nil)
                                                 (poll)
                                                 t))
                                         (catch (lambda () (say (label "unavailable")) false))))
                                (post (text)
                                  (setf halted nil failures 0)
                                  (chain (request "POST" (+ "/api/conversations/" conv "/messages")
                                                  (create message text))
                                         (then ok-json)
                                         (then (lambda (j)
                                                 (setf awaiting (@ j cursor))
                                                 (poll)))
                                         (catch (lambda (r)
                                                  (setf (@ input value) text)
                                                  (if (and r (= (@ r status) 404))
                                                      (open)
                                                      (say (label "unavailable")))))))
                                (send ()
                                  (let ((text (chain input value (trim))))
                                    (when text
                                      (setf (@ input value) "")
                                      (if conv
                                          (post text)
                                          (chain (open)
                                                 (then (lambda (opened)
                                                         (if (and opened conv)
                                                             (post text)
                                                             (setf (@ input value) text))))))))))
                         (chain form (add-event-listener "submit"
                                                         (lambda (e)
                                                           (chain e (prevent-default))
                                                           (send))))
                         (chain input (add-event-listener "keydown"
                                                          (lambda (e)
                                                            (when (and (= (@ e key) "Enter")
                                                                       (not (@ e shift-key))
                                                                       (not (@ e is-composing)))
                                                              (chain e (prevent-default))
                                                              (send)))))
                         (chain stop (add-event-listener "click"
                                                         (lambda ()
                                                           (setf halted nil failures 0)
                                                           (chain (request "POST" "/api/cancel" nil)
                                                                  (then (lambda () (poll)))
                                                                  (catch (lambda () (say (label "unavailable"))))))))
                         (open)))))))
           (setf (@ window px-chat-start) start)
           (chain *array prototype for-each
                  (call (chain document (query-selector-all ".px-chat[data-px-chat-api]")) start))))))))
