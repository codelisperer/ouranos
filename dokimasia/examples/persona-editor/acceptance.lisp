;;;; acceptance.lisp --- acceptance tests, as data, for praxeon's persona editor (#1547)
;;;;
;;;; The app is praxeon/examples/persona-editor. Each page is checked at desktop and at phone width, and
;;;; the axe-core audit runs on it in the light and the dark scheme:
;;;;   - the list of personas and teams;
;;;;   - a persona's form, and a team's;
;;;;   - the form after a save the editor refused, with an error at its field;
;;;;   - the page that asks before an edit is dropped.
;;;; FITS, in each case, checks that no page is wider than the window, which a phone would scroll sideways.

(defpackage #:dokimasia/examples/persona-editor
  (:use #:cl)
  (:local-nicknames (#:d #:dokimasia)
                    (#:dh #:dokimasia/hyperion)
                    (#:app #:praxeon/examples/persona-editor))
  (:export #:app-target #:run-acceptance))

(in-package #:dokimasia/examples/persona-editor)

(defun app-target ()
  (dh:hyperion-target :app (lambda (backend) (declare (ignore backend)) (app:make-app))
                      :server :uv))

(d:define-case editor-list
  :requirement "PERSONA-LIST"
  :steps ((:visit "/personas")
          (:expect-text ".hy-persona-editor" "Vera")
          (:expect-text ".hy-persona-editor" "The Desk")
          (:wait-for (:expression "document.documentElement.scrollWidth <= window.innerWidth"))
          (:screenshot "list")
          (:audit)))

(d:define-case editor-form
  :requirement "PERSONA-FORM"
  :rows ((:id "persona" :path "/personas/persona/editor" :heading "Vera")
         (:id "team" :path "/personas/team/desk" :heading "The Desk"))
  :steps ((:visit (:input :path))
          (:expect-text "h1" (:input :heading))
          ;; A checkbox's text is as large as the page's, and Bulma styles the dropdowns.
          (:wait-for (:expression "[...document.querySelectorAll('.hy-check')].every(e => getComputedStyle(e).fontSize === getComputedStyle(document.body).fontSize)"))
          (:wait-for (:expression "[...document.querySelectorAll('select')].every(e => getComputedStyle(e).appearance === 'none')"))
          (:wait-for (:expression "document.documentElement.scrollWidth <= window.innerWidth"))
          (:screenshot "form")
          (:audit)))

(d:define-case editor-error
  :requirement "PERSONA-ERROR"
  :steps ((:visit "/personas/persona/checker")
          (:fill "#hy-field-name" "")
          (:fill "#hy-field-summary-en" "A summary that must not be lost.")
          (:click "form button[type=submit]")
          (:expect-text "#hy-field-name-problems .is-error" "needs a name")
          (:wait-for (:expression "document.getElementById('hy-field-summary-en').value === 'A summary that must not be lost.'"))
          (:wait-for (:expression "document.documentElement.scrollWidth <= window.innerWidth"))
          (:screenshot "error")
          (:audit)))

(d:define-case editor-save-and-revert
  :requirement "PERSONA-SAVE"
  :steps ((:visit "/personas/persona/editor")
          (:fill "#hy-field-name" "Vera the second")
          (:click "form button[type=submit]")
          (:expect-text "[role=status]" "Saved.")
          (:expect-text "h1" "Vera the second")
          (:click "a[href$='/revert']")
          (:expect-text ".hy-persona-editor" "Your changes to this will be lost.")
          (:screenshot "revert")
          (:audit)
          (:click "form button[type=submit]")
          (:expect-screen shipped-persona)))

(d:define-screen shipped-persona
  :path "/personas/persona/editor"
  :present '("#hy-field-name")
  :absent '("a[href$='/revert']"))

;; The browser logs the 422 of a refused save as an error, and it is what the case is about.
(d:define-suite persona-editor
  :cases (editor-list editor-form editor-error editor-save-and-revert)
  :ignore-console ("status of 422")
  :target (app-target))

(defun run-acceptance (&key out (viewports '(:desktop :phone)) (schemes '(:light :dark)) (explain t))
  "Run the suite and write the report to OUT. The cases run in the first of VIEWPORTS and SCHEMES, a
screenshot is taken in each, and the audit runs in each scheme. Returns true when every row passed, and
the path of report.txt."
  (d:run :persona-editor :out out :viewports viewports :schemes schemes :explain explain))
