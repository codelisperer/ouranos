;;;; build.lisp --- build the executable the Praxeon service image runs (#1462)
;;;;
;;;;   sbcl --dynamic-space-size 4096 --script deploy/praxeon-service/build.lisp OUTPUT
;;;;
;;;; Run from the root of an Ouranos tree after scripts/setup.sh and bootstrap.lisp, as the
;;;; image's builder stage does. Loads praxeon/models, aion/random/openssl and service.lisp, and dumps an executable
;;;; at OUTPUT through scripts/dump-image.lisp, so it takes its temporary directory and caches from
;;;; the environment it runs in. The executable's entry point is PRAXEON-SERVICE:MAIN.

(require :asdf)
(defparameter *root*
  (uiop:pathname-parent-directory-pathname
   (uiop:pathname-parent-directory-pathname
    (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*)))))
(asdf:initialize-source-registry `(:source-registry (:tree ,*root*) :inherit-configuration))
(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))

(let ((output (first (uiop:command-line-arguments))))
  (unless output
    (format *error-output* "~&usage: sbcl --script deploy/praxeon-service/build.lisp OUTPUT~%")
    (uiop:quit 2))
  (funcall (read-from-string "ql:quickload") '("praxeon/models" "aion/random/openssl") :silent t)
  (load (merge-pathnames "deploy/praxeon-service/service.lisp" *root*))
  (load (merge-pathnames "scripts/dump-image.lisp" *root*))
  (format t "~&build.lisp: dumping ~A~%" output)
  (finish-output)
  (funcall (read-from-string "ouranos-dump:dump-executable")
           (uiop:native-namestring (uiop:parse-native-namestring output))
           (read-from-string "praxeon-service:main")))
