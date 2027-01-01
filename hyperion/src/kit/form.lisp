;;;; form.lisp --- labelled form fields, and reading them back (#1547)
;;;;
;;;; Each function writes one field: a label, the control, an optional help text, and the
;;;; problems the server found with the value. The control's aria-describedby names the help and
;;;; the problems, and aria-invalid is set when one of them is an error, so a screen reader says
;;;; what a sighted reader sees beside the field.
;;;;
;;;; No field needs script. A field for a text in several languages shows the default language,
;;;; and every other one in a <details>, which the keyboard opens already; a colour's picker is
;;;; hidden with CSS while "use the default" is ticked. So the fields work before htmx has
;;;; loaded, and after any swap, with nothing to install.
;;;;
;;;; A list of lines is a <textarea> with one item on each line, which is what the FORM- readers
;;;; at the end split again. Browsers post line ends as CR LF; the readers give back LF.

(cl:defpackage #:hyperion/kit/form
  (:use #:cl)
  (:local-nicknames (#:spin #:spinneret)
                    (#:http #:hyperion/http))
  (:documentation
   "Form fields (TEXT-FIELD, TEXT-AREA, LINES-FIELD, SELECT-FIELD, CHECKBOX-GROUP, COLOUR-FIELD,
    LOCALE-FIELDS), and reading them from a posted body (FORM-TEXT, FORM-LINES, FORM-COLOUR,
    FORM-LOCALES).")
  (:export #:text-field #:text-area #:lines-field #:select-field #:checkbox-group #:colour-field
           #:locale-fields #:*problem-labels*
           #:form-text #:form-lines #:form-colour #:form-locales))

(in-package #:hyperion/kit/form)

(defparameter *problem-labels* '(:error "Error" :warning "Warning")
  "The word before a problem's text, by severity, so that the severity does not depend on colour. An app
binds its own plist, such as a translation.")

(defun %id (name)
  "An element id for the field NAME, such as \"hy-field-title-ru\" for \"title[ru]\"."
  (format nil "hy-field-~A"
          (string-right-trim "-" (substitute-if-not #\- (lambda (c) (or (alphanumericp c) (find c "-_"))) name))))

(defun %check-problems (problems)
  (dolist (p problems problems)
    (unless (and (consp p) (getf *problem-labels* (first p)) (stringp (second p)) (null (cddr p)))
      (error "A problem is (:ERROR TEXT) or (:WARNING TEXT), not ~S." p))))

(defun %notes (id help problems)
  "Write the help text and the problems of the field whose control is ID."
  (spin:with-html
    ;; Not a <p>: Spinneret leaves out </p>, and a browser would put a checkbox that follows inside it.
    (when help (:div :id (format nil "~A-help" id) :class "hy-field-help" help))
    (when problems
      (:ul :id (format nil "~A-problems" id) :class "hy-field-problems"
        (loop for (severity text) in problems
              do (spin:with-html
                   (:li :class (if (eq severity :error) "hy-problem is-error" "hy-problem is-warning")
                     (:strong (format nil "~A: " (getf *problem-labels* severity)))
                     text)))))))

(defun %described (id help problems)
  "The attributes that tie the control ID to its notes."
  (append (when (or help problems)
            (list :aria-describedby
                  (format nil "~{~A~^ ~}" (append (when problems (list (format nil "~A-problems" id)))
                                                  (when help (list (format nil "~A-help" id)))))))
          (when (find :error problems :key #'first) (list :aria-invalid "true"))))

(defun %field (id label help problems control)
  "Write a field: LABEL for the control with ID, which CONTROL writes, given its attributes."
  (%check-problems problems)
  (spin:with-html
    (:div :class "hy-field"
      (:label :class "hy-field-label" :for id label)
      (funcall control (%described id help problems))
      (%notes id help problems))))

(defun %group (id label help problems contents)
  "Write a group of controls named LABEL, which CONTENTS writes."
  (%check-problems problems)
  (spin:with-html
    (:fieldset :id id :class "hy-field hy-field-group" :attrs (%described id help problems)
      (:legend :class "hy-field-label" label)
      (%notes id help problems)
      (funcall contents))))

(defun %write-textarea (id name text rows lang readonly attributes)
  ;; An HTML parser drops a line break right after <textarea>, so one is always written: without it a
  ;; text that begins with a blank line would lose it. The text is written as it is, escaped, because
  ;; Spinneret would otherwise fill long lines, and the line breaks it adds would be posted back.
  (spin:with-html
    (:textarea :id id :name name :class "textarea" :rows rows :lang lang :dir "auto" :readonly readonly
               :attrs attributes
      (:raw (format nil "~%~A" (spin:escape-string text))))))

(defun text-field (name label value &key (id (%id name)) help problems required readonly max-length
                                      placeholder lang)
  "Write a one-line text field named NAME into SPINNERET:*HTML*, holding VALUE, a string. HELP is a
sentence under it. PROBLEMS is a list of (:ERROR TEXT) and (:WARNING TEXT), shown under it. LANG is
the language of its text."
  (%field id label help problems
          (lambda (attributes)
            (spin:with-html
              (:input :type "text" :id id :name name :value value :class "input" :required required
                      :readonly readonly :maxlength max-length :placeholder placeholder :lang lang
                      :dir "auto" :attrs attributes)))))

(defun text-area (name label value &key (id (%id name)) help problems readonly (rows 4) lang)
  "Write a field for a text of several lines, as TEXT-FIELD writes one for a single line. The text is
posted back as it was written here. Read it with FORM-TEXT."
  (%field id label help problems
          (lambda (attributes) (%write-textarea id name value rows lang readonly attributes))))

(defun lines-field (name label items &key (id (%id name)) help problems readonly (rows 4) lang)
  "Write a field for ITEMS, a list of strings with no line breaks, as a text area with one item on each
line. Read it with FORM-LINES."
  (when (find-if (lambda (item) (find-if (lambda (c) (find c '(#\Newline #\Return))) item)) items)
    (error "An item of ~S has a line break in it, so it would be read back as two." name))
  (text-area name label (format nil "~{~A~^~%~}" items)
             :id id :help help :problems problems :readonly readonly :rows rows :lang lang))

(defun %check-options (options)
  (dolist (o options)
    (unless (and (consp o) (stringp (first o)) (stringp (second o)) (null (cddr o)))
      (error "An option is (VALUE TEXT), two strings, not ~S." o))))

(defun select-field (name label options &key selected (id (%id name)) help problems disabled)
  "Write a <select> named NAME with OPTIONS, a list of (VALUE TEXT), of which the one whose value is
SELECTED is chosen. Signals when SELECTED is given and is not one of them, since the browser would
then show and post the first one instead."
  (%check-options options)
  (when (and selected (not (find selected options :key #'first :test #'string=)))
    (error "~S is not one of ~S's options." selected name))
  (%field id label help problems
          (lambda (attributes)
            (spin:with-html
              ;; Bulma styles a <select> by the element around it.
              (:div :class "select"
                (:select :id id :name name :disabled disabled :attrs attributes
                  (loop for (value text) in options
                        do (spin:with-html
                             (:option :value value :selected (equal value selected) text)))))))))

(defun checkbox-group (name label options &key checked (id (%id name)) help problems disabled)
  "Write a group of checkboxes that all post as NAME, one for each of OPTIONS, a list of (VALUE TEXT).
Those whose value is in CHECKED are ticked. Read the ticked ones with HTTP:FORM-PARAMS. A browser
posts nothing for a group with none ticked, and nothing for a DISABLED one. A value in CHECKED that is
not in OPTIONS has no checkbox, so an app that wants to keep it, or to show it as a problem, adds it to
OPTIONS."
  (%check-options options)
  (%group id label help problems
          (lambda ()
            (loop for (value text) in options
                  do (spin:with-html
                       (:label :class "hy-check"
                         (:input :type "checkbox" :name name :value value :disabled disabled
                                 :checked (and (member value checked :test #'string=) t))
                         (:span text)))))))

(defun %colour-p (text)
  (and (= 7 (length text)) (char= #\# (char text 0))
       (loop for i from 1 below 7 always (find (char text i) "0123456789abcdefABCDEF"))))

(defun %none-name (name) (format nil "~A-none" name))

(defun colour-field (name label value &key (none-label "Use the default colour") (fallback "#5b6573")
                                        (id (%id name)) help problems disabled)
  "Write a field for a colour, VALUE: \"#rrggbb\", or \"\" for none, or a text that is not a colour, which
counts as none. A browser's colour picker always has a colour, so none is a checkbox, labelled
NONE-LABEL. While it is ticked kit.css hides the picker, which starts at FALLBACK. Read the field with
FORM-COLOUR."
  (unless (%colour-p fallback) (error "FALLBACK must be #rrggbb, not ~S." fallback))
  (let ((colour-p (%colour-p value)))
    (%group id label help problems
            (lambda ()
              (spin:with-html
                (:div :class "hy-colour"
                  (:input :type "checkbox" :id (format nil "~A-none" id) :class "hy-colour-none"
                          :name (%none-name name) :value "1" :checked (not colour-p) :disabled disabled)
                  (:label :for (format nil "~A-none" id) none-label)
                  (:input :type "color" :class "hy-colour-picker" :name name :aria-label label
                          :value (if colour-p (string-downcase value) fallback) :disabled disabled)))))))

(defun %locale-name (name locale) (format nil "~A[~A]" name locale))

(defun locale-fields (name label values locales &key default (kind :area) help problems readonly (rows 4)
                                                  (empty-label "empty") (id (%id name)))
  "Write a field for a text in several languages. LOCALES is a list of (LOCALE TEXT), each locale's tag
and its name for the reader. VALUES is an alist from locale to its value: a string, or with KIND :LINES
a list of strings. KIND is :AREA, :LINES, or :TEXT for a single line.

The locale DEFAULT, or else the first, is shown. Each other one is in a <details> named by TEXT, with
EMPTY-LABEL beside it when it has no value, and open when it has a problem. PROBLEMS is an alist from
locale to a list of problems. Each control posts as \"NAME[LOCALE]\"; read them all with FORM-LOCALES."
  (let ((default (or default (first (first locales)))))
    (%check-options locales)
    (unless (find default locales :key #'first :test #'string=)
      (error "The default locale ~S is not one of ~S." default (mapcar #'first locales)))
    (dolist (entry (append values problems))
      (unless (find (car entry) locales :key #'first :test #'string=)
        (error "~S has a value or a problem for the locale ~S, which is not one of ~S, so it would not be shown."
               name (car entry) (mapcar #'first locales))))
    (flet ((of (locale alist) (cdr (assoc locale alist :test #'string=)))
           (control (locale text value problems)
             (let ((name (%locale-name name locale)))
               (ecase kind
                 (:area (text-area name text (or value "") :problems problems :rows rows :lang locale
                                                           :readonly readonly))
                 (:lines (lines-field name text value :problems problems :rows rows :lang locale
                                                      :readonly readonly))
                 (:text (text-field name text (or value "") :problems problems :lang locale
                                                            :readonly readonly))))))
      (%group id label help '()
              (lambda ()
                (control default (second (find default locales :key #'first :test #'string=))
                         (of default values) (of default problems))
                (loop for (locale text) in locales
                      for value = (of locale values)
                      unless (string= locale default)
                        do (spin:with-html
                             (:details :class "hy-locale" :open (and (of locale problems) t)
                               (:summary text
                                 (when (or (null value) (equal value ""))
                                   (:span :class "hy-locale-empty" (format nil " (~A)" empty-label))))
                               (control locale text value (of locale problems))))))))))

;;; --- reading ------------------------------------------------------------------------

(defun %unify-lines (text)
  "TEXT with each CR LF, and each CR alone, as LF."
  (with-output-to-string (out)
    (loop with n = (length text)
          for i from 0 below n
          for c = (char text i)
          do (cond ((char/= c #\Return) (write-char c out))
                   ((and (< (1+ i) n) (char= (char text (1+ i)) #\Newline)))
                   (t (write-char #\Newline out))))))

(defun form-text (body name)
  "The text posted as NAME in BODY, a urlencoded string, with LF line ends, or NIL when it was not
posted."
  (let ((text (http:form-param body name)))
    (and text (%unify-lines text))))

(defun form-lines (body name)
  "The items of a LINES-FIELD posted as NAME in BODY: each line without the spaces around it, leaving
out the empty ones. NIL when it is empty or was not posted."
  (loop for line in (uiop:split-string (or (form-text body name) "") :separator '(#\Newline))
        for item = (string-trim '(#\Space #\Tab) line)
        unless (string= item "") collect item))

(defun form-colour (body name)
  "The colour of a COLOUR-FIELD posted as NAME in BODY: \"#rrggbb\" in lower case, or \"\" when none was
chosen. NIL when what was posted is not a colour, or nothing was."
  (if (http:form-param body (%none-name name))
      ""
      (let ((text (http:form-param body name)))
        (and text (%colour-p text) (string-downcase text)))))

(defun form-locales (body name locales &key (kind :area))
  "The values of a LOCALE-FIELDS posted as NAME in BODY, as an alist from locale to its value, for each of
LOCALES, a list of tags, that has one. KIND is as in LOCALE-FIELDS. A locale whose text is blank is left
out, and one that is not in LOCALES is not read."
  (loop for locale in locales
        for posted = (%locale-name name locale)
        for value = (if (eq kind :lines)
                        (form-lines body posted)
                        (let ((text (form-text body posted)))
                          (and text (string/= "" (string-trim '(#\Space #\Tab #\Newline) text)) text)))
        when value collect (cons locale value)))
