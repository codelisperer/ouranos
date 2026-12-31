;;;; chat.lisp --- one terminal chat that runs on a subscription, an API key or a local model (#1546)
;;;;
;;;; PRAXEON_AGENT_BACKEND says what the agent runs on, and nothing below changes with it:
;;;;
;;;;     subscription:claude    the Claude Code CLI, on your own sign-in
;;;;     subscription:codex     the Codex CLI, on your own ChatGPT sign-in
;;;;     api-key:claude         the Claude Code CLI, on the key in ANTHROPIC_API_KEY
;;;;     local:llama-cpp        a model llama-server runs on this machine (PRAXEON_LLAMA_CPP_MODEL)
;;;;     auto, or not set       the first subscription that is signed in, then the API key
;;;;
;;;; To run it:
;;;;
;;;;     (asdf:load-system "praxeon/examples/any-backend")
;;;;     (praxeon/examples/any-backend:chat)      ; an empty line ends it
;;;;
;;;; The file has two parts. REPLY is the agent code. OPEN-CHOSEN is where the user is asked, when
;;;; the framework stops because an API key would be billed or because another vendor would be used.

(defpackage #:praxeon/examples/any-backend
  (:use #:cl)
  (:local-nicknames (#:ab #:praxeon/agent-backend)
                    (#:choice #:praxeon/agent-backend/choice))
  (:documentation "A terminal chat whose agent backend is chosen by one setting (#1546).")
  (:export #:chat #:reply #:open-chosen))

(in-package #:praxeon/examples/any-backend)

(defparameter *system-prompt* "Answer in one or two plain sentences.")

;;; --- the agent code ---------------------------------------------------------------------------

(defun reply (session text)
  "The agent's answer to TEXT. SESSION may be open on any backend."
  (ab:turn-result-text (ab:send-turn session text)))

;;; --- choosing, and asking the user -------------------------------------------------------------

(defun %title (vendor)
  (getf (rest (assoc vendor choice:+vendors+)) :title))

(defun %api-keys ()
  (let ((key (uiop:getenv "ANTHROPIC_API_KEY")))
    (and key (plusp (length key)) (list :claude key))))

(defun open-chosen (&key setting (api-keys (%api-keys)) commands skip (ask #'y-or-n-p))
  "A session on the backend SETTING names, or PRAXEON_AGENT_BACKEND when it is NIL, and that
backend's name. ASK is called with one question for the user and returns true for yes. SKIP is a
list of backend names not to use, such as a subscription that has reached its limit. COMMANDS is
as CHOOSE-BACKEND takes it. When the user says no, or the backend is not set up, the framework's
condition reaches the caller."
  (handler-bind
      ((choice:billing-consent-required
         (lambda (c)
           (when (funcall ask (format nil "Use the ~A API key? It is billed per token."
                                      (%title (choice:billing-consent-required-vendor c))))
             (invoke-restart 'choice:give-billing-consent))))
       (choice:vendor-change-consent-required
         (lambda (c)
           (when (funcall ask (format nil "~A cannot be used. Send this conversation to ~A instead?"
                                      (%title (choice:vendor-change-consent-required-from c))
                                      (%title (choice:vendor-change-consent-required-to c))))
             (invoke-restart 'choice:give-vendor-change-consent)))))
    (let ((backend (choice:choose-backend :setting setting :api-keys api-keys
                                          :commands commands :skip skip)))
      (values (ab:open-session backend :append-system-prompt *system-prompt*)
              (ab:backend-name backend)))))

(defun chat (&key setting)
  "Read lines from the terminal and print the agent's answer to each, until an empty line. When a
subscription reaches its usage limit, the next backend is offered; it starts a new conversation."
  (let ((skip '()))
    (loop
      (handler-case
          (multiple-value-bind (session name) (open-chosen :setting setting :skip skip)
            (unwind-protect
                 (progn
                   (format t "~&Running on ~A.~%" name)
                   (loop
                     (format t "~&> ")
                     (finish-output)
                     (let ((line (read-line *standard-input* nil "")))
                       (when (string= "" (string-trim " " line)) (return-from chat))
                       (format t "~A~%" (reply session line)))))
              (ab:close-session session)))
        (ab:backend-usage-limit (c)
          (format t "~&~A has reached its usage limit.~%" (ab:backend-error-backend c))
          (push (ab:backend-error-backend c) skip))
        (ab:backend-error (c)
          (format t "~&~A~%" c)
          (return))))))
