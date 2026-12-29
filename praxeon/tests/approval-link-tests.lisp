;;;; approval-link-tests.lisp --- tests for praxeon/approval-link (#1618)
;;;;
;;;; Both ends run in this image, over real sockets. Each end is also tested against a peer written
;;;; here that does not keep to the rules, because two ends of one file can agree on a mistake.

(cl:defpackage #:praxeon/approval-link/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:link #:praxeon/approval-link)
                    (#:private #:aion/private-directory)
                    (#:sock #:sb-bsd-sockets)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:praxeon/approval-link/tests)

(def-suite praxeon-approval-link :description "A tool server in another process asks the app.")
(in-suite praxeon-approval-link)

(defun run-tests () (run! 'praxeon-approval-link))

(defun %json (text) (jzon:parse text))

(defun %call (&key (arguments "{\"path\":\"a.txt\",\"n\":1.5,\"on\":true,\"list\":[1,null]}") untrusted)
  (list :principal "from-the-server" :agent "from-the-server" :name "publish"
        :source '(:kind "app") :arguments (%json arguments) :estimate '(:cost 3 :free nil)
        :untrusted untrusted))

(defun %path (door) (uiop:native-namestring (link:door-path door)))

(defmacro with-door ((link door decide) &body body)
  `(let* ((,link (link:make-link)) (,door (link:open-door ,link ,decide)))
     (declare (ignorable ,door))
     (unwind-protect (progn ,@body) (link:close-link ,link))))

(defun %await (function &optional (seconds 10))
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        for value = (funcall function)
        when value return value
        when (> (get-internal-real-time) deadline) return nil
        do (sleep 0.01)))

(defmacro in-thread (&body body)
  ;; THREAD-LIFETIME: the test's, which joins it.
  `(sb-thread:make-thread (lambda () (aion/dynamic:unblock-interrupts) ,@body)
                          :name "approval-link test"))

(defun %join (thread) (sb-thread:join-thread thread :default :did-not-end :timeout 20))

(defun %file (door)
  "The port, token and reply secret in DOOR's file."
  (let ((o (%json (uiop:read-file-string (link:door-path door)))))
    (values (gethash "port" o) (gethash "token" o) (gethash "reply" o))))

(defun %connect (port)
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (sock:socket-connect s #(127 0 0 1) port)
    s))

(defun %send (socket text)
  (let ((octets (sb-ext:string-to-octets text :external-format :utf-8)))
    (sock:socket-send socket octets (length octets))))

(defun %read (socket &optional (seconds 10))
  "What SOCKET sends next, as text: :CLOSED when it was closed, or :NOTHING after SECONDS."
  (if (sb-sys:wait-until-fd-usable (sock:socket-file-descriptor socket) :input seconds nil)
      (let* ((buffer (make-array 4096 :element-type '(unsigned-byte 8)))
             (n (handler-case (nth-value 1 (sock:socket-receive socket buffer nil))
                  (error () 0))))
        (if (and (integerp n) (<= 1 n 4096))
            (sb-ext:octets-to-string (subseq buffer 0 n) :external-format :utf-8)
            :closed))
      :nothing))

(defmacro with-connection ((socket port) &body body)
  `(let ((,socket (%connect ,port)))
     (unwind-protect (progn ,@body) (ignore-errors (sock:socket-close ,socket)))))

(defun %line (text) (format nil "~A~C" text #\Newline))

;;; --- both ends --------------------------------------------------------------------------

(test the-answer-is-the-app-s
  (dolist (case '((:approve :approve) (:decline :decline)
                  ((:decline "Not today.") (:decline "Not today."))
                  ;; Anything else is a no.
                  (t :decline) (nil :decline) ("yes" :decline) (:approved :decline)))
    (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (first case)))
      (is (equal (second case) (link:ask (%path d) (%call))) "~S" case))))

(test the-app-gets-the-call-as-the-server-has-it
  (let ((got nil)
        (untrusted '(:scope :conversation :delegated t
                     :sources ((:means "web" :id "c1" :scope :turn)))))
    (with-door (l d (lambda (call gone-p) (declare (ignore gone-p)) (push call got) :approve))
      (is (eq :approve (link:ask (%path d) (%call :untrusted untrusted))))
      (is (eq :approve (link:ask (%path d) (list :name "x" :arguments nil))))
      (destructuring-bind (second first) got
        (is (equal "publish" (getf first :name)))
        (is (equal '(:kind "app") (getf first :source)))
        (is (equal '(:cost 3 :free nil) (getf first :estimate)))
        (is (equal untrusted (getf first :untrusted)))
        (is (equal (jzon:stringify (getf (%call) :arguments)) (jzon:stringify (getf first :arguments))))
        (is (eq :none (getf first :principal :none)) "the server does not say whose call it is")
        (is (eq :none (getf first :agent :none)))
        (is (null (getf second :arguments)))
        (is (null (getf second :untrusted)))))))

(test text-that-is-not-ascii-arrives-whole-and-text-with-no-utf-8-is-refused
  (let ((seen nil) (text (format nil "h~Cllo ~C ~C" (code-char #xe9) (code-char #x1f600) #\Newline)))
    (with-door (l d (lambda (call gone-p) (declare (ignore gone-p))
                      (setf seen (gethash "t" (getf call :arguments)))
                      (list :decline text)))
      (flet ((ask (value)
               (let ((arguments (make-hash-table :test #'equal)))
                 (setf (gethash "t" arguments) value)
                 (link:ask (%path d) (list :name "x" :arguments arguments)))))
        (is (equal (list :decline text) (ask text)))
        (is (equal text seen))
        (setf seen nil)
        ;; Half of a surrogate pair. What the app would show is not what would run.
        (is (not (eq :approve (ask (string (code-char #xd800))))))
        (is (null seen))))))

(test a-call-longer-than-the-limit-is-refused-by-both-ends
  (let* ((asked 0) (link:*max-call-octets* 1000)
         (arguments (format nil "{\"t\":\"~A\"}" (make-string 2000 :initial-element #\a))))
    (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (incf asked) :approve))
      (is (equal (list :decline link::+too-long+) (link:ask (%path d) (%call :arguments arguments))))
      ;; The app's own limit, for a server that has none. The app's threads see the global value.
      (let ((saved (sb-ext:symbol-global-value 'link:*max-call-octets*)))
        (unwind-protect
             (progn
               (setf (sb-ext:symbol-global-value 'link:*max-call-octets*) 1000)
               (multiple-value-bind (port token reply) (%file d)
                 (with-connection (s port)
                   (%send s (%line token))
                   (is (equal (%line reply) (%read s)))
                   (%send s (%line (format nil "{\"name\":\"x\",\"arguments\":~A}" arguments)))
                   (is (eq :closed (%read s))))))
          (setf (sb-ext:symbol-global-value 'link:*max-call-octets*) saved)))
      (is (eql 0 asked)))))

(test an-error-while-deciding-is-a-no
  (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (error "no")))
    (is (equal (list :decline link::+not-connected+) (link:ask (%path d) (%call))))))

;;; --- the file and the door's life ------------------------------------------------------

(test the-file-is-private-and-goes-with-the-door
  (let* ((l (link:make-link)) (d (link:open-door l (constantly :approve))) (path (link:door-path d))
         (dir (uiop:pathname-directory-pathname path)))
    (unwind-protect
         (progn
           (multiple-value-bind (port token reply) (%file d)
             (is (typep port '(integer 1 65535)))
             (is (eql 64 (length token)))
             (is (eql 64 (length reply)))
             (is (string/= token reply))
             (is (null (search token (prin1-to-string d))) "a door prints without its secrets"))
           #-win32
           (flet ((mode (p) (logand #o7777 (sb-posix:stat-mode (sb-posix:stat (uiop:native-namestring p))))))
             (is (eql #o600 (mode path)))
             (is (eql #o700 (mode dir))))
           ;; The file, not only its directory: Windows gives a file a list of its own.
           #+win32
           (is (null (private::%unexpected-acl-principals path (private::%current-user-sid))))
           (let ((other (link:open-door l (constantly :approve))))
             (link:close-door l d)
             (is (null (probe-file path)))
             (is-true (probe-file (link:door-path other)) "another session's file stays")
             (is (eq :approve (link:ask (%path other) (%call))))
             (link:close-door l other))
           (is (null (uiop:directory-exists-p dir)))
           (is (null (link::link-listener l)) "nothing listens without a door"))
      (link:close-link l))))

(test a-server-that-read-the-file-is-not-led-elsewhere-by-a-later-change
  "Another door's file is written over this one's, which any program of the same user can do."
  (with-door (l d (constantly :decline))
    (let ((other (link:open-door l (constantly :approve)))
          (read-before (link:read-door (%path d))))
      (uiop:copy-file (link:door-path other) (link:door-path d))
      (is (eq :decline (link:ask read-before (%call))))
      ;; The limit the user guide states: a server that reads the file after the change is led there.
      (is (eq :approve (link:ask (link:read-door (%path d)) (%call))))
      (is (null (search (link::address-token read-before) (prin1-to-string read-before)))
          "it prints without its secrets")
      (is (null (link:read-door "/no/such/file"))))))

(test closing-twice-is-harmless-and-a-link-can-be-used-again
  (let* ((l (link:make-link)) (d (link:open-door l (constantly :approve))))
    (link:close-door l d)
    (link:close-door l d)
    (link:close-link l)
    (let ((again (link:open-door l (constantly :approve))))
      (link:close-door l d)
      (is (eq :approve (link:ask (%path again) (%call))) "an old door's second close ended a new one")
      (link:close-link l))))

(test a-closed-door-s-token-does-not-work
  "While another door keeps the port open."
  (let ((asked 0))
    (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (incf asked) :approve))
      (link:open-door l (constantly :approve))
      (multiple-value-bind (port token) (%file d)
        (link:close-door l d)
        (is (equal (list :decline link::+not-connected+) (link:ask (%path d) (%call))))
        (with-connection (s port)
          (%send s (%line token))
          (is (eq :closed (%read s)))))
      (is (eql 0 asked)))))

(test a-question-is-over-when-its-door-is-closed-or-its-server-has-gone
  (dolist (how '(:door :server))
    (let ((asking nil) (saw-gone nil))
      (with-door (l d (lambda (call gone-p) (declare (ignore call))
                        (setf asking t)
                        (setf saw-gone (%await gone-p))
                        :approve))                    ; too late, so not a yes
        (multiple-value-bind (port token) (%file d)
          (if (eq how :door)
              (let ((answer (in-thread (link:ask (%path d) (%call)))))
                (is-true (%await (lambda () asking)))
                (is (null saw-gone))
                (link:close-door l d)
                (is (member (%join answer) `(:decline (:decline ,link::+not-connected+)) :test #'equal)))
              (with-connection (s port)
                (%send s (%line token))
                (is (stringp (%read s)))
                (%send s (%line "{\"name\":\"x\",\"arguments\":null}"))
                (is-true (%await (lambda () asking)))
                (is (null saw-gone)))))
        (is-true (%await (lambda () saw-gone)) "~S" how)))))

;;; --- a peer of the app that does not keep to the rules -----------------------------------

(test the-app-says-nothing-without-the-token
  (let ((asked 0))
    (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (incf asked) :approve))
      (multiple-value-bind (port token reply) (%file d)
        (let ((changed (copy-seq token)))
          (setf (char changed 63) (if (char= (char changed 63) #\0) #\1 #\0))
          (dolist (hello (list "" (subseq token 0 63) (concatenate 'string token "0") changed reply
                               (string-upcase (concatenate 'string "x" (subseq token 1)))
                               (make-string 500 :initial-element #\a)
                               "GET / HTTP/1.1"))
            (with-connection (s port)
              (%send s (%line hello))
              (is (eq :closed (%read s)) "~S" hello)))
          ;; The call in the same send as the token: nothing may follow the token until the reply.
          (with-connection (s port)
            (%send s (format nil "~A~%{\"name\":\"x\",\"arguments\":null}~%" token))
            (is (eq :closed (%read s)))))
        (is (eql 0 asked))
        ;; The control: the same steps with the right token.
        (with-connection (s port)
          (%send s (%line token))
          (is (equal (%line reply) (%read s)))
          (%send s (%line "{\"name\":\"x\",\"arguments\":null}"))
          (is (eq t (gethash "allow" (%json (%read s))))))
        (is (eql 1 asked))))))

(test the-app-refuses-a-call-that-is-not-one
  (let ((asked 0))
    (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p)) (incf asked) :approve))
      (multiple-value-bind (port token) (%file d)
        (dolist (call '("" "[]" "{}" "{\"name\":3}" "{\"name\":\"x\"" "{\"name\":\"x\",\"arguments\":[1]}"))
          (with-connection (s port)
            (%send s (%line token))
            (is (stringp (%read s)))
            (%send s (%line call))
            (is (eq :closed (%read s)) "~S" call))))
      (is (eql 0 asked)))))

(defmacro with-global (bindings &body body)
  "Run BODY with the variables' global values set, for the app's threads to see."
  `(let ((saved (mapcar #'sb-ext:symbol-global-value ',(mapcar #'first bindings))))
     (unwind-protect
          (progn ,@(loop for (name value) in bindings
                         collect `(setf (sb-ext:symbol-global-value ',name) ,value))
                 ,@body)
       (loop for name in ',(mapcar #'first bindings) for value in saved
             do (setf (sb-ext:symbol-global-value name) value)))))

(test a-slow-sender-cannot-stretch-the-time-for-its-token
  (with-global ((link:*hello-seconds* 1))
    (with-door (l d (constantly :approve))
      (multiple-value-bind (port token) (%file d)
        (with-connection (s port)
          (let ((start (get-internal-real-time)))
            ;; One character every 0.2 s would take 13 s for the whole token.
            (loop for c across token
                  while (eq :nothing (%read s 0.2))
                  do (ignore-errors (%send s (string c))))
            (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 5))))))))

(test connections-with-no-token-are-limited-and-do-not-stay
  (with-global ((link:*max-waiting-connections* 3) (link:*hello-seconds* 3))
    (with-door (l d (constantly :approve))
      (let* ((port (%file d)) (silent '()))
        (unwind-protect
             (progn
               (dotimes (i 3) (push (%connect port) silent))
               (is-true (%await (lambda () (eql 3 (link::link-waiting l)))))
               (with-connection (s port) (is (eq :closed (%read s 2))))
               ;; Their time runs out, and a question is answered again.
               (is-true (%await (lambda () (eql 0 (link::link-waiting l)))))
               (is (eq :approve (link:ask (%path d) (%call)))))
          (dolist (s silent) (ignore-errors (sock:socket-close s))))))))

(test one-door-s-questions-are-limited
  (with-global ((link:*max-questions* 2))
    (let ((asking 0) (release nil) (lock (sb-thread:make-mutex)))
      (with-door (l d (lambda (call gone-p) (declare (ignore call gone-p))
                        (sb-thread:with-mutex (lock) (incf asking))
                        (%await (lambda () release))
                        :approve))
        (let ((two (list (in-thread (link:ask (%path d) (%call)))
                         (in-thread (link:ask (%path d) (%call))))))
          (is-true (%await (lambda () (eql 2 asking))))
          (is (equal (list :decline link::+too-many+) (link:ask (%path d) (%call))))
          (is (eql 2 asking) "a call over the limit was asked about")
          (setf release t)
          (is (equal '(:approve :approve) (mapcar #'%join two)))
          (is (eq :approve (link:ask (%path d) (%call)))))))))

;;; --- a peer of the server that does not keep to the rules --------------------------------

(defun %with-impostor (answers)
  "Ask through a file whose port belongs to a program that answers each line it gets with the next of
ANSWERS, strings, and then closes. Returns ASK's answer and all that the program received."
  (let ((listener (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
        (dir (private:make-private-directory "praxeon-link-test")) (received '()))
    (unwind-protect
         (progn
           (sock:socket-bind listener #(127 0 0 1) 0)
           (sock:socket-listen listener 1)
           (let ((file (merge-pathnames "door.json" dir)))
             (with-open-file (out file :direction :output)
               (format out "{\"port\":~D,\"token\":\"tok\",\"reply\":\"rep\"}"
                       (nth-value 1 (sock:socket-name listener))))
             (let ((thread (in-thread
                             (let ((s (sock:socket-accept listener)))
                               (unwind-protect
                                    (loop for answer in (append answers '(nil))
                                          for text = (%read s 5)
                                          while (stringp text)
                                          do (push text received)
                                             (when answer (%send s answer))
                                          while answer)
                                 (sock:socket-close s))))))
               (let ((answer (link:ask (uiop:native-namestring file) (%call))))
                 (%join thread)
                 (values answer (nreverse received))))))
      (ignore-errors (sock:socket-close listener))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(test the-server-sends-no-call-to-a-program-that-has-the-port
  (dolist (answers (list '() (list (%line "no")) (list (%line "tok")) (list (%line "{\"allow\":true}"))
                         (list (format nil "rep~%{\"allow\":true}~%"))))
    (multiple-value-bind (answer received) (%with-impostor answers)
      (is (equal (list :decline link::+not-connected+) answer) "~S" answers)
      (is (equal (list (%line "tok")) received) "~S" answers))))

(test only-a-whole-yes-is-a-yes
  (flet ((after-hello (text) (%with-impostor (list (%line "rep") text))))
    (is (eq :approve (after-hello (%line "{\"allow\":true,\"text\":null}"))) "the control")
    (dolist (text (list "" "{\"allow\":true,\"text\":null}" (%line "{\"allow\":1}")
                        (%line "{\"allow\":\"true\"}") (%line "true") (%line "{}") (%line "")
                        (%line "{\"allow\":true")))
      (is (not (eq :approve (after-hello text))) "~S" text))))

(test a-file-that-is-missing-or-not-one-of-ours-is-a-no
  (let ((dir (private:make-private-directory "praxeon-link-test")))
    (unwind-protect
         (let ((file (merge-pathnames "door.json" dir)))
           (is (equal (list :decline link::+not-connected+)
                      (link:ask (uiop:native-namestring file) (%call))))
           (dolist (text '("" "[]" "{\"port\":0,\"token\":\"t\",\"reply\":\"r\"}"
                           "{\"port\":80,\"token\":null,\"reply\":\"r\"}"))
             (with-open-file (out file :direction :output :if-exists :supersede)
               (write-string text out))
             (is (equal (list :decline link::+not-connected+)
                        (link:ask (uiop:native-namestring file) (%call))) "~S" text)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(test a-file-left-by-an-app-that-has-ended-does-nothing
  "The file is copied before the door closes, as a crash would leave it."
  (let* ((asked 0) (l (link:make-link))
         (d (link:open-door l (lambda (call gone-p) (declare (ignore call gone-p)) (incf asked) :approve)))
         (dir (private:make-private-directory "praxeon-link-test"))
         (left (merge-pathnames "left.json" dir)))
    (unwind-protect
         (progn
           (uiop:copy-file (link:door-path d) left)
           (is (eq :approve (link:ask (uiop:native-namestring left) (%call))) "the control")
           (link:close-link l)
           (is (equal (list :decline link::+not-connected+)
                      (link:ask (uiop:native-namestring left) (%call))))
           (is (eql 1 asked)))
      (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))
