;;;; assistant-pane.lisp --- example: an assistant with two personas in a pane (#1544)
;;;;
;;;;   (ql:quickload "praxeon/examples/assistant-pane")
;;;;   (praxeon/examples/assistant-pane:start)      ; then open http://127.0.0.1:8080/
;;;;   (praxeon/examples/assistant-pane:stop)
;;;;
;;;; The page is an article with a side panel. The pane starts docked in the panel. Float, Dock and
;;;; Minimize are in its header, with the picker for its two personas. A script writes the answers,
;;;; so the example needs no model and no account:
;;;;   - Guide repeats what it is told;
;;;;   - Editor asks before it publishes. Send it a message, choose Guide and wait, and the line
;;;;     above Guide's chat says that Editor is waiting.
;;;;
;;;; WHAT AN APP WRITES is in this file: MAKE-APP has the assistant, PAGE has the pane, and
;;;; +PAGE-SCRIPT+ saves what the user chose, which PAGE passes back the next time.
;;;; It has one user, whoever opens the page on this computer. An app with accounts returns the
;;;; signed-in user's key from :CONVERSATION-KEY and keeps the state for that user.

(cl:defpackage #:praxeon/examples/assistant-pane
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:llm #:praxeon/llm)
                    (#:assistant #:praxeon/assistant)
                    (#:ap #:praxeon/assistant-pane)
                    (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router)
                    (#:http #:hyperion/http)
                    (#:srv #:hyperion/server)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation "Example: an assistant with two personas in a pane that docks, floats and minimizes.")
  (:export #:make-app #:start #:stop))

(in-package #:praxeon/examples/assistant-pane)

(defparameter +personas+
  '((:id "guide" :name "Guide" :title "Repeats what it is told" :accent "#1f6f5c" :initials "G")
    (:id "editor" :name "Editor" :title "Asks before it publishes" :accent "#f2c14e" :initials "E")))

;;; --- the answers --------------------------------------------------------------------------

(defclass scripted (llm:provider)
  ((persona :initarg :persona :reader persona))
  (:documentation "Answers from a script, in place of a model."))

(defmethod llm:complete ((p scripted) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore system tools max-tokens temperature tool-choice))
  (let* ((content (getf (car (last messages)) :content))
         (result (and (consp content)
                      (find :tool-result content :key (lambda (part) (getf part :type)))))
         (said (if (stringp content)
                   content
                   (or (getf (find :text (and (consp content) content)
                                   :key (lambda (part) (getf part :type)))
                             :text)
                       ""))))
    (cond (result
           (llm:make-completion :stop-reason :end
                                :text (if (search "published" (princ-to-string result))
                                          "It is published."
                                          "It was not published.")))
          ((equal (persona p) "editor")
           (llm:make-completion
            :stop-reason :tool-use
            :tool-calls (list (llm:make-tool-call
                               :id "publish-1" :name "publish"
                               :arguments (let ((h (make-hash-table :test 'equal)))
                                            (setf (gethash "text" h) said)
                                            h)))))
          (t (llm:make-completion :stop-reason :end :text (format nil "You said: ~A" said))))))

(defun agent-for (id)
  (let ((agent (actor:make-agent :name id :provider (make-instance 'scripted :persona id))))
    (when (equal id "editor")
      (actor:register-means agent "publish" "Publishes a text."
                            (lambda (arguments) (declare (ignore arguments)) "published")
                            :schema (jzon:parse "{\"type\":\"object\"}")
                            :confirm t))
    agent))

;;; --- the page -----------------------------------------------------------------------------

(defparameter +page-style+
  ".layout{display:grid;grid-template-columns:1fr 24rem;min-height:100vh}
.article{padding:2rem}
#side{position:sticky;top:0;height:100vh;border-left:1px solid var(--bulma-border)}
@media (max-width:900px){.layout{grid-template-columns:1fr}#side{display:none}}")

(defparameter +page-script+
  "(function () {
  function save(name, value) {
    fetch('/state', {method: 'POST', headers: {'Content-Type': 'application/json'},
                     body: JSON.stringify({[name]: value})});
  }
  document.addEventListener('pane:change', function (e) { save('pane', e.detail); });
  document.addEventListener('assistant:persona', function (e) { save('persona', e.detail.id); });
})();"
  "Saves where the user put the pane, and which persona they chose.")

(defun page (state)
  "The page, with the pane as STATE, a hash table of what +PAGE-SCRIPT+ sent, says it was."
  (let ((saved (gethash "pane" state)))
    (flet ((kept (key) (and (hash-table-p saved) (gethash key saved))))
      (spinneret:with-html-string
        (:doctype)
        (:html :lang "en"
          (:head
            (:meta :charset "utf-8")
            (:meta :name "viewport" :content "width=device-width, initial-scale=1")
            (:title "An assistant in a pane")
            (:link :rel "stylesheet" :href (assets:url :bulma))
            (:link :rel "stylesheet" :href (assets:url :kit))
            (:style (:raw +page-style+))
            (:style (:raw (ap:assistant-pane-css))))
          (:body
            (:div :class "layout"
              (:main :class "article content"
                (:h1 "An assistant in a pane")
                (:p "The assistant starts in the panel at the side. Its header has the picker for its two personas, and the buttons that float, dock and minimize it.")
                (:p "Where you put it, and the persona you chose, are kept while this program runs. Load the page again to see it."))
              (:div :id "side"))
            (ap:assistant-pane "assistant" "Assistant"
                               :prefix "/assistant" :personas +personas+
                               :persona (gethash "persona" state)
                               :dock-id "side" :breakpoint 900 :status nil
                               :saved (list :posture (kept "posture") :reopen (kept "reopen")
                                            :x (kept "x") :y (kept "y") :w (kept "w") :h (kept "h")))
            (:script (:raw (ap:assistant-pane-js)))
            (:script (:raw +page-script+))))))))

;;; --- the app ------------------------------------------------------------------------------

(defun make-app ()
  "The example as a Clack app: the page, the route that keeps its state, the stylesheets, and the
assistant under /assistant."
  (let* ((state (make-hash-table :test 'equal :synchronized t))
         (assets (router:to-app (router:router (assets:mount))))
         (assistant (assistant:make-assistant
                     :prefix "/assistant" :personas +personas+ :agent-for #'agent-for
                     :conversation-key (constantly "me") :approvals t)))
    (assistant:wrap-assistant
     assistant
     (lambda (env)
       (let ((path (getf env :path-info)) (method (getf env :request-method)))
         (cond ((and (string= path "/") (member method '(:get :head)))
                (list 200 '(:content-type "text/html; charset=utf-8") (list (page state))))
               ((and (string= path "/state") (eq method :post))
                (let ((sent (ignore-errors (jzon:parse (http:body-string env)))))
                  (when (hash-table-p sent)
                    (dolist (key '("pane" "persona"))
                      (multiple-value-bind (value present) (gethash key sent)
                        (when present (setf (gethash key state) value))))))
                (list 204 '() '("")))
               (t (funcall assets env))))))))

(defvar *handler* nil "The running server, or NIL.")

(defun start (&key (port 8080))
  "Serve the example at http://127.0.0.1:PORT/, to this computer only. Stop it with STOP."
  (when *handler* (stop))
  (setf *handler* (srv:start (make-app) :port port :host "127.0.0.1" :workers 4)))

(defun stop ()
  "Stop the server START started."
  (when *handler*
    (srv:stop *handler*)
    (setf *handler* nil)
    t))
