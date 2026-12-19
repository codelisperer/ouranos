;;;; assistant-pane.lisp --- an example host page with the assistant pane (#1544)
;;;;
;;;; A page of a pretend app with praxeon/assistant-pane in it: two personas, every state of the
;;;; pane, and a backend status the developer switches from the REPL. Nothing calls a model:
;;;; each persona's turn answers from a fixed responder.
;;;;
;;;;   (ql:quickload :praxeon/examples/assistant-pane)
;;;;   (praxeon/examples/assistant-pane:start :port 8095)   ; then open http://127.0.0.1:8095/
;;;;   (setf praxeon/examples/assistant-pane:*backend* :logged-out)  ; the status line says so
;;;;   (praxeon/examples/assistant-pane:stop)

(cl:defpackage #:praxeon/examples/assistant-pane
  (:use #:cl)
  (:local-nicknames (#:ap #:praxeon/assistant-pane)
                    (#:actor #:praxeon/actor)
                    (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router))
  (:documentation "An example host page with praxeon/assistant-pane, on agents that call no model.")
  (:export #:start #:stop #:*backend* #:make-example-pane #:example-app))

(cl:in-package #:praxeon/examples/assistant-pane)

(defvar *backend* :ready
  "What the example's status function reports: :READY, :LOGGED-OUT or :NOT-INSTALLED.")

(defparameter *personas*
  '((:id "planner" :version 1 :name "Planner" :title "Breaks work into steps"
     :summary "Turns a goal into a list of steps." :accent "#2942ff" :initials "PL")
    (:id "editor" :version 1 :name "Editor" :title "Tightens prose"
     :summary "Suggests a shorter version of what you paste." :accent "#ffd84d" :initials "ED")))

(defun %responder (agent message locale)
  "A turn that calls no model: the persona says what it would do with MESSAGE."
  (declare (ignore locale))
  (format nil "~A would work on: ~A" (actor:agent-name agent) message))

(defun make-example-pane ()
  (ap:make-assistant-pane
   :title "Assistant"
   :personas *personas*
   :agent-for (lambda (id) (actor:make-agent :name (string-capitalize id)))
   ;; One browser user in the example. An app returns its signed-in user's id.
   :conversation-key (constantly "example-user")
   :status (lambda (env) (declare (ignore env)) *backend*)
   :settings-href "/settings"
   :responder #'%responder
   :pane-options '(:state :floating :launcher-label "Ask the assistant")))

(defun %page (pane env)
  (spinneret:with-html-string
    (:doctype)
    (:html
      (:head (:meta :charset "utf-8")
             (:title "An app with an assistant pane")
             (:script :src (assets:url :htmx))
             (ap:assistant-pane-head pane)
             ;; The page makes room for the docked pane, as hyperion/kit/pane leaves to the app.
             (:style (:raw "html.hy-pane-docked-right body { margin-right: var(--hy-pane-docked-width); }
body { font-family: system-ui, sans-serif; margin: 2rem; }")))
      (:body
        (:h1 "An app with an assistant pane")
        (:p "Float the pane, dock it on the right, or minimize it, from the buttons in its header.")
        (ap:assistant-pane pane env)))))

(defvar *handler* nil)

(defun example-app ()
  "The example as a Clack app: the page at /, a settings page, and the pane under /assistant."
  (let* ((pane (make-example-pane))
         (app (router:to-app
               (router:router
                (assets:mount)
                (router:route :get "/" (lambda (env)
                                         (list 200 '(:content-type "text/html; charset=utf-8")
                                               (list (%page pane env)))))
                (router:route :get "/settings"
                              (lambda (env) (declare (ignore env))
                                (list 200 '(:content-type "text/plain; charset=utf-8")
                                      (list "The app's settings page."))))))))
    (ap:wrap-assistant-pane pane app)))

(defun start (&key (port 8095) (host "127.0.0.1"))
  "Serve the example on HOST and PORT, and return the handler."
  (setf *handler* (hyperion/server:start (example-app) :port port :host host)))

(defun stop ()
  "Stop the example's server."
  (when *handler*
    (hyperion/server:stop *handler*)
    (setf *handler* nil)))
