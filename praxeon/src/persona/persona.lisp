;;;; persona/persona.lisp --- the persona record, its file, its version, and where local
;;;; definitions are kept (#1547, ADR-0004).
;;;;
;;;; A PERSONA is a definition an agent is built from. An app ships definitions as text files and
;;;; may let its users and operators edit them or write their own, which are kept in a
;;;; PERSONA-STORE. A LIBRARY holds both and resolves an id to the definition that applies.
;;;;
;;;; THE FILE. A `key: value' header, a blank line, then sections, each starting with a line
;;;; `--- name' or `--- name [locale]'. A per-locale header field is written `key[locale]:'.
;;;;
;;;;   format: 1
;;;;   id: editor
;;;;   locale: en
;;;;   name: Vera
;;;;   title: Editor
;;;;   title[ru]: Редактор
;;;;   summary: Reads a draft and says what to cut.
;;;;   accent: #3366cc
;;;;   visibility: user
;;;;   owner: system
;;;;   means: search, read-document
;;;;
;;;;   --- role
;;;;   You edit drafts for clarity.
;;;;
;;;;   --- must-not
;;;;   Rewrite the user's sentences.
;;;;   Invent quotations.
;;;;
;;;; THE FILE IS NEVER READ WITH THE LISP READER. A definition can be written by a user, so it is
;;;; split into lines and each line into a key and a value. Nothing in it is evaluated or interned.
;;;;
;;;; THE VERSION is the SHA-256 of the definition's canonical text (PERSONA-TEXT, built by
;;;; PRAXEON/PERSONA/CORE:CANONICAL-TEXT), as lowercase hex. It identifies content and
;;;; authenticates nothing: anyone can compute it for any text.

(in-package #:praxeon/persona)

;;; --- the record ----------------------------------------------------------------------

(defstruct (persona (:copier copy-persona))
  "A persona definition. Fields marked per locale hold an alist from locale tag to value; the
entry for LOCALE, the definition's default locale, is the one every other locale falls back to.

ORIGIN is :SHIPPED for a definition an app ships as a file, :EDITED for a local copy of a shipped
definition, which also records BASE-VERSION, the version it was copied from, and :AUTHORED for one
written locally. They are not part of the definition's text or its version."
  (id "" :type string)
  (format "1" :type string)
  (locale "en" :type string)
  (name "" :type string)                 ; a person's name, not translated
  (title '() :type list)                 ; per locale
  (summary '() :type list)               ; per locale
  (accent "" :type string)               ; #rrggbb, or "" for the app's default
  (icon "" :type string)                 ; an icon name, or "" for initials from the name
  (visibility :user)                     ; :user or :operator
  (owner :system)                        ; :system or :user
  (model "" :type string)                ; "" for the user's choice, then the platform default
  (means '() :type list)                 ; an allowlist of means names
  (corpora '() :type list)               ; an allowlist of corpus names
  (role '() :type list)                  ; per locale: what it is for
  (expertise '() :type list)             ; per locale
  (tone '() :type list)                  ; per locale
  (must-not '() :type list)              ; per locale: a list of strings each
  (brief '() :type list)                 ; per locale: further instructions
  (samples '() :type list)               ; per locale: a list of prompts each
  (origin :shipped)
  (base-version nil))

(defun localized (alist locale default-locale)
  "ALIST's value for LOCALE, or for DEFAULT-LOCALE when LOCALE has none, or NIL."
  (or (cdr (assoc locale alist :test #'string=))
      (cdr (assoc default-locale alist :test #'string=))))

;;; --- findings ------------------------------------------------------------------------

(defstruct (finding (:constructor %make-finding (severity code field message)))
  "Something wrong with a definition. SEVERITY is :BLOCKING, which stops it from loading or being
saved, or :ADVISORY. CODE is a keyword such as :BAD-ID, FIELD the field's name and MESSAGE a
sentence for the person editing it."
  severity code field message)

(defun %finding (f)
  (%make-finding (if (core:finding-blocking? f) :blocking :advisory)
                 (intern (string-upcase (core:finding-code f)) :keyword)
                 (core:finding-field f)
                 (core:finding-message f)))

(define-condition persona-invalid (error)
  ((id :initarg :id :reader persona-invalid-id)
   (findings :initarg :findings :reader persona-invalid-findings))
  (:report (lambda (c stream)
             (format stream "praxeon/persona: the definition ~S is not valid: ~{~A (~A)~^; ~}"
                     (persona-invalid-id c)
                     (loop for f in (persona-invalid-findings c)
                           collect (finding-message f) collect (finding-field f)))))
  (:documentation "Signalled when a definition with a blocking finding is loaded or saved."))

(defun %keyword-text (value)
  (if (keywordp value) (string-downcase (symbol-name value)) (princ-to-string value)))

(defun validate-persona (persona)
  "PERSONA's findings, as a list of FINDING, empty when there are none."
  (let ((default (persona-locale persona)))
    (mapcar #'%finding
            (core:check-structure (persona-format persona) (persona-id persona) default
                                  (persona-name persona)
                                  (or (localized (persona-title persona) default default) "")
                                  (or (localized (persona-summary persona) default default) "")
                                  (persona-accent persona)
                                  (or (localized (persona-role persona) default default) "")
                                  (%keyword-text (persona-visibility persona))
                                  (%keyword-text (persona-owner persona))))))

;;; --- the quality checks -----------------------------------------------------------------

(defparameter +parts+
  '(("Role" . persona-role) ("Expertise" . persona-expertise) ("Tone" . persona-tone)
    ("What you must not do" . persona-must-not) ("Further instructions" . persona-brief))
  "The parts of a definition an agent is told, in order, each with its heading.")

(defun %part-text (value)
  "VALUE, a part's text or its list of items, as an agent is given it: \"\" when there is nothing in it."
  (if (listp value)
      (format nil "~{- ~A~^~%~}" (remove "" value :key #'core:normalize-text :test #'string=))
      (core:normalize-text value)))

(defun persona-instructions (persona &key locale)
  "What PERSONA tells the agent built from it, as one string: its role, expertise, tone, what it must
not do, and its brief, each under a heading. A part missing in LOCALE, by default the persona's own, is
taken from the persona's default locale, and a part it does not have is left out. The app's rules are not
in it: they come first in the agent's system prompt."
  (let* ((default (persona-locale persona)) (locale (or locale default)))
    (format nil "~{~A~^~%~%~}"
            (loop for (heading . reader) in +parts+
                  for texts = (loop for (l . value) in (funcall reader persona)
                                    for text = (%part-text value)
                                    unless (string= "" text) collect (cons l text))
                  for text = (localized texts locale default)
                  when text
                    collect (format nil "## ~A~%~A" heading text)))))

(defun %locales (persona)
  "Every locale PERSONA has text in, the default one first."
  (let ((locales (list (persona-locale persona))))
    (dolist (reader '(persona-title persona-summary persona-role persona-expertise persona-tone
                      persona-must-not persona-brief persona-samples)
                    (nreverse locales))
      (loop for (locale . value) in (funcall reader persona)
            unless (string= "" (%part-text value)) do (pushnew locale locales :test #'string=)))))

(defun %length-findings (persona rules budget count-tokens)
  "The finding for the longest of PERSONA's locales, when it is too long."
  (let ((longest nil) (tokens -1))
    (dolist (locale (%locales persona))
      (let* ((text (format nil "~@[~A~%~%~]~A" rules (persona-instructions persona :locale locale)))
             (n (funcall (or count-tokens #'prompt:estimate-tokens) text)))
        (when (> n tokens) (setf tokens n longest locale))))
    (core:check-length tokens budget (null count-tokens) longest)))

(defun check-persona (persona &key (means nil means-p) (corpora nil corpora-p) excluded-means others
                                rules budget count-tokens)
  "PERSONA's findings before it is saved: VALIDATE-PERSONA's, then those of the quality checks. A
:BLOCKING finding should stop the save and an :ADVISORY one should be shown. EDIT-PERSONA and
AUTHOR-PERSONA refuse only VALIDATE-PERSONA's, because the rest depend on what the app passes here:

  MEANS, CORPORA    the names the app offers. A name in the persona's allowlist that is not among them is
                    :MEANS-NOT-OFFERED or :CORPUS-NOT-OFFERED. Without the argument that is not checked.
  EXCLUDED-MEANS    the means the app's rules let no persona use: :MEANS-EXCLUDED-BY-RULES.
  OTHERS            the app's personas, such as LIST-PERSONAS returns. One with another id and the same
                    name is :DUPLICATE-NAME, advisory.
  BUDGET            the most tokens that RULES, the app's rules, and the persona's instructions may take
                    together: :TOO-LONG, advisory from four fifths of it. COUNT-TOKENS is a function from
                    a string to its number of tokens; without it they are estimated.

The checks that need nothing from the app are all advisory: :EMPTY-MUST-NOT, :NO-SAMPLES, and :LOCALE-GAP
for a locale that has some of the persona's text and not its role."
  (check-type budget (or null (integer 1)))
  (let ((default (persona-locale persona)))
    (flet ((strings (list name)
             (boundary:check-elements list 'string :function 'check-persona :argument name)))
      (let ((wanted (strings (persona-means persona) "persona-means")))
        (append
         (validate-persona persona)
         (mapcar
          #'%finding
          (append
           (core:check-text (%join-lines (localized (persona-must-not persona) default default))
                            (%join-lines (localized (persona-samples persona) default default))
                            (strings (%locales persona) "locales")
                            ;; A default locale without a role is VALIDATE-PERSONA's to report.
                            (strings (cons default (loop for (l . role) in (persona-role persona)
                                                         unless (string= "" (core:normalize-text role))
                                                           collect l))
                                     "role-locales"))
           (when means-p
             (core:check-offered "means-not-offered" "means" "tool" wanted (strings means "means")))
           (core:check-excluded wanted (strings excluded-means "excluded-means"))
           (when corpora-p
             (core:check-offered "corpus-not-offered" "corpora" "collection of documents"
                                 (strings (persona-corpora persona) "persona-corpora")
                                 (strings corpora "corpora")))
           (core:check-name (persona-name persona)
                            (strings (loop for p in others
                                           unless (string= (persona-id p) (persona-id persona))
                                             collect (persona-name p))
                                     "others"))
           (when budget (%length-findings persona rules budget count-tokens)))))))))

(defun %check (persona)
  "PERSONA, or a PERSONA-INVALID error when it has a blocking finding."
  (let ((blocking (remove :advisory (validate-persona persona) :key #'finding-severity)))
    (when blocking
      (error 'persona-invalid :id (persona-id persona) :findings blocking))
    persona))

;;; --- the text and the version --------------------------------------------------------

(defparameter +per-locale-header+ '("title" "summary"))
(defparameter +header-keys+
  '("format" "id" "locale" "name" "title" "summary" "accent" "icon" "visibility" "owner"
    "model" "means" "corpora"))
(defparameter +section-names+ '("role" "expertise" "tone" "must-not" "brief" "samples"))

(defun %join-lines (items)
  (format nil "~{~A~^~%~}" items))

(defun %list-text (items)
  (format nil "~{~A~^, ~}" items))

(defun persona-text (persona)
  "PERSONA's definition as canonical text: the form a shipped file is written in and the text its
version is taken over. See the commentary of praxeon/persona/core for the rules."
  (let ((hk '()) (hl '()) (hv '()) (sn '()) (sl '()) (sb '()))
    (flet ((header (key locale value) (push key hk) (push locale hl) (push value hv))
           (section (name locale body) (push name sn) (push locale sl) (push body sb)))
      (header "format" "" (persona-format persona))
      (header "id" "" (persona-id persona))
      (header "locale" "" (persona-locale persona))
      (header "name" "" (persona-name persona))
      (loop for (l . v) in (persona-title persona) do (header "title" l v))
      (loop for (l . v) in (persona-summary persona) do (header "summary" l v))
      (header "accent" "" (persona-accent persona))
      (header "icon" "" (persona-icon persona))
      (header "visibility" "" (%keyword-text (persona-visibility persona)))
      (header "owner" "" (%keyword-text (persona-owner persona)))
      (header "model" "" (persona-model persona))
      (header "means" "" (%list-text (persona-means persona)))
      (header "corpora" "" (%list-text (persona-corpora persona)))
      (loop for (name reader joiner) in `(("role" ,#'persona-role ,#'identity)
                                          ("expertise" ,#'persona-expertise ,#'identity)
                                          ("tone" ,#'persona-tone ,#'identity)
                                          ("must-not" ,#'persona-must-not ,#'%join-lines)
                                          ("brief" ,#'persona-brief ,#'identity)
                                          ("samples" ,#'persona-samples ,#'%join-lines))
            do (loop for (l . v) in (funcall reader persona)
                     do (section name l (funcall joiner v)))))
    (flet ((strings (list name)
             (boundary:check-elements (nreverse list) 'string
                                      :function 'core:canonical-text :argument name)))
      (core:canonical-text (persona-locale persona)
                           (strings hk "hkeys") (strings hl "hlocales") (strings hv "hvalues")
                           (strings sn "snames") (strings sl "slocales") (strings sb "sbodies")))))

(defun persona-version (persona)
  "The SHA-256 of PERSONA-TEXT, as 64 lowercase hex digits."
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (sb-ext:string-to-octets (persona-text persona)
                                                               :external-format :utf-8))))

;;; --- reading a file ------------------------------------------------------------------

(define-condition persona-file-invalid (error)
  ((source :initarg :source :initform nil :reader persona-file-invalid-source)
   (line :initarg :line :initform nil :reader persona-file-invalid-line)
   (field :initarg :field :initform nil :reader persona-file-invalid-field)
   (reason :initarg :reason :reader persona-file-invalid-reason))
  (:report (lambda (c stream)
             (format stream "praxeon/persona: ~@[~A, ~]~@[line ~D: ~]~@[~A: ~]~A"
                     (persona-file-invalid-source c) (persona-file-invalid-line c)
                     (persona-file-invalid-field c) (persona-file-invalid-reason c))))
  (:documentation "Signalled by PARSE-PERSONA for text that is not a definition file."))

(defun %split-lines (text)
  (let ((unified (core:normalize-text (if (stringp text) text ""))))
    ;; NORMALIZE-TEXT drops leading blank lines, which would move the header; that is harmless,
    ;; because a header line is never blank.
    (loop with start = 0
          for end = (position #\Newline unified :start start)
          collect (subseq unified start end)
          while end
          do (setf start (1+ end)))))

(defun %key-and-locale (key)
  "KEY as (values NAME LOCALE): \"title[ru]\" is \"title\" and \"ru\"; \"title\" has locale NIL."
  (let ((open (position #\[ key)))
    (if (and open (char= (char key (1- (length key))) #\]))
        (values (subseq key 0 open) (subseq key (1+ open) (1- (length key))))
        (values key nil))))

(defun %section-head (line)
  "For a line `--- name' or `--- name [locale]', (values NAME LOCALE-or-NIL); otherwise NIL."
  (when (and (>= (length line) 4) (string= "--- " line :end2 4))
    (let* ((rest (string-trim " " (subseq line 4)))
           (space (position #\Space rest)))
      (if (and space (char= #\[ (char rest (1+ space)))
               (char= #\] (char rest (1- (length rest)))))
          (values (subseq rest 0 space) (subseq rest (+ space 2) (1- (length rest))))
          (values rest nil)))))

(defun %keyword-value (value allowed field source line)
  (or (find value allowed :key #'%keyword-text :test #'string=)
      (error 'persona-file-invalid :source source :line line :field field
                                   :reason (format nil "~S is not one of ~{~A~^, ~}" value
                                                   (mapcar #'%keyword-text allowed)))))

(defun %split-list (value)
  (loop with start = 0
        for end = (position #\, value :start start)
        for item = (string-trim '(#\Space #\Tab) (subseq value start end))
        unless (string= item "") collect item
        while end
        do (setf start (1+ end))))

(defun %items (body)
  (remove "" (mapcar (lambda (l) (string-trim '(#\Space #\Tab) l)) (%split-lines body))
          :test #'string=))

(defun parse-persona (text &key source)
  "The persona defined by TEXT, a definition file's contents, without validating it. Signals
PERSONA-FILE-INVALID, naming SOURCE and the line, for an unknown or repeated field or section,
a header line with no colon, or text outside a section. Use LOAD-PERSONA-FILE to validate too."
  (let ((lines (%split-lines text))
        (header '()) (sections '()) (seen (make-hash-table :test #'equal))
        (n 0))
    (flet ((fail (line field reason)
             (error 'persona-file-invalid :source source :line line :field field :reason reason)))
      ;; The header: every line up to the first blank one.
      (loop while lines
            for line = (pop lines)
            do (incf n)
               (when (string= line "") (return))
               (let ((colon (position #\: line)))
                 (unless colon (fail n nil "a header line must be `key: value'"))
                 (multiple-value-bind (key locale)
                     (%key-and-locale (string-trim " " (subseq line 0 colon)))
                   (unless (member key +header-keys+ :test #'string=)
                     (fail n key "unknown field"))
                   (when (and locale (not (member key +per-locale-header+ :test #'string=)))
                     (fail n key "this field is not per locale"))
                   (when (gethash (cons key locale) seen)
                     (fail n key "the field appears twice"))
                   (setf (gethash (cons key locale) seen) t)
                   (push (list key locale (string-trim '(#\Space #\Tab) (subseq line (1+ colon))))
                         header))))
      ;; The sections.
      (let ((current nil) (body '()))
        (flet ((close-section ()
                 (when current
                   (push (list (first current) (second current) (%join-lines (nreverse body)))
                         sections))
                 (setf body '())))
          (loop while lines
                for line = (pop lines)
                do (incf n)
                   (multiple-value-bind (name locale) (%section-head line)
                     (cond
                       (name
                        (unless (member name +section-names+ :test #'string=)
                          (fail n name "unknown section"))
                        (when (gethash (list :section name locale) seen)
                          (fail n name "the section appears twice"))
                        (setf (gethash (list :section name locale) seen) t)
                        (close-section)
                        (setf current (list name locale)))
                       ((null current)
                        (unless (string= line "")
                          (fail n nil "text before the first section")))
                       (t (push line body)))))
          (close-section))))
    (let* ((get (lambda (key) (third (find-if (lambda (h) (and (string= (first h) key)
                                                                 (null (second h))))
                                                header))))
           (default (or (funcall get "locale") ""))
           (persona (make-persona :id (or (funcall get "id") "")
                                  :format (or (funcall get "format") "")
                                  :locale default
                                  :name (or (funcall get "name") "")
                                  :accent (or (funcall get "accent") "")
                                  :icon (or (funcall get "icon") "")
                                  :model (or (funcall get "model") "")
                                  :means (%split-list (or (funcall get "means") ""))
                                  :corpora (%split-list (or (funcall get "corpora") ""))
                                  :visibility (%keyword-value (or (funcall get "visibility") "user")
                                                              '(:user :operator) "visibility"
                                                              source nil)
                                  :owner (%keyword-value (or (funcall get "owner") "system")
                                                         '(:system :user) "owner" source nil))))
      (flet ((per-locale (key)
               (loop for (k l v) in (reverse header)
                     when (string= k key) collect (cons (or l default) v)))
             (section (name itemize)
               (loop for (s l b) in (reverse sections)
                     when (string= s name)
                       collect (cons (or l default)
                                     (if itemize (%items b) (core:normalize-text b))))))
        (setf (persona-title persona) (per-locale "title")
              (persona-summary persona) (per-locale "summary")
              (persona-role persona) (section "role" nil)
              (persona-expertise persona) (section "expertise" nil)
              (persona-tone persona) (section "tone" nil)
              (persona-must-not persona) (section "must-not" t)
              (persona-brief persona) (section "brief" nil)
              (persona-samples persona) (section "samples" t)))
      persona)))

(defun load-persona-file (path)
  "The shipped persona defined in the file at PATH. Signals PERSONA-FILE-INVALID when it is not a
definition file and PERSONA-INVALID when it has a blocking finding."
  (let ((text (with-open-file (in path :external-format :utf-8)
                (let* ((buffer (make-string (file-length in)))
                       (n (read-sequence buffer in)))
                  (subseq buffer 0 n)))))
    (%check (parse-persona text :source (namestring path)))))

(defun load-persona-directory (directory)
  "The shipped personas in DIRECTORY's personas/*.persona files, sorted by id. Signals when two
files define the same id."
  (let ((personas (sort (mapcar #'load-persona-file
                                (directory (merge-pathnames "personas/*.persona"
                                                            (uiop:ensure-directory-pathname directory))))
                        #'string< :key #'persona-id)))
    (loop for (a b) on personas
          when (and b (string= (persona-id a) (persona-id b)))
            do (error "praxeon/persona: two files in ~A define the persona ~S" directory (persona-id a)))
    personas))

;;; --- stores ----------------------------------------------------------------------------

(defgeneric persona-get (store id)
  (:documentation "The local definition stored under ID in STORE, or NIL."))
(defgeneric persona-put (store persona)
  (:documentation "Store PERSONA under its id, replacing any definition stored there; return it."))
(defgeneric persona-list (store)
  (:documentation "Every local definition in STORE, sorted by id."))
(defgeneric persona-delete (store id)
  (:documentation "Remove the definition stored under ID; return T if there was one."))

(defclass persona-store () ()
  (:documentation "Where an app keeps its local persona definitions, edited and authored. An app
implements the four generic functions for its own storage, or uses the memory store here or a
database store from praxeon/persona-db."))

(defclass memory-persona-store (persona-store)
  ((table :initform (make-hash-table :test #'equal) :reader %table)
   (lock :initform (bt:make-lock "praxeon/persona memory store") :reader %lock))
  (:documentation "A PERSONA-STORE in memory, safe to use from several threads. It keeps copies,
so changing a persona after storing it does not change what is stored."))

(defun make-memory-persona-store ()
  (make-instance 'memory-persona-store))

(defmethod persona-get ((store memory-persona-store) id)
  (bt:with-lock-held ((%lock store))
    (let ((p (gethash id (%table store)))) (and p (copy-persona p)))))

(defmethod persona-put ((store memory-persona-store) persona)
  (bt:with-lock-held ((%lock store))
    (setf (gethash (persona-id persona) (%table store)) (copy-persona persona)))
  persona)

(defmethod persona-list ((store memory-persona-store))
  (bt:with-lock-held ((%lock store))
    (sort (loop for p being the hash-values of (%table store) collect (copy-persona p))
          #'string< :key #'persona-id)))

(defmethod persona-delete ((store memory-persona-store) id)
  (bt:with-lock-held ((%lock store))
    (remhash id (%table store))))

(defun new-persona-id ()
  "An id for an authored persona: \"p-\" and 128 random bits as hex, so it matches [A-Za-z0-9_-]
and can never be the id of a definition an app ships."
  (concatenate 'string "p-" (string-downcase (rnd:random-hex 128))))

;;; --- the library -----------------------------------------------------------------------

(defstruct (library (:constructor %make-library (shipped store)))
  "An app's personas: SHIPPED, its shipped definitions, and STORE, where local ones are kept."
  (shipped '() :type list)
  store)

(defun make-library (&key shipped (store (make-memory-persona-store)))
  "A library of SHIPPED, a list of shipped personas such as LOAD-PERSONA-DIRECTORY returns, and
STORE. Each shipped persona is validated; their ids must be distinct."
  (let ((ids (make-hash-table :test #'equal)))
    (dolist (p shipped)
      (%check p)
      (when (gethash (persona-id p) ids)
        (error "praxeon/persona: two shipped personas have the id ~S" (persona-id p)))
      (setf (gethash (persona-id p) ids) t)))
  (%make-library (mapcar (lambda (p) (let ((c (copy-persona p))) (setf (persona-origin c) :shipped) c))
                         shipped)
                 store))

(defun %shipped (library id)
  (find id (library-shipped library) :key #'persona-id :test #'string=))

(define-condition no-shipped-definition (error)
  ((id :initarg :id :reader no-shipped-definition-id)
   (reason :initarg :reason :reader %reason))
  (:report (lambda (c stream)
             (format stream "praxeon/persona: ~S ~A" (no-shipped-definition-id c) (%reason c))))
  (:documentation "Signalled by an operation that needs a shipped definition behind a persona,
such as PERSONA-DIFF and PERSONA-REVERT, when there is none."))

(defun resolve-persona (library id)
  "The definition that applies for ID: its local definition when the store has one, edited or
authored, otherwise the shipped one, or NIL."
  (or (persona-get (library-store library) id)
      (let ((p (%shipped library id))) (and p (copy-persona p)))))

(defun list-personas (library)
  "Every persona in LIBRARY as it resolves: the shipped ones, each replaced by its local edit
when there is one, in shipped order, then the store's other definitions by id. An edit whose
shipped definition is no longer shipped is among the latter, and keeps working."
  (let ((local (persona-list (library-store library))))
    (append (mapcar (lambda (p)
                      (or (find (persona-id p) local :key #'persona-id :test #'string=)
                          (copy-persona p)))
                    (library-shipped library))
            (remove-if (lambda (p) (%shipped library (persona-id p))) local))))

(defun edit-persona (library persona)
  "Store PERSONA as the local edit of the shipped definition with its id, recording the shipped
version it was copied from. Signals NO-SHIPPED-DEFINITION when nothing is shipped under that id,
and PERSONA-INVALID when PERSONA has a blocking finding. Returns the stored persona."
  (let ((shipped (%shipped library (persona-id persona))))
    (unless shipped
      (error 'no-shipped-definition :id (persona-id persona)
                                    :reason "is not shipped, so it cannot be edited; author a persona instead"))
    (let ((p (copy-persona (%check persona))))
      (setf (persona-origin p) :edited
            (persona-base-version p) (persona-version shipped))
      (persona-put (library-store library) p))))

(defun author-persona (library persona)
  "Store PERSONA as a new authored definition, under an id the library generates, whatever id
PERSONA has. Signals PERSONA-INVALID when it has a blocking finding. Returns the stored persona."
  (let ((p (copy-persona persona)))
    (setf (persona-id p) (new-persona-id)
          (persona-origin p) :authored
          (persona-base-version p) nil)
    (persona-put (library-store library) (%check p))))

(defparameter +compared-fields+
  `((:name . ,#'persona-name) (:title . ,#'persona-title) (:summary . ,#'persona-summary)
    (:accent . ,#'persona-accent) (:icon . ,#'persona-icon) (:visibility . ,#'persona-visibility)
    (:owner . ,#'persona-owner) (:model . ,#'persona-model) (:means . ,#'persona-means)
    (:corpora . ,#'persona-corpora) (:role . ,#'persona-role) (:expertise . ,#'persona-expertise)
    (:tone . ,#'persona-tone) (:must-not . ,#'persona-must-not) (:brief . ,#'persona-brief)
    (:samples . ,#'persona-samples) (:locale . ,#'persona-locale)))

(defun persona-diff (library id)
  "Compare ID's local edit with the definition shipped now. Returns (values DIFFERENCES STATUS):
DIFFERENCES is a list of (FIELD EDITED SHIPPED) for each field that differs, and STATUS is
:UNCHANGED when the shipped definition is still the one the edit was copied from, :CHANGED when
it has changed since, :NOT-SHIPPED when it is no longer shipped, and :NOT-EDITED when ID has no
local edit. Signals NO-SHIPPED-DEFINITION for an authored persona."
  (let ((local (persona-get (library-store library) id))
        (shipped (%shipped library id)))
    (cond
      ((and local (eq (persona-origin local) :authored))
       (error 'no-shipped-definition :id id :reason "was authored locally, so there is no shipped definition to compare it with"))
      ((null local) (values '() :not-edited))
      ((null shipped) (values '() :not-shipped))
      (t (values (loop for (field . reader) in +compared-fields+
                       for a = (funcall reader local)
                       for b = (funcall reader shipped)
                       unless (equal a b) collect (list field a b))
                 (if (string= (persona-version shipped) (or (persona-base-version local) ""))
                     :unchanged
                     :changed))))))

(defun persona-revert (library id)
  "Delete ID's local edit, so the shipped definition applies again, and return that definition.
Signals NO-SHIPPED-DEFINITION when ID is authored or is no longer shipped."
  (let ((local (persona-get (library-store library) id))
        (shipped (%shipped library id)))
    (cond
      ((and local (eq (persona-origin local) :authored))
       (error 'no-shipped-definition :id id :reason "was authored locally, so there is nothing to revert to; delete it instead"))
      ((null shipped)
       (error 'no-shipped-definition :id id :reason "is no longer shipped, so there is nothing to revert to"))
      (t (when local (persona-delete (library-store library) id))
         (copy-persona shipped)))))

(defun delete-persona (library id)
  "Delete the authored persona ID. Signals an error for a shipped or edited one, which is
reverted rather than deleted. Returns T."
  (let ((local (persona-get (library-store library) id)))
    (unless (and local (eq (persona-origin local) :authored))
      (error "praxeon/persona: ~S is not an authored persona; a shipped one is reverted with PERSONA-REVERT" id))
    (persona-delete (library-store library) id)))

;;; --- choosing one ----------------------------------------------------------------------

(defun visible-p (persona caller)
  "Whether CALLER, :USER or :OPERATOR, may see PERSONA. An operator sees every persona; a user
sees only those whose visibility is :USER."
  (ecase caller
    (:operator t)
    (:user (eq (persona-visibility persona) :user))))

(defun select-persona (library scopes &key (caller :user))
  "The first persona named in SCOPES, a list of ids or NILs in the app's order (typically a
per-call override, the project's, the user's default, the built-in default), that exists in
LIBRARY and that CALLER may see; NIL when none does."
  (loop for id in scopes
        for p = (and id (resolve-persona library id))
        when (and p (visible-p p caller)) return p))

(defun %initials (name)
  "Up to two characters from NAME: the first letters of its first two words, upper-cased."
  (let ((words (remove "" (uiop:split-string (string-trim " " name) :separator " ") :test #'string=)))
    (string-upcase (coerce (mapcar (lambda (w) (char w 0)) (subseq words 0 (min 2 (length words))))
                           'string))))

(defun persona-choices (library &key locale (caller :user) (default-accent "#5b6573"))
  "The personas CALLER may see, for a picker, as one plist each, in LIST-PERSONAS's order:
  :ID       the id, which matches [A-Za-z0-9_-] and does not change when the persona is renamed;
  :VERSION  the version;
  :NAME     the name;
  :TITLE, :SUMMARY  in LOCALE, falling back to the persona's default locale;
  :ACCENT   a #rrggbb string: the persona's, or DEFAULT-ACCENT when it has none;
  and exactly one of :ICON, the persona's icon name, or :INITIALS, up to two characters from its
  name. CALLER is :USER, the default, or :OPERATOR; a user never sees an operator's persona."
  (unless (core:accent-ok? default-accent)
    (error "praxeon/persona: the default accent ~S is not #rrggbb" default-accent))
  (loop for p in (list-personas library)
        for default = (persona-locale p)
        for l = (or locale default)
        when (visible-p p caller)
          collect (append (list :id (persona-id p)
                                :version (persona-version p)
                                :name (persona-name p)
                                :title (localized (persona-title p) l default)
                                :summary (localized (persona-summary p) l default)
                                :accent (if (string= (persona-accent p) "")
                                            default-accent
                                            (persona-accent p)))
                          (if (string= (persona-icon p) "")
                              (list :initials (%initials (persona-name p)))
                              (list :icon (persona-icon p))))))
