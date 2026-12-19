;;;; persona-tests.lisp --- praxeon/persona: the file, the canonical text and version, validation,
;;;; the store and the library (#1547).

(cl:defpackage #:praxeon/persona/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:p #:praxeon/persona))
  (:export #:run-tests))

(in-package #:praxeon/persona/tests)

(def-suite persona :description "praxeon/persona (#1547).")
(in-suite persona)

(defun run-tests ()
  (let ((result (run 'persona)))
    (explain! result)
    (results-status result)))

(defparameter +editor+
  "format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
visibility: user
owner: system
means: search, read-document

--- role
You edit drafts for clarity.

--- role [ru]
Вы редактируете черновики.

--- must-not
Rewrite the user's sentences.
Invent quotations.

--- samples
Shorten this paragraph.
")

(defun editor (&rest changes)
  "The editor persona, with CHANGES, alternating accessor names and values, applied."
  (let ((p (p:parse-persona +editor+)))
    (loop for (slot value) on changes by #'cddr
          do (funcall (fdefinition `(setf ,slot)) value p))
    p))

(defun crlf (text)
  (with-output-to-string (out)
    (loop for c across text
          do (if (char= c #\Newline) (progn (write-char #\Return out) (write-char #\Newline out))
                 (write-char c out)))))

;;; --- the file -------------------------------------------------------------------------

(test a-definition-file-is-read-into-the-record
  (let ((e (editor)))
    (is (equal "editor" (p:persona-id e)))
    (is (equal "en" (p:persona-locale e)))
    (is (equal "Vera Lind" (p:persona-name e)))
    (is (equal '(("en" . "Editor") ("ru" . "Редактор")) (p:persona-title e)))
    (is (equal "Редактор" (p:localized (p:persona-title e) "ru" "en")))
    (is (equal "Editor" (p:localized (p:persona-title e) "de" "en")) "a missing locale falls back")
    (is (equal '("search" "read-document") (p:persona-means e)))
    (is (equal '(("en" "Rewrite the user's sentences." "Invent quotations.")) (p:persona-must-not e)))
    (is (equal '(("en" . "You edit drafts for clarity.") ("ru" . "Вы редактируете черновики."))
               (p:persona-role e)))
    (is (eq :user (p:persona-visibility e)))
    (is (eq :system (p:persona-owner e)))))

(defvar *marker* (list nil)
  "Set to :EVALUATED, in the car, by the #. form in the reader test, if it is ever evaluated.")

(test the-file-is-not-read-with-the-lisp-reader
  (setf *marker* (list nil))
  (let* ((*read-eval* t)
         (marker *marker*)
         (text (concatenate 'string +editor+
                            "--- brief
#.(setf (car praxeon/persona/tests::*marker*) :evaluated)
#+sbcl only-on-sbcl
")))
    (let ((e (p:parse-persona text)))
      (is (equal "#.(setf (car praxeon/persona/tests::*marker*) :evaluated)
#+sbcl only-on-sbcl"
                 (p:localized (p:persona-brief e) "en" "en"))
          "the section comes back as the text it was")
      (is (null (car marker)) "nothing in it was evaluated"))
    ;; Control: the same text given to the Lisp reader with *READ-EVAL* on is evaluated, so the
    ;; check above would see it if PARSE-PERSONA used the reader.
    (read-from-string "#.(setf (car praxeon/persona/tests::*marker*) :evaluated)")
    (is (eq :evaluated (car marker)) "the control: the reader evaluates #.")))

(test a-file-that-is-not-a-definition-is-refused-with-its-line
  (dolist (case `(("format: 1
colour: red
" "colour" 2)
                  ("format: 1
id: a
id: b
" "id" 3)
                  ("id[ru]: a
" "id" 1)
                  ("format 1
" nil 1)
                  ("format: 1

stray text
" nil 3)
                  ("format: 1

--- mood
x
" "mood" 3)
                  ("format: 1

--- role
a
--- role
b
" "role" 5)))
    (destructuring-bind (text field line) case
      (handler-case (progn (p:parse-persona text :source "t.persona")
                           (fail "~S was accepted" text))
        (p:persona-file-invalid (c)
          (is (equal field (p:persona-file-invalid-field c)) "the field for ~S" text)
          (is (eql line (p:persona-file-invalid-line c)) "the line for ~S" text)))))
  (signals p:persona-file-invalid (p:parse-persona "visibility: everyone
")))

;;; --- the canonical text and the version ----------------------------------------------------

(test the-canonical-text-follows-the-fixed-order
  (is (equal "format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
visibility: user
owner: system
means: read-document, search

--- role
You edit drafts for clarity.

--- role [ru]
Вы редактируете черновики.

--- must-not
Rewrite the user's sentences.
Invent quotations.

--- samples
Shorten this paragraph.
"
             (p:persona-text (editor)))))

(test two-editors-saving-the-same-persona-get-the-same-version
  (let ((v (p:persona-version (editor)))
        (messy "id: editor
format: 1
summary: Reads a draft and says what to cut.
title[ru]: Редактор
name: Vera Lind
locale: en
title: Editor
means: search,  read-document, search
accent: #3366cc
owner: system
visibility: user


--- samples
Shorten this paragraph.

--- must-not

Rewrite the user's sentences.

Invent quotations.
--- role [ru]
Вы редактируете черновики.
--- role


You edit drafts for clarity.

"))
    (is (= 64 (length v)))
    (is (equal v (p:persona-version (p:parse-persona (crlf +editor+)))) "CRLF line endings")
    (is (equal v (p:persona-version (p:parse-persona (string-right-trim '(#\Newline) +editor+))))
        "no final newline")
    (is (equal v (p:persona-version (p:parse-persona messy)))
        "another order, trailing spaces and tabs, blank lines, a repeated allowlist entry")
    (is (equal v (p:persona-version (p:parse-persona (p:persona-text (editor)))))
        "the canonical text reads back to the same version")
    ;; Controls: one changed word, and a changed item order, each change the version.
    (is (not (equal v (p:persona-version (p:parse-persona
                                          (uiop:frob-substrings +editor+ '("clarity") "brevity"))))))
    (is (not (equal v (p:persona-version
                       (editor 'p:persona-must-not '(("en" "Invent quotations."
                                                      "Rewrite the user's sentences.")))))))
    (is (equal (p:persona-version (editor 'p:persona-origin :edited 'p:persona-base-version "x")) v)
        "where a definition came from is not part of its version")))

;;; --- validation -----------------------------------------------------------------------------

(defun codes (persona)
  (mapcar (lambda (f) (list (p:finding-code f) (p:finding-field f))) (p:validate-persona persona)))

(test each-structural-rule-has-a-finding
  (is (null (p:validate-persona (editor))) "the control: a good definition has none")
  (is (equal '((:bad-id "id")) (codes (editor 'p:persona-id "two words"))))
  (is (equal '((:bad-id "id")) (codes (editor 'p:persona-id ""))))
  (is (equal '((:bad-format "format")) (codes (editor 'p:persona-format "2"))))
  (is (equal '((:missing-locale "locale")) (codes (editor 'p:persona-locale ""
                                                          'p:persona-title '(("" . "Editor"))
                                                          'p:persona-summary '(("" . "S"))
                                                          'p:persona-role '(("" . "R"))))))
  (is (equal '((:missing-display "name")) (codes (editor 'p:persona-name ""))))
  (is (equal '((:missing-display "title")) (codes (editor 'p:persona-title '(("ru" . "Т"))))))
  (is (equal '((:missing-display "summary")) (codes (editor 'p:persona-summary '()))))
  (is (equal '((:missing-role "role")) (codes (editor 'p:persona-role '(("ru" . "x"))))))
  (dolist (bad '("#36c" "3366cc" "#3366cg" "red"))
    (is (equal '((:bad-accent "accent")) (codes (editor 'p:persona-accent bad))) "~S" bad))
  (is (null (codes (editor 'p:persona-accent ""))) "no accent is allowed: the app's default applies")
  (is (equal '((:bad-visibility "visibility")) (codes (editor 'p:persona-visibility :everyone))))
  (is (equal '((:bad-owner "owner")) (codes (editor 'p:persona-owner :nobody))))
  (is (every (lambda (f) (eq :blocking (p:finding-severity f)))
             (p:validate-persona (editor 'p:persona-id "" 'p:persona-name "")))))

;;; --- files on disk ------------------------------------------------------------------------

(defmacro with-fresh-directory ((dir) &body body)
  "BODY with DIR bound to a new directory whose name no earlier run used."
  `(let ((,dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "persona-tests-~A-~36R/"
                                         (get-universal-time) (random (expt 2 64) (make-random-state t)))
                                 (uiop:temporary-directory)))))
     (ensure-directories-exist ,dir)
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t :if-does-not-exist :ignore))))

(defun write-file (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :external-format :utf-8 :if-exists :supersede)
    (write-string text out)))

(test a-directory-of-definitions-is-loaded-and-checked
  (with-fresh-directory (dir)
    (write-file (merge-pathnames "personas/editor.persona" dir) +editor+)
    (write-file (merge-pathnames "personas/scout.persona" dir)
                (uiop:frob-substrings +editor+ '("id: editor") "id: scout"))
    (let ((personas (p:load-persona-directory dir)))
      (is (equal '("editor" "scout") (mapcar #'p:persona-id personas))))
    (write-file (merge-pathnames "personas/bad.persona" dir)
                (uiop:frob-substrings +editor+ '("id: editor") "id: two words"))
    (handler-case (progn (p:load-persona-directory dir) (fail "a bad file was loaded"))
      (p:persona-invalid (c)
        (is (equal "two words" (p:persona-invalid-id c)))
        (is (equal '(:bad-id) (mapcar #'p:finding-code (p:persona-invalid-findings c))))))))

;;; --- the store and the library -----------------------------------------------------------------

(test the-memory-store-keeps-copies
  (let ((s (p:make-memory-persona-store))
        (e (editor)))
    (p:persona-put s e)
    (setf (p:persona-name e) "Changed")
    (is (equal "Vera Lind" (p:persona-name (p:persona-get s "editor"))))
    (is (equal '("editor") (mapcar #'p:persona-id (p:persona-list s))))
    (is-true (p:persona-delete s "editor"))
    (is (null (p:persona-get s "editor")))
    (is-false (p:persona-delete s "editor"))))

(defun library (&rest shipped)
  (p:make-library :shipped (or shipped (list (editor)))))

(test an-edit-replaces-the-shipped-definition-and-reverts
  (let* ((lib (library))
         (shipped-version (p:persona-version (p:resolve-persona lib "editor"))))
    (is (eq :shipped (p:persona-origin (p:resolve-persona lib "editor"))))
    (is (equal '(() :not-edited) (multiple-value-list (p:persona-diff lib "editor"))))
    (p:edit-persona lib (editor 'p:persona-name "Vera"))
    (let ((r (p:resolve-persona lib "editor")))
      (is (eq :edited (p:persona-origin r)))
      (is (equal "Vera" (p:persona-name r)))
      (is (equal shipped-version (p:persona-base-version r))))
    (multiple-value-bind (diff status) (p:persona-diff lib "editor")
      (is (eq :unchanged status) "the shipped definition is the one the edit was copied from")
      (is (equal '((:name "Vera" "Vera Lind")) diff)))
    (is (equal '("editor") (mapcar #'p:persona-id (p:list-personas lib))) "the edit stands in for it")
    (is (equal "Vera Lind" (p:persona-name (p:persona-revert lib "editor"))))
    (is (eq :shipped (p:persona-origin (p:resolve-persona lib "editor"))) "reverted")))

(test a-shipped-definition-that-changed-or-went-away-is-reported
  (let* ((store (p:make-memory-persona-store))
         (lib (p:make-library :shipped (list (editor)) :store store)))
    (p:edit-persona lib (editor 'p:persona-name "Vera"))
    ;; A later release changes the shipped definition.
    (let ((next (p:make-library :shipped (list (editor 'p:persona-title '(("en" . "Copy editor"))))
                                :store store)))
      (is (eq :changed (nth-value 1 (p:persona-diff next "editor")))))
    ;; A later release stops shipping it: the edit keeps working, and revert has nothing to go to.
    (let ((gone (p:make-library :shipped '() :store store)))
      (is (equal "Vera" (p:persona-name (p:resolve-persona gone "editor"))))
      (is (eq :not-shipped (nth-value 1 (p:persona-diff gone "editor"))))
      (is (equal '("editor") (mapcar #'p:persona-id (p:list-personas gone))))
      (signals p:no-shipped-definition (p:persona-revert gone "editor")))))

(test an-authored-persona-gets-an-id-no-shipped-definition-can-have
  (let* ((lib (library))
         (a (p:author-persona lib (editor 'p:persona-name "Mine"))))
    (is (eq :authored (p:persona-origin a)))
    (is (not (equal "editor" (p:persona-id a))) "the id it came with is replaced")
    (is (eql 0 (search "p-" (p:persona-id a))))
    (is (null (p:validate-persona a)) "the generated id passes the id rule")
    (is (equal (list "editor" (p:persona-id a)) (mapcar #'p:persona-id (p:list-personas lib))))
    (signals p:no-shipped-definition (p:persona-diff lib (p:persona-id a)))
    (signals p:no-shipped-definition (p:persona-revert lib (p:persona-id a)))
    (signals error (p:delete-persona lib "editor") "a shipped persona is reverted, not deleted")
    (is-true (p:delete-persona lib (p:persona-id a)))
    (is (null (p:resolve-persona lib (p:persona-id a))))))

(test only-a-shipped-persona-can-be-edited-and-only-a-valid-one-saved
  (let ((lib (library)))
    (signals p:no-shipped-definition (p:edit-persona lib (editor 'p:persona-id "other")))
    (signals p:persona-invalid (p:edit-persona lib (editor 'p:persona-accent "red")))
    (signals p:persona-invalid (p:author-persona lib (editor 'p:persona-role '())))
    (is (null (p:persona-list (p:library-store lib))) "nothing invalid was stored")))

;;; --- choosing one ------------------------------------------------------------------------------

(defun staff ()
  (library (editor)
           (editor 'p:persona-id "auditor" 'p:persona-name "Ada"
                   'p:persona-visibility :operator 'p:persona-icon "shield"
                   'p:persona-accent "")))

(test select-persona-takes-the-first-scope-that-exists-and-is-visible
  (let ((lib (staff)))
    (is (equal "editor" (p:persona-id (p:select-persona lib '(nil "missing" "editor" "auditor")))))
    (is (equal "editor" (p:persona-id (p:select-persona lib '("auditor" "editor"))))
        "a user does not get an operator's persona, even when it is named first")
    (is (equal "auditor" (p:persona-id (p:select-persona lib '("auditor" "editor") :caller :operator))))
    (is (null (p:select-persona lib '("missing" nil))))))

(test persona-choices-gives-the-pane-what-it-agreed-on
  (let* ((lib (staff))
         (user (p:persona-choices lib :locale "ru"))
         (operator (p:persona-choices lib :caller :operator :default-accent "#112233")))
    (is (equal '("editor") (mapcar (lambda (c) (getf c :id)) user))
        "an operator's persona never appears to a user")
    (is (equal '("editor" "auditor") (mapcar (lambda (c) (getf c :id)) operator)))
    (let ((e (first user)))
      (is (equal "Редактор" (getf e :title)) "the title in the locale asked for")
      (is (equal "Reads a draft and says what to cut." (getf e :summary)) "falls back to the default")
      (is (equal "#3366cc" (getf e :accent)))
      (is (equal "VL" (getf e :initials)))
      (is (not (member :icon e)) "exactly one of :icon and :initials")
      (is (= 64 (length (getf e :version)))))
    (let ((a (second operator)))
      (is (equal "shield" (getf a :icon)))
      (is (not (member :initials a)))
      (is (equal "#112233" (getf a :accent)) "a persona with no accent gets the app's default"))
    (dolist (c operator)
      (is (every (lambda (ch) (or (alphanumericp ch) (member ch '(#\_ #\-)))) (getf c :id))))
    (signals error (p:persona-choices lib :default-accent "grey"))))
