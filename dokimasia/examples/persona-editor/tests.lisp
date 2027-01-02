;;;; tests.lisp --- the persona editor's acceptance suite in a real headless browser, at desktop and at
;;;; phone width (#1547)
;;;;
;;;; When OURANOS_DOKIMASIA_EXAMPLE_OUT names a directory, the desktop run writes its report and its
;;;; screenshots to persona-editor/ in it, and CI uploads them.

(defpackage #:dokimasia/examples/persona-editor/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:ex #:dokimasia/examples/persona-editor)
                    (#:cdp #:aion/cdp))
  (:export #:run-tests))

(in-package #:dokimasia/examples/persona-editor/tests)

(def-suite dokimasia/examples/persona-editor
  :description "dokimasia's acceptance suite for praxeon's persona editor.")
(in-suite dokimasia/examples/persona-editor)

(defun run-tests () (run! 'dokimasia/examples/persona-editor))

(defun browser-available-p ()
  "True when a browser can be run. Otherwise skips the test, or fails it when OURANOS_REQUIRE_BROWSER=1."
  (cond ((cdp:find-browser) t)
        ((equal (uiop:getenv "OURANOS_REQUIRE_BROWSER") "1")
         (fail "no Chrome or Edge was found, and OURANOS_REQUIRE_BROWSER=1") nil)
        (t (skip "no Chrome or Edge was found; set OURANOS_BROWSER to run the browser tests") nil)))

(defun check-run (out &rest options)
  "Run the suite, and check that it passed and wrote each screenshot it should."
  (multiple-value-bind (passed report) (apply #'ex:run-acceptance :out out :explain nil options)
    (is-true passed "the run failed:~%~A" (uiop:read-file-string report))
    (is (= (* 7 (length (getf options :viewports)) (length (getf options :schemes)))
           (length (directory (merge-pathnames "**/*.png" out))))
        "seven pages, in each viewport and scheme")))

(defun call-with-temporary-out (function)
  (let ((dir (aion/fs:make-temporary-directory "persona-editor-out")))
    (unwind-protect (funcall function dir)
      (aion/fs:delete-tree dir))))

(test the-editor-s-pages-pass-at-desktop-width
  (when (browser-available-p)
    (let ((keep (uiop:getenv "OURANOS_DOKIMASIA_EXAMPLE_OUT")))
      (flet ((check (out) (check-run out :viewports '(:desktop :phone) :schemes '(:light :dark))))
        (if (and keep (plusp (length keep)))
            (let ((out (merge-pathnames "persona-editor/" (uiop:ensure-directory-pathname keep))))
              (ensure-directories-exist out)
              (check out))
            (call-with-temporary-out #'check))))))

(test the-editor-s-pages-pass-at-phone-width
  (when (browser-available-p)
    (call-with-temporary-out
     (lambda (out) (check-run out :viewports '(:phone) :schemes '(:dark))))))
