;;;; private-directory.lisp --- tests for aion/private-directory (#1618)
;;;;
;;;; The Windows access lists are also tested where they were first written, in
;;;; hyperion/tests/update-client-tests.lisp, which grants a real account real access.

(defpackage #:aion/private-directory/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:priv #:aion/private-directory))
  (:export #:run-tests))

(in-package #:aion/private-directory/tests)

(def-suite aion-private-directory :description "Directories only this user can open.")
(in-suite aion-private-directory)

(defun run-tests () (run! 'aion-private-directory))

(defmacro with-directory ((var) &body body)
  `(let ((,var (priv:make-private-directory "aion-private-test")))
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,var :validate t :if-does-not-exist :ignore))))

(defun %icacls (path &rest arguments)
  (uiop:run-program (list* "icacls" (string-right-trim "/\\" (uiop:native-namestring path)) arguments)
                    :output '(:string :stripped t) :error-output nil :ignore-error-status t))

(test a-new-private-directory-is-this-user-s-alone
  (with-directory (dir)
    (is-true (uiop:directory-exists-p dir))
    (is (null (uiop:directory-files dir)))
    #-win32
    (let ((st (sb-posix:stat (uiop:native-namestring dir))))
      (is (= #o700 (logand #o7777 (sb-posix:stat-mode st))))
      (is (= (sb-posix:getuid) (sb-posix:stat-uid st))))
    #+win32
    (is (null (priv::%unexpected-acl-principals dir (priv::%current-user-sid))) "~A" (%icacls dir))
    (with-directory (other) (is (not (equal dir other))))))

(test a-file-made-in-it-is-private-too
  "On Windows a file has a list of its own, which it takes from the directory. On Unix nobody else
can reach the file through a directory with mode 700."
  (with-directory (dir)
    (let ((file (merge-pathnames "one.txt" dir)))
      (with-open-file (out file :direction :output) (write-line "x" out))
      (is (equal "x" (uiop:read-file-line file)))
      #+win32
      (let ((listed (priv::%directory-dacl file)))
        (is-true listed)
        (is (null (priv::%unexpected-acl-principals file (priv::%current-user-sid)))
            "~A" (%icacls file))))))

(test a-directory-that-others-can-open-is-made-private-or-refused
  (with-directory (dir)
    #-win32
    (progn (sb-posix:chmod (uiop:native-namestring dir) #o777)
           (is (equal dir (priv:make-directory-private dir)))
           (is (= #o700 (logand #o7777 (sb-posix:stat-mode (sb-posix:stat (uiop:native-namestring dir)))))))
    ;; Everyone, granted for real. /grant:r replaces only the entries of the accounts it names, so
    ;; Everyone's stays and the directory is refused.
    #+win32
    (progn (%icacls dir "/grant" "*S-1-1-0:(OI)(CI)F")
           (is (member "WD" (priv::%directory-dacl dir) :test #'string-equal))
           (handler-case (progn (priv:make-directory-private dir) (fail "accepted"))
             (priv:directory-not-private (c)
               (is (search "WD" (priv:directory-not-private-detail c))))))))

(test a-directory-whose-permissions-cannot-be-checked-is-refused
  "One that is not there stands in for a file system that keeps no permissions."
  (signals priv:directory-not-private
    (priv:make-directory-private
     (merge-pathnames "aion-private-test-that-is-not-there/" (uiop:temporary-directory)))))

(test the-prefix-is-one-plain-name
  (dolist (bad (list "" "a/b" ".." "a*b" "a.b" nil (string (code-char 233))))
    (signals error (priv:make-private-directory bad))))
