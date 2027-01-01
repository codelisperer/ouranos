;;;; pane.lisp --- a pane the user docks, floats, drags and minimizes (#1544)
;;;;
;;;; PANE writes a panel with a header, and whatever the app puts in its body: a chat, a help
;;;; view, a preview. The user moves it between three postures:
;;;;   - docked: inside an element of the app's page, such as a side panel, or, when the page
;;;;     has no such element, against the right edge of the window;
;;;;   - floating: a card over the page, dragged by its header, resized by its corner;
;;;;   - minimized: out of sight, with a launcher button at the bottom right in its place.
;;;;
;;;; THERE IS ONE PANE, AND IT IS MOVED. Changing posture never writes its contents again. The
;;;; element itself goes from its place in the page to the docking element and back, with its
;;;; focus and scroll positions kept, so a script that holds a reference to something inside it
;;;; keeps working. A <template> beside the pane marks where it lives. The marker must be outside
;;;; the docking element and outside anything the page swaps: when the page replaces its side
;;;; panel with the pane docked in it, PANE-JS puts the same pane back, into the new docking
;;;; element if there is one.
;;;;
;;;; MINIMIZED IS NOT display:none. A minimized pane keeps its size and is hidden with
;;;; visibility:hidden and `inert', so a transcript in it goes on scrolling to its newest line.
;;;;
;;;; THE APP KEEPS THE STATE. Nothing is read from or written to localStorage, because it
;;;; belongs to one origin and a desktop app's origin changes with its port. The app passes
;;;; what it saved as :SAVED, which goes into the page as data attributes, and a short script
;;;; right after the pane fits it to the window before the browser first draws it. When the
;;;; user changes something the pane dispatches one event, pane:change, once per change and not
;;;; while a drag is going on. Its detail has posture, reopen, x, y, w and h. The app saves them
;;;; where it likes and passes them back.
;;;;
;;;; THE KEYBOARD. Escape minimizes the pane only while it floats and has focus. While it
;;;; floats, its header can be focused, and the arrow keys move it by 16 pixels, or 64 with
;;;; Shift; the corner's button resizes it the same way. The floating pane is a dialog that is
;;;; not modal: focus is never held in it. Opening it focuses what :FOCUS selects, and
;;;; minimizing it focuses the launcher.
;;;;
;;;; SOMETHING IS WAITING. The pane never answers for its contents: Escape, minimizing and
;;;; moving change only where it is. When :ATTENTION, a CSS selector, matches an element in the
;;;; pane that is not hidden, the launcher shows a dot, its name says so, and a status line
;;;; announces it, because a live region inside a pane that is not visible is not read out.
;;;;
;;;; THE HOST'S PAGE. Every colour and size is a --hy-pane-* custom property with a Bulma
;;;; fallback; set them on :root, because the pane changes parents. kit.css's rules for the pane
;;;; are in no cascade layer, no element here is a <section> or has one of Bulma's class
;;;; names, so Bulma's own rules do not reach it. Nothing loads a script or assigns window.htmx.
;;;; The listeners are on the document, once, so nothing is lost when the page swaps a panel.

(cl:defpackage #:hyperion/kit/pane
  (:use #:cl)
  (:local-nicknames (#:spin #:spinneret)
                    (#:out #:hyperion/output))
  (:import-from #:parenscript #:chain #:@ #:create #:new #:try)
  (:documentation
   "PANE, a panel that docks, floats, is dragged and minimizes, with whatever body the app
    writes, and PANE-JS, the script behind it.")
  (:export #:pane #:pane-js #:+postures+ #:+pane-texts+))

(in-package #:hyperion/kit/pane)

(defparameter +postures+ '(:docked :floating :minimized)
  "The postures a pane can have.")

(defparameter +pane-texts+
  '(:float "Float" :dock "Dock" :minimize "Minimize" :resize "Resize"
    :move "Move with the arrow keys" :waiting "A question is waiting")
  "The pane's own words, as a plist. An app passes :TEXTS to PANE with any of these keys to
replace them, for its own wording or language.")

(defconstant +largest+ 10000
  "The largest position or size, in pixels, that PANE writes from :SAVED.")

(defconstant +grip+ 48
  "How many pixels of the floating pane's header stay inside the window's right and bottom edges.")

;;; --- what the app saved -------------------------------------------------------------------

(defun %posture-of (value)
  "The posture VALUE names, as a keyword or a string in any case, or NIL. It interns nothing."
  (and (typep value '(or string (and symbol (not null))))
       (find value +postures+ :test #'string-equal)))

(defun %number-in (text)
  "The whole part of the decimal number TEXT is, as \"120\" or \"-3.5\", or NIL."
  (let* ((text (string-trim " " text))
         (dot (or (position #\. text) (length text))))
    (and (<= (length text) 20)
         (every #'digit-char-p (subseq text (min (length text) (1+ dot))))
         (ignore-errors (parse-integer text :end dot)))))

(defun %pixels (value low)
  "VALUE, a real number or a string that is one, as a whole number between LOW and +LARGEST+. NIL
when it is neither."
  (let ((number (if (stringp value) (%number-in value) value)))
    (and (realp number)
         (not (and (floatp number) (sb-ext:float-nan-p number)))
         (round (max low (min +largest+ number))))))

(defun %plist-or-nil (value)
  "VALUE when it is a plist, or NIL."
  (and (listp value) (evenp (or (ignore-errors (list-length value)) 1)) value))

(defun %opened-posture (wanted postures)
  "WANTED when it is a posture other than :MINIMIZED that POSTURES has, or the first such one."
  (if (and (member wanted postures) (not (eq wanted :minimized)))
      wanted
      (find :minimized postures :test-not #'eq)))

;;; --- the script -----------------------------------------------------------------------------

(defparameter *layout-forms*
  `(funcall
    (lambda ()
      (unless (@ window hy-pane)
        (let ((html (@ document document-element)))
          (labels ((attr (el name) (chain el (get-attribute name)))
                   (num (el name)
                     (let ((n (parse-float (attr el name))))
                       (if (is-na-n n) nil n)))
                   (between (v low high) (chain *math (min high (chain *math (max low v)))))
                   (put (el name value)
                     ;; Only a change is written, so that watching the page for changes ends.
                     (if (= value nil)
                         (when (chain el (has-attribute name)) (chain el (remove-attribute name)))
                         (unless (= (attr el name) (+ "" value))
                           (chain el (set-attribute name value)))))
                   (offers (el posture)
                     (>= (chain (attr el "data-postures") (split " ") (index-of posture)) 0))
                   (narrow (el)
                     (< (@ window inner-width) (or (num el "data-breakpoint") 0)))
                   ;; Below the breakpoint a floating pane shows as docked, and one that would cover
                   ;; the page shows as minimized until the user opens it, which hyPaneOver notes.
                   ;; data-posture, which is what the app saves, does not change.
                   (shown (el)
                     (let ((posture (attr el "data-posture")))
                       (cond ((opened el) "docked")
                             ((covers el) "minimized")
                             ((and (= posture "floating") (narrow el)) "docked")
                             (t posture))))
                   ;; Whether the user has the pane open on a narrow window. It goes out of sight with
                   ;; the panel it is in, and does not then open over the page by itself. Nor does it
                   ;; after the window has been wide, because LAY then clears hyPaneOver.
                   (opened (el)
                     (and (@ el hy-pane-over)
                          (narrow el)
                          (not (and (= (attr el "data-place") "dock") (covers el)))))
                   (marker (el)
                     (chain document (query-selector
                                      (+ "template[data-hy-pane-home=\"" (@ el id) "\"]"))))
                   (dock-of (el)
                     (let ((id (attr el "data-dock")))
                       (if id (chain document (get-element-by-id id)) nil)))
                   ;; Where a floating pane goes in this window, which it is no larger than. It stops
                   ;; at the left and the top, and +GRIP+ pixels from the right and the bottom, so the
                   ;; part of its header that shows is the title's end, by which it can be dragged.
                   (geometry (el)
                     (let* ((vw (@ html client-width))
                            (vh (@ window inner-height))
                            (w (between (num el "data-w") (num el "data-min-w") vw))
                            (h (between (num el "data-h") (num el "data-min-h") vh))
                            (x (num el "data-x"))
                            (y (num el "data-y")))
                       (create w w h h
                               x (chain *math (max 0 (between (if (= x nil) (- vw w 16) x)
                                                              0 (- vw ,+grip+))))
                               y (chain *math (max 0 (between (if (= y nil) (- vh h 16) y)
                                                              0 (- vh ,+grip+)))))))
                   (place (el)
                     (let ((g (if (= (shown el) "docked") nil (geometry el)))
                           (style (@ el style)))
                       (setf (@ style left) (if g (+ (@ g x) "px") "")
                             (@ style top) (if g (+ (@ g y) "px") "")
                             (@ style width) (if g (+ (@ g w) "px") "")
                             (@ style height) (if g (+ (@ g h) "px") ""))))
                   ;; Note where E is scrolled to. At its end, it is the end that is kept, because a
                   ;; transcript is another height when the pane is another width.
                   ;; One that is not drawn answers 0, so what was noted before stays.
                   (note (e)
                     (when (> (@ e client-height) 0)
                       (setf (@ e hy-pane-scroll)
                             (create top (@ e scroll-top) left (@ e scroll-left)
                                     end (and (> (@ e scroll-top) 0)
                                              (>= (+ (@ e scroll-top) (@ e client-height) 2)
                                                  (@ e scroll-height)))))))
                   (inside (el) (chain *array (from (chain el (query-selector-all "*")))))
                   ;; True when the user can see E, or scroll to it. An app hides a side panel with
                   ;; display or visibility, or in a closed <details>, or puts it beside the window
                   ;; with a transform or a position. A panel with a fixed position can also be above
                   ;; or below the window, where scrolling the page does not reach.
                   (in-reach (e)
                     (let ((r (chain e (get-bounding-client-rect)))
                           (box (fixed-box e)))
                       (and (> (@ (chain e (get-client-rects)) length) 0)
                            (= (@ (chain window (get-computed-style e)) visibility) "visible")
                            ;; What a closed <details> holds has a box, and only this says no.
                            (or (not (@ e check-visibility)) (chain e (check-visibility)))
                            (> (@ r width) 0) (> (@ r right) 0) (< (@ r left) (@ html client-width))
                            (or (not box)
                                (let ((b (chain box (get-bounding-client-rect))))
                                  (and (>= (@ b bottom) 0) (< (@ b top) (@ window inner-height))))))))
                   ;; What has to be in the window for E, which is in a fixed panel, to be reached: E, or
                   ;; the outermost element in the panel that the user scrolls to get to it. NIL when no
                   ;; ancestor of E has a fixed position.
                   (fixed-box (e)
                     (let ((box e) (found nil))
                       (do ((at e (@ at parent-element))) ((or found (not at)))
                         (let ((style (chain window (get-computed-style at))))
                           (when (and (not (= at e))
                                      (or (= (@ style overflow-y) "auto") (= (@ style overflow-y) "scroll"))
                                      (> (@ at scroll-height) (@ at client-height)))
                             (setf box at))
                           (when (= (@ style position) "fixed") (setf found box))))
                       found))
                   ;; The docking element to use. On a narrow window, a side panel is often out of
                   ;; sight, and a pane in it could not be reached; then the window's edge is used.
                   (usable-dock (el)
                     (let ((dock (dock-of el)))
                       (if (and dock (narrow el) (not (in-reach dock))) nil dock)))
                   ;; True when the pane, if it were open, would be over the whole of a narrow window.
                   (covers (el)
                     (and (narrow el) (offers el "minimized") (not (usable-dock el))))
                   (place-of (el)
                     (cond ((not (= (shown el) "docked")) nil)
                           ((usable-dock el) "dock")
                           (t "edge")))
                   ;; Put EL in the element its posture needs. True when it moved. Only a docked pane
                   ;; is in the docking element, whose tab may be hidden.
                   (settle (el)
                     (let* ((home (marker el))
                            (place (place-of el))
                            (parent (if (= place "dock") (dock-of el) (and home (@ home parent-node))))
                            (moves (and parent (not (= (@ el parent-node) parent)))))
                       (when moves
                         (when (@ el is-connected) (chain (inside el) (for-each note)))
                         (chain parent (insert-before el (if (= place "dock") nil (@ home next-sibling)))))
                       (put el "data-place" place)
                       moves))
                   (restore (el focused)
                     (chain (inside el)
                            (for-each (lambda (e)
                                        (let ((kept (@ e hy-pane-scroll)))
                                          (when (and kept (or (@ kept top) (@ kept left)))
                                            (setf (@ e scroll-top) (if (@ kept end) (@ e scroll-height) (@ kept top))
                                                  (@ e scroll-left) (@ kept left)))))))
                     (when (and focused (not (= focused (@ document active-element)))
                                (chain el (contains focused)))
                       (chain focused (focus (create prevent-scroll t)))))
                   (launcher (el) (chain document (get-element-by-id (+ (@ el id) "-launcher"))))
                   ;; The launcher, and what it says about something waiting in the pane.
                   (mark (el)
                     (let* ((minimized (= (shown el) "minimized"))
                            (button (launcher el))
                            (status (chain document (get-element-by-id (+ (@ el id) "-waiting"))))
                            (selector (attr el "data-attention"))
                            (waiting (and selector
                                          (chain *array (from (chain el (query-selector-all selector)))
                                                 (some (lambda (e)
                                                         (let ((hider (chain e (closest "[hidden]"))))
                                                           (not (and hider (chain el (contains hider))))))))))
                            (text (attr el "data-waiting-text")))
                       (when button
                         (put button "hidden" (if minimized nil ""))
                         (put button "data-waiting" (if waiting "true" nil))
                         (put button "aria-label"
                              (+ (attr button "data-label") (if waiting (+ ". " text) ""))))
                       (when status
                         (let ((says (if (and minimized waiting) text "")))
                           (unless (= (@ status text-content) says)
                             (setf (@ status text-content) says))))))
                   (lay (el)
                     (setf (@ el hy-pane-over) (opened el))
                     (let* ((posture (shown el))
                            (floating (= posture "floating"))
                            (header (chain el (query-selector "[data-hy-pane-header]")))
                            (toggle (chain el (query-selector "[data-hy-pane-toggle]")))
                            (focused (@ document active-element))
                            (moved (settle el)))
                       (put el "data-shown" posture)
                       (put el "data-narrow" (if (narrow el) "true" nil))
                       (put el "inert" (if (= posture "minimized") "" nil))
                       (put el "role" (if (= posture "docked") "complementary" "dialog"))
                       (put el "aria-modal" (if (= posture "docked") nil "false"))
                       (put header "tabindex" (if floating "0" nil))
                       (put header "role" (if floating "group" nil))
                       (put header "aria-label" (if floating (attr header "data-move-text") nil))
                       (when toggle
                         (let ((text (attr toggle (if floating "data-dock-text" "data-float-text"))))
                           (unless (= (@ toggle text-content) text)
                             (setf (@ toggle text-content) text)))
                         (put toggle "hidden" (if (narrow el) "" nil)))
                       ;; A page whose pane is against the window's edge makes room with this.
                       (if (and (= (attr el "data-place") "edge") (not (narrow el)))
                           (put html "data-hy-pane-docked" (@ el id))
                           (when (= (attr html "data-hy-pane-docked") (@ el id))
                             (put html "data-hy-pane-docked" nil)))
                       (place el)
                       (when moved (restore el focused))
                       ;; The stylesheet hides a pane that has not been put in its place yet.
                       (put el "data-ready" "true")
                       (mark el))))
            (setf (@ window hy-pane)
                  (create lay lay place place geometry geometry mark mark shown shown covers covers
                          marker marker dock-of dock-of place-of place-of offers offers put put
                          note note restore restore
                          launcher launcher))))))))

