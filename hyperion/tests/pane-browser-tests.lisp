;;;; pane-browser-tests.lisp --- hyperion/kit's pane, run by a real browser (#1544)
;;;;
;;;; The pane is moved in the page, dragged with the pointer and drawn over a host's own styles,
;;;; none of which can be read from its markup. This file serves host pages that load the vendored
;;;; Bulma and htmx, and drives them in a headless Chrome or Edge through aion/cdp, with real
;;;; pointer and key events. The page:
;;;;   - has a side panel with #dock in it, which a button swaps through htmx for a new one;
;;;;   - gives every button display:inline-flex, as Bulma's .button does, to check that `hidden'
;;;;     still hides the launcher;
;;;;   - records every pane:change in window.changes, and, through animation frames asked for from
;;;;     before the pane is written, where the pane was at the first frame that showed it.
;;;; Bulma gives every page a vertical scrollbar, which is 15 pixels wide on some systems and none on
;;;; others, so the page turns that off to have one width everywhere. One check turns it on again.
;;;; The query string gives what the app saved, so a test starts a page in any posture.
;;;;
;;;; It SKIPS where no browser is found, as the other browser tests here do.

(in-package #:hyperion/assets/tests)

(in-suite hyperion-assets)

(defparameter +pane-page-style+
  "html { overflow-y: auto; } body { margin: 0; } button { display: inline-flex; }
#side { position: fixed; right: 0; top: 60px; bottom: 0; width: 300px; }
#dock { height: 100%; }
:root { --hy-pane-top: 60px; --hy-pane-dock-width: 340px; }")

(defparameter +pane-page-script+
  "window.changes = [];
document.addEventListener('pane:change', e => window.changes.push(Object.assign({id: e.target.id}, e.detail)));
requestAnimationFrame(function look() { const p = document.getElementById('help'); if (!p || getComputedStyle(p).visibility === 'hidden') { requestAnimationFrame(look); return; } const r = p.getBoundingClientRect(); window.firstFrame = [p.dataset.shown, r.left, r.top, p.parentNode.id || p.parentNode.nodeName]; });")

(defparameter +long-title+ "A title that is far too long to fit in the header of a narrow pane")

(defun %pane-side ()
  (spinneret:with-html
    (:div :id "side" (:div :id "dock"))))

(defun %pane-body ()
  (spinneret:with-html
    (:div :id "contents"
      (:div :id "log" :style "height: 100px; overflow: auto" (:div :style "height: 2000px" "log"))
      (:textarea :id "message")
      (:div :id "pop" :popover "auto" "A menu")
      (:div :id "question" :hidden t (:button :type "button" :id "yes" "Yes")))))

(defun %pane-page (query)
  "A host page with the pane #help. QUERY's parameters are its :SAVED. dock=no leaves the docking
element out, hide=yes hides the side panel, and long=yes gives the pane a long title and no :HEADER."
  (flet ((q (name) (cdr (assoc name query :test #'string=)))
         (n (value) (and value (parse-integer value :junk-allowed t))))
    (spinneret:with-html-string
      (:doctype)
      (:html
        (:head (:meta :charset "utf-8")
               (:meta :name "viewport" :content "width=device-width, initial-scale=1")
               (:link :rel "stylesheet" :href (assets:url :bulma))
               (:link :rel "stylesheet" :href (assets:url :kit))
               (:script :src (assets:url :htmx))
               (:style (:raw +pane-page-style+))
               (:script (:raw +pane-page-script+)))
        (:body
          (when (q "hide") (:style "#side { display: none }"))
          (unless (equal (q "dock") "no") (%pane-side))
          (:button :type "button" :id "swap" :hx-get "/pane/side" :hx-target "#side"
                   :hx-swap "outerHTML" "Swap")
          (pane:pane "help" (if (q "long") +long-title+ "Help") :body #'%pane-body :dock-id "dock"
                     :header (unless (q "long")
                               (lambda () (spinneret:with-html
                                            (:button :type "button" :id "extra" "Extra"))))
                     :focus "#message" :attention "#question, .asking"
                     :saved (list :posture (q "posture") :reopen (q "reopen")
                                  :x (n (q "x")) :y (n (q "y")) :w (n (q "w")) :h (n (q "h"))))
          (:script (:raw (pane:pane-js)))
          (:script (:raw "window.node = document.getElementById('help'); window.log = document.getElementById('log');")))))))

(defun %pane-query (env)
  (loop for pair in (uiop:split-string (or (getf env :query-string) "") :separator "&")
        for at = (position #\= pair)
        when at collect (cons (subseq pair 0 at) (subseq pair (1+ at)))))

(defun %pane-app ()
  (let ((assets (router:to-app (router:router (assets:mount)))))
    (lambda (env)
      (let ((path (getf env :path-info)))
        (flet ((html (text) (list 200 '(:content-type "text/html; charset=utf-8") (list text))))
          (cond ((string= path "/pane") (html (%pane-page (%pane-query env))))
                ((string= path "/pane/side")
                 (html (spinneret:with-html-string (%pane-side))))
                (t (funcall assets env))))))))

(defun %call-with-pane-page (function)
  "Call FUNCTION with a page and the function that loads /pane with a query string into it."
  (let ((browser-path (aion/cdp:find-browser)) (port nil))
    (if (null browser-path)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the pane's page")
        (let ((handler (ports:call-with-port
                        (lambda (p)
                          (prog1 (hyperion/server:start (%pane-app) :port p :host "127.0.0.1"
                                                                    :log nil :workers 4)
                            (setf port p))))))
          (unwind-protect
               (aion/cdp:with-browser (browser :executable browser-path)
                 (let ((page (aion/cdp:new-page browser)))
                   (aion/cdp:set-viewport page 1200 800)
                   (funcall function page
                            (lambda (query)
                              (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/pane?~A"
                                                              port query))))))
            (ignore-errors (hyperion/server:stop handler)))))))

(defun %js (page control &rest arguments)
  (aion/cdp:evaluate page (apply #'format nil control arguments)))

(defun %pane-box (page)
  "The pane's left, top, width and height, rounded, as a list."
  (coerce (%js page "(r => [r.left, r.top, r.width, r.height].map(Math.round))(document.getElementById('help').getBoundingClientRect())")
          'list))

(defun %first-frame (page)
  "Where the pane was at the first frame that showed it."
  (%sse-within page "window.firstFrame")
  (%js page "window.firstFrame"))

(defun %pane-shown (page) (%js page "document.getElementById('help').dataset.shown"))
(defun %pane-parent (page) (%js page "(p => p.id || p.nodeName)(document.getElementById('help').parentNode)"))
(defun %focused (page) (%js page "document.activeElement.id || document.activeElement.className"))
(defun %changes (page) (%js page "window.changes.length"))
(defun %last-change (page)
  (coerce (%js page "(c => c ? [c.id, c.posture, c.reopen, c.x, c.y, c.w, c.h] : [])(window.changes[window.changes.length - 1])")
          'list))
(defun %visible-p (page id)
  (%js page "(s => s.display !== 'none' && s.visibility !== 'hidden')(getComputedStyle(document.getElementById('~A')))" id))

(defun %mouse (page type x y &key (clicks 1))
  (aion/cdp:send page "Input.dispatchMouseEvent"
                 :params (aion/cdp:json-object "type" type "x" x "y" y "button" "left"
                                               "buttons" (if (string= type "mouseReleased") 0 1)
                                               "clickCount" clicks)))

(defun %drag (page from to)
  "Press at FROM, move to TO in steps, and return a function that lets go there."
  (destructuring-bind ((x0 y0) (x1 y1)) (list from to)
    (%mouse page "mousePressed" x0 y0)
    (loop for i from 1 to 4
          do (%mouse page "mouseMoved" (+ x0 (* i (/ (- x1 x0) 4.0))) (+ y0 (* i (/ (- y1 y0) 4.0)))))
    (lambda () (%mouse page "mouseReleased" x1 y1))))

(defun %key (page key &key shift (up t))
  (flet ((event (type)
           (aion/cdp:send page "Input.dispatchKeyEvent"
                          :params (aion/cdp:json-object "type" type "key" key "code" key
                                                        ;; Chrome closes a popover by this code.
                                                        "windowsVirtualKeyCode"
                                                        (if (string= key "Escape") 27 0)
                                                        "modifiers" (if shift 8 0)))))
    (event "rawKeyDown")
    (when up (event "keyUp"))))

(test the-pane-is-where-the-app-saved-it-at-the-first-frame
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=floating&x=200&y=150&w=400&h=300")
     (is-true (%js page "getComputedStyle(document.body).getPropertyValue('--bulma-link') !== ''")
              "the page did not load Bulma")
     (is (equalp #("floating" 200 150 "BODY") (%first-frame page)))
     (is (equal '(200 150 400 300) (%pane-box page)))
     (is (equal "flex" (%js page "getComputedStyle(document.getElementById('help')).display")))
     (is (equal "dialog" (%js page "document.getElementById('help').getAttribute('role')")))
     (is-false (%visible-p page "help-launcher") "the launcher shows while the pane is open")
     ;; Saved in a larger window: 48 pixels of the header stay inside this one.
     (funcall load "posture=floating&x=5000&y=5000&w=400&h=300")
     (is (equalp #("floating" 1152 752 "BODY") (%first-frame page)))
     (is (equal '(1152 752 400 300) (%pane-box page)))
     (funcall load "posture=floating&x=-5000&y=-50&w=400&h=300")
     (is (equal '(0 0 400 300) (%pane-box page)))
     ;; What cannot be used is ignored.
     (funcall load "posture=sideways&x=left&w=1&h=99999")
     (is (equal "docked" (%pane-shown page)))
     (is (equalp #("docked" 900 60 "dock") (%first-frame page))
         "a docked pane is in the docking element at the first frame")
     (is (eql 0 (%changes page)) "loading the page dispatched pane:change"))))

(test the-one-pane-moves-between-its-postures-and-keeps-its-contents
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=docked&x=100&y=100&w=400&h=300")
     (is (equal "dock" (%pane-parent page)))
     (is (equal '(900 60 300 740) (%pane-box page)) "the docked pane fills the docking element")
     (is (equal "complementary" (%js page "document.getElementById('help').getAttribute('role')")))
     (is (equal "Float" (aion/cdp:text-of page "[data-hy-pane-toggle]")))
     (aion/cdp:type-text page "#message" "half a sentence")
     (%js page "window.log.scrollTop = 700, true")
     (aion/cdp:click page "[data-hy-pane-toggle]")
     (is (equal "floating" (%pane-shown page)))
     (is (equal "BODY" (%pane-parent page)))
     (is (equal '(100 100 400 300) (%pane-box page)))
     (is (equal "Dock" (aion/cdp:text-of page "[data-hy-pane-toggle]")))
     (is (equal '("help" "floating" "floating" 100 100 400 300) (%last-change page)))
     (is (eql 1 (%changes page)))
     (flet ((same-contents (when)
              (is-true (%js page "document.getElementById('help') === window.node && document.getElementById('log') === window.log && document.querySelectorAll('#log').length === 1")
                       "~A, the pane or its contents are other elements" when)
              (is (eql 700 (%js page "window.log.scrollTop")) "~A, the transcript's scroll position changed" when)
              (is (equal "half a sentence" (%js page "document.getElementById('message').value")))))
       (same-contents "floating")
       ;; Focus stays on a control that moved the pane.
       (is-true (%js page "document.activeElement.hasAttribute('data-hy-pane-toggle')")
                "the button lost focus when the pane moved: ~S" (%focused page))
       (aion/cdp:click page "[data-hy-pane-minimize]")
       (is-false (%visible-p page "help"))
       (is-true (%visible-p page "help-launcher"))
       (is (equal "help-launcher" (%focused page)) "minimizing did not focus the launcher")
       (is (equal '("minimized" "floating") (subseq (%last-change page) 1 3)))
       (same-contents "minimized")
       ;; A transcript that scrolls to its end while the pane is minimized gets there.
       (is (eql 1900 (%js page "window.log.scrollTop = 1e6, window.log.scrollTop")))
       (%js page "window.log.scrollTop = 700, true")
       (aion/cdp:click page "#help-launcher")
       (is (equal "floating" (%pane-shown page)) "the launcher did not return to the posture it left")
       (is (equal "message" (%focused page)) "opening did not focus the message box")
       (is-false (%visible-p page "help-launcher"))
       ;; Escape: from inside the floating pane only.
       (%js page "document.activeElement.blur(), true")
       (%key page "Escape")
       (is (equal "floating" (%pane-shown page)) "Escape outside the pane minimized it")
       (%js page "document.getElementById('message').focus(), true")
       (%key page "Escape")
       (is (equal "minimized" (%pane-shown page)))
       (is (equal "help-launcher" (%focused page)))
       (aion/cdp:click page "#help-launcher")
       ;; A double click on the header docks it.
       (dolist (clicks '(1 2))
         (%mouse page "mousePressed" 120 115 :clicks clicks)
         (%mouse page "mouseReleased" 120 115 :clicks clicks))
       (is (equal "docked" (%pane-shown page)))
       (is (equal "dock" (%pane-parent page)))
       (same-contents "docked again")
       (%js page "document.getElementById('message').focus(), true")
       (%key page "Escape")
       (is (equal "docked" (%pane-shown page)) "Escape minimized the docked pane"))
     ;; A pane that starts minimized returns to the posture the app saved.
     (funcall load "posture=minimized&reopen=floating&x=100&y=100&w=400&h=300")
     (is-true (%visible-p page "help-launcher"))
     (is-false (%visible-p page "help"))
     (let ((box (coerce (%js page "(r => [r.right, r.bottom, getComputedStyle(document.getElementById('help-launcher')).position])(document.getElementById('help-launcher').getBoundingClientRect())") 'list)))
       (is (equal '(1184 784 "fixed") box) "the launcher is not at the bottom right"))
     (aion/cdp:click page "#help-launcher")
     (is (equal "floating" (%pane-shown page)))
     ;; The host's attribute hides every posture.
     (%js page "document.documentElement.setAttribute('data-hy-pane-off', ''), true")
     (is-false (%visible-p page "help"))
     (%js page "document.documentElement.removeAttribute('data-hy-pane-off'), true")
     (is-true (%visible-p page "help")))))

(test the-floating-pane-is-dragged-resized-and-moved-with-the-keyboard
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=floating&x=200&y=150&w=400&h=300")
     (let ((let-go (%drag page '(220 165) '(320 265))))
       (is (equal '(300 250 400 300) (%pane-box page)))
       (is (eql 0 (%changes page)) "pane:change was dispatched before the pointer was let go")
       (funcall let-go))
     (is (equal '("help" "floating" "floating" 300 250 400 300) (%last-change page)))
     (is (eql 1 (%changes page)))
     ;; Out of the window: 48 pixels of the header stay.
     (funcall (%drag page '(320 265) '(1190 795)))
     (is (equal '(1152 752 400 300) (%pane-box page)))
     (is (eql 2 (%changes page)))
     (funcall (%drag page '(1165 765) '(313 263)))
     (is (equal '(300 250 400 300) (%pane-box page)))
     ;; A press on a button in the header is not a drag, and a press with no move is no change.
     (let ((x (%js page "(r => r.left + 5)(document.getElementById('extra').getBoundingClientRect())"))
           (y (%js page "(r => r.top + 5)(document.getElementById('extra').getBoundingClientRect())")))
       (funcall (%drag page (list x y) (list (- x 100) (+ y 100)))))
     (%mouse page "mousePressed" 320 265)
     (%mouse page "mouseReleased" 320 265)
     (is (equal '(300 250 400 300) (%pane-box page)))
     (is (eql 3 (%changes page)))
     ;; The corner: to a size, to the minimum, and no further than the window.
     (funcall (%drag page '(694 544) '(794 594)))
     (is (equal '(300 250 500 350) (%pane-box page)))
     (funcall (%drag page '(794 594) '(310 260)))
     (is (equal '(300 250 260 240) (%pane-box page)))
     (funcall (%drag page '(554 484) '(1199 799)))
     (is (equal '(300 250 900 550) (mapcar (lambda (a b) (if (<= (abs (- a b)) 6) b a))
                                           (%pane-box page) '(300 250 900 550))))
     ;; The keyboard, on the header; one event per key let go, however long it is held.
     (funcall load "posture=floating&x=200&y=150&w=400&h=300")
     (%js page "document.querySelector('[data-hy-pane-header]').focus(), true")
     (is-true (%js page "document.activeElement.hasAttribute('data-hy-pane-header')")
              "the floating pane's header cannot be focused")
     (%key page "ArrowRight")
     (is (equal '(216 150 400 300) (%pane-box page)))
     (%key page "ArrowDown" :shift t)
     (is (equal '(216 214 400 300) (%pane-box page)))
     (is (eql 2 (%changes page)))
     (dotimes (i 3) (%key page "ArrowLeft" :up nil))
     (is (eql 2 (%changes page)))
     (%key page "ArrowLeft")
     (is (equal '(152 214 400 300) (%pane-box page)))
     (is (eql 3 (%changes page)))
     (%js page "document.querySelector('[data-hy-pane-resize]').focus(), true")
     (%key page "ArrowRight")
     (is (equal '(152 214 416 300) (%pane-box page)))
     ;; Arrow keys in the message box are the message box's.
     (%js page "document.getElementById('message').focus(), true")
     (%key page "ArrowRight")
     (is (equal '(152 214 416 300) (%pane-box page))))))

(test the-pane-fits-a-smaller-window-without-changing-what-is-saved
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=floating&x=700&y=400&w=400&h=300")
     (aion/cdp:set-viewport page 720 420)
     (is-true (%sse-within page "document.getElementById('help').getBoundingClientRect().left === 672"))
     (is (equal '(672 372 400 300) (%pane-box page)))
     (aion/cdp:set-viewport page 1200 800)
     (is-true (%sse-within page "document.getElementById('help').getBoundingClientRect().left === 700")
              "the pane did not go back when the window grew")
     ;; Below the breakpoint it shows as docked in the side panel, and is still saved as floating.
     (aion/cdp:set-viewport page 500 800)
     (is-true (%sse-within page "document.getElementById('help').dataset.shown === 'docked'"))
     (is (equal "floating" (%js page "document.getElementById('help').dataset.posture")))
     (is (equal "dock" (%pane-parent page)))
     (is (equal "none" (%js page "getComputedStyle(document.querySelector('[data-hy-pane-toggle]')).display")))
     (is (eql 0 (%changes page)) "a change of the window's size dispatched pane:change")
     (aion/cdp:set-viewport page 1200 800)
     (is-true (%sse-within page "document.getElementById('help').dataset.shown === 'floating'"))
     (is (equal '(700 400 400 300) (%pane-box page)))
     ;; With no docking element: the window's edge, below the page's header.
     (funcall load "dock=no&posture=docked")
     (is (equal '(860 60 340 740) (%pane-box page)))
     (is (equal "help" (%js page "document.documentElement.getAttribute('data-hy-pane-docked')")))
     ;; On a narrow window it would cover the page, so it waits behind its launcher.
     (aion/cdp:set-viewport page 500 800)
     (is-true (%sse-within page "document.getElementById('help').dataset.shown === 'minimized'"))
     (is-true (%visible-p page "help-launcher"))
     (aion/cdp:click page "#help-launcher")
     (is-true (%sse-within page "document.getElementById('help').getBoundingClientRect().width === 500"))
     (is-true (%js page "!document.documentElement.hasAttribute('data-hy-pane-docked')"))
     ;; With a scrollbar, the pane is as wide as the page beside it, not as the window.
     (%js page "document.documentElement.style.overflowY = 'scroll', true")
     (is-true (%js page "(r => r.left === 0 && r.right === document.documentElement.clientWidth)(document.getElementById('help').getBoundingClientRect())")
              "the pane is not the page's width: ~S" (%pane-box page))
     (aion/cdp:click page "[data-hy-pane-minimize]")
     (is (equal "minimized" (%pane-shown page)))
     (is (equal "help-launcher" (%focused page)))
     ;; None of that is for the wide window, and the app was not told.
     (is (eql 0 (%changes page)) "opening or minimizing over a narrow page dispatched pane:change")
     (aion/cdp:set-viewport page 1200 800)
     (is-true (%sse-within page "document.getElementById('help').dataset.shown === 'docked'"))
     ;; Opened on a narrow window, it waits behind the launcher again after the window was wide,
     ;; whatever its posture there is, with a docking element and without.
     (dolist (query '("dock=no&posture=docked" "dock=no&posture=floating" "dock=no&posture=minimized"
                      "hide=yes&posture=docked" "hide=yes&posture=floating"))
       (aion/cdp:set-viewport page 500 800)
       (funcall load query)
       (aion/cdp:click page "#help-launcher")
       (is (equal "docked" (%pane-shown page)))
       (aion/cdp:set-viewport page 1200 800)
       (is-true (%sse-within page "!document.getElementById('help').dataset.narrow"))
       (aion/cdp:set-viewport page 500 800)
       (is-true (%sse-within page "document.getElementById('help').dataset.shown === 'minimized'")
                "~A: the pane covers the page after the window was wide" query))
     ;; A phone with a hidden side panel starts with the launcher, whatever was saved.
     (aion/cdp:set-viewport page 500 800)
     (funcall load "hide=yes&posture=docked")
     (is (equal "minimized" (%pane-shown page)))
     (is-true (%visible-p page "help-launcher"))
     (is-false (%visible-p page "help"))
     (funcall load "hide=yes&posture=minimized&reopen=floating")
     (aion/cdp:click page "#help-launcher")
     (is (equal '(0 60 500 740) (%pane-box page)))
     (is (eql 0 (%changes page))))))

(test the-pane-survives-a-swap-of-the-panel-it-is-docked-in
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=docked&x=100&y=100&w=400&h=300")
     (aion/cdp:type-text page "#message" "half a sentence")
     (%js page "window.log.scrollTop = 700, window.oldSide = document.getElementById('side'), true")
     ;; The pane notes a scroll position when the browser reports it, at its next frame.
     (is-true (%sse-within page "window.log.hyPaneScroll && window.log.hyPaneScroll.top === 700"))
     (dotimes (i 2)
       (%js page "document.getElementById('swap').click(), true")
       (is-true (%sse-within page "document.getElementById('side') !== window.oldSide && document.getElementById('dock').contains(window.node)")
                "after swap ~D, the pane is not in the new docking element" (1+ i))
       (is (eql 1 (%js page "document.querySelectorAll('#help').length")))
       (is (eql 700 (%js page "window.log.scrollTop")))
       (is (equal "half a sentence" (%js page "document.getElementById('message').value")))
       (%js page "window.oldSide = document.getElementById('side'), true"))
     ;; Its listeners still work.
     (aion/cdp:click page "[data-hy-pane-toggle]")
     (is (equal "floating" (%pane-shown page)))
     (funcall (%drag page '(120 115) '(220 215)))
     (is (equal '(200 200 400 300) (%pane-box page)))
     (aion/cdp:click page "[data-hy-pane-toggle]")
     ;; The panel goes for good: the pane is at the window's edge, and returns with the panel.
     (%js page "window.oldSide = document.getElementById('side'), window.oldSide.remove(), true")
     (is-true (%sse-within page "window.node.isConnected && window.node.dataset.place === 'edge'"))
     (%js page "document.body.prepend(window.oldSide), true")
     (is-true (%sse-within page "document.getElementById('dock').contains(window.node)"))
     ;; A copy of the pane in the docking element, as htmx restores one from its history.
     (%js page "document.getElementById('dock').append(window.node.cloneNode(true)), true")
     (is-true (%sse-within page "document.querySelectorAll('#help').length === 1 && document.getElementById('help') === window.node"))
     ;; The page lets the pane go by removing its marker with it.
     (%js page "document.querySelector('template[data-hy-pane-home]').remove(), document.getElementById('side').remove(), true")
     (sleep 0.3)
     (is-false (%js page "window.node.isConnected")
               "a pane whose marker was removed was put back"))))

(test the-launcher-says-that-something-in-the-pane-is-waiting
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "posture=floating&x=100&y=100&w=400&h=500")
     (%js page "window.answers = 0, document.getElementById('yes').addEventListener('click', () => window.answers++), document.getElementById('question').hidden = false, true")
     (is-true (%sse-within page "document.getElementById('help-launcher').hasAttribute('data-waiting')"))
     (is (equal "" (aion/cdp:text-of page "#help-waiting")) "the open pane announced its own contents")
     (%js page "document.getElementById('yes').focus(), true")
     (%key page "Escape")
     (is (equal "minimized" (%pane-shown page)))
     (is (equal "A question is waiting" (aion/cdp:text-of page "#help-waiting")))
     (is (equal "Help. A question is waiting"
                (%js page "document.getElementById('help-launcher').getAttribute('aria-label')")))
     (is (eql 14 (%js page "Math.round(parseFloat(getComputedStyle(document.getElementById('help-launcher'), '::after').width))"))
         "the launcher has no dot")
     (aion/cdp:click page "#help-launcher")
     (is-true (%visible-p page "yes") "the question did not survive the change of posture")
     (aion/cdp:click page "[data-hy-pane-toggle]")
     (is-true (%visible-p page "yes"))
     (is (eql 0 (%js page "window.answers")) "Escape, minimizing or moving the pane answered the question")
     (aion/cdp:click page "[data-hy-pane-minimize]")
     (%js page "document.getElementById('question').remove(), true")
     (is-true (%sse-within page "!document.getElementById('help-launcher').hasAttribute('data-waiting')"))
     (is (equal "" (aion/cdp:text-of page "#help-waiting")))
     ;; Something that stays in the pane and says with a class that it waits.
     (%js page "document.getElementById('log').classList.add('asking'), true")
     (is-true (%sse-within page "document.getElementById('help-launcher').hasAttribute('data-waiting')")
              "a class that began to match :attention was not seen")
     (%js page "document.getElementById('log').classList.remove('asking'), true")
     (is-true (%sse-within page "!document.getElementById('help-launcher').hasAttribute('data-waiting')")
              "a class that stopped matching :attention was not seen"))))

(test the-pane-s-buttons-are-reachable-beside-a-long-title
  (%call-with-pane-page
   (lambda (page load)
     (funcall load "long=yes&posture=floating&x=100&y=100&w=260&h=300")
     (is (equal +long-title+ (%js page "document.getElementById(document.getElementById('help').getAttribute('aria-labelledby')).textContent.trim()"))
         "the pane's name holds more than its title")
     (dolist (button '("toggle" "minimize" "resize"))
       (is-true (%js page "(b => { const r = b.getBoundingClientRect(); return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2) === b; })(document.querySelector('[data-hy-pane-~A]'))" button)
                "the ~A button cannot be clicked" button)))))

(test the-pane-can-be-reached-when-its-side-panel-is-hidden
  (%call-with-pane-page
   (lambda (page load)
     ;; Minimized from a side panel that is then hidden.
     (funcall load "posture=docked")
     (aion/cdp:click page "[data-hy-pane-minimize]")
     (%js page "document.getElementById('side').hidden = true, document.getElementById('side').style.display = 'none', document.getElementById('question').hidden = false, true")
     (is-true (%sse-within page "document.getElementById('help-waiting').textContent === 'A question is waiting'")
              "the launcher does not say that something waits in a pane minimized from a hidden panel")
     (is (eql 1900 (%js page "window.log.scrollTop = 1e6, window.log.scrollTop"))
         "a transcript in it cannot scroll to its end")
     ;; On a narrow window a docked pane goes to the edge while the side panel is not shown.
     (aion/cdp:set-viewport page 500 800)
     (aion/cdp:click page "#help-launcher")
     (is (equal '(0 60 500 740) (%pane-box page)))
     (%js page "document.getElementById('side').hidden = false, document.getElementById('side').style.display = '', true")
     (is-true (%sse-within page "document.getElementById('dock').contains(window.node)"))
     (is-false (%visible-p page "help-launcher"))
     ;; Minimized there, although minimized is what the wide window has.
     (aion/cdp:click page "[data-hy-pane-minimize]")
     (is (equal "minimized" (%pane-shown page)))
     (%js page "document.getElementById('side').style.display = 'none', document.getElementById('side').hidden = true")
     (aion/cdp:click page "#help-launcher")
     (is (equal '(0 60 500 740) (%pane-box page)))
     (%js page "document.getElementById('side').hidden = false, document.getElementById('side').style.display = '', true")
     (is-true (%sse-within page "document.getElementById('dock').contains(window.node)"))
     ;; Hidden again, the pane does not open over the page by itself.
     (%js page "document.getElementById('side').style.display = 'none', document.getElementById('side').hidden = true")
     (is-true (%sse-within page "window.node.dataset.shown === 'minimized'"))
     (is-true (%visible-p page "help-launcher")))))

(test a-side-panel-on-a-narrow-window-can-be-hidden-in-several-ways
  "Each way to hide it leaves the launcher, and showing it, through its style alone, puts the pane in
it. A panel that slides counts once it has stopped."
  (%call-with-pane-page
   (lambda (page load)
     (aion/cdp:set-viewport page 500 800)
     (dolist (way '(("display" "none" "") ("visibility" "hidden" "")
                    ("transform" "translateX(100%)" "none") ("left" "-500px" "0px")
                    ("transform" "translateY(100%)" "none")))
       (destructuring-bind (property hidden shown) way
         (dolist (slide '("" "transition: transform .15s, left .15s;"))
           (funcall load "posture=docked")
           (%js page "document.getElementById('side').style.cssText = 'position: fixed; left: 0; top: 60px; width: 100vw; height: 740px; ~A ~A: ~A', true"
                slide property hidden)
           (is-true (%sse-within page "window.node.dataset.shown === 'minimized'")
                    "~A: ~A (~A) left the pane out of sight" property hidden slide)
           (is-true (%visible-p page "help-launcher"))
           (%js page "document.getElementById('side').style.setProperty('~A', '~A'), true" property shown)
           (is-true (%sse-within page "window.node.dataset.place === 'dock'")
                    "~A: ~A (~A) did not put the pane in the panel" property shown slide)
           (is-false (%visible-p page "help-launcher"))))))))

(test a-side-panel-switched-by-something-else-is-noticed-on-a-narrow-window
  "An attribute the pane does not watch, a checkbox and a <details>, each of which displays the panel
or not. No class, style or `hidden' changes."
  (%call-with-pane-page
   (lambda (page load)
     (aion/cdp:set-viewport page 500 800)
     (dolist (way '(("an attribute" "#side { display: none } #side[data-open] { display: block }" ""
                     "document.getElementById('side').toggleAttribute('data-open')")
                    ("a checkbox" "#side { display: none } #box:checked ~~ #side { display: block }"
                     "document.getElementById('side').insertAdjacentHTML('beforebegin', '<input id=box type=checkbox>'),"
                     "document.getElementById('box').click()")
                    ("a <details>" "" "(d => { const s = document.getElementById('side'); s.before(d); d.append(s); })(document.createElement('details')),"
                     "(d => { d.open = !d.open; })(document.querySelector('details'))")))
       (destructuring-bind (name style setup switch) way
         (funcall load "posture=docked")
         (%js page "document.head.insertAdjacentHTML('beforeend', '<style>~@?</style>'), ~A true" style setup)
         (is-true (%sse-within page "window.node.dataset.shown === 'minimized'") "~A: hidden at first" name)
         ;; The browser reports a size at its next frame, and the script would switch back before it.
         (sleep 0.2)
         (dotimes (i 2)
           (%js page "~A, true" switch)
           (is-true (%sse-within page "window.node.dataset.place === 'dock'") "~A: shown, ~D" name i)
           (%js page "~A, true" switch)
           (is-true (%sse-within page "window.node.dataset.shown === 'minimized'") "~A: hidden, ~D" name i)
           (is-true (%visible-p page "help-launcher") "~A: there is no launcher" name)))))))

(test a-docking-element-scrolled-away-in-its-panel-is-still-in-reach
  "The panel is fixed and scrolls, and the docking element is below its fold."
  (%call-with-pane-page
   (lambda (page load)
     (aion/cdp:set-viewport page 500 800)
     (funcall load "posture=docked")
     (%js page "(s => { s.style.cssText = 'position: fixed; left: 0; top: 60px; width: 100vw; height: 300px; overflow-y: auto'; const d = document.createElement('div'); d.style.height = '2000px'; s.prepend(d); })(document.getElementById('side')), true")
     (sleep 0.3)
     (is-true (%js page "document.getElementById('dock').getBoundingClientRect().top > window.innerHeight"))
     (is (equal "dock" (%pane-parent page)))
     (is (equal "docked" (%pane-shown page))))))

(test the-pane-keeps-focus-and-gives-escape-to-what-is-open-in-it
  (%call-with-pane-page
   (lambda (page load)
     ;; The message box is disabled: opening focuses the pane.
     (funcall load "posture=minimized&reopen=floating&x=100&y=100&w=400&h=400")
     (%js page "document.getElementById('message').disabled = true")
     (aion/cdp:click page "#help-launcher")
     (is (equal "help" (%focused page)))
     ;; Escape closes a popover in the pane, and only the next one minimizes.
     (%js page "document.getElementById('message').disabled = false, document.getElementById('message').focus(), document.getElementById('pop').showPopover(), true")
     (%key page "Escape")
     (is (equal "floating" (%pane-shown page)) "Escape minimized the pane while a popover was open in it")
     (is-true (%sse-within page "!document.getElementById('pop').matches(':popover-open')"))
     (%key page "Escape")
     (is (equal "minimized" (%pane-shown page)))
     ;; Escape in a drag puts the pane back and tells the page nothing.
     (funcall load "posture=floating&x=200&y=150&w=400&h=300")
     (%js page "document.getElementById('message').focus(), true")
     (let ((let-go (%drag page '(220 165) '(320 265))))
       (is (equal '(300 250 400 300) (%pane-box page)))
       (%key page "Escape")
       (is (equal '(200 150 400 300) (%pane-box page)))
       (is (equal "floating" (%pane-shown page)))
       (funcall let-go))
     (is (equal '(200 150 400 300) (%pane-box page)))
     (is (eql 0 (%changes page)))
     ;; The page swaps the side panel while the user types in the pane docked there.
     (funcall load "posture=docked")
     (aion/cdp:type-text page "#message" "half a sentence")
     (%js page "document.getElementById('message').setSelectionRange(4, 6), window.oldSide = document.getElementById('side'), htmx.trigger('#swap', 'click'), true")
     (is-true (%sse-within page "document.getElementById('side') !== window.oldSide && document.getElementById('dock').contains(window.node)"))
     (is (equal "message" (%focused page)) "the message box lost focus when the panel was swapped")
     (is (equalp #(4 6) (%js page "(m => [m.selectionStart, m.selectionEnd])(document.getElementById('message'))"))))))
