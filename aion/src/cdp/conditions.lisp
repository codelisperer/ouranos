;;;; conditions.lisp --- what aion/cdp signals (#1028).

(cl:in-package #:aion/cdp)

(define-condition cdp-condition (error) ()
  (:documentation "The parent of every condition aion/cdp signals about a browser."))

(define-condition browser-not-found (cdp-condition)
  ((executable :initarg :executable :initform nil :reader browser-not-found-executable))
  (:report (lambda (c s)
             (if (browser-not-found-executable c)
                 (format s "The browser ~A does not exist." (browser-not-found-executable c))
                 (format s "No Chrome or Edge was found. Set OURANOS_BROWSER to a browser executable."))))
  (:documentation "No browser to launch: FIND-BROWSER found none, or the one named does not exist."))

(define-condition browser-exited (cdp-condition)
  ((code :initarg :code :initform nil :reader browser-exited-code)
   (signal :initarg :signal :initform nil :reader browser-exited-signal)
   (output :initarg :output :initform "" :reader browser-exited-output)
   (pid :initarg :pid :initform nil :reader browser-exited-pid))
  (:report (lambda (c s)
             (format s "The browser~@[ (process ~A)~] " (browser-exited-pid c))
             (if (browser-exited-signal c)
                 (format s "was killed by signal ~A before it was ready." (browser-exited-signal c))
                 (format s "exited~@[ with code ~A~] before it was ready." (browser-exited-code c)))
             (let ((o (browser-exited-output c)))
               (if (plusp (length o))
                   (format s "~%Its last output:~%~A" o)
                   (format s " It wrote nothing to standard error.")))))
  (:documentation "The browser process ended while it was being started or used. CODE is the
status it exited with, and NIL when it was killed by a signal. SIGNAL is the number of the
signal that killed it, and NIL when it exited by itself; it is always NIL on Windows. OUTPUT is
the end of what it wrote to standard error. PID is its process id, so that an entry in the
system's log about the process, such as the kernel's record of killing it, can be matched to it
(#1305)."))

(define-condition cdp-error (cdp-condition)
  ((method :initarg :method :initform nil :reader cdp-error-method)
   (code :initarg :code :initform nil :reader cdp-error-code)
   (message :initarg :message :initform "" :reader cdp-error-message))
  (:report (lambda (c s)
             (format s "~@[~A: ~]~A~@[ (CDP error ~A)~]"
                     (cdp-error-method c) (cdp-error-message c) (cdp-error-code c))))
  (:documentation "The browser answered a command with an error. CODE and MESSAGE are the
protocol's own error object."))

(define-condition evaluation-error (cdp-error) ()
  (:documentation "JavaScript run by EVALUATE threw, or its promise was rejected. MESSAGE is the
exception's description."))

(define-condition element-not-found (cdp-error)
  ((selector :initarg :selector :reader element-not-found-selector))
  (:report (lambda (c s)
             (format s "No element matches the selector ~S." (element-not-found-selector c))))
  (:documentation "A command that acts on an element found no element for its selector."))

(define-condition cdp-timeout (cdp-condition)
  ((what :initarg :what :reader cdp-timeout-what)
   (seconds :initarg :seconds :reader cdp-timeout-seconds))
  (:report (lambda (c s)
             (format s "~A did not finish within ~A seconds."
                     (cdp-timeout-what c) (cdp-timeout-seconds c))))
  (:documentation "A command, a wait, or the browser's start took longer than its timeout."))

(define-condition target-crashed (cdp-condition)
  ((target-id :initarg :target-id :initform nil :reader target-crashed-target-id))
  (:report (lambda (c s)
             (format s "The page~@[ ~A~] crashed." (target-crashed-target-id c))))
  (:documentation "The page's renderer crashed. Every later command on the page signals this."))

(define-condition connection-closed (cdp-condition)
  ((reason :initarg :reason :initform "" :reader connection-closed-reason))
  (:report (lambda (c s)
             (format s "The connection to the browser is closed: ~A" (connection-closed-reason c))))
  (:documentation "The connection to the browser ended, so no command can be answered."))
