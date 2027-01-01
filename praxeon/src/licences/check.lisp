;;;; check.lisp --- the licence and model-origin check for the offline service (#1464).
;;;;
;;;; praxeon/docs/licence-policy.md says what the service may ship, load and run beside it. This
;;;; file checks three things against it:
;;;;   - the components in a CycloneDX bill of materials (`cons sbom`, #1461), against a table of
;;;;     licences that someone read from each component's own licence file;
;;;;   - the models in a model manifest (#1458), against their origin records;
;;;;   - files that start programs, such as Dockerfiles, for a program the policy excludes.
;;;;
;;;; The rules are data, in a policy file, so that a ruling by the maintainer is an edit to that
;;;; file and not to this code. Each check returns a list of VIOLATIONs and prints nothing.

(cl:defpackage #:praxeon/licences
  (:use #:cl)
  (:local-nicknames (#:sexp #:aion/sexp)
                    (#:models #:praxeon/models)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:read-licence-policy #:read-component-table #:read-origin-record
           #:licence-policy #:licence-policy-allowed-licences #:licence-policy-excluded-names
           #:licence-policy-excluded-countries #:licence-policy-excluded-programs
           #:licence-policy-approved-usage-policies #:licence-policy-notice-licences
           #:licence-policy-exceptions #:component-source #:component-notices
           #:component-entry #:component-name #:component-group #:component-release
           #:component-spdx
           #:licence-file-invalid #:licence-file-invalid-path #:licence-file-invalid-detail
           #:violation #:violation-subject #:violation-rule
           #:licence-allowed-p #:excluded-name
           #:check-components #:check-models #:check-image-models #:check-programs #:report-violations))

(cl:in-package #:praxeon/licences)

;;; --- reading the files ------------------------------------------------------------------------

(define-condition licence-file-invalid (error)
  ((path :initarg :path :reader licence-file-invalid-path)
   (detail :initarg :detail :reader licence-file-invalid-detail))
  (:report (lambda (c s)
             (format s "~A is not a valid file for the licence check: ~A"
                     (licence-file-invalid-path c) (licence-file-invalid-detail c))))
  (:documentation "Signalled when the policy, the component table, an origin record or a bill of
materials cannot be read, or is not in the form this check reads. It is an error and not a
violation: a check that cannot read its rules has not passed anything."))

(defun %invalid (path fmt &rest args)
  (error 'licence-file-invalid :path (uiop:native-namestring path)
                               :detail (apply #'format nil fmt args)))

(defun %read-file (path head)
  "The one datum in the file at PATH, read as plain data. It must be a list whose first element is
the keyword HEAD. Returns the rest of the list."
  (let* ((text (handler-case
                   (with-open-file (in path :external-format :utf-8)
                     (let* ((buffer (make-string (1+ sexp:*max-input*)))
                            (count (read-sequence buffer in)))
                       (subseq buffer 0 count)))
                 (file-error (c) (%invalid path "it cannot be read: ~A" c))))
         (datum (handler-case (sexp:read-data text :intern-keywords :existing :comments :skip)
                  (sexp:unsafe-data (c) (%invalid path "it is not plain data: ~A" c)))))
    (unless (and (consp datum) (eq head (first datum)))
      (%invalid path "it is not a (~S ...) list" head))
    (rest datum)))

(defun %plist (path context plist fields required)
  "Check that PLIST is a property list whose keys are among FIELDS, each given once, and that every
key in REQUIRED is present. CONTEXT names the place in the file for the error."
  (unless (and (listp plist) (evenp (or (ignore-errors (list-length plist)) 1)))
    (%invalid path "~A is not a list of fields and values" context))
  (loop for (key) on plist by #'cddr
        do (cond ((sexp:unknown-keyword-p key)
                  (%invalid path "~A has an unknown field :~(~A~)" context
                            (sexp:unknown-keyword-name key)))
                 ((not (member key fields))
                  (%invalid path "~A has an unknown field ~S" context key))
                 ((/= 1 (loop for (k) on plist by #'cddr count (eq k key)))
                  (%invalid path "~A gives ~S more than once" context key))))
  (dolist (key required)
    (unless (loop for (k) on plist by #'cddr thereis (eq k key))
      (%invalid path "~A has no ~S" context key)))
  plist)

(defun %non-empty-string-p (x) (and (stringp x) (plusp (length x))))

(defun %strings (path context list)
  (unless (and (listp list) (every #'%non-empty-string-p list))
    (%invalid path "~A is not a list of strings" context))
  list)

(defun %hex-p (string)
  (and (stringp string) (= 64 (length string))
       (every (lambda (c) (find c "0123456789abcdef")) string)))

;;; --- the policy -------------------------------------------------------------------------------

(defstruct (licence-policy (:constructor %make-licence-policy) (:copier nil))
  "The rules, as the policy file states them. ALLOWED-LICENCES are SPDX identifiers.
NOTICE-LICENCES are allowed licences under which a component also needs its source location and
its notices recorded (the LLGPL, #1464). EXCEPTIONS are (NAME RELEASE LICENCE) lists: a component
the maintainer approved by name, at one release, under a licence that is otherwise not allowed.
EXCLUDED-NAMES are lists of lowercase words, each a name the policy excludes, such as (\"qwen\") or
(\"arctic\" \"embed\" \"v2\"). EXCLUDED-COUNTRIES are compared without regard to case.
EXCLUDED-PROGRAMS are lowercase program names. APPROVED-USAGE-POLICIES are (URL . SHA256) pairs."
  (allowed-licences '() :read-only t) (notice-licences '() :read-only t)
  (exceptions '() :read-only t) (excluded-names '() :read-only t)
  (excluded-countries '() :read-only t) (excluded-programs '() :read-only t)
  (approved-usage-policies '() :read-only t))

(defun %words (string)
  "STRING's words: its runs of letters and digits, lowercased. \"Arctic-Embed-L-v2.0\" gives
(\"arctic\" \"embed\" \"l\" \"v2\" \"0\")."
  (let ((words '()) (start nil))
    (loop for i from 0 to (length string)
          for c = (and (< i (length string)) (char string i))
          do (cond ((and c (alphanumericp c)) (unless start (setf start i)))
                   (start (push (string-downcase (subseq string start i)) words)
                          (setf start nil))))
    (nreverse words)))

(defun read-licence-policy (path)
  "Read the policy file at PATH and return a LICENCE-POLICY. The file is one list:
  (:licence-policy
   :allowed-licences (\"Apache-2.0\" ...)
   :notice-licences (\"LicenseRef-LLGPL\")
   :exceptions ((:name \"...\" :release \"...\" :licence \"...\" :reason \"...\"
                 :approved-by \"...\" :approved-on \"YYYY-MM-DD\") ...)
   :excluded-names (\"Qwen\" \"Arctic-Embed v2\" ...)
   :excluded-countries (\"China\" ...)
   :excluded-programs (\"ollama\" ...)
   :approved-usage-policies ((:url \"...\" :sha256 \"...\") ...))
An excluded name is matched as a run of whole words (EXCLUDED-NAME), so \"Yi\" matches
\"Yi-34B\" and not \"Yield\". Signals LICENCE-FILE-INVALID when the file is not in this form."
  (let* ((fields '(:allowed-licences :notice-licences :exceptions :excluded-names
                   :excluded-countries :excluded-programs :approved-usage-policies))
         (plist (%plist path "the policy" (%read-file path :licence-policy) fields fields)))
    (flet ((field (key) (%strings path (format nil "~S" key) (getf plist key))))
      (let ((approved (getf plist :approved-usage-policies))
            (exceptions (getf plist :exceptions)))
        (unless (listp approved)
          (%invalid path ":approved-usage-policies is not a list"))
        (unless (listp exceptions)
          (%invalid path ":exceptions is not a list"))
        (unless (subsetp (field :notice-licences) (field :allowed-licences) :test #'string=)
          (%invalid path "every one of :notice-licences must also be in :allowed-licences"))
        (%make-licence-policy
         :allowed-licences (field :allowed-licences)
         :notice-licences (field :notice-licences)
         :exceptions
         (loop for entry in exceptions
               for i from 1
               collect (let* ((fields '(:name :release :licence :reason :approved-by :approved-on))
                              (e (%plist path (format nil "exception ~D" i) entry fields fields)))
                         (dolist (key fields)
                           (unless (%non-empty-string-p (getf e key))
                             (%invalid path "exception ~D's ~S is not a non-empty string" i key)))
                         (list (getf e :name) (getf e :release) (getf e :licence))))
         :excluded-names (mapcar (lambda (name)
                                   (or (%words name)
                                       (%invalid path "the excluded name ~S has no words" name)))
                                 (field :excluded-names))
         :excluded-countries (field :excluded-countries)
         :excluded-programs (mapcar #'string-downcase (field :excluded-programs))
         :approved-usage-policies
         (loop for entry in approved
               for i from 1
               collect (let ((p (%plist path (format nil "approved usage policy ~D" i) entry
                                        '(:url :sha256) '(:url :sha256))))
                         (unless (and (%non-empty-string-p (getf p :url)) (%hex-p (getf p :sha256)))
                           (%invalid path "approved usage policy ~D needs a :url and a :sha256 of 64 lowercase hex digits" i))
                         (cons (getf p :url) (getf p :sha256)))))))))

(defun %word-matches-p (name-word word)
  "True when WORD is NAME-WORD, or NAME-WORD followed only by digits, as \"qwen2\" is \"qwen\" with
a version number glued on."
  (and (<= (length name-word) (length word))
       (string= name-word word :end2 (length name-word))
       (every #'digit-char-p (subseq word (length name-word)))))

(defun excluded-name (text policy)
  "The first name POLICY excludes that appears in TEXT as a run of whole words, as the policy file
wrote it in words, or NIL. A word in TEXT also matches when it is the name's word followed only by
digits, so the name \"Qwen\" matches \"Qwen2.5-7B\" and \"InternLM\" matches \"internlm2\"."
  (let ((words (%words text)))
    (loop for name in (licence-policy-excluded-names policy)
          when (loop for tail on words
                     thereis (and (<= (length name) (length tail))
                                  (every #'%word-matches-p name tail)))
            return (format nil "~{~A~^ ~}" name))))

;;; --- licences ---------------------------------------------------------------------------------

(defun %spdx-terms (expression)
  "EXPRESSION, an SPDX licence expression, as (values OPERATOR IDS). OPERATOR is :SINGLE, :OR or
:AND. Returns NIL for an expression this check does not read: one with parentheses, WITH, or both
AND and OR."
  (let ((tokens (uiop:split-string (string-trim " " expression) :separator " ")))
    (setf tokens (remove "" tokens :test #'string=))
    (cond ((or (null tokens) (find #\( expression) (find #\) expression)
               (member "WITH" tokens :test #'string=))
           nil)
          ((= 1 (length tokens)) (values :single tokens))
          (t (let ((ops (loop for tail on (rest tokens) by #'cddr collect (first tail)))
                   (ids (loop for tail on tokens by #'cddr collect (first tail))))
               (when (and (oddp (length tokens))
                          (every (lambda (o) (member o '("AND" "OR") :test #'string=)) ops)
                          (= 1 (length (remove-duplicates ops :test #'string=)))
                          (notany (lambda (i) (member i '("AND" "OR") :test #'string=)) ids))
                 (values (if (string= "OR" (first ops)) :or :and) ids)))))))

(defun %licences-used (expression policy)
  "The licences a component under EXPRESSION is used under, for an expression POLICY allows: for
A OR B, an allowed one that needs no notices if there is one, otherwise the allowed ones; for one
licence or A AND B, all of them."
  (multiple-value-bind (operator ids) (%spdx-terms expression)
    (let* ((allowed (remove-if-not (lambda (id) (member id (licence-policy-allowed-licences policy)
                                                        :test #'string=))
                                   ids))
           (plain (remove-if (lambda (id) (member id (licence-policy-notice-licences policy)
                                                  :test #'string=))
                             allowed)))
      (if (eq operator :or)
          (if plain (list (first plain)) allowed)
          ids))))

(defun licence-allowed-p (expression policy)
  "Whether EXPRESSION, an SPDX licence expression, is allowed by POLICY: its one licence is allowed;
for A OR B, one of them is; for A AND B, every one is. Returns a second value, the reason when it
is not allowed."
  (multiple-value-bind (operator ids) (%spdx-terms expression)
    (let ((allowed (licence-policy-allowed-licences policy)))
      (flet ((ok (id) (member id allowed :test #'string=)))
        (case operator
          ((nil) (values nil (format nil "the licence expression ~S is not one this check reads" expression)))
          (:or (if (some #'ok ids)
                   t
                   (values nil (format nil "none of ~{~A~^, ~} is an allowed licence" ids))))
          (t (let ((bad (remove-if #'ok ids)))
               (if bad
                   (values nil (format nil "~{~A~^, ~} ~:[is~;are~] not an allowed licence" bad (rest bad)))
                   t))))))))

;;; --- violations -------------------------------------------------------------------------------

(defstruct (violation (:constructor %violation (subject rule)) (:copier nil))
  "One way something breaks the policy. SUBJECT names the component, model or file; RULE says
which rule it breaks, in a sentence."
  (subject nil :read-only t) (rule nil :read-only t))

(defun report-violations (violations &optional (stream *standard-output*))
  "Print each of VIOLATIONS on its own line to STREAM, and return how many there were."
  (dolist (v violations (length violations))
    (format stream "~&FAIL ~A: ~A~%" (violation-subject v) (violation-rule v))))

;;; --- components -------------------------------------------------------------------------------

(defstruct (component-entry (:conc-name component-) (:constructor %make-component-entry)
                            (:copier nil))
  "One component in the reviewed table. GROUP is NIL or a string such as \"sbcl-contrib\". RELEASE
is the version the bill of materials gives, or NIL when it gives none. SPDX is the licence
expression read from LICENCE-FILE by READ-BY on READ-ON. SOURCE, where the component's source can
be obtained, and NOTICES, the file of its licence text and notices that ships with the image, are
required under a licence the policy lists in :NOTICE-LICENCES."
  (name nil :read-only t) (group nil :read-only t) (release nil :read-only t)
  (spdx nil :read-only t) (licence-file nil :read-only t) (read-by nil :read-only t)
  (read-on nil :read-only t) (source nil :read-only t) (notices nil :read-only t))

(defun read-component-table (path)
  "Read the reviewed component table at PATH: (:component-table (:component :name ... :release ...
:spdx ... :licence-file ... :read-by ... :read-on ...) ...), with :group optional. :release is a
string, or NIL for a component whose bill-of-materials entry has no version. Signals
LICENCE-FILE-INVALID when the file is not in this form or lists one component twice."
  (let ((fields '(:name :group :release :spdx :licence-file :read-by :read-on :source :notices))
        (entries '()))
    (loop for form in (%read-file path :component-table)
          for i from 1
          for context = (format nil "component ~D" i)
          do (unless (and (consp form) (eq :component (first form)))
               (%invalid path "~A is not a (:component ...) list" context))
             (let ((p (%plist path context (rest form) fields
                              (set-difference fields '(:group :source :notices)))))
               (dolist (key '(:name :spdx :licence-file :read-by :read-on))
                 (unless (%non-empty-string-p (getf p key))
                   (%invalid path "~A's ~S is not a non-empty string" context key)))
               (unless (or (null (getf p :release)) (%non-empty-string-p (getf p :release)))
                 (%invalid path "~A's :release is neither a string nor NIL" context))
               (dolist (key '(:group :source :notices))
                 (unless (or (null (getf p key)) (%non-empty-string-p (getf p key)))
                   (%invalid path "~A's ~S is neither a string nor absent" context key)))
               (let ((entry (%make-component-entry
                             :name (getf p :name) :group (getf p :group) :release (getf p :release)
                             :spdx (getf p :spdx) :licence-file (getf p :licence-file)
                             :read-by (getf p :read-by) :read-on (getf p :read-on)
                             :source (getf p :source) :notices (getf p :notices))))
                 (when (find-if (lambda (e) (%same-component-p e (component-group entry)
                                                               (component-name entry)))
                                entries)
                   (%invalid path "~A lists ~A a second time" context (getf p :name)))
                 (push entry entries))))
    (nreverse entries)))

(defun %same-component-p (entry group name)
  (and (equal (component-group entry) group) (string= (component-name entry) name)))

(defun %sbom-components (path)
  "The library components of the CycloneDX document at PATH, as (GROUP NAME VERSION DECLARED)
lists. DECLARED is the licence the component itself declares, or NIL. Models are left out: the
model manifest is checked on its own."
  (let ((doc (handler-case (with-open-file (in path :external-format :utf-8) (jzon:parse in))
               (error (c) (%invalid path "it is not a JSON document: ~A" c)))))
    (unless (and (hash-table-p doc) (equal "CycloneDX" (gethash "bomFormat" doc)))
      (%invalid path "it is not a CycloneDX bill of materials"))
    (loop for c across (or (gethash "components" doc) #())
          when (equal "library" (gethash "type" c))
            collect (flet ((str (x) (and (stringp x) x)))   ; JSON null reads as the symbol NULL
                      (let ((licences (gethash "licenses" c)))
                        (list (str (gethash "group" c)) (str (gethash "name" c))
                              (str (gethash "version" c))
                              (let ((l (and (vectorp licences) (plusp (length licences))
                                            (aref licences 0))))
                                (and (hash-table-p l)
                                     (or (str (gethash "expression" l))
                                         (let ((inner (gethash "license" l)))
                                           (and (hash-table-p inner)
                                                (or (str (gethash "id" inner))
                                                    (str (gethash "name" inner))))))))))))))

(defun check-components (sbom-path table policy)
  "The violations of POLICY by the library components of the bill of materials at SBOM-PATH, as
TABLE, a list of COMPONENT-ENTRY, records their licences. A component breaks the policy when the
table has no entry for it, when the entry is for another release, when the entry's licence is not
allowed and no exception names this component, release and licence, or when it is used under a
notice licence and the entry has no :SOURCE or :NOTICES. The licence a component declares is never used: it is only quoted."
  (loop for (group name version declared) in (%sbom-components sbom-path)
        for subject = (format nil "component ~@[~A/~]~A ~A" group name (or version "(no version)"))
        for entry = (find-if (lambda (e) (%same-component-p e group name)) table)
        append (cond ((null entry)
                      (list (%violation subject
                                        (format nil "it has no entry in the reviewed licence table (it declares ~:[no licence~;~:*~S~])" declared))))
                     ((not (equal (component-release entry) version))
                      (list (%violation subject
                                        (format nil "the reviewed licence table's entry is for release ~:[(no version)~;~:*~A~], so this release's licence has not been read" (component-release entry)))))
                     ((find (list name version (component-spdx entry))
                            (licence-policy-exceptions policy) :test #'equal)
                      '())
                     (t (multiple-value-bind (ok why) (licence-allowed-p (component-spdx entry) policy)
                          (cond ((not ok)
                                 (list (%violation subject
                                                   (format nil "~A (read from ~A)" why (component-licence-file entry)))))
                                ((and (intersection (%licences-used (component-spdx entry) policy)
                                                    (licence-policy-notice-licences policy)
                                                    :test #'string=)
                                      (not (and (component-source entry) (component-notices entry))))
                                 (list (%violation subject
                                                   (format nil "it is used under ~A, so its table entry needs :source, where its source can be obtained, and :notices, the file of its licence text and notices that ships with the image"
                                                           (component-spdx entry)))))))))))

;;; --- models -----------------------------------------------------------------------------------

(defparameter +origin-fields+
  '(:model-id :developer :country :ancestry :training-data :usage-policy :reviewed-by :reviewed-on))

(defun read-origin-record (path)
  "Read the origin record at PATH and return its fields as a property list. The record is
  (:origin-record
   :model-id \"...\" :developer \"...\" :country \"...\"
   :ancestry ((:model \"...\" :revision \"...\") ...)   ; back to the first pretrained model
   :training-data \"what is published about it\"
   :usage-policy :none                                ; or (:url \"...\" :sha256 \"...\")
   :reviewed-by \"...\" :reviewed-on \"YYYY-MM-DD\")
Every field is required. :USAGE-POLICY is :NONE only when the reviewer read the model's card and it
binds use to no policy besides the licence. Signals LICENCE-FILE-INVALID when the record is not in
this form."
  (let ((p (%plist path "the origin record" (%read-file path :origin-record) +origin-fields+
                   +origin-fields+)))
    (dolist (key '(:model-id :developer :country :training-data :reviewed-by :reviewed-on))
      (unless (%non-empty-string-p (getf p key))
        (%invalid path "~S is not a non-empty string" key)))
    (let ((ancestry (getf p :ancestry)))
      (unless (and (consp ancestry) (ignore-errors (list-length ancestry)))
        (%invalid path ":ancestry is empty: it names at least the model itself"))
      (loop for step in ancestry
            for i from 1
            do (let ((s (%plist path (format nil "ancestry step ~D" i)
                                (if (consp step)
                                    step
                                    (%invalid path "ancestry step ~D is not a (:model ... :revision ...) list" i))
                                '(:model :revision) '(:model :revision))))
                 (unless (and (%non-empty-string-p (getf s :model)) (%non-empty-string-p (getf s :revision)))
                   (%invalid path "ancestry step ~D needs a :model and a :revision" i)))))
    (let ((usage (getf p :usage-policy)))
      (unless (or (eq usage :none)
                  (and (consp usage)
                       (let ((u (%plist path ":usage-policy" usage '(:url :sha256) '(:url :sha256))))
                         (and (%non-empty-string-p (getf u :url)) (%hex-p (getf u :sha256))))))
        (%invalid path ":usage-policy is neither :none nor (:url ... :sha256 <64 lowercase hex digits>)")))
    p))

(defun %model-violations (policy &key id licence named record-path)
  "The violations by one model: its LICENCE, the strings NAMED, which the list it is in gives about
it, and the origin record at RECORD-PATH."
  (let* ((subject (format nil "model ~A" id))
         (out '()))
    (flet ((fail (fmt &rest args) (push (%violation subject (apply #'format nil fmt args)) out))
           (excluded (text) (excluded-name text policy)))
      (multiple-value-bind (ok why) (licence-allowed-p licence policy)
        (unless ok (fail "~A" why)))
      (dolist (field named)
        (let ((name (excluded field)))
          (when name (fail "the manifest names ~S, which the policy excludes, in ~S" name field))))
      (let ((record (if (probe-file record-path)
                        (handler-case (read-origin-record record-path)
                          (licence-file-invalid (c) (fail "its origin record is not complete: ~A" c) nil))
                        (progn (fail "its origin record ~A does not exist" (uiop:native-namestring record-path))
                               nil))))
        (when record
          (unless (equal (getf record :model-id) id)
            (fail "its origin record is for the model ~S" (getf record :model-id)))
          (when (member (getf record :country) (licence-policy-excluded-countries policy)
                        :test #'string-equal)
            (fail "its origin record gives the country ~S, which the policy excludes" (getf record :country)))
          (let ((name (excluded (getf record :developer))))
            (when name (fail "its developer is ~S, which the policy excludes" name)))
          (dolist (step (getf record :ancestry))
            (let ((name (excluded (getf step :model))))
              (when name (fail "its ancestry includes ~S, which the policy excludes" (getf step :model)))))
          (let ((name (excluded (getf record :training-data))))
            (when name (fail "its training data includes ~S, which the policy excludes" name)))
          (let ((usage (getf record :usage-policy)))
            (unless (or (eq usage :none)
                        (member (cons (getf usage :url) (getf usage :sha256))
                                (licence-policy-approved-usage-policies policy) :test #'equal))
              (fail "its use is bound by the usage policy ~A, which is not on the policy's approved list"
                    (getf usage :url)))))))
    (nreverse out)))

(defun %beside (path relative)
  "RELATIVE, a path with forward slashes, in the directory of the file at PATH."
  (merge-pathnames (uiop:parse-unix-namestring relative)
                   (uiop:pathname-directory-pathname (uiop:ensure-pathname path :want-file t))))

(defun check-models (manifest-path policy)
  "The violations of POLICY by the models in the manifest at MANIFEST-PATH. Each model's licence
must be allowed; no excluded name may appear in its id, source, path or origin; and its origin
record, at the path :ORIGIN-RECORD gives relative to the manifest's directory, must be complete
and must name no excluded country, developer, ancestor or training source. A usage policy other
than :NONE must be on the approved list. Nothing is hashed: verifying the files is
PRAXEON/MODELS's job at startup."
  (let ((manifest (models:read-model-manifest manifest-path)))
    (loop for entry in (models:manifest-models manifest)
          append (%model-violations
                  policy :id (models:model-id entry) :licence (models:model-licence entry)
                         :named (list (models:model-id entry) (models:model-source entry)
                                      (models:model-path entry) (models:model-origin entry))
                         :record-path (%beside manifest-path (models:model-origin-record entry))))))

(defparameter +image-model-fields+ '(:model-id :file :sha256 :licence :source :origin-record))

(defun check-image-models (path policy)
  "The violations of POLICY by the models an image carries, as the list at PATH gives them:
  (:image-models
   (:model :model-id \"...\" :file \"...\" :sha256 \"<64 lowercase hex digits>\" :licence \"...\"
           :source \"<where the file comes from>\" :origin-record \"<path beside this file>\") ...)
They are models that other programs in the deployment read, such as Tesseract's data files, so the
service's model manifest does not name them. Every field is required, and the rules are the ones
CHECK-MODELS applies. Signals LICENCE-FILE-INVALID when the file is not in this form, when it lists
no model, and when two entries have the same id or the same checksum. Nothing is hashed: the image's
build compares the checksums with its files."
  (let ((entries (%read-file path :image-models))
        (seen '()))
    (unless (and (consp entries) (ignore-errors (list-length entries)))
      (%invalid path "it lists no model"))
    (loop for entry in entries
          for i from 1
          for what = (format nil "model ~D" i)
          for p = (if (and (consp entry) (eq :model (first entry)))
                      (%plist path what (rest entry) +image-model-fields+ +image-model-fields+)
                      (%invalid path "~A is not a (:model ...) list" what))
          do (dolist (key +image-model-fields+)
               (unless (%non-empty-string-p (getf p key))
                 (%invalid path "~A: ~S is not a non-empty string" what key)))
             (unless (%hex-p (getf p :sha256))
               (%invalid path "~A: :sha256 is not 64 lowercase hex digits" what))
             (dolist (key '(:model-id :sha256))
               (when (member (getf p key) seen :test #'string=)
                 (%invalid path "~A repeats the ~S ~S" what key (getf p key)))
               (push (getf p key) seen))
          append (%model-violations
                  policy :id (getf p :model-id) :licence (getf p :licence)
                         :named (list (getf p :model-id) (getf p :source) (getf p :file))
                         :record-path (%beside path (getf p :origin-record))))))

;;; --- programs ---------------------------------------------------------------------------------

(defun check-programs (paths policy)
  "The violations of POLICY by the files at PATHS, such as Dockerfiles: a file that names a program
the policy excludes, as a whole word, breaks it."
  (loop for path in paths
        for words = (%words (handler-case (uiop:read-file-string path)
                              (file-error (c) (%invalid path "it cannot be read: ~A" c))))
        append (loop for program in (licence-policy-excluded-programs policy)
                     when (member program words :test #'string=)
                       collect (%violation (format nil "file ~A" (uiop:native-namestring path))
                                           (format nil "it names ~A, a program the policy excludes" program)))))
