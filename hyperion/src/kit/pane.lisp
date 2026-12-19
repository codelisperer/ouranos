;;;; pane.lisp --- a pane that floats over the page, docks on the right, or minimizes (#1544)
;;;;
;;;; FLOATING-PANE writes a panel with three states, which the user switches between from
;;;; its header:
;;;;   - floating: a window over the page, dragged by its header;
;;;;   - docked: fixed to the right edge at the window's full height, with a width the user
;;;;     drags, or changes with the arrow keys on the resize handle;
;;;;   - minimized: the panel is hidden and a launcher button shows in its place.
;;;; Its contents load from a route, as a dock panel's do (hyperion/kit/dock), so this
;;;; component knows nothing about what it shows. praxeon/assistant-pane puts an assistant in
;;;; it; a help pane or a preview would do as well.
;;;;
;;;; THE STATE IS REMEMBERED PER BROWSER. The state, the floating position and the docked
;;;; width are kept in localStorage under "hy-pane:" and the pane's id. Every read and write
;;;; is inside a try, because private windows and some embedded webviews refuse storage, and
;;;; then the pane starts from the app's defaults each time. What is read back is checked: a
;;;; state the app does not offer is ignored, and a position or width is clamped to the
;;;; window, so a pane saved on a larger screen does not open off this one.
;;;;
;;;; THE PAGE MAKES ROOM, NOT THE PANE. Docking sets the class hy-pane-docked-right on <html>
;;;; and the CSS variable --hy-pane-docked-width on it to the docked width. The pane never
;;;; moves the page's content; an app that wants its content beside the pane rather than
;;;; under it adds, for example, `html.hy-pane-docked-right body { margin-right:
;;;; var(--hy-pane-docked-width) }`.
;;;;
;;;; THE KEYBOARD. Every control is a button, labelled for screen readers. Escape minimizes
;;;; the pane only when focus is inside it, and not when the key was pressed in an open dialog
;;;; inside it, so the app's own dialogs keep Escape. The pane is not a modal dialog and does
;;;; not trap focus. Minimizing moves focus to the launcher; restoring moves it to the pane's
;;;; title.
;;;;
;;;; THE APP STYLES IT. Every colour, size and shadow is a --hy-pane-* custom property, and the
;;;; rules are in the cascade layer hy-pane in kit.css, so any rule of the app's own wins over
;;;; them without needing a more specific selector.
;;;;
;;;; THE HOST'S SCRIPTS. Like the dock, nothing here loads a script, defines an AMD or UMD
;;;; module, or assigns window.htmx. PANE-JS, included once per page, starts every pane on the
;;;; page, and window.hyPaneStart starts one added later.

(cl:defpackage #:hyperion/kit/pane
  (:use #:cl)
  (:local-nicknames (#:spin #:spinneret)
                    (#:out #:hyperion/output)
                    (#:page #:hyperion/kit/page))  ; SAFE-HREF-P, for the contents' href
  (:import-from #:parenscript #:chain #:@ #:create #:new #:try)
  (:documentation
   "FLOATING-PANE, a pane that floats, docks on the right or minimizes, whose contents htmx
    loads from a route, and PANE-JS, the script behind it.")
  (:export #:floating-pane #:pane-js #:+pane-states+ #:*pane-texts*))

(in-package #:hyperion/kit/pane)

(defparameter +pane-states+ '(:floating :docked :minimized)
  "The states a pane can be in, in the order its header offers them.")

(defparameter *pane-texts*
  '(:float "Float" :dock "Dock to the right" :minimize "Minimize" :resize "Resize the pane"
    :loading "Loading…")
  "The pane's own words, as a plist. An app passes :TEXTS to FLOATING-PANE with any of these
keys to replace them, for its own wording or language.")

(defun %text (texts key)
  (or (getf texts key) (getf *pane-texts* key)))

(defun %id-p (id)
  "True when ID can be an element id and a storage key here: a letter, then letters, digits,
hyphens and underscores."
  (and (stringp id) (plusp (length id)) (alpha-char-p (char id 0))
       (every (lambda (c) (or (and (char< c (code-char 128)) (alphanumericp c)) (find c "-_")))
              id)))

(defun %state-name (state) (string-downcase (symbol-name state)))

(defun %check (states state dock width min-width max-width height load texts)
  (unless (and (consp states) (subsetp states +pane-states+)
               (= (length states) (length (remove-duplicates states))))
    (error "A pane's :STATES must be a list of some of ~S, each at most once, not ~S."
           +pane-states+ states))
  (unless (member state states)
    (error "A pane's :STATE must be one of its :STATES ~S, not ~S." states state))
  (unless (eq dock :right)
    (error "A pane's :DOCK must be :RIGHT, the only side it docks on, not ~S." dock))
  (unless (and (typep min-width '(integer 120)) (typep max-width 'integer)
               (typep width 'integer) (<= min-width width max-width))
    (error "A pane's widths must be whole numbers of pixels with :MIN-WIDTH (at least 120) <= :WIDTH <= :MAX-WIDTH, not ~S <= ~S <= ~S."
           min-width width max-width))
  (unless (typep height '(integer 120))
    (error "A pane's :HEIGHT must be a whole number of pixels, at least 120, not ~S." height))
  (unless (member load '(:at-once :on-open))
    (error "A pane's :LOAD must be :AT-ONCE or :ON-OPEN, not ~S." load))
  (unless (and (listp texts) (evenp (length texts))
               (loop for (k v) on texts by #'cddr
                     always (and (getf *pane-texts* k) (stringp v))))
    (error "A pane's :TEXTS must be a plist of strings with keys from ~S, not ~S."
           (loop for k in *pane-texts* by #'cddr collect k) texts)))

(defun floating-pane (id title content-href
                      &key (state :floating) (states +pane-states+) (dock :right)
                           (width 380) (min-width 280) (max-width 720) (height 520)
                           (load :at-once) launcher-label launcher-icon header texts)
  "Write a pane and its launcher into SPINNERET:*HTML*. Put them at the end of the page's
<body>, and include PANE-JS once.

ID names the pane: its element id, the launcher's aria-controls, and its storage key. It is a
letter followed by letters, digits, hyphens and underscores. TITLE is shown in its header and
names it for screen readers. CONTENT-HREF is the route htmx loads its contents from: http,
https or relative.

STATE is the state it starts in the first time this browser sees it; after that, the state the
user left it in. STATES is the states the app offers, some of +PANE-STATES+, in any order;
the header has a button for each, and a pane with one state has none. DOCK is the side it
docks on, :RIGHT, the only one for now. WIDTH is the floating width, and the docked width
until the user changes it, between MIN-WIDTH and MAX-WIDTH, which bound the docked width the
user can drag; HEIGHT is the floating height. All are in pixels. Changing the docked width
does not change the floating one.

LOAD is :AT-ONCE, when the page loads, or :ON-OPEN, the first time the pane is not minimized.
With :ON-OPEN, a pane that starts open loads its contents whether PANE-JS is inline at the end
of the body, in the <head>, or a deferred script, which runs before htmx processes the page.

LAUNCHER-LABEL is the launcher button's text, TITLE by default. LAUNCHER-ICON, if given, is a
function that writes the icon in front of it. HEADER, if given, is a function that writes
into the header between the title and the buttons. TEXTS replaces any of *PANE-TEXTS*."
  (check-type id string)
  (check-type title string)
  (check-type content-href string)
  (unless (%id-p id)
    (error "A pane's ID must be a letter followed by letters, digits, hyphens and underscores, not ~S." id))
  (unless (page:safe-href-p content-href)
    (error "A pane's CONTENT-HREF must be http, https or relative, not ~S." content-href))
  (check-type launcher-label (or null string))
  (check-type launcher-icon (or null function))
  (check-type header (or null function))
  (%check states state dock width min-width max-width height load texts)
  (let ((title-id (format nil "~A-title" id))
        (launcher-id (format nil "~A-launcher" id))
        (minimized (eq state :minimized)))
    (spin:with-html
      (:section :id id :class "hy-pane" :aria-labelledby title-id
                :hidden minimized
                :data-hy-pane "true"
                :data-state (%state-name state)
                :data-states (format nil "~{~A~^ ~}" (mapcar #'%state-name states))
                :data-dock (%state-name dock)
                :data-width width :data-min-width min-width :data-max-width max-width
                :data-height height
                :data-launcher launcher-id
        (:header :class "hy-pane-header" :data-hy-pane-drag "true"
          (:h2 :class "hy-pane-title" :id title-id :tabindex "-1" title)
          (when header
            (:div :class "hy-pane-slot" (funcall header)))
          (when (> (length states) 1)
            (:div :class "hy-pane-controls" :role "group" :aria-label title
              (dolist (s (remove :minimized states))
                (:button :type "button" :class "hy-pane-control"
                         :data-hy-pane-to (%state-name s)
                         :aria-pressed (if (eq s state) "true" "false")
                         :aria-label (%text texts (if (eq s :docked) :dock :float))
                         :title (%text texts (if (eq s :docked) :dock :float))
                         (if (eq s :docked) "⇥" "⧉")))
              (when (member :minimized states)
                (:button :type "button" :class "hy-pane-control"
                         :data-hy-pane-to "minimized"
                         :aria-label (%text texts :minimize)
                         :title (%text texts :minimize)
                         "–")))))
        (:div :class "hy-pane-body"
              :hx-get content-href
              :hx-trigger (if (eq load :on-open) "hy-pane-open once" "load")
              :hx-swap "innerHTML"
          (:p :class "hy-pane-loading" :role "status" (%text texts :loading)))
        (when (member :docked states)
          (:div :class "hy-pane-resize" :role "separator" :tabindex "0"
                :aria-orientation "vertical" :aria-label (%text texts :resize)
                :aria-valuemin min-width :aria-valuemax max-width :aria-valuenow width
                :data-hy-pane-resize "true")))
      (when (member :minimized states)
        (:button :type "button" :id launcher-id :class "hy-pane-launcher button"
                 :aria-controls id :aria-expanded (if minimized "false" "true")
                 :hidden (not minimized)
                 :data-hy-pane-restore "true"
          (when launcher-icon
            (:span :class "hy-pane-launcher-icon" :aria-hidden "true" (funcall launcher-icon)))
          (:span :class "hy-pane-launcher-label" (or launcher-label title)))))))

(defun pane-js ()
  "Compiled JS that starts every pane on the page, installed once. Include it once with
(:script (:raw (pane-js))). A pane added to the page later is started with
window.hyPaneStart(element). Each change of state dispatches hy-pane-change on the pane, with
the state in event.detail.state."
  (out:js-string
   '(funcall
     (lambda ()
       (unless (@ window hy-pane-start)
         (let* ((html (@ document document-element))
                (num (lambda (el name fallback)
                       (let ((n (parse-int (chain el (get-attribute name)) 10)))
                         (if (is-na-n n) fallback n))))
                (clamp (lambda (v lo hi) ((@ *math max) lo ((@ *math min) hi v))))
                (read-saved (lambda (key)
                              (try (let ((raw (chain window local-storage (get-item key))))
                                     (if raw (chain *json* (parse raw)) nil))
                                   (:catch (e) nil))))
                (write-saved (lambda (key value)
                               (try (chain window local-storage
                                           (set-item key (chain *json* (stringify value))))
                                    (:catch (e) nil))))
                (start
                  (lambda (el)
                    (unless (@ el hy-pane)
                      (let* ((key (+ "hy-pane:" (@ el id)))
                             (states (chain (chain el (get-attribute "data-states")) (split " ")))
                             (offers (lambda (s) (>= (chain states (index-of s)) 0)))
                             (min-w (funcall num el "data-min-width" 280))
                             (max-w (funcall num el "data-max-width" 720))
                             (height (funcall num el "data-height" 520))
                             (launcher (chain document (get-element-by-id
                                                        (chain el (get-attribute "data-launcher")))))
                             (header (chain el (query-selector ".hy-pane-header")))
                             (body (chain el (query-selector ".hy-pane-body")))
                             (handle (chain el (query-selector "[data-hy-pane-resize]")))
                             (title (chain el (query-selector ".hy-pane-title")))
                             (initial (chain el (get-attribute "data-state")))
                             ;; The floating width is the app's. ST's width is the docked one,
                             ;; which the user changes, and which starts at the app's width.
                             (float-w (funcall num el "data-width" 380))
                             (st (create state initial
                                         last (if (= initial "minimized")
                                                  (if (funcall offers "floating") "floating" "docked")
                                                  initial)
                                         x nil y nil
                                         width (funcall num el "data-width" 380)))
                             (saved (funcall read-saved key))
                             (opened nil)
                             (max-width (lambda () ((@ *math max) min-w ((@ *math min) max-w (@ window inner-width)))))
                             (place
                               (lambda ()
                                 (let ((w ((@ *math min) float-w (@ window inner-width)))
                                       (h ((@ *math min) height (@ window inner-height))))
                                   (setf (@ el style width) (+ w "px"))
                                   (setf (@ el style height) (+ h "px"))
                                   (when (or (= (@ st x) nil) (= (@ st y) nil))
                                     (setf (@ st x) (- (@ window inner-width) w 16)
                                           (@ st y) (- (@ window inner-height) h 16)))
                                   (setf (@ st x) (funcall clamp (@ st x) 0
                                                           ((@ *math max) 0 (- (@ window inner-width) w)))
                                         (@ st y) (funcall clamp (@ st y) 0
                                                           ((@ *math max) 0 (- (@ window inner-height)
                                                                           (@ header offset-height)))))
                                   (setf (@ el style left) (+ (@ st x) "px"))
                                   (setf (@ el style top) (+ (@ st y) "px")))))
                             ;; Load the body: the body's hx-trigger is "hy-pane-open once". htmx
                             ;; adds its listener when it processes the page, which it does on
                             ;; DOMContentLoaded unless the document is already complete. A
                             ;; deferred script, or one in the <head>, runs before that, so the
                             ;; first event can come before anything listens for it. It is sent
                             ;; again after DOMContentLoaded; `once' makes htmx load the body
                             ;; once whichever event it hears.
                             (open-body
                               (lambda ()
                                 (when body
                                   (let ((fire (lambda ()
                                                 (chain body (dispatch-event
                                                              (new (*custom-event "hy-pane-open")))))))
                                     (funcall fire)
                                     (unless (= (@ document ready-state) "complete")
                                       (chain document (add-event-listener
                                                        "DOMContentLoaded"
                                                        (lambda () (set-timeout fire 0))
                                                        (create once t))))))))
                             (dock-width
                               (lambda ()
                                 (setf (@ st width) (funcall clamp (@ st width) min-w (funcall max-width)))
                                 (setf (@ el style width) (+ (@ st width) "px"))
                                 (setf (@ el style height) "")
                                 (setf (@ el style left) "")
                                 (setf (@ el style top) "")
                                 (chain html style (set-property "--hy-pane-docked-width"
                                                                 (+ (@ st width) "px")))
                                 (when handle
                                   (chain handle (set-attribute "aria-valuenow" (@ st width))))))
                             (apply-state
                               (lambda ()
                                 (let ((s (@ st state)))
                                   (chain el (set-attribute "data-state" s))
                                   (setf (@ el hidden) (= s "minimized"))
                                   (when launcher
                                     (setf (@ launcher hidden) (not (= s "minimized")))
                                     (chain launcher (set-attribute "aria-expanded"
                                                                    (if (= s "minimized") "false" "true"))))
                                   (chain el (query-selector-all "[data-hy-pane-to]")
                                          (for-each (lambda (b)
                                                      (unless (= (chain b (get-attribute "data-hy-pane-to"))
                                                                 "minimized")
                                                        (chain b (set-attribute
                                                                  "aria-pressed"
                                                                  (if (= (chain b (get-attribute "data-hy-pane-to")) s)
                                                                      "true" "false")))))))
                                   (if (= s "docked")
                                       (progn (chain html class-list (add "hy-pane-docked-right"))
                                              (funcall dock-width))
                                       (progn (chain html class-list (remove "hy-pane-docked-right"))
                                              (chain html style (remove-property "--hy-pane-docked-width"))))
                                   (when (= s "floating") (funcall place))
                                   (when (and (not (= s "minimized")) (not opened))
                                     (setf opened t)
                                     (funcall open-body))
                                   (chain el (dispatch-event
                                              (new (*custom-event "hy-pane-change"
                                                                  (create detail (create state s)))))))))
                             (save (lambda () (funcall write-saved key st)))
                             (switch-to (lambda (s)
                                   (when (funcall offers s)
                                     (unless (= s "minimized") (setf (@ st last) s))
                                     (setf (@ st state) s)
                                     (funcall apply-state)
                                     (funcall save)))))
                        (setf (@ el hy-pane) t)
                        ;; What storage gave back is used only where it is valid.
                        (when (and saved (= (typeof saved) "object"))
                          (when (and (= (typeof (@ saved state)) "string") (funcall offers (@ saved state)))
                            (setf (@ st state) (@ saved state)))
                          (when (and (= (typeof (@ saved last)) "string") (funcall offers (@ saved last))
                                     (not (= (@ saved last) "minimized")))
                            (setf (@ st last) (@ saved last)))
                          (when (= (typeof (@ saved x)) "number") (setf (@ st x) (@ saved x)))
                          (when (= (typeof (@ saved y)) "number") (setf (@ st y) (@ saved y)))
                          (when (= (typeof (@ saved width)) "number") (setf (@ st width) (@ saved width))))
                        (funcall apply-state)
                        ;; The header's buttons.
                        (chain el (add-event-listener
                                   "click"
                                   (lambda (e)
                                     (let ((b (chain e target (closest "[data-hy-pane-to]"))))
                                       (when (and b (chain el (contains b)))
                                         (let ((to (chain b (get-attribute "data-hy-pane-to"))))
                                           (funcall switch-to to)
                                           (when (and (= to "minimized") launcher)
                                             (chain launcher (focus)))))))))
                        (when launcher
                          (chain launcher (add-event-listener
                                           "click"
                                           (lambda ()
                                             (funcall switch-to (@ st last))
                                             (when title (chain title (focus)))))))
                        ;; Escape minimizes only from inside the pane, and not from a dialog in it.
                        (chain el (add-event-listener
                                   "keydown"
                                   (lambda (e)
                                     (when (and (= (@ e key) "Escape") (not (@ e default-prevented))
                                                (funcall offers "minimized")
                                                (not (= (@ st state) "minimized"))
                                                (not (chain e target (closest "dialog[open]"))))
                                       (chain e (prevent-default))
                                       (funcall switch-to "minimized")
                                       (when launcher (chain launcher (focus)))))))
                        ;; Dragging by the header, while floating. Not from a control in it.
                        (when header
                          (chain header (add-event-listener
                                         "pointerdown"
                                         (lambda (e)
                                           (when (and (= (@ st state) "floating") (= (@ e button) 0)
                                                      (not (chain e target (closest "button, a, input, select, textarea"))))
                                             (let ((dx (- (@ e client-x) (@ st x)))
                                                   (dy (- (@ e client-y) (@ st y))))
                                               (chain e (prevent-default))
                                               (try (chain header (set-pointer-capture (@ e pointer-id)))
                                                    (:catch (err) nil))
                                               (let* ((move (lambda (m)
                                                              (setf (@ st x) (- (@ m client-x) dx)
                                                                    (@ st y) (- (@ m client-y) dy))
                                                              (funcall place)))
                                                      (up nil))
                                                 (setf up (lambda ()
                                                            (chain header (remove-event-listener "pointermove" move))
                                                            (chain header (remove-event-listener "pointerup" up))
                                                            (chain header (remove-event-listener "pointercancel" up))
                                                            (funcall save)))
                                                 (chain header (add-event-listener "pointermove" move))
                                                 (chain header (add-event-listener "pointerup" up))
                                                 (chain header (add-event-listener "pointercancel" up)))))))))
                        ;; The docked width: dragged on the handle, or the arrow keys on it.
                        (when handle
                          (chain handle (add-event-listener
                                         "pointerdown"
                                         (lambda (e)
                                           (when (= (@ e button) 0)
                                             (chain e (prevent-default))
                                             (try (chain handle (set-pointer-capture (@ e pointer-id)))
                                                  (:catch (err) nil))
                                             (let* ((move (lambda (m)
                                                            (setf (@ st width) (- (@ window inner-width) (@ m client-x)))
                                                            (funcall dock-width)))
                                                    (up nil))
                                               (setf up (lambda ()
                                                          (chain handle (remove-event-listener "pointermove" move))
                                                          (chain handle (remove-event-listener "pointerup" up))
                                                          (chain handle (remove-event-listener "pointercancel" up))
                                                          (funcall save)))
                                               (chain handle (add-event-listener "pointermove" move))
                                               (chain handle (add-event-listener "pointerup" up))
                                               (chain handle (add-event-listener "pointercancel" up)))))))
                          (chain handle (add-event-listener
                                         "keydown"
                                         (lambda (e)
                                           (let ((step (cond ((= (@ e key) "ArrowLeft") 16)
                                                             ((= (@ e key) "ArrowRight") -16)
                                                             (t 0))))
                                             (unless (= step 0)
                                               (chain e (prevent-default))
                                               (setf (@ st width) (+ (@ st width) step))
                                               (funcall dock-width)
                                               (funcall save)))))))
                        ;; A smaller window keeps the pane on it.
                        (chain window (add-event-listener
                                       "resize"
                                       (lambda ()
                                         (cond ((= (@ st state) "floating") (funcall place))
                                               ((= (@ st state) "docked") (funcall dock-width))))))))))))
           (setf (@ window hy-pane-start) start)
           (let ((start-all (lambda ()
                              (chain document (query-selector-all "[data-hy-pane]")
                                     (for-each (lambda (el) (funcall start el)))))))
             (if (= (@ document ready-state) "loading")
                 (chain document (add-event-listener "DOMContentLoaded" start-all))
                 (funcall start-all))))))))
