;;;; persona-editor.lisp --- example: the pages that create and edit personas and teams (#1547)
;;;;
;;;;   (ql:quickload "praxeon/examples/persona-editor")
;;;;   (praxeon/examples/persona-editor:start)   ; then open http://127.0.0.1:8080/personas
;;;;   (praxeon/examples/persona-editor:stop)
;;;;
;;;; WHAT AN APP WRITES is in MAKE-APP and PAGE. The app ships three personas and a team, in two
;;;; languages, and keeps what is edited in memory, so stopping it drops every change. Everyone who opens
;;;; the page is an operator. An app with accounts returns :USER for its users, and gives each a library
;;;; of their own (see MAKE-PERSONA-EDITOR).

(cl:defpackage #:praxeon/examples/persona-editor
  (:use #:cl)
  (:local-nicknames (#:ui #:praxeon/persona-ui)
                    (#:p #:praxeon/persona)
                    (#:appearance #:hyperion/appearance)
                    (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router)
                    (#:srv #:hyperion/server))
  (:documentation "Example: the persona editor in an app's own page.")
  (:export #:make-app #:start #:stop))

(in-package #:praxeon/examples/persona-editor)

(defun make-library ()
  "The personas and the team the example ships. An app reads them from files, with
PRAXEON/PERSONA:LOAD-PERSONA-DIRECTORY."
  (p:make-library
   :shipped
   (list (p:make-persona
          :id "editor" :name "Vera" :accent "#3366cc" :owner :user
          :title '(("en" . "Editor") ("ru" . "Редактор"))
          :summary '(("en" . "Reads a draft and says what to cut.") ("ru" . "Читает черновик и говорит, что убрать."))
          :role '(("en" . "You help writers to cut a draft. You work on one chapter at a time.")
                  ("ru" . "Ты помогаешь писателям сокращать черновик."))
          :tone '(("en" . "Plain and direct. Name the problem before the praise."))
          :must-not '(("en" "Rewrite the user's sentences." "Invent a quotation."))
          :samples '(("en" "Shorten this paragraph." "Write my next chapter for me."))
          :means '("search" "read-document") :corpora '("style-guide"))
         (p:make-persona
          :id "checker" :name "Chen" :accent "#1f6f5c" :title '(("en" . "Fact checker"))
          :summary '(("en" . "Finds the claims in a draft and says which have a source."))
          :role '(("en" . "You check the facts in a draft.")) :means '("search")
          :must-not '(("en" "Correct the style.")) :samples '(("en" "Which of these dates are wrong?")))
         (p:make-persona
          :id "auditor" :name "Ines" :visibility :operator :title '(("en" . "Auditor"))
          :summary '(("en" . "Reads the other personas' answers for the operators."))
          :role '(("en" . "You review answers against the house rules."))))
   :teams
   (list (p:make-team :id "desk" :name "The Desk" :title '(("en" . "Two editors"))
                      :summary '(("en" . "One edits and one checks facts."))
                      :members '("checker" "editor") :lead "checker"
                      :brief '(("en" . "Work from the same draft."))))))

(defun page (title contents)
  "The app's page around the editor's CONTENTS. The editor needs the two stylesheets; the third is
hyperion/appearance's, which gives Bulma's grey texts enough contrast in both colour schemes."
  (spinneret:with-html-string
    (:doctype)
    (:html :lang "en"
      (:head
        (:meta :charset "utf-8")
        (:meta :name "viewport" :content "width=device-width, initial-scale=1")
        (:title title)
        (:link :rel "stylesheet" :href (assets:url :bulma))
        (:link :rel "stylesheet" :href (assets:url :kit))
        (:style (:raw (appearance:appearance-css))))
      (:body
        (:main :class "section"
          (:div :class "container" (funcall contents)))))))

(defun make-app (&key (library (make-library)) (caller :operator))
  "The example as a Clack app: the editor of LIBRARY under /personas, for CALLER, and the stylesheets."
  (ui:wrap-editor
   (ui:make-persona-editor
    :library library
    :caller (constantly caller)
    :layout (lambda (env title contents) (declare (ignore env)) (page title contents))
    :locales '(("en" "English") ("ru" "Русский"))
    :means '(("search" "Search the web") ("read-document" "Read a document") ("write-document" "Write a document"))
    :excluded-means '("write-document")
    :corpora '(("style-guide" "The style guide") ("archive" "Published articles"))
    :rules "Answer in the language of the question. Never give legal advice."
    :budget 2000)
   (router:to-app (router:router (assets:mount)))))

(defvar *handler* nil "The running server, or NIL.")

(defun start (&key (port 8080))
  "Serve the example at http://127.0.0.1:PORT/personas, to this computer only. Stop it with STOP."
  (when *handler* (stop))
  (setf *handler* (srv:start (make-app) :port port :host "127.0.0.1" :workers 4)))

(defun stop ()
  "Stop the server START started."
  (when *handler*
    (srv:stop *handler*)
    (setf *handler* nil)
    t))