(defun %first-layout-js (id)
  "The script written right after the pane: it defines the layout functions when the page does
not have them yet, and fits this pane to the window before it is drawn."
  (out:with-output-style (:compact)
    (concatenate 'string
                 (out:js-string *layout-forms*)
                 (out:js-string `(chain window hy-pane
                                        (lay (chain document (get-element-by-id ,id))))))))

(defun pane-js ()
  "Compiled JS for every pane on the page, installed once on the document. Include it once with
(:script (:raw (pane-js))), anywhere after the panes. It works for a pane put in the page later.

A button of the page's own opens a pane with data-hy-pane-open=\"ID\". Each time the user changes
a pane it dispatches pane:change on the pane, which bubbles, with these in event.detail: posture,
\"docked\", \"floating\" or \"minimized\"; reopen, the posture the launcher returns to; and x, y, w
and h, the floating card's place and size in pixels."
  (concatenate
   'string
   (out:js-string *layout-forms*)
   (out:js-string
    '(funcall
      (lambda ()
        (unless (@ window hy-pane listening)
          (setf (@ window hy-pane listening) t)
          (let ((p (@ window hy-pane))
                (panes (array))
                (drag nil)
                (keyed nil)
                (docks nil))
            (labels ((attr (el name) (chain el (get-attribute name)))
                     (on (target event handler)
                       (chain target (add-event-listener event handler)))
                     ;; The nearest ancestor of the event's target that matches SELECTOR.
                     (from-event (e selector)
                       (if (and (@ e target) (@ e target closest))
                           (chain e target (closest selector))
                           nil))
                     (tell (el)
                       (let* ((g (chain p (geometry el)))
                              (saved (lambda (name fallback)
                                       (let ((n (parse-float (attr el name))))
                                         (chain *math (round (if (is-na-n n) fallback n)))))))
                         (chain el (dispatch-event
                                    (new (*custom-event
                                          "pane:change"
                                          (create bubbles t
                                                  detail (create posture (attr el "data-posture")
                                                                 reopen (attr el "data-reopen")
                                                                 x (funcall saved "data-x" (@ g x))
                                                                 y (funcall saved "data-y" (@ g y))
                                                                 w (funcall saved "data-w" (@ g w))
                                                                 h (funcall saved "data-h" (@ g h))))))))))
                     (change (el posture)
                       (when (and (chain p (offers el posture))
                                  (not (= (attr el "data-posture") posture)))
                         (chain p (put el "data-reopen"
                                       (if (= posture "minimized") (attr el "data-posture") posture)))
                         (chain p (put el "data-posture" posture))
                         (chain p (lay el))
                         (tell el)))
                     ;; Over the whole of a narrow window, opening and minimizing are for this
                     ;; page only: the app is not told, so a wide window keeps its own posture.
                     (cover (el over)
                       (setf (@ el hy-pane-over) over)
                       (chain p (lay el)))
                     (minimize (el)
                       (setf (@ el hy-pane-over) false)
                       (if (or (chain p (covers el)) (= (attr el "data-posture") "minimized"))
                           (cover el false)
                           (change el "minimized"))
                       (let ((button (chain p (launcher el))))
                         (when button (chain button (focus)))))
                     (open-pane (el)
                       (cond ((chain p (covers el)) (cover el t))
                             ((= (attr el "data-posture") "minimized")
                              (change el (attr el "data-reopen"))))
                       (let ((selector (attr el "data-focus")))
                         (let ((target (if selector (chain el (query-selector selector)) nil)))
                           (when target (chain target (focus)))
                           ;; There may be none, or one that is disabled.
                           (unless (and target (= (@ document active-element) target))
                             (chain el (focus))))))
                     (floating (el) (and el (= (chain p (shown el)) "floating")))
                     ;; Put the floating pane at X, Y with size W, H, as near as the window allows.
                     (move-to (el x y w h)
                       (chain p (put el "data-x" x))
                       (chain p (put el "data-y" y))
                       (chain p (put el "data-w" w))
                       (chain p (put el "data-h" h))
                       (let ((g (chain p (geometry el))))
                         (chain p (put el "data-x" (@ g x)))
                         (chain p (put el "data-y" (@ g y)))
                         (chain p (put el "data-w" (@ g w)))
                         (chain p (put el "data-h" (@ g h))))
                       (chain p (place el)))
                     (move-by (el g dx dy) (move-to el (+ (@ g x) dx) (+ (@ g y) dy) (@ g w) (@ g h)))
                     ;; The size stops at the window's edge, so the corner stays in reach.
                     (size-by (el g dx dy)
                       (move-to el (@ g x) (@ g y)
                                (chain *math (min (+ (@ g w) dx)
                                                  (- (@ document document-element client-width) (@ g x))))
                                (chain *math (min (+ (@ g h) dy)
                                                  (- (@ window inner-height) (@ g y))))))
                     (drop ()
                       (when drag
                         (let ((d drag))
                           (setf drag nil)
                           (when (@ d moved) (tell (@ d el))))))
                     ;; Escape in a drag: the pane goes back, and nothing is told.
                     (undo ()
                       (let ((d drag))
                         (setf drag nil)
                         (chain (@ d saved) (for-each (lambda (pair)
                                                        (chain p (put (@ d el) (aref pair 0) (aref pair 1))))))
                         (chain p (place (@ d el)))))
                     (popover-open (el)
                       ;; An older browser does not know the selector, and has no popovers.
                       (let ((found nil))
                         (try (setf found (chain el (query-selector ":popover-open:not([popover=manual])")))
                              (:catch (err) nil))
                         found))
                     (keys-done ()
                       (when keyed
                         (let ((el keyed))
                           (setf keyed nil)
                           (tell el))))
                     ;; On a phone the on-screen keyboard covers the bottom of the window. These
                     ;; two properties keep a pane at the edge inside the part that is visible.
                     (fit-view ()
                       ;; A page zoomed with two fingers has a smaller visible part too, and is left alone.
                       (let ((v (@ window visual-viewport)))
                         (when (and v (< (chain *math (abs (- (@ v scale) 1))) 0.01))
                           (chain panes
                                  (for-each
                                   (lambda (el)
                                     (chain el style (set-property "--hy-pane-view-top"
                                                                   (+ (@ v offset-top) "px")))
                                     (chain el style
                                            (set-property "--hy-pane-view-bottom"
                                                          (+ (chain *math (max 0 (- (@ window inner-height)
                                                                                    (@ v height)
                                                                                    (@ v offset-top))))
                                                             "px")))))))))
                     (lay-all ()
                       (chain panes (for-each (lambda (el) (chain p (lay el)))))
                       (fit-view))
                     ;; Whether TARGET, an event's or a change's, is or holds a docking element.
                     (has-dock (target)
                       (chain panes
                              (some (lambda (el)
                                      (let ((dock (chain p (dock-of el))))
                                        (and dock (@ target contains) (chain target (contains dock))))))))
                     ;; After the page changed. A pane that was taken out with its docking
                     ;; element goes back, while its marker is still in the page. A second element
                     ;; with its id inside the docking element is a copy, such as htmx restores
                     ;; from its history, and is removed. One elsewhere is a new pane the page
                     ;; put in its place, and the old one is let go.
                     (check ()
                       (setf panes
                             (chain panes
                                    (filter
                                     (lambda (el)
                                       (let ((dock (chain p (dock-of el)))
                                             (was-in (@ el is-connected)))
                                         (unless (= dock (@ el hy-pane-watched))
                                           (when (@ el hy-pane-watched)
                                             (chain docks (unobserve (@ el hy-pane-watched))))
                                           (when dock (chain docks (observe dock)))
                                           (setf (@ el hy-pane-watched) dock))
                                         (when dock
                                           (chain dock (query-selector-all "[data-hy-pane]")
                                                  (for-each (lambda (other)
                                                              (when (and (= (@ other id) (@ el id))
                                                                         (not (= other el)))
                                                                (chain other (remove)))))))
                                         (cond ((and (not was-in)
                                                     (or (not (chain p (marker el)))
                                                         (chain document (get-element-by-id (@ el id)))))
                                                false)
                                               (t
                                                (when (or (not was-in)
                                                          (not (= (attr el "data-place")
                                                                  (chain p (place-of el)))))
                                                  (let ((focused (@ el hy-pane-focused)))
                                                    (chain p (lay el))
                                                    (unless was-in
                                                      (chain p (restore el
                                                                        (if (= (@ document active-element)
                                                                               (@ document body))
                                                                            focused nil))))))
                                                ;; htmx drops its own listeners from what it removes.
                                                (when (and (not was-in) (@ window htmx))
                                                  (chain window htmx (process el)))
                                                (chain p (mark el))
                                                t)))))))
                       (chain document (query-selector-all "[data-hy-pane]")
                              (for-each (lambda (el)
                                          (when (< (chain panes (index-of el)) 0)
                                            (chain panes (push el))
                                            (chain p (lay el))
                                            (fit-view)))))))
              (on document "click"
                  (lambda (e)
                    (let ((opener (from-event e "[data-hy-pane-open]"))
                          (el (from-event e "[data-hy-pane]")))
                      (cond (opener
                             (let ((pane (chain document (get-element-by-id
                                                          (attr opener "data-hy-pane-open")))))
                               (when pane (open-pane pane))))
                            ((and el (from-event e "[data-hy-pane-minimize]")) (minimize el))
                            ((and el (from-event e "[data-hy-pane-toggle]"))
                             (change el (if (floating el) "docked" "floating")))))))
              (on document "dblclick"
                  (lambda (e)
                    (let ((el (from-event e "[data-hy-pane]")))
                      (when (and (floating el) (from-event e "[data-hy-pane-header]")
                                 (not (from-event e "button, a, input, select, textarea, summary, label, [role=menu]")))
                        (change el "docked")))))
              (on document "pointerdown"
                  (lambda (e)
                    (let* ((el (from-event e "[data-hy-pane]"))
                           (corner (from-event e "[data-hy-pane-resize]"))
                           (header (from-event e "[data-hy-pane-header]"))
                           (handle (or corner
                                       (and header
                                            (not (from-event e "button, a, input, select, textarea, summary, label, [role=menu]"))
                                            header))))
                      (when (and (floating el) handle (= (@ e button) 0) (not drag))
                        (setf drag (create el el id (@ e pointer-id) x (@ e client-x) y (@ e client-y)
                                           size (if corner t false) from (chain p (geometry el))
                                           saved (chain (array "data-x" "data-y" "data-w" "data-h")
                                                        (map (lambda (name) (array name (attr el name)))))
                                           moved false))
                        ;; Capture sends every later event of this pointer here, even when it
                        ;; leaves the window.
                        (try (chain handle (set-pointer-capture (@ e pointer-id)))
                             (:catch (err) nil))))))
              (on document "pointermove"
                  (lambda (e)
                    (when (and drag (= (@ e pointer-id) (@ drag id)))
                      (let ((dx (- (@ e client-x) (@ drag x)))
                            (dy (- (@ e client-y) (@ drag y))))
                        (when (or (@ drag moved) (not (= dx 0)) (not (= dy 0)))
                          (setf (@ drag moved) t)
                          (if (@ drag size)
                              (size-by (@ drag el) (@ drag from) dx dy)
                              (move-by (@ drag el) (@ drag from) dx dy)))))))
              (chain (array "pointerup" "pointercancel" "lostpointercapture")
                     (for-each (lambda (name)
                                 (on document name
                                     (lambda (e)
                                       (when (and drag (= (@ e pointer-id) (@ drag id))) (drop)))))))
              (on document "keydown"
                  (lambda (e)
                    (let ((el (from-event e "[data-hy-pane]")))
                      (when (and drag (= (@ e key) "Escape"))
                        (chain e (prevent-default))
                        (undo))
                      (when (and (floating el) (not (@ e default-prevented)) (not (@ e is-composing))
                                 (not (@ e alt-key)) (not (@ e ctrl-key)) (not (@ e meta-key)))
                        (let* ((step (if (@ e shift-key) 64 16))
                               (key (@ e key))
                               (dx (cond ((= key "ArrowLeft") (- step)) ((= key "ArrowRight") step) (t 0)))
                               (dy (cond ((= key "ArrowUp") (- step)) ((= key "ArrowDown") step) (t 0)))
                               (header (chain e target (has-attribute "data-hy-pane-header")))
                               (corner (chain e target (has-attribute "data-hy-pane-resize"))))
                          (cond ((= key "Escape")
                                 (when (and (chain p (offers el "minimized"))
                                            (not (from-event e "dialog[open]"))
                                            (not (popover-open el)))
                                   (chain e (prevent-default))
                                   (keys-done)
                                   (minimize el)))
                                ((and (or header corner) (or dx dy))
                                 (chain e (prevent-default))
                                 (setf keyed el)
                                 (if header
                                     (move-by el (chain p (geometry el)) dx dy)
                                     (size-by el (chain p (geometry el)) dx dy)))))))))
              ;; One pane:change when the arrow key is let go, however long it was held.
              (on document "keyup" keys-done)
              (on document "focusout" keys-done)
              ;; A detached element loses its scroll positions, so they are noted when the browser
              ;; reports them, which is at its next frame.
              (chain document
                     (add-event-listener
                      "scroll"
                      (lambda (e)
                        (when (from-event e "[data-hy-pane]")
                          (chain p (note (@ e target)))))
                      t))
              ;; What had focus in a pane, for when the page takes the pane out with its docking
              ;; element. Taking it out can blur it first, so a blur counts only if, a moment
              ;; later, the pane is still in the page and focus is somewhere else.
              (on document "focusin"
                  (lambda (e)
                    (chain panes (for-each (lambda (el)
                                             (setf (@ el hy-pane-focused)
                                                   (if (chain el (contains (@ e target))) (@ e target) nil)))))))
              (on document "focusout"
                  (lambda (e)
                    (let ((el (from-event e "[data-hy-pane]")))
                      (when el
                        (set-timeout (lambda ()
                                       (unless (chain el (contains (@ document active-element)))
                                         (setf (@ el hy-pane-focused) nil)))
                                     0)))))
              (on window "resize" lay-all)
              (when (@ window visual-viewport)
                (on (@ window visual-viewport) "resize" fit-view)
                (on (@ window visual-viewport) "scroll" fit-view))
              ;; The docking element has another size when it starts or stops being displayed, whatever
              ;; does that: another attribute, a checkbox, a media query. The look is after the
              ;; browser has told every observer, because it can change the size again.
              (setf docks (new (*resize-observer (lambda () (set-timeout check 0)))))
              ;; A <details> hides what it holds without changing its size. The event does not bubble.
              (chain document (add-event-listener "toggle" (lambda (e) (when (has-dock (@ e target)) (check))) t))
              (chain (new (*mutation-observer check))
                     (observe (@ document document-element)
                              (create child-list t subtree t attributes t
                                      attribute-filter (array "hidden" "class" "disabled" "aria-hidden"))))
              ;; A panel can also be shown through its style, or slide in: what matters is where it is
              ;; when it stops. The page's other styles are not looked at, because a script can write
              ;; them at every frame.
              (chain (new (*mutation-observer
                           (lambda (records)
                             (when (chain records (some (lambda (r) (has-dock (@ r target))))) (check)))))
                     (observe (@ document document-element)
                              (create subtree t attributes t attribute-filter (array "style"))))
              (chain (array "transitionend" "transitioncancel" "animationend")
                     (for-each (lambda (name)
                                 (on document name
                                     (lambda (e) (when (has-dock (@ e target)) (check)))))))
              (check)))))))))

;;; --- the markup -----------------------------------------------------------------------------

(defun %id-p (id)
  "True when ID can be an element id, and part of a selector, as it is."
  (and (stringp id) (plusp (length id)) (alpha-char-p (char id 0))
       (every (lambda (c) (or (and (char< c (code-char 128)) (alphanumericp c)) (find c "-_"))) id)))

(defun %check (id dock-id postures posture width height min-width min-height breakpoint texts)
  (unless (%id-p id)
    (error "A pane's ID must be a letter followed by letters, digits, hyphens and underscores, not ~S." id))
  (unless (or (null dock-id) (%id-p dock-id))
    (error "A pane's :DOCK-ID must be NIL or an element id made as its own ID is, not ~S." dock-id))
  (unless (and (listp postures) (subsetp postures +postures+)
               (= (length postures) (length (remove-duplicates postures)))
               (or (member :docked postures) (member :floating postures)))
    (error "A pane's :POSTURES must be a list of some of ~S, each at most once, with :DOCKED or :FLOATING among them, not ~S."
           +postures+ postures))
  (unless (member posture postures)
    (error "A pane's :POSTURE must be one of its :POSTURES ~S, not ~S." postures posture))
  (unless (and (typep min-width '(integer 120 #.+largest+)) (typep width '(integer 0 #.+largest+))
               (<= min-width width))
    (error "A pane's widths must be whole numbers of pixels with :MIN-WIDTH, at least 120, no larger than :WIDTH, not ~S and ~S."
           min-width width))
  (unless (and (typep min-height '(integer 120 #.+largest+)) (typep height '(integer 0 #.+largest+))
               (<= min-height height))
    (error "A pane's heights must be whole numbers of pixels with :MIN-HEIGHT, at least 120, no larger than :HEIGHT, not ~S and ~S."
           min-height height))
  (unless (typep breakpoint '(or null (integer 1)))
    (error "A pane's :BREAKPOINT must be NIL or a whole number of pixels, not ~S." breakpoint))
  (unless (and (listp texts) (evenp (length texts))
               (loop for (k v) on texts by #'cddr
                     always (and (getf +pane-texts+ k) (stringp v))))
    (error "A pane's :TEXTS must be a plist of strings with keys from ~S, not ~S."
           (loop for k in +pane-texts+ by #'cddr collect k) texts)))

(defun %chat-icon ()
  (spin:with-html
    (:raw "<svg viewBox=\"0 0 24 24\" width=\"24\" height=\"24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" focusable=\"false\"><path d=\"M21 11.5a8.4 8.4 0 0 1-8.5 8.5 8.9 8.9 0 0 1-3.8-.9L3 21l1.9-5.2A8.3 8.3 0 0 1 4 11.5 8.4 8.4 0 0 1 12.5 3 8.4 8.4 0 0 1 21 11.5z\"/></svg>")))

(defun pane (id title &key body header footer
                           (postures +postures+) (posture (first postures)) saved dock-id
                           (width 380) (height 520) (min-width 260) (min-height 240)
                           (breakpoint 700) focus attention
                           (launcher-label title) (launcher-icon #'%chat-icon)
                           texts nonce)
  "Write a pane and its launcher into SPINNERET:*HTML*. Put them at the end of the page's <body>,
outside the docking element and outside anything the page swaps, and include PANE-JS once. A page
has one pane: two would use the same places. An <iframe> in the pane loads again when it moves.

ID names the pane: a letter followed by letters, digits, hyphens and underscores. TITLE is shown in
its header and names it for screen readers. BODY, HEADER and FOOTER are functions that write into
the pane: its contents, what goes between the title and the header's buttons, and what goes under
the contents. Only BODY scrolls.

POSTURES is what the app offers, some of +POSTURES+; one of :DOCKED and :FLOATING has to be
there. POSTURE is the one the pane starts in when nothing was saved. DOCK-ID is the id of the
page's element that a docked pane goes into, and fills. Without it, or on a page that has no such
element, a docked pane is against the right edge of the window, below --hy-pane-top. In a wide
window, a docked pane is hidden with the docking element, so an app that puts it in a tab shows that
tab when pane:change says the pane was docked.

In a window narrower than BREAKPOINT the pane is in the docking element while that is in reach: it
is displayed, it is not visibility:hidden, and no transform or position puts it outside the window.
The pane notices when the docking element starts or stops being displayed, however the page does that.
For a panel that keeps its size while it is hidden, with visibility, a transform or a position, change
a class, a style or `hidden' to show it, or give it a transition; another attribute is not noticed.
Otherwise the pane would cover the page, so it starts minimized, whatever its posture is, and the
launcher opens it over the page, until the window is wide again. Opening and minimizing it there are
for that page only: there is no
pane:change, and the posture the app saved for a wide window stays. An app that does not offer
:MINIMIZED has no launcher, so there the pane covers the page.
Give the docking element a width of its own, not one that comes only from what it holds, such as
max-content. Without the pane such an element is 0 pixels wide, which counts as out of reach, so in a
narrow window the pane does not go back into it after the page hides it and shows it again.

SAVED is what the app kept from the last pane:change event, a plist with any of :POSTURE, :REOPEN,
:X, :Y, :W and :H. It may come from a file a person can edit, so what is not usable is ignored and a
number out of range is brought into it. Postures and numbers may be strings.

WIDTH and HEIGHT are the floating card's size until the user changes it, and MIN-WIDTH and
MIN-HEIGHT the smallest it can be. In a window narrower than BREAKPOINT, a floating pane shows as
docked, and its saved posture stays :FLOATING; NIL turns that off.

FOCUS is a CSS selector for the element in the pane that gets focus when it is opened, such as a
message box. ATTENTION is a CSS selector for something in the pane that waits for the user; while
one is there and not hidden, the launcher says so. The pane looks again when an element is added or
removed and when a class, `hidden', `disabled' or `aria-hidden' changes, so the selector can use
those. LAUNCHER-LABEL names the launcher, TITLE by default, and LAUNCHER-ICON is a function that
writes its icon, a chat bubble by default. TEXTS replaces any of +PANE-TEXTS+. NONCE goes on the
pane's one inline script, for a Content-Security-Policy that uses nonces.

While the page's <html> element has the attribute data-hy-pane-off, no pane and no launcher shows."
  (check-type title string)
  (check-type launcher-label string)
  (check-type body function)
  (check-type header (or null function))
  (check-type footer (or null function))
  (check-type launcher-icon function)
  (check-type focus (or null string))
  (check-type attention (or null string))
  (check-type nonce (or null string))
  (%check id dock-id postures posture width height min-width min-height breakpoint texts)
  (let* ((saved (%plist-or-nil saved))
         (now (let ((kept (%posture-of (getf saved :posture))))
                (if (member kept postures) kept posture)))
         (reopen (%opened-posture (if (eq now :minimized) (%posture-of (getf saved :reopen)) now)
                                  postures))
         (w (or (%pixels (getf saved :w) min-width) width))
         (h (or (%pixels (getf saved :h) min-height) height))
         (minimized (eq now :minimized))
         (floating (eq now :floating))
         (title-id (format nil "~A-title" id)))
    (flet ((text (key) (or (getf texts key) (getf +pane-texts+ key)))
           (name (posture) (string-downcase (symbol-name posture))))
      (spin:with-html
        (when (member :minimized postures)
          (:button :type "button" :id (format nil "~A-launcher" id) :class "hy-pane-launcher"
                   :aria-label launcher-label :title launcher-label :data-label launcher-label
                   :aria-controls id :data-hy-pane-open id :hidden (not minimized)
            (:span :aria-hidden "true" (funcall launcher-icon)))
          (:span :id (format nil "~A-waiting" id) :class "hy-pane-status" :role "status"))
        (:template :data-hy-pane-home id)
        (:div :id id :class "hy-pane" :tabindex "-1"
              :role (if (eq now :docked) "complementary" "dialog")
              :aria-labelledby title-id
              :attrs (when minimized '(:inert ""))
              :data-hy-pane "true"
              :data-posture (name now) :data-shown (name now) :data-reopen (name reopen)
              :data-postures (format nil "~{~A~^ ~}" (mapcar #'name postures))
              :data-dock dock-id :data-place (when (eq now :docked) "edge")
              :data-x (%pixels (getf saved :x) 0) :data-y (%pixels (getf saved :y) 0)
              :data-w w :data-h h :data-min-w min-width :data-min-h min-height
              :data-breakpoint breakpoint
              :data-focus focus :data-attention attention :data-waiting-text (text :waiting)
          (:div :class "hy-pane-header" :data-hy-pane-header "true" :data-move-text (text :move)
            ;; A <div>, because Spinneret leaves out </p>, and a <button> does not end a paragraph.
            (:div :class "hy-pane-title" :id title-id title)
            (when header (:div :class "hy-pane-slot" (funcall header)))
            (when (and (member :docked postures) (member :floating postures))
              (:button :type "button" :class "hy-pane-control" :data-hy-pane-toggle "true"
                       :data-float-text (text :float) :data-dock-text (text :dock)
                       (if floating (text :dock) (text :float))))
            (when (member :minimized postures)
              (:button :type "button" :class "hy-pane-control" :data-hy-pane-minimize "true"
                       (text :minimize))))
          (:div :class "hy-pane-body" (funcall body))
          (when footer (:div :class "hy-pane-footer" (funcall footer)))
          (when (member :floating postures)
            (:button :type "button" :class "hy-pane-resize" :data-hy-pane-resize "true"
                     :aria-label (text :resize) :title (text :resize))))
        (:script :nonce nonce (:raw (%first-layout-js id)))))))
