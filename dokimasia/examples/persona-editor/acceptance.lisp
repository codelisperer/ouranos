;;;; acceptance.lisp --- acceptance tests, as data, for praxeon's persona editor (#1547)
;;;;
;;;; The app is praxeon/examples/persona-editor. Each page is checked at desktop and at phone width, and
;;;; the axe-core audit runs on it in the light and the dark scheme:
;;;;   - the list of personas and teams;
;;;;   - a persona's form, and a team's;
;;;;   - the form after a save the editor refused, with an error at its field;
;;;;   - the page that asks before an edit is dropped;
;;;;   - what trying a persona will do and cost, and how it went. The model is scripted, so nothing is sent.
;;;; FITS, in each case, checks that no page is wider than the window, which a phone would scroll sideways.

(defpackage #:dokimasia/examples/persona-editor
  (:use #:cl)
  (:local-nicknames (#:d #:dokimasia)
                    (#:dh #:dokimasia/hyperion)
                    (#:llm #:praxeon/llm)
                    (#:app #:praxeon/examples/persona-editor))
  (:export #:app-target #:run-acceptance))

(in-package #:dokimasia/examples/persona-editor)

(defclass scripted-model (llm:provider) ()
  (:documentation "Calls a tool once in each conversation and then answers, and finds one thing wrong with
any persona."))

(defmethod llm:model-of ((m scripted-model)) "scripted")
(defmethod llm:supports-tool-choice-p ((m scripted-model)) t)

(defmethod llm:complete ((m scripted-model) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore system tools max-tokens temperature))
  (flet ((call (name key value)
           (let ((arguments (make-hash-table :test #'equal)))
             (setf (gethash key arguments) value)
             (llm:make-completion
              :stop-reason :tool-use :input-tokens 900 :output-tokens 20
              :tool-calls (list (llm:make-tool-call :id "call-1" :name name :arguments arguments))))))
    (cond ((consp tool-choice)
           (call (second tool-choice) "contradictions"
                 (vector "It offers to say who would win in court, and the rules forbid legal advice.")))
          ((rest messages)
           (llm:make-completion
            :text (format nil "The third line says what the second line has already said.~%~%Cut it: \"~A\""
                          "Nobody had told her about the letter, and so she counted the lamps again.")
            :input-tokens 1100 :output-tokens 60))
          (t (call "read-document" "name" "chapter-1")))))

(defun app-target ()
  (dh:hyperion-target :app (lambda (backend)
                             (declare (ignore backend))
                             (app:make-app :provider (make-instance 'scripted-model)))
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

(d:define-case editor-trial
  :requirement "PERSONA-TRIAL"
  :steps ((:visit "/personas/persona/reader")
          (:fill "#hy-field-role-en" "You read a draft as a judge would.")
          (:click "button[formaction]")
          (:expect-text "h1" "Try Odile")
          (:expect-text ".hy-persona-editor" "may cost money")
          (:wait-for (:expression "document.documentElement.scrollWidth <= window.innerWidth"))
          (:screenshot "trial-plan")
          (:audit)
          (:click "input[name=agreed]")
          (:click "form button[type=submit]")
          (:expect-text ".hy-persona-editor" "The trial has ended.")
          (:expect-text ".hy-persona-editor" "the rules forbid legal advice")
          (:expect-text ".hy-persona-editor" "Cut it:")
          (:wait-for (:expression "document.documentElement.scrollWidth <= window.innerWidth"))
          (:screenshot "trial-result")
          (:audit)
          (:click "a[href$='/edit']")
          (:expect-text "[role=status]" "has not been saved")
          (:wait-for (:expression "document.getElementById('hy-field-role-en').value === 'You read a draft as a judge would.'"))))

;; The browser logs the 422 of a refused save as an error, and it is what the case is about.
(d:define-suite persona-editor
  :cases (editor-list editor-form editor-error editor-save-and-revert editor-trial)
  :ignore-console ("status of 422")
  :target (app-target))

(defun run-acceptance (&key out (viewports '(:desktop :phone)) (schemes '(:light :dark)) (explain t))
  "Run the suite and write the report to OUT. The cases run in the first of VIEWPORTS and SCHEMES, a
screenshot is taken in each, and the audit runs in each scheme. Returns true when every row passed, and
the path of report.txt."
  (d:run :persona-editor :out out :viewports viewports :schemes schemes :explain explain))
