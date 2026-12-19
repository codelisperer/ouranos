;;;; unsaved-tests.lisp --- the unsaved-changes guard: its table, attributes and markup (#982).
;;;;
;;;; What the guard does with a real htmx in a real browser is checked in hyperion/assets/tests
;;;; (unsaved-browser-tests.lisp), which also reads the table back from the browser's copy of the
;;;; script. This file checks the table, the script's copy of it as text, and what the two
;;;; functions write.

(in-package #:hyperion/tests)

(def-suite unsaved :description "hyperion/unsaved: the unsaved-changes guard for autosave forms (#982)." :in hyperion)
(in-suite unsaved)

(defparameter +unsaved-events+ '(:input :request :success :failure :stay))

(test every-state-has-exactly-one-transition-for-every-event
  (let ((states (hyperion/unsaved:save-states))
        (rows hyperion/unsaved::+transitions+))
    (is (equal '(:clean :pending :saving :failed) states))
    (is (equal +unsaved-events+ hyperion/unsaved::+events+))
    (is (eql (* (length states) (length +unsaved-events+)) (length rows)) "~S" rows)
    (dolist (state states)
      (dolist (event +unsaved-events+)
        (is (eql 1 (count-if (lambda (row) (and (eq (first row) state) (eq (second row) event))) rows))
            "~S ~S" state event)
        (is (member (hyperion/unsaved:transition state event) states) "~S ~S" state event)))
    (signals error (hyperion/unsaved:transition :saved :input))
    (signals error (hyperion/unsaved:transition :clean :typed))))

(test the-transitions-do-what-the-header-says
  (flet ((to (state event) (hyperion/unsaved:transition state event)))
    (is (eq :pending (to :clean :input)) "typing makes a clean form pending")
    (is (eq :saving (to :pending :request)) "sending the save")
    (is (eq :clean (to :saving :success)) "a save that succeeded")
    (is (eq :failed (to :saving :failure)) "a save that failed")
    (is (eq :pending (to :saving :input)) "typing while a save is in flight leaves a change to send")
    (is (eq :pending (to :pending :success))
        "a save answered after the user typed again leaves the newer change to send")
    (is (eq :pending (to :pending :failure)) "and the newer save will carry every change")
    (is (eq :failed (to :saving :stay)) "Stay on a save still in flight marks it failed")
    (is (eq :pending (to :failed :input)) "typing after a failure sends a new save")
    (is (eq :clean (to :failed :success)))
    (is (eq :clean (to :clean :stay)) "Stay leaves a clean form clean")))

(defun %count-in (needle haystack)
  (loop with start = 0 for at = (search needle haystack :start2 start)
        while at count t do (setf start (1+ at))))

(defun %js-object-body (js key)
  "The text between \"KEY\":{ and the next } in JS, or NIL."
  (let* ((open (search (format nil "\"~A\":{" key) js))
         (start (and open (+ open (length key) 4)))
         (end (and start (position #\} js :start start))))
    (and end (subseq js start end))))

(test the-scripts-table-is-the-lisp-table
  (let* ((js (hyperion/unsaved:guard-script))
         (table (hyperion/unsaved:transition-table-js))
         (at (search (format nil "var T=~A;" table) js)))
    (is-true at "the script holds TRANSITION-TABLE-JS as its table: ~A" table)
    (is (eql 1 (%count-in "var T=" js)) "once")
    (dolist (state (hyperion/unsaved:save-states))
      (let ((body (%js-object-body table (string-downcase (symbol-name state)))))
        (is-true body "~S has an entry in ~A" state table)
        (when body
          (is (eql (length +unsaved-events+) (%count-in "\":\"" body)) "~S: ~A" state body)
          (dolist (event +unsaved-events+)
            (is (search (format nil "\"~(~A~)\":\"~(~A~)\"" event (hyperion/unsaved:transition state event))
                        body)
                "~S ~S: ~A" state event body)))))))

(test autosave-attributes-give-the-trigger-and-the-starting-state
  (let ((attrs (hyperion/unsaved:autosave-attributes)))
    (is (equal "input delay:800ms, hyperion:save-now" (getf attrs :hx-trigger)) "~S" attrs)
    (is (equal "clean" (getf attrs :data-hyperion-save-state)) "~S" attrs)
    (is-true (getf attrs :data-hyperion-autosave) "~S" attrs))
  (is (equal "input delay:2000ms, hyperion:save-now"
             (getf (hyperion/unsaved:autosave-attributes :delay 2000) :hx-trigger)))
  (is (equal "input delay:0ms, hyperion:save-now"
             (getf (hyperion/unsaved:autosave-attributes :delay 0) :hx-trigger)))
  (signals error (hyperion/unsaved:autosave-attributes :delay -1))
  (signals error (hyperion/unsaved:autosave-attributes :delay 0.5))
  (signals error (hyperion/unsaved:autosave-attributes :delay "800ms"))
  (let ((html (let ((*print-pretty* nil))
                (spin:with-html-string
                  (:form :attrs (hyperion/unsaved:autosave-attributes) :hx-post "/draft"
                    (:input :name "title"))))))
    (is (search "data-hyperion-autosave" html) "~A" html)
    (is (search "data-hyperion-save-state=clean" html) "~A" html)
    (is (search "hx-trigger=\"input delay:800ms, hyperion:save-now\"" html) "~A" html)
    (is (search "hx-post=\"/draft\"" html) "the app's own attributes are kept: ~A" html)))

(test the-guard-writes-a-hidden-alertdialog-bar-and-its-script
  (let ((html (%notice-html #'hyperion/unsaved:unsaved-changes-guard)))
    (is (search "id=hyperion-unsaved-bar" html) "~A" html)
    (is (search "role=alertdialog" html) "~A" html)
    (is (search "aria-labelledby=hyperion-unsaved-text" html) "~A" html)
    (is (search "<div class=hyperion-unsaved-text id=hyperion-unsaved-text>" html)
        "the message is a div; a p's end tag is left out, and setting its text removed the buttons: ~A" html)
    (is (search " hidden" html) "hidden until a hold needs it: ~A" html)
    (is (search "data-hold-timeout=10000" html) "10 s by default (the hub's ruling): ~A" html)
    (is (search ">Leave without saving<" html) "~A" html)
    (is (search ">Stay<" html) "~A" html)
    (is (search "data-unsaved=\"Your latest changes have not been saved yet.\"" html) "~A" html)
    (is (search "data-failed=\"Your latest changes could not be saved.\"" html) "~A" html)
    (is (search "data-lost=\"Your last change on the previous page was not saved.\"" html) "~A" html)
    (is (search (hyperion/unsaved:guard-script) html) "the script is written whole")
    (is (null (search "onclick" html)) "no inline handler: ~A" html))
  (is (search "data-hold-timeout=2500"
              (%notice-html #'hyperion/unsaved:unsaved-changes-guard :hold-timeout 2.5))
      "the hold timeout is settable per guard")
  (signals error (%notice-html #'hyperion/unsaved:unsaved-changes-guard :hold-timeout 0))
  (signals error (%notice-html #'hyperion/unsaved:unsaved-changes-guard :hold-timeout -3))
  (signals error (%notice-html #'hyperion/unsaved:unsaved-changes-guard :hold-timeout "10"))
  (let ((html (%notice-html #'hyperion/unsaved:unsaved-changes-guard :script nil)))
    (is (null (search "<script" html)) "~A" html)
    (is (search "id=hyperion-unsaved-bar" html) "the bar is still written: ~A" html))
  (is (search "<script nonce=abc123>" (%notice-html #'hyperion/unsaved:unsaved-changes-guard :nonce "abc123"))))

(test the-guards-text-comes-from-the-translation-source
  (let* ((source (i18n:make-dictionary
                  (%ht "fr" (%ht "guard" (%ht "stay" "Rester"
                                              "leave" "Partir sans enregistrer")))
                  :default :fr))
         (html (%notice-html #'hyperion/unsaved:unsaved-changes-guard :locale "fr" :source source)))
    (is (search ">Rester<" html) "~A" html)
    (is (search ">Partir sans enregistrer<" html) "~A" html)
    (is (search "Your latest changes could not be saved." html)
        "a key the source lacks falls back to English: ~A" html)))

(test the-script-leaves-history-to-htmx-and-writes-text-as-text
  "The hub's ruling on #982: the guard does not wrap window.onpopstate. It listens for popstate
itself, sends a pending save, and reports a later failure."
  (let ((js (hyperion/unsaved:guard-script)))
    (is (null (search "onpopstate" js)) "htmx's handler is not touched")
    (is (search "addEventListener('popstate'" js))
    (is (search "addEventListener('beforeunload'" js))
    (is (search "addEventListener('htmx:confirm'" js))
    (is (search "d.issueRequest()" js)
        "a held htmx request is issued without an argument, so htmx still asks hx-confirm's question")
    (is (search "'hyperion:save-now'" js))
    (is (search "textContent" js))
    (is (null (search "innerHTML" js)) "no text is written as HTML")
    (is (null (search "onclick" js)))))
