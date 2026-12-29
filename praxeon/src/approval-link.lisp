;;;; approval-link.lisp --- a tool server in another process asks the app about a call (#1618)
;;;;
;;;; A CLI such as Claude Code or Codex starts its tool servers itself, so a server has no
;;;; connection to the app whose user should be asked before a tool runs. This is that connection.
;;;; The app has a LINK, on which it offers each CLI session a DOOR. The app puts DOOR-PATH, the path
;;;; of a file, in the environment of the session's servers, and a server calls ASK with it.
;;;;
;;;; THE FILE holds a port of 127.0.0.1 and two secrets. It is made in a directory that only this
;;;; user can open (`aion/private-directory'). If that cannot be proven, no door is offered, and the
;;;; servers then decline.
;;;;
;;;; THE CONVERSATION, over TCP, one connection for each question:
;;;;
;;;;   server -> app   the token, and a newline
;;;;   app -> server   the reply secret, and a newline
;;;;   server -> app   the call as one line of JSON (`praxeon/actor:held-call-to-json')
;;;;   app -> server   {"allow": BOOLEAN, "text": STRING or null}, and a newline
;;;;
;;;; The app shows nothing and says nothing until it has seen the token. The server sends nothing but
;;;; the token until it has seen the reply secret, so another program that got the port of an app that
;;;; has ended learns no arguments and cannot say yes. A server that closes its connection has
;;;; stopped waiting, and the question is declined.
;;;;
;;;; ONLY THE APP'S YES, READ TO THE END, IS A YES. A missing file, a closed connection, a line that
;;;; is not as above, and any error are all a no.
;;;;
;;;; WHAT IT DOES NOT PROTECT AGAINST: another program of the same user. It can read the file, and ask.
;;;; It can also write the file, and so name a port of its own, where it answers yes for the user. A
;;;; server reads the file once, when it starts (READ-DOOR), so a later change does nothing to it, but
;;;; one made before that does. Every server of a session is told the path, so each must be trusted.
;;;;
;;;; Reads wait in SB-SYS:WAIT-UNTIL-FD-USABLE before each receive, because on Windows neither a
;;;; stream's timeout nor a deadline ends a receive that has begun (#188).

(defpackage #:praxeon/approval-link
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:log #:aion/log)
                    (#:private #:aion/private-directory)
                    (#:jzon #:com.inuoe.jzon)
                    (#:sock #:sb-bsd-sockets))
  (:documentation "Lets a tool server that a CLI started ask the app before it runs a call (#1618).")
  (:export #:make-link #:open-door #:close-door #:close-link #:door #:door-path #:door-open-p
           #:ask #:read-door
           #:*hello-seconds* #:*call-seconds* #:*max-call-octets* #:*max-waiting-connections*
           #:*max-questions*))

(in-package #:praxeon/approval-link)

(defparameter *hello-seconds* 5
  "How long a new connection has, in all, to send its token. The server waits as long for the reply.")
(defparameter *call-seconds* 10
  "How long a connection has, in all, to send the call after its token was accepted.")
(defparameter *max-call-octets* (* 1024 1024) "The most octets a call may take as JSON.")
(defparameter *max-waiting-connections* 16
  "The most connections that have not sent their token yet. One more is closed at once.")
(defparameter *max-questions* 8 "The most questions one door has open at once.")

(defparameter +secret-bits+ 256)
(defparameter +max-hello-octets+ 128)
(defparameter +max-answer-octets+ 65536)
(defparameter +look-seconds+ 0.25 "How often a waiting thread looks at whether it should end.")

(defparameter +not-connected+ "Not run: this tool needs the user's confirmation, and the app that could ask for it cannot be reached.")
(defparameter +too-many+ "Not run: this tool needs the user's confirmation, and too many calls are waiting for one already.")
(defparameter +too-long+ "Not run: the call is too long to show to the user for confirmation.")

;;; --- sockets -----------------------------------------------------------------------------

(defun %deadline (seconds)
  (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second))))

(defun %left (deadline)
  (/ (- deadline (get-internal-real-time)) internal-time-units-per-second))

(defun %readable-p (socket seconds)
  "Wait up to SECONDS for SOCKET to have something to read or accept, or to have been closed by the
other end."
  (sb-sys:wait-until-fd-usable (sock:socket-file-descriptor socket) :input seconds nil))

(defun %receive-line (socket limit deadline)
  "The octets SOCKET sends before the first newline, which must be the last thing it has sent. NIL
when that takes more than LIMIT octets, when DEADLINE, unless it is NIL, passes first, or when the
other end closes."
  (let ((buffer (make-array 4096 :element-type '(unsigned-byte 8)))
        (parts '()) (total 0))
    (loop
      (let ((left (if deadline (%left deadline) 3600)))
        (unless (plusp left) (return nil))
        (when (%readable-p socket left)
          (let ((n (nth-value 1 (sock:socket-receive socket buffer nil))))
            ;; 0 is the other end's close. On Windows SBCL can return recv's -1 as 4294967295
            ;; instead of signalling (#1259).
            (unless (and (integerp n) (<= 1 n (length buffer))) (return nil))
            (let ((end (position 10 buffer :end n)))
              (incf total (or end n))
              (when (> total limit) (return nil))
              (push (subseq buffer 0 (or end n)) parts)
              (when end
                (return (and (= end (1- n))
                             (apply #'concatenate '(vector (unsigned-byte 8)) (nreverse parts))))))))))))

(defun %send-line (socket octets)
  (let* ((line (concatenate '(simple-array (unsigned-byte 8) (*)) octets #(10)))
         (at 0) (n (length line)))
    (loop while (< at n)
          do (let ((sent (sock:socket-send socket (if (zerop at) line (subseq line at)) (- n at))))
               (unless (and (integerp sent) (<= 1 sent (- n at)))
                 (error "praxeon/approval-link: the connection took no more"))
               (incf at sent)))))

(defun %octets (string) (sb-ext:string-to-octets string :external-format :utf-8))
(defun %string (octets) (sb-ext:octets-to-string (coerce octets '(simple-array (unsigned-byte 8) (*)))
                                                 :external-format :utf-8))

(defun %same-secret-p (octets secret)
  "Whether OCTETS are SECRET's, a string of ASCII. The time it takes does not depend on where they
differ. It does return early when the lengths differ, and the length is no secret."
  (and octets (= (length octets) (length secret))
       (let ((difference 0))
         (loop for o across octets for c across secret
               do (setf difference (logior difference (logxor o (char-code c)))))
         (zerop difference))))

(defun %tcp-socket () (make-instance 'sock:inet-socket :type :stream :protocol :tcp))

;;; --- the app's side ----------------------------------------------------------------------

(defstruct (door (:constructor %make-door (path token reply decide)))
  "One session's way to ask. DECIDE is described at OPEN-DOOR. The link's lock guards OPEN and
QUESTIONS, how many are being asked now."
  path token reply decide (open t) (questions 0))

;;; LISTENER is the listening socket while there is a door, with THREAD accepting on it and DIRECTORY
;;; holding the doors' files. Each time the first door is opened there are new ones. STOP is a list
;;; whose first element that thread reads: true ends it. LOCK guards the fields and every door;
;;; CHANGING is held while a listener is started or stopped, which takes longer.
(defstruct (link (:constructor %make-link ()) (:copier nil))
  (doors '()) (listener nil) (port nil) (directory nil) (thread nil) (stop nil) (waiting 0)
  (lock (sb-thread:make-mutex :name "praxeon-approval-link") :read-only t)
  (changing (sb-thread:make-mutex :name "praxeon-approval-link changing") :read-only t))

(defun make-link ()
  "A link with no door. It listens, and has a directory, only while it has one."
  (%make-link))

(defmethod print-object ((d door) stream)      ; the default would print the secrets
  (print-unreadable-object (d stream :type t :identity t)))
(defmethod print-object ((l link) stream)
  (print-unreadable-object (l stream :type t :identity t)
    (format stream "~D door~:P" (length (link-doors l)))))

(defun %listen (link)
  "Start LINK's listener, with CHANGING held."
  (let ((listener (%tcp-socket)) (directory nil) (stop (list nil)) (started nil))
    (unwind-protect
         (progn
           (setf directory (private:make-private-directory "praxeon-approvals"))
           (sock:socket-bind listener #(127 0 0 1) 0)
           (sock:socket-listen listener 16)
           (setf (link-port link) (nth-value 1 (sock:socket-name listener))
                 (link-listener link) listener (link-directory link) directory (link-stop link) stop
                 (link-thread link)
                 ;; THREAD-LIFETIME: the listener's. %UNLISTEN stops it and waits for it.
                 (sb-thread:make-thread (lambda ()
                                          (aion/dynamic:unblock-interrupts)
                                          (%accept link listener stop))
                                        :name "praxeon-approval-link")
                 started t))
      (unless started
        (ignore-errors (sock:socket-close listener))
        (when directory (%delete-directory directory))))))

(defun %delete-directory (directory)
  (%try (lambda ()
          (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)
          t)))

(defun %try (function)
  "Call FUNCTION until it returns true, for up to a second: on Windows a file cannot be deleted while
another process, such as a server or a virus scanner, has it open to read."
  (loop repeat 20 until (ignore-errors (funcall function)) do (sleep 0.05)))

(defun %unlisten (link)
  "Stop LINK's listener, with CHANGING held."
  (when (link-listener link)
    (setf (first (link-stop link)) t)
    (sb-thread:join-thread (link-thread link) :default nil :timeout 5)
    (ignore-errors (sock:socket-close (link-listener link)))
    (%delete-directory (link-directory link))
    (setf (link-listener link) nil (link-thread link) nil (link-directory link) nil
          (link-port link) nil)))

(defun %write-door-file (link door)
  "Write DOOR's file, which must not exist yet."
  (let ((octets (%octets (jzon:stringify
                          (alexandria:plist-hash-table
                           (list "port" (link-port link) "token" (door-token door)
                                 "reply" (door-reply door))
                           :test #'equal)))))
    (with-open-file (out (door-path door) :direction :output :if-exists :error
                                          :element-type '(unsigned-byte 8))
      ;; The directory keeps other users out. This is for a copy of the file made elsewhere.
      #-win32 (sb-posix:fchmod (sb-sys:fd-stream-fd out) #o600)
      (write-sequence octets out))))

(defun open-door (link decide)
  "Offer a door on LINK and return it. DOOR-PATH is the file's path, for ASK.

DECIDE is called for each question, on a thread of its own, with the call, the plist
`praxeon/actor:held-call-from-json' returns, and a function of no arguments that returns true once
nobody waits for the answer. It returns what an :ON-HOLD function does: :APPROVE, :DECLINE or
(:DECLINE text). Anything else, and an error, is a no.

Signals an error, `aion/private-directory:directory-not-private' among others, when the door cannot
be made safely."
  (sb-thread:with-recursive-lock ((link-changing link))
    (unless (link-listener link) (%listen link))
    (let ((door (%make-door (merge-pathnames (format nil "~A.json" (aion/random:random-hex 128))
                                             (link-directory link))
                            (aion/random:random-hex +secret-bits+)
                            (aion/random:random-hex +secret-bits+)
                            decide))
          (made nil))
      (unwind-protect
           (progn (%write-door-file link door)
                  (sb-thread:with-mutex ((link-lock link)) (push door (link-doors link)))
                  (setf made t)
                  door)
        (unless made (close-door link door))))))

(defun close-door (link door)
  "End DOOR: its token no longer works, its file is deleted, and a question that is being asked
through it is declined. The listener stops with the last door. Doing it again changes nothing."
  (sb-thread:with-mutex ((link-lock link))
    (setf (door-open door) nil
          (link-doors link) (remove door (link-doors link))))
  (sb-thread:with-recursive-lock ((link-changing link))
    (%try (lambda () (or (not (probe-file (door-path door))) (delete-file (door-path door)))))
    (when (null (sb-thread:with-mutex ((link-lock link)) (link-doors link)))
      (%unlisten link)))
  nil)

(defun door-open-p (door) (door-open door))

(defun close-link (link)
  "End every door of LINK."
  (mapc (lambda (door) (close-door link door))
        (sb-thread:with-mutex ((link-lock link)) (copy-list (link-doors link))))
  nil)

(defun %accept (link listener stop)
  "Accept connections on LISTENER until the first element of STOP is true."
  (loop until (first stop)
        do (handler-case
               (when (%readable-p listener +look-seconds+)
                 (let ((socket (sock:socket-accept listener)))
                   (when socket (%take link socket))))
             ;; Such as a connection that was reset before it was accepted, or no free descriptor.
             (error () (sleep +look-seconds+)))))

(defun %take (link socket)
  "Serve SOCKET on a new thread, or close it when too many connections have sent no token yet."
  (if (sb-thread:with-mutex ((link-lock link))
        (and (< (link-waiting link) *max-waiting-connections*) (incf (link-waiting link))))
      (let ((started nil))
        (unwind-protect
             ;; THREAD-LIFETIME: independent. It ends when the question is decided or the server has
             ;; closed the connection. DECIDE is told when the door is closed.
             (progn (sb-thread:make-thread (lambda ()
                                             (aion/dynamic:unblock-interrupts)
                                             (%serve link socket))
                                           :name "praxeon-approval-link question")
                    (setf started t))
          (unless started
            (sb-thread:with-mutex ((link-lock link)) (decf (link-waiting link)))
            (ignore-errors (sock:socket-close socket)))))
      (progn (log:warn "approval link: too many connections, so one was closed")
             (ignore-errors (sock:socket-close socket)))))

(defun %door-for (link octets)
  "The open door whose token OCTETS are, or NIL. The second value is true when one more question was
counted, and NIL when the door has *MAX-QUESTIONS* open. Every door is compared, so the time says
nothing about which one it was."
  (sb-thread:with-mutex ((link-lock link))
    (let ((found nil))
      (dolist (door (link-doors link))
        (when (%same-secret-p octets (door-token door)) (setf found door)))
      (values found
              (when (and found (< (door-questions found) *max-questions*))
                (incf (door-questions found))
                t)))))

(defun %serve (link socket)
  "Answer one connection, and close it."
  (let ((door nil) (asking nil) (counted t))
    (flet ((hello-over ()
             (when counted
               (sb-thread:with-mutex ((link-lock link)) (decf (link-waiting link)))
               (setf counted nil))))
      (unwind-protect
           (handler-case
               (progn
                 (setf (values door asking)
                       (%door-for link (%receive-line socket +max-hello-octets+
                                                      (%deadline *hello-seconds*))))
                 (cond ((null door)
                        (log:warn "approval link: a connection was closed, because it had no valid token"))
                       (asking
                        (hello-over)
                        (%send-line socket (%octets (door-reply door)))
                        (%answer door socket))
                       ;; It stays counted as waiting, so that these are limited too.
                       (t (log:warn "approval link: a call was declined, because its session has too many questions open")
                          (%send-line socket (%octets (door-reply door)))
                          (when (%receive-line socket *max-call-octets* (%deadline *call-seconds*))
                            (%send-answer socket nil +too-many+)))))
             (error (e)
               (log:warn "approval link: a question failed, so the call is not run"
                         :condition (type-of e))))
        (hello-over)
        (when asking
          (sb-thread:with-mutex ((link-lock link)) (decf (door-questions door))))
        (ignore-errors (sock:socket-close socket))))))

(defun %send-answer (socket allow text)
  (%send-line socket (%octets (jzon:stringify
                               (alexandria:plist-hash-table (list "allow" allow "text" (or text 'null))
                                                            :test #'equal)))))

(defun %answer (door socket)
  "Read the call from SOCKET, decide it, and send the answer."
  (let ((line (%receive-line socket *max-call-octets* (%deadline *call-seconds*))))
    (when line
      (flet ((gone-p ()
               ;; The server sends nothing after the call, so anything to read is its close.
               (or (not (door-open door)) (%readable-p socket 0))))
        (let* ((call (actor:held-call-from-json (%string line)))
               (decision (funcall (door-decide door) call #'gone-p))
               (allow (and (eq decision :approve) (not (gone-p))))
               (text (and (consp decision) (eq (first decision) :decline) (stringp (second decision))
                          (second decision))))
          (%send-answer socket allow text))))))

;;; --- the server's side -------------------------------------------------------------------

(defstruct (address (:constructor %make-address (port token reply)))
  "What a server needs to reach the app: what the file of a door holds."
  port token reply)

(defmethod print-object ((a address) stream)   ; the default would print the secrets
  (print-unreadable-object (a stream :type t :identity t)))

(defun read-door (path)
  "What the file at PATH, a native name, says about reaching the app, for ASK, or NIL when it cannot
be read. A server calls this once, when it starts, so that a program that changes the file later does
not answer its questions."
  (handler-case (%read-door-file path)
    (error (e)
      (log:warn "approval link: the file that says how to reach the app could not be read"
                :condition (type-of e))
      nil)))

(defun %read-door-file (path)
  (let ((o (jzon:parse (uiop:read-file-string (uiop:parse-native-namestring path)
                                              :external-format :utf-8))))
    (flet ((field (name type)
             (let ((v (and (hash-table-p o) (gethash name o))))
               (if (typep v type) v (error "praxeon/approval-link: the file is not one of ours")))))
      (%make-address (field "port" '(integer 1 65535)) (field "token" 'string)
                     (field "reply" 'string)))))

(defun ask (door call)
  "Ask the app about CALL, the plist an :ON-HOLD function gets, through DOOR, which is what READ-DOOR
returned or the native name of the file, and wait for the answer: :APPROVE, :DECLINE, or
(:DECLINE text) with the text for the model. Never signals an error: whatever goes wrong is a (:DECLINE text)."
  (handler-case
      (let* ((json (actor:held-call-to-json call)) (octets (%octets json)))
        (when (> (length octets) *max-call-octets*) (return-from ask (list :decline +too-long+)))
        ;; A string with half of a surrogate pair has no UTF-8, so the app would show something else.
        (unless (string= json (%string octets)) (return-from ask :decline))
        (let ((address (if (address-p door) door (%read-door-file door)))
              (socket (%tcp-socket)))
          (unwind-protect
               (progn
                 (sock:socket-connect socket #(127 0 0 1) (address-port address))
                 (%send-line socket (%octets (address-token address)))
                 (unless (%same-secret-p (%receive-line socket +max-hello-octets+
                                                        (%deadline *hello-seconds*))
                                         (address-reply address))
                   (error "praxeon/approval-link: the port does not belong to the app"))
                 (%send-line socket octets)
                 (let* ((line (%receive-line socket +max-answer-octets+ nil))
                        (answer (and line (jzon:parse (%string line)))))
                   (cond ((not (hash-table-p answer)) (list :decline +not-connected+))
                         ((eq t (gethash "allow" answer)) :approve)
                         ((and (stringp (gethash "text" answer))
                               (plusp (length (gethash "text" answer))))
                          (list :decline (gethash "text" answer)))
                         (t :decline))))
            (ignore-errors (sock:socket-close socket)))))
    (error (e)
      (log:warn "approval link: the app could not be asked, so the call is not run"
                :condition (type-of e))
      (list :decline +not-connected+))))
