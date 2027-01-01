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
  (:documentation "Signalled when a definition, a persona's or a team's, with a blocking finding is
loaded or saved."))

(defun %keyword-text (value)
  (if (keywordp value) (string-downcase (symbol-name value)) (princ-to-string value)))

;;; A TEAM is a set of personas an app offers together (#1547). Its members are named by id, so a
;;; member's local edit applies in the team too, and the team's version covers its own file only.

(defstruct (team (:copier copy-team))
  "A team of personas. TITLE, SUMMARY and BRIEF are per locale, as a persona's are. MEMBERS is a list of
persona ids, and LEAD the id of the member a conversation starts with, or \"\" for the first. BRIEF is what
every member is told besides its own instructions. ORIGIN and BASE-VERSION are as a persona's."
  (id "" :type string)
  (format "1" :type string)
  (locale "en" :type string)
  (name "" :type string)
  (title '() :type list)
  (summary '() :type list)
  (accent "" :type string)
  (icon "" :type string)
  (members '() :type list)
  (lead "" :type string)
  (brief '() :type list)
  (origin :shipped)
  (base-version nil))

(defun %locale-entries (default &rest entries)
  "The locales for %WRITABLE-FINDINGS: DEFAULT, the definition's own, and ENTRIES, lists of (FIELD . LOCALES).
None when the default one is missing, which has a finding of its own."
  (unless (string= default "") (cons (list "locale" default) (apply #'append entries))))

(defun %writable-findings (&key lines names bodies per-locale)
  "The findings for the values the file format cannot hold. Each argument is a list of (FIELD . VALUES):
LINES are the values with one line in the file, NAMES the lists separated by commas, BODIES the sections'
texts, and PER-LOCALE the locales each field has a text in."
  (flet ((check (function entries)
           (let ((fields (loop for (field . values) in entries
                               append (make-list (length values) :initial-element field)))
                 (values (loop for (nil . values) in entries append values)))
             (funcall function
                      (boundary:check-elements fields 'string :function 'validate-persona :argument "fields")
                      (boundary:check-elements values 'string :function 'validate-persona :argument "values")))))
    (append (check #'core:check-lines lines) (check #'core:check-names names)
            (check #'core:check-bodies bodies) (check #'core:check-locales per-locale))))

(defun %per-locale-entries (definition fields)
  "For %WRITABLE-FINDINGS: for each (FIELD . READER) of FIELDS, the locales and the values of DEFINITION's
text, as two lists of (FIELD . THINGS)."
  (loop for (field . reader) in fields
        for texts = (funcall reader definition)
        collect (cons field (mapcar #'car texts)) into locales
        collect (cons field (mapcar #'cdr texts)) into values
        finally (return (values locales values))))

(defun validate-persona (persona)
  "PERSONA's findings, as a list of FINDING, empty when there are none. Besides what a definition must
have, they cover each value its file could not hold: :LINE-BREAK, :BAD-NAME, :SECTION-LINE, :BAD-LOCALE and
:REPEATED-LOCALE. Such a value would read back as something else, for example a name with a line break in
it as a name and another field."
  (let ((default (persona-locale persona)))
    (mapcar #'%finding
            (append
             (core:check-structure (persona-format persona) (persona-id persona) default
                                   (persona-name persona)
                                   (or (localized (persona-title persona) default default) "")
                                   (or (localized (persona-summary persona) default default) "")
                                   (persona-accent persona)
                                   (or (localized (persona-role persona) default default) "")
                                   (%keyword-text (persona-visibility persona))
                                   (%keyword-text (persona-owner persona)))
             (multiple-value-bind (head-locales heads)
                 (%per-locale-entries persona '(("title" . persona-title) ("summary" . persona-summary)))
               (multiple-value-bind (text-locales texts)
                   (%per-locale-entries persona '(("role" . persona-role) ("expertise" . persona-expertise)
                                                  ("tone" . persona-tone) ("brief" . persona-brief)))
                 (multiple-value-bind (list-locales lists)
                     (%per-locale-entries persona '(("must-not" . persona-must-not) ("samples" . persona-samples)))
                   (let ((names (list (cons "means" (persona-means persona))
                                      (cons "corpora" (persona-corpora persona))))
                         (items (loop for (field . items) in lists
                                      collect (cons field (%tidy-items (apply #'append items))))))
                     (%writable-findings
                      :lines (append (list (list "name" (persona-name persona)) (list "icon" (persona-icon persona))
                                           (list "model" (persona-model persona)))
                                     heads names items)
                      :names names
                      :bodies (append texts items)
                      :per-locale (%locale-entries default head-locales text-locales
                                          list-locales))))))))))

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

(defun %texts (alist)
  "ALIST, a part per locale, as the texts an agent is given, without the blank ones."
  (loop for (locale . value) in alist
        for text = (%part-text value)
        unless (string= "" text) collect (cons locale text)))

(defun persona-instructions (persona &key locale team)
  "What PERSONA tells the agent built from it, as one string: its role, expertise, tone, what it must
not do, and its brief, each under a heading. A part missing in LOCALE, by default the persona's own, is
taken from the persona's default locale, and a part it does not have is left out. With TEAM, a TEAM the
persona is working in, the team's brief comes first.

An app builds the agent's system prompt from its own rules, a blank line and this. The rules are not in
it, and come first."
  (let* ((default (persona-locale persona))
         (locale (or locale default))
         (team-brief (and team (localized (%texts (team-brief team)) locale (team-locale team)))))
    (flet ((part (heading text) (format nil "## ~A~%~A" heading text)))
      (format nil "~{~A~^~%~%~}"
              (append (when team-brief (list (part "Your team" team-brief)))
                      (loop for (heading . reader) in +parts+
                            for text = (localized (%texts (funcall reader persona)) locale default)
                            when text collect (part heading text)))))))

(defun %locales (persona)
  "Every locale PERSONA has text in, the default one first."
  (let ((locales (list (persona-locale persona))))
    (dolist (reader '(persona-title persona-summary persona-role persona-expertise persona-tone
                      persona-must-not persona-brief persona-samples)
                    (nreverse locales))
      (loop for (locale) in (%texts (funcall reader persona))
            do (pushnew locale locales :test #'string=)))))

(defun %length-findings (personas rules budget count-tokens &key team)
  "The finding for the longest instructions one of PERSONAS has in any locale, working in TEAM when it is
given, when they are too long."
  (let ((longest nil) (tokens -1))
    (dolist (persona personas)
      (dolist (locale (union (%locales persona)
                             (and team (mapcar #'car (%texts (team-brief team))))
                             :test #'string=))
        (let* ((text (format nil "~@[~A~%~%~]~A" rules
                             (persona-instructions persona :locale locale :team team)))
               (n (funcall (or count-tokens #'prompt:estimate-tokens) text)))
          (when (> n tokens) (setf tokens n longest locale)))))
    (when longest
      (core:check-length tokens budget (null count-tokens) longest))))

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
           (when budget (%length-findings (list persona) rules budget count-tokens)))))))))

(defun validate-team (team)
  "TEAM's findings, as VALIDATE-PERSONA gives a persona's: :NO-MEMBERS, :REPEATED-MEMBER,
:TEAM-LEAD-NOT-MEMBER, and the codes a persona's header and its brief can have."
  (let ((default (team-locale team)))
    (mapcar #'%finding
            (append
             (core:check-team-structure (team-format team) (team-id team) default (team-name team)
                                        (or (localized (team-title team) default default) "")
                                        (or (localized (team-summary team) default default) "")
                                        (team-accent team)
                                        (boundary:check-elements (team-members team) 'string
                                                                 :function 'validate-team :argument "members")
                                        (team-lead team))
             (multiple-value-bind (head-locales heads)
                 (%per-locale-entries team '(("title" . team-title) ("summary" . team-summary)))
               (multiple-value-bind (brief-locales briefs) (%per-locale-entries team '(("brief" . team-brief)))
                 (let ((names (list (cons "members" (team-members team)))))
                   (%writable-findings
                    :lines (append (list (list "name" (team-name team)) (list "icon" (team-icon team)))
                                   heads names)
                    :names names
                    :bodies briefs
                    :per-locale (%locale-entries default head-locales brief-locales)))))))))

(defun check-team (team personas &key rules budget count-tokens)
  "TEAM's findings before it is saved: VALIDATE-TEAM's, then :TEAM-MEMBER-MISSING for each member that is
not among PERSONAS, such as LIST-PERSONAS returns, and :TOO-LONG as in CHECK-PERSONA, for the member
whose instructions, with the team's brief and RULES, are the longest."
  (check-type budget (or null (integer 1)))
  (append (validate-team team)
          (mapcar #'%finding
                  (append (core:check-members (team-members team) (mapcar #'persona-id personas))
                          (when budget
                            (%length-findings (remove-if-not (lambda (p) (member (persona-id p) (team-members team)
                                                                                 :test #'string=))
                                                             personas)
                                              rules budget count-tokens :team team))))))

(defun %check-team (team personas)
  "TEAM, or a PERSONA-INVALID error when it has a blocking finding or a member not among PERSONAS."
  (let ((blocking (remove :advisory (check-team team personas) :key #'finding-severity)))
    (when blocking (error 'persona-invalid :id (team-id team) :findings blocking))
    team))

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
(defparameter +team-header-keys+
  '("format" "id" "locale" "name" "title" "summary" "accent" "icon" "members" "lead"))
(defparameter +section-names+ '("role" "expertise" "tone" "must-not" "brief" "samples"))

(defun %join-lines (items)
  (format nil "~{~A~^~%~}" items))

(defun %tidy-items (items)
  "ITEMS as the file holds them: without spaces and tabs at either end, and without blank ones."
  (remove "" (mapcar (lambda (i) (string-trim '(#\Space #\Tab) i)) items) :test #'string=))

(defun %items-text (items)
  (%join-lines (%tidy-items items)))

(defun %list-text (items)
  (format nil "~{~A~^, ~}" (%tidy-items items)))

(defun %canonical-text (default header sections)
  "The canonical text of a definition whose default locale is DEFAULT. HEADER is a list of (KEY LOCALE
VALUE) and SECTIONS one of (NAME LOCALE BODY)."
  (flet ((strings (key list name)
           (boundary:check-elements (mapcar key list) 'string
                                    :function 'core:canonical-text :argument name)))
    (core:canonical-text default
                         (strings #'first header "hkeys") (strings #'second header "hlocales")
                         (strings #'third header "hvalues")
                         (strings #'first sections "snames") (strings #'second sections "slocales")
                         (strings #'third sections "sbodies"))))

(defun %per-locale (name alist &optional (text #'identity))
  (loop for (locale . value) in alist collect (list name locale (funcall text value))))

(defun persona-text (persona)
  "PERSONA's definition as canonical text: the form a shipped file is written in and the text its
version is taken over. See the commentary of praxeon/persona/core for the rules."
  (%canonical-text
   (persona-locale persona)
   (append (list (list "format" "" (persona-format persona))
                 (list "id" "" (persona-id persona))
                 (list "locale" "" (persona-locale persona))
                 (list "name" "" (persona-name persona)))
           (%per-locale "title" (persona-title persona))
           (%per-locale "summary" (persona-summary persona))
           (list (list "accent" "" (persona-accent persona))
                 (list "icon" "" (persona-icon persona))
                 (list "visibility" "" (%keyword-text (persona-visibility persona)))
                 (list "owner" "" (%keyword-text (persona-owner persona)))
                 (list "model" "" (persona-model persona))
                 (list "means" "" (%list-text (persona-means persona)))
                 (list "corpora" "" (%list-text (persona-corpora persona)))))
   (append (%per-locale "role" (persona-role persona))
           (%per-locale "expertise" (persona-expertise persona))
           (%per-locale "tone" (persona-tone persona))
           (%per-locale "must-not" (persona-must-not persona) #'%items-text)
           (%per-locale "brief" (persona-brief persona))
           (%per-locale "samples" (persona-samples persona) #'%items-text))))

(defun team-text (team)
  "TEAM's definition as canonical text, as PERSONA-TEXT is a persona's."
  (%canonical-text
   (team-locale team)
   (append (list (list "format" "" (team-format team))
                 (list "id" "" (team-id team))
                 (list "locale" "" (team-locale team))
                 (list "name" "" (team-name team)))
           (%per-locale "title" (team-title team))
           (%per-locale "summary" (team-summary team))
           (list (list "accent" "" (team-accent team))
                 (list "icon" "" (team-icon team))
                 (list "members" "" (%list-text (team-members team)))
                 (list "lead" "" (team-lead team))))
   (%per-locale "brief" (team-brief team))))

(defun %digest (text)
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (sb-ext:string-to-octets text :external-format :utf-8))))

(defun persona-version (persona)
  "The SHA-256 of PERSONA-TEXT, as 64 lowercase hex digits."
  (%digest (persona-text persona)))

(defun team-version (team)
  "The SHA-256 of TEAM-TEXT. It covers the team's own definition, and not its members'."
  (%digest (team-text team)))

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
  (%tidy-items (%split-lines body)))

(defun %read-definition (text source header-keys section-names)
  "The header and the sections of TEXT, a definition file's contents, each as a list of (NAME LOCALE
TEXT), in the file's order, where the default locale is NIL. The names allowed are HEADER-KEYS and
SECTION-NAMES. Signals PERSONA-FILE-INVALID as PARSE-PERSONA says."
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
                   (unless (member key header-keys :test #'string=)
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
                        (unless (member name section-names :test #'string=)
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
    (values (nreverse header) (nreverse sections))))

(defun %field (header key)
  "The value of KEY without a locale in HEADER, or \"\"."
  (or (third (find-if (lambda (h) (and (string= (first h) key) (null (second h)))) header)) ""))

(defun %localised-entries (entries name default &optional (read #'identity))
  "The alist from locale to value of NAME in ENTRIES, a header or the sections."
  (loop for (n locale text) in entries
        when (string= n name) collect (cons (or locale default) (funcall read text))))

(defun parse-persona (text &key source)
  "The persona defined by TEXT, a definition file's contents, without validating it. Signals
PERSONA-FILE-INVALID, naming SOURCE and the line, for an unknown or repeated field or section,
a header line with no colon, or text outside a section. Use LOAD-PERSONA-FILE to validate too."
  (multiple-value-bind (header sections) (%read-definition text source +header-keys+ +section-names+)
    (let ((default (%field header "locale")))
      (flet ((choice (key default allowed)
               (let ((value (%field header key)))
                 ;; A field that is there and empty is refused; one that is absent has its default.
                 (%keyword-value (if (find key header :key #'first :test #'string=) value default)
                                 allowed key source nil)))
             (section (name &optional (read #'core:normalize-text))
               (%localised-entries sections name default read)))
        (make-persona :id (%field header "id") :format (%field header "format") :locale default
                      :name (%field header "name")
                      :title (%localised-entries header "title" default)
                      :summary (%localised-entries header "summary" default)
                      :accent (%field header "accent") :icon (%field header "icon")
                      :model (%field header "model")
                      :means (%split-list (%field header "means"))
                      :corpora (%split-list (%field header "corpora"))
                      :visibility (choice "visibility" "user" '(:user :operator))
                      :owner (choice "owner" "system" '(:system :user))
                      :role (section "role") :expertise (section "expertise") :tone (section "tone")
                      :must-not (section "must-not" #'%items) :brief (section "brief")
                      :samples (section "samples" #'%items))))))

(defun parse-team (text &key source)
  "The team defined by TEXT, a team file's contents, without validating it. The file is a persona's
with other fields: `members', the members' ids separated by commas, and `lead'. Its one section is
`brief'. Signals PERSONA-FILE-INVALID as PARSE-PERSONA does."
  (multiple-value-bind (header sections) (%read-definition text source +team-header-keys+ '("brief"))
    (let ((default (%field header "locale")))
      (make-team :id (%field header "id") :format (%field header "format") :locale default
                 :name (%field header "name")
                 :title (%localised-entries header "title" default)
                 :summary (%localised-entries header "summary" default)
                 :accent (%field header "accent") :icon (%field header "icon")
                 :members (%split-list (%field header "members"))
                 :lead (%field header "lead")
                 :brief (%localised-entries sections "brief" default #'core:normalize-text)))))

(defun %file-text (path)
  (with-open-file (in path :external-format :utf-8)
    (let* ((buffer (make-string (file-length in)))
           (n (read-sequence buffer in)))
      (subseq buffer 0 n))))

(defun load-persona-file (path)
  "The shipped persona defined in the file at PATH. Signals PERSONA-FILE-INVALID when it is not a
definition file and PERSONA-INVALID when it has a blocking finding."
  (%check (parse-persona (%file-text path) :source (namestring path))))

(defun load-team-file (path personas)
  "The team defined in the file at PATH, whose members must be among PERSONAS. Signals as
LOAD-PERSONA-FILE does."
  (%check-team (parse-team (%file-text path) :source (namestring path)) personas))

(defun %load-each (load directory wildcard id kind)
  "What LOAD makes of each file in DIRECTORY that WILDCARD matches, sorted by ID and with distinct ones."
  (let ((all (sort (mapcar load (directory (merge-pathnames wildcard (uiop:ensure-directory-pathname directory))))
                   #'string< :key id)))
    (loop for (a b) on all
          when (and b (string= (funcall id a) (funcall id b)))
            do (error "praxeon/persona: two files in ~A define the ~A ~S" directory kind (funcall id a)))
    all))

(defun load-persona-directory (directory)
  "The shipped personas in DIRECTORY's personas/*.persona files, sorted by id, and as a second value the
teams in its teams/*.team files, for MAKE-LIBRARY's :TEAMS. Signals when two files define the same id, or
when a team names a persona the directory does not define."
  (let ((personas (%load-each #'load-persona-file directory "personas/*.persona" #'persona-id "persona")))
    (values personas
            (%load-each (lambda (path) (load-team-file path personas)) directory "teams/*.team"
                        #'team-id "team"))))

;;; --- stores ----------------------------------------------------------------------------
;;;
;;; A store holds one kind of definition, personas or teams, and an app that has both has two. The
;;; functions below read either kind, so one store class serves both.

(defgeneric definition-id (definition)
  (:documentation "The id of DEFINITION, a persona or a team.")
  (:method ((d persona)) (persona-id d))
  (:method ((d team)) (team-id d)))
(defgeneric definition-text (definition)
  (:documentation "The canonical text of DEFINITION: PERSONA-TEXT's or TEAM-TEXT's.")
  (:method ((d persona)) (persona-text d))
  (:method ((d team)) (team-text d)))
(defgeneric definition-origin (definition)
  (:documentation "Where DEFINITION came from: :SHIPPED, :EDITED or :AUTHORED.")
  (:method ((d persona)) (persona-origin d))
  (:method ((d team)) (team-origin d)))
(defgeneric definition-base-version (definition)
  (:documentation "For an edited DEFINITION, the version of the shipped one it was copied from, or NIL.")
  (:method ((d persona)) (persona-base-version d))
  (:method ((d team)) (team-base-version d)))

(defgeneric persona-get (store id)
  (:documentation "The local definition stored under ID in STORE, or NIL."))
(defgeneric persona-put (store persona)
  (:documentation "Store PERSONA, or a team in a store of teams, under its id, replacing any definition
stored there; return it."))
(defgeneric persona-list (store)
  (:documentation "Every local definition in STORE, sorted by id."))
(defgeneric persona-delete (store id)
  (:documentation "Remove the definition stored under ID; return T if there was one."))

(defclass persona-store () ()
  (:documentation "Where an app keeps its local definitions, edited and authored: of personas, or, in a
second store, of teams. An app implements the four generic functions for its own storage, or uses the
memory store here or a database store from praxeon/persona-db."))

(defclass memory-persona-store (persona-store)
  ((table :initform (make-hash-table :test #'equal) :reader %table)
   (lock :initform (bt:make-lock "praxeon/persona memory store") :reader %lock))
  (:documentation "A PERSONA-STORE in memory, safe to use from several threads. It keeps copies,
so changing a persona after storing it does not change what is stored."))

(defun make-memory-persona-store ()
  (make-instance 'memory-persona-store))

(defmethod persona-get ((store memory-persona-store) id)
  (bt:with-lock-held ((%lock store))
    (let ((d (gethash id (%table store)))) (and d (copy-structure d)))))

(defmethod persona-put ((store memory-persona-store) persona)
  (bt:with-lock-held ((%lock store))
    (setf (gethash (definition-id persona) (%table store)) (copy-structure persona)))
  persona)

(defmethod persona-list ((store memory-persona-store))
  (bt:with-lock-held ((%lock store))
    (sort (loop for d being the hash-values of (%table store) collect (copy-structure d))
          #'string< :key #'definition-id)))

(defmethod persona-delete ((store memory-persona-store) id)
  (bt:with-lock-held ((%lock store))
    (remhash id (%table store))))

(defun new-persona-id ()
  "An id for an authored persona: \"p-\" and 128 random bits as hex, so it matches [A-Za-z0-9_-]
and can never be the id of a definition an app ships."
  (concatenate 'string "p-" (string-downcase (rnd:random-hex 128))))

(defun new-team-id ()
  "An id for an authored team: \"t-\" and 128 random bits as hex, as NEW-PERSONA-ID's."
  (concatenate 'string "t-" (string-downcase (rnd:random-hex 128))))

;;; --- the library -----------------------------------------------------------------------

(defstruct (library (:constructor %make-library (shipped store teams team-store)))
  "An app's personas: SHIPPED, its shipped definitions, STORE, where local ones are kept, TEAMS, its
shipped teams, and TEAM-STORE, where local teams are kept."
  (shipped '() :type list)
  store
  (teams '() :type list)
  team-store)

(defun make-library (&key shipped (store (make-memory-persona-store)) teams
                       (team-store (make-memory-persona-store)))
  "A library of SHIPPED, a list of shipped personas such as LOAD-PERSONA-DIRECTORY returns, STORE,
TEAMS, its second value, and TEAM-STORE, a store of its own for local teams. Each definition is validated, and a team's members must be among SHIPPED. The ids
of the personas must be distinct, and those of the teams."
  (let ((ids (make-hash-table :test #'equal)))
    (dolist (p shipped)
      (%check p)
      (when (gethash (persona-id p) ids)
        (error "praxeon/persona: two shipped personas have the id ~S" (persona-id p)))
      (setf (gethash (persona-id p) ids) t)))
  (%make-library (mapcar (lambda (p) (let ((c (copy-persona p))) (setf (persona-origin c) :shipped) c))
                         shipped)
                 store
                 (loop for (team . rest) on teams
                       when (find (team-id team) rest :key #'team-id :test #'string=)
                         do (error "praxeon/persona: two teams have the id ~S" (team-id team))
                       collect (let ((c (copy-team (%check-team team shipped))))
                                 (setf (team-origin c) :shipped)
                                 c))
                 team-store))

(define-condition no-shipped-definition (error)
  ((id :initarg :id :reader no-shipped-definition-id)
   (reason :initarg :reason :reader %reason))
  (:report (lambda (c stream)
             (format stream "praxeon/persona: ~S ~A" (no-shipped-definition-id c) (%reason c))))
  (:documentation "Signalled by an operation that needs a shipped definition behind a persona
or a team, such as PERSONA-DIFF and TEAM-REVERT, when there is none."))

(defun %find (id definitions)
  (find id definitions :key #'definition-id :test #'string=))

(defun %resolve (id shipped store)
  "The definition that applies for ID: the one in STORE, or else the one in SHIPPED, or NIL."
  (or (persona-get store id)
      (let ((d (%find id shipped))) (and d (copy-structure d)))))

(defun %list (shipped store)
  "Every definition as it resolves: the SHIPPED ones in their order, then STORE's others by id."
  (let ((local (persona-list store)))
    (append (mapcar (lambda (d) (or (%find (definition-id d) local) (copy-structure d))) shipped)
            (remove-if (lambda (d) (%find (definition-id d) shipped)) local))))

(defun resolve-persona (library id)
  "The definition that applies for ID: its local definition when the store has one, edited or
authored, otherwise the shipped one, or NIL."
  (%resolve id (library-shipped library) (library-store library)))

(defun list-personas (library)
  "Every persona in LIBRARY as it resolves: the shipped ones, each replaced by its local edit
when there is one, in shipped order, then the store's other definitions by id. An edit whose
shipped definition is no longer shipped is among the latter, and keeps working."
  (%list (library-shipped library) (library-store library)))

(defun resolve-team (library id)
  "The team that applies for ID, as RESOLVE-PERSONA gives a persona, or NIL."
  (%resolve id (library-teams library) (library-team-store library)))

(defun list-teams (library)
  "Every team in LIBRARY as it resolves, in LIST-PERSONAS's order."
  (%list (library-teams library) (library-team-store library)))

(defun %team-personas (library id)
  "The definitions that apply for the members of LIBRARY's team ID, the lead first and the others in the
team's order. A member that has been deleted is left out."
  (let* ((team (or (resolve-team library id) (error "praxeon/persona: there is no team ~S" id)))
         (lead (team-lead team)))
    (loop for member in (if (string= lead "")
                            (team-members team)
                            (cons lead (remove lead (team-members team) :test #'string=)))
          for persona = (resolve-persona library member)
          when persona collect persona)))

(defun %shipped-or-lose (id shipped)
  (or (%find id shipped)
      (error 'no-shipped-definition :id id :reason "is not shipped, so it cannot be edited; author a new one instead")))

(defun edit-persona (library persona)
  "Store PERSONA as the local edit of the shipped definition with its id, recording the shipped
version it was copied from. Signals NO-SHIPPED-DEFINITION when nothing is shipped under that id,
and PERSONA-INVALID when PERSONA has a blocking finding. Returns the stored persona."
  (let ((shipped (%shipped-or-lose (persona-id persona) (library-shipped library)))
        (p (copy-persona (%check persona))))
    (setf (persona-origin p) :edited
          (persona-base-version p) (persona-version shipped))
    (persona-put (library-store library) p)))

(defun author-persona (library persona)
  "Store PERSONA as a new authored definition, under an id the library generates, whatever id
PERSONA has. Signals PERSONA-INVALID when it has a blocking finding. Returns the stored persona."
  (let ((p (copy-persona persona)))
    (setf (persona-id p) (new-persona-id)
          (persona-origin p) :authored
          (persona-base-version p) nil)
    (persona-put (library-store library) (%check p))))

(defun %local-or-lose (id store)
  (or (persona-get store id)
      (error "praxeon/persona: there is no local definition ~S to update" id)))

(defun update-persona (library persona)
  "Store PERSONA in place of the local definition with its id, which keeps its origin and the version it was
copied from: for a change to an authored persona, or to an edit of one that is no longer shipped. Signals an
error when there is no local definition with that id, and PERSONA-INVALID when PERSONA has a blocking
finding. Returns the stored persona."
  (let ((old (%local-or-lose (persona-id persona) (library-store library)))
        (p (copy-persona (%check persona))))
    (setf (persona-origin p) (persona-origin old)
          (persona-base-version p) (persona-base-version old))
    (persona-put (library-store library) p)))

(defun update-team (library team)
  "Store TEAM in place of the local team with its id, as UPDATE-PERSONA does a persona."
  (let ((old (%local-or-lose (team-id team) (library-team-store library)))
        (c (copy-team (%check-team team (list-personas library)))))
    (setf (team-origin c) (team-origin old)
          (team-base-version c) (team-base-version old))
    (persona-put (library-team-store library) c)))

(defun edit-team (library team)
  "Store TEAM as the local edit of the shipped team with its id, as EDIT-PERSONA does a persona. Its
members may be any of LIBRARY's personas, authored ones too: PERSONA-INVALID when one does not exist."
  (let ((shipped (%shipped-or-lose (team-id team) (library-teams library)))
        (c (copy-team (%check-team team (list-personas library)))))
    (setf (team-origin c) :edited
          (team-base-version c) (team-version shipped))
    (persona-put (library-team-store library) c)))

(defun author-team (library team)
  "Store TEAM as a new authored team, under an id the library generates, as AUTHOR-PERSONA does a
persona. Its members may be any of LIBRARY's personas."
  (let ((c (copy-team team)))
    (setf (team-id c) (new-team-id)
          (team-origin c) :authored
          (team-base-version c) nil)
    (persona-put (library-team-store library) (%check-team c (list-personas library)))))

(defparameter +compared-fields+
  `((:name . ,#'persona-name) (:title . ,#'persona-title) (:summary . ,#'persona-summary)
    (:accent . ,#'persona-accent) (:icon . ,#'persona-icon) (:visibility . ,#'persona-visibility)
    (:owner . ,#'persona-owner) (:model . ,#'persona-model) (:means . ,#'persona-means)
    (:corpora . ,#'persona-corpora) (:role . ,#'persona-role) (:expertise . ,#'persona-expertise)
    (:tone . ,#'persona-tone) (:must-not . ,#'persona-must-not) (:brief . ,#'persona-brief)
    (:samples . ,#'persona-samples) (:locale . ,#'persona-locale)))

(defparameter +compared-team-fields+
  `((:name . ,#'team-name) (:title . ,#'team-title) (:summary . ,#'team-summary)
    (:accent . ,#'team-accent) (:icon . ,#'team-icon) (:members . ,#'team-members)
    (:lead . ,#'team-lead) (:brief . ,#'team-brief) (:locale . ,#'team-locale)))

(defun %authored-p (definition)
  (and definition (eq (definition-origin definition) :authored)))

(defun %diff (id shipped store fields)
  (let ((local (persona-get store id))
        (shipped (%find id shipped)))
    (cond
      ((%authored-p local)
       (error 'no-shipped-definition :id id :reason "was authored locally, so there is no shipped definition to compare it with"))
      ((null local) (values '() :not-edited))
      ((null shipped) (values '() :not-shipped))
      (t (values (loop for (field . reader) in fields
                       for a = (funcall reader local)
                       for b = (funcall reader shipped)
                       unless (equal a b) collect (list field a b))
                 (if (string= (%digest (definition-text shipped)) (or (definition-base-version local) ""))
                     :unchanged
                     :changed))))))

(defun %revert (id shipped store)
  (let ((local (persona-get store id))
        (shipped (%find id shipped)))
    (cond
      ((%authored-p local)
       (error 'no-shipped-definition :id id :reason "was authored locally, so there is nothing to revert to; delete it instead"))
      ((null shipped)
       (error 'no-shipped-definition :id id :reason "is no longer shipped, so there is nothing to revert to"))
      (t (when local (persona-delete store id))
         (copy-structure shipped)))))

(defun persona-diff (library id)
  "Compare ID's local edit with the definition shipped now. Returns (values DIFFERENCES STATUS):
DIFFERENCES is a list of (FIELD EDITED SHIPPED) for each field that differs, and STATUS is
:UNCHANGED when the shipped definition is still the one the edit was copied from, :CHANGED when
it has changed since, :NOT-SHIPPED when it is no longer shipped, and :NOT-EDITED when ID has no
local edit. Signals NO-SHIPPED-DEFINITION for an authored persona."
  (%diff id (library-shipped library) (library-store library) +compared-fields+))

(defun team-diff (library id)
  "Compare the local edit of the team ID with the team shipped now, as PERSONA-DIFF does a persona's."
  (%diff id (library-teams library) (library-team-store library) +compared-team-fields+))

(defun persona-revert (library id)
  "Delete ID's local edit, so the shipped definition applies again, and return that definition.
Signals NO-SHIPPED-DEFINITION when ID is authored or is no longer shipped."
  (%revert id (library-shipped library) (library-store library)))

(defun team-revert (library id)
  "Delete the local edit of the team ID, as PERSONA-REVERT does a persona's, and return the shipped team."
  (%revert id (library-teams library) (library-team-store library)))

(defun delete-persona (library id)
  "Delete the authored persona ID. Signals an error for a shipped or edited one, which is
reverted rather than deleted. A team that has it as a member keeps its id, which CHECK-TEAM then reports.
Returns T."
  (let ((store (library-store library)))
    (unless (%authored-p (persona-get store id))
      (error "praxeon/persona: ~S is not an authored persona; a shipped one is reverted with PERSONA-REVERT" id))
    (persona-delete store id)))

(defun delete-team (library id)
  "Delete the authored team ID, and not its members. Signals an error for a shipped or edited one, which
is reverted with TEAM-REVERT. Returns T."
  (let ((store (library-team-store library)))
    (unless (%authored-p (persona-get store id))
      (error "praxeon/persona: ~S is not an authored team; a shipped one is reverted with TEAM-REVERT" id))
    (persona-delete store id)))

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

(defun persona-choices (library &key locale (caller :user) (default-accent "#5b6573") team)
  "The personas CALLER may see, for a picker, as one plist each, in LIST-PERSONAS's order, or with TEAM, a
team's id, that team's members only, the lead first. A team of personas the caller may not see gives NIL.
  :ID       the id, which matches [A-Za-z0-9_-] and does not change when the persona is renamed;
  :VERSION  the version;
  :NAME     the name;
  :TITLE, :SUMMARY  in LOCALE, falling back to the persona's default locale;
  :ACCENT   a #rrggbb string: the persona's, or DEFAULT-ACCENT when it has none;
  and exactly one of :ICON, the persona's icon name, or :INITIALS, up to two characters from its
  name. CALLER is :USER, the default, or :OPERATOR; a user never sees an operator's persona."
  (unless (core:accent-ok? default-accent)
    (error "praxeon/persona: the default accent ~S is not #rrggbb" default-accent))
  (loop for p in (if team (%team-personas library team) (list-personas library))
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
