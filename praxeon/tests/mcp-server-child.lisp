;;;; mcp-server-child.lisp --- the program praxeon/mcp-server's pipe tests start (#1536)
;;;;
;;;;   sbcl --script mcp-server-child.lisp QUICKLISP-SETUP
;;;;
;;;; It loads praxeon/mcp-server through ASDF, with this process's environment finding the
;;;; tree, registers five means on an agent and serves four of them over stdin and stdout
;;;; with SERVE-STDIO, as an app's MCP server program would. It is never loaded into the test
;;;; image. Everything it prints while loading goes to stderr, so stdout carries only the
;;;; protocol, which the tests check.
;;;;
;;;; The means: echo (returns its text argument), read-page (registered :untrusted), send
;;;; (registered :requires-user-intent), whoami (returns the principal) and secret, which is
;;;; registered and not offered.
;;;;
;;;; When PRAXEON_APPROVALS is set, as praxeon/assistant sets it for a CLI's servers, it also serves
;;;; publish (registered :confirm), and asks the app before it runs (#1618).

(let ((*standard-output* *error-output*))
  (load (second sb-ext:*posix-argv*))
  (funcall (intern "QUICKLOAD" "QL") :com.inuoe.jzon :silent t)
  (funcall (intern "LOAD-SYSTEM" "ASDF") "praxeon/mcp-server")
  (funcall (intern "SETUP" "AION/LOG") :stream *error-output*))

(defun means (agent name fn &rest keys)
  (apply (intern "REGISTER-MEANS" "PRAXEON/ACTOR") agent name (format nil "The ~A tool." name)
         fn keys))

(let ((agent (funcall (intern "MAKE-AGENT" "PRAXEON/ACTOR") :name "child")))
  (means agent "echo" (lambda (args) (gethash "text" args "")))
  (means agent "read-page" (lambda (args) (declare (ignore args)) "page text") :untrusted t)
  (means agent "send" (lambda (args) (declare (ignore args)) "sent") :requires-user-intent t)
  (means agent "whoami" (lambda (args) (declare (ignore args))
                          (symbol-value (intern "*PRINCIPAL*" "PRAXEON/ACTOR"))))
  (means agent "secret" (lambda (args) (declare (ignore args)) "secret"))
  (let ((asks (sb-ext:posix-getenv "PRAXEON_APPROVALS")))
    (when asks
      (means agent "publish" (lambda (args) (format nil "published ~A" (gethash "text" args "")))
             :confirm t
             ;; Asked after read-page too, where the default for :confirm is to refuse.
             :requires-user-intent nil))
    (funcall (intern "SERVE-STDIO" "PRAXEON/MCP-SERVER")
             (apply (intern "MAKE-SERVER" "PRAXEON/MCP-SERVER") agent
                    :only (append '("echo" "read-page" "send" "whoami") (and asks '("publish")))
                    :principal "user-1" :name "child-server"
                    (and asks (list :on-hold (funcall (intern "ASK-THE-APP"
                                                              "PRAXEON/MCP-SERVER"))))))))
(sb-ext:exit :code 0 :abort t)
