;;;; persona-editor.lisp --- example: a team of personas, and the pages that edit and try them (#1547)
;;;;
;;;;   (ql:quickload "praxeon/examples/persona-editor")
;;;;   (praxeon/examples/persona-editor:start)   ; then open http://127.0.0.1:8080/personas
;;;;   (praxeon/examples/persona-editor:stop)
;;;;
;;;; THE TEAM is in files beside this one: three personas that read one draft, in personas/, and the
;;;; definition that makes them a team, in teams/. A fourth persona is for operators only. The example keeps
;;;; what is edited in memory, so stopping it drops every change.
;;;;
;;;; TO TRY A PERSONA, or to talk to one, give it a model. This one is what the environment names, such as
;;;; PRAXEON_LLM_IMPL=llama-cpp for a llama-server on this computer (the user guide, section 8):
;;;;
;;;;   (defvar *model* (praxeon/llm:make-provider-from-env))
;;;;   (praxeon/examples/persona-editor:start :port 8090 :provider *model*)
;;;;   (praxeon/examples/persona-editor:ask *model* "checker" "Which claims in chapter-1 need a source?")
;;;;
;;;; WHAT AN APP WRITES is in MAKE-APP and PAGE, and in ASK for the agent. Everyone who opens the page is an
;;;; operator. An app with accounts returns :USER for its users, and gives each a library of their own (see
;;;; MAKE-PERSONA-EDITOR).

(cl:defpackage #:praxeon/examples/persona-editor
  (:use #:cl)
  (:local-nicknames (#:ui #:praxeon/persona-ui)
                    (#:p #:praxeon/persona)
                    (#:actor #:praxeon/actor)
                    (#:ceiling #:praxeon/ceiling)
                    (#:llm #:praxeon/llm)
                    (#:appearance #:hyperion/appearance)
                    (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router)
                    (#:srv #:hyperion/server))
  (:documentation "Example: a team of personas, and the persona editor in an app's own page.")
  (:export #:make-app #:make-library #:ask #:start #:stop))

(in-package #:praxeon/examples/persona-editor)

(defparameter *rules* "Answer in the language of the question. Never give legal advice."
  "What the app tells every persona. It comes before the persona's own text, and no persona can change it.")

(defun make-library ()
  "The personas and the team the example ships."
  (multiple-value-bind (personas teams)
      (p:load-persona-directory (asdf:system-relative-pathname "praxeon" "examples/persona-editor/"))
    (p:make-library :shipped personas :teams teams)))

;;; --- the tools ------------------------------------------------------------------------------

(defparameter *documents*
  '(("chapter-1" . "The train left Perm at six. It was the winter of 1891, and the bridge at Kungur had been finished for a year.
Anna counted the lamps. Nobody had told her about the letter.
Nobody had told her about the letter, and so she counted the lamps again.")
    ("style-guide" . "Say a thing once.
Dates are written in figures, and centuries in words.
A chapter ends on an action, not on a thought."))
  "What the two tools can reach.")

(defun %read-document (arguments)
  (let ((name (gethash "name" arguments)))
    (or (cdr (assoc name *documents* :test #'equal))
        (format nil "There is no document ~S. There are: ~{~A~^, ~}." name (mapcar #'car *documents*)))))

(defun %search (arguments)
  "Each line that has the words, with the name of its document."
  (let ((words (gethash "words" arguments)))
    (or (and (stringp words) (string/= words "")
             (let ((lines (loop for (name . text) in *documents*
                                append (loop for line in (uiop:split-string text :separator '(#\Newline))
                                             when (search words line :test #'char-equal)
                                               collect (format nil "~A: ~A" name line)))))
               (and lines (format nil "~{~A~^~%~}" lines))))
        "Nothing was found.")))

(defun %schema (argument description)
  (flet ((table (&rest pairs)
           (let ((table (make-hash-table :test #'equal)))
             (loop for (key value) on pairs by #'cddr do (setf (gethash key table) value))
             table)))
    (table "type" "object" "required" (vector argument)
           "properties" (table argument (table "type" "string" "description" description)))))

(defun register-tools (agent persona)
  "Give AGENT the app's tools. PERSONA-AGENT then takes away those the persona does not name."
  (declare (ignore persona))
  (actor:register-means agent "read-document" "Read one document." #'%read-document
                        :schema (%schema "name" "The document's name, such as chapter-1."))
  (actor:register-means agent "search" "Find the lines of the documents that have some words in them." #'%search
                        :schema (%schema "words" "The words to look for.")))

(defun ask (provider id text &key (library (make-library)) (team "desk") (caller :user))
  "What the persona ID answers to TEXT, on PROVIDER, as a member of TEAM. An app keeps the agent for the length
of a conversation, and the ledger for as long as the caller's limit holds."
  (actor:run-turn
   (p:persona-agent library id
                    :team team :caller caller :rules *rules* :means #'register-tools
                    :resolver (lambda (persona context) (declare (ignore persona context)) provider)
                    :ledger (ceiling:make-ledger (ceiling:local-grant "example" :tokens 50000 :calls 10))
                    ;; No tool here labels its results, so there is nothing for a hosted model to be refused.
                    :policy :hosted :consent (constantly nil))
   text))

;;; --- the pages --------------------------------------------------------------------------------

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

(defun make-app (&key (library (make-library)) (caller :operator) provider)
  "The example as a Clack app: the editor of LIBRARY under /personas, for CALLER, and the stylesheets. With
PROVIDER, the model it runs on, a persona's form has a button that tries it."
  (ui:wrap-editor
   (ui:make-persona-editor
    :library library
    :caller (constantly caller)
    :layout (lambda (env title contents) (declare (ignore env)) (page title contents))
    :locales '(("en" "English") ("ru" "Русский"))
    :means '(("read-document" "Read a document") ("search" "Search the documents") ("write-document" "Write a document"))
    :excluded-means '("write-document")
    :corpora '(("style-guide" "The style guide") ("archive" "Published articles"))
    :rules *rules*
    :budget 2000
    :trial (and provider
                (lambda (env draft)
                  (declare (ignore env draft))
                  (list :resolver (constantly provider) :policy :hosted :consent (constantly nil)
                        ;; Both tools only read, so they run when a persona is tried.
                        :means #'register-tools :safe-means '("read-document" "search")))))
   (router:to-app (router:router (assets:mount)))))

(defvar *handler* nil "The running server, or NIL.")

(defun start (&key (port 8080) provider)
  "Serve the example at http://127.0.0.1:PORT/personas, to this computer only, with PROVIDER to try personas on.
Stop it with STOP."
  (when *handler* (stop))
  (setf *handler* (srv:start (make-app :provider provider) :port port :host "127.0.0.1" :workers 4)))

(defun stop ()
  "Stop the server START started."
  (when *handler*
    (srv:stop *handler*)
    (setf *handler* nil)
    t))
