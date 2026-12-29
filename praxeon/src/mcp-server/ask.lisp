;;;; ask.lisp --- asking the app's user about a call, from a server the CLI started (#1618)

(cl:in-package #:praxeon/mcp-server)

(defun ask-the-app (&optional path)
  "A function for MAKE-SERVER's :ON-HOLD that asks the user in the app's chat, and waits.

For a server that `praxeon/assistant' passes to a CLI session in :MCP-SERVERS while its :APPROVALS is
on. PATH, a native file name, says how to reach the app. When it is not given, it is the value that
PRAXEON_APPROVALS has when this is called. The assistant sets that variable for each server of the
session. A server that starts another one, or that runs in the app and is reached through a relay,
passes the path on itself.

The call runs only when the user, or the app's own :APPROVALS function, says yes. With no path, no
answer, a stopped turn, a closed session or any failure, it does not. The server needs a :PRINCIPAL,
as for any :ON-HOLD."
  (let ((path (or path (uiop:getenvp "PRAXEON_APPROVALS"))))
    (lambda (call)
      (if path
          (link:ask path call)
          (list :decline "Not run: this tool needs the user's confirmation, and no app that could ask for it is connected.")))))
