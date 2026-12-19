;;;; desktop-dialogs.lisp --- native open, save-as and folder dialogs for a desktop app (#986).
;;;;
;;;; hyperion-view shows the dialog, owned by its window, when the app's page calls
;;;; window.hyperionDialog(request); the page receives the chosen path and posts it to one of the
;;;; app's routes. This file renders that call for a page and checks its arguments, with the same
;;;; limits hyperion-view applies (hyperion/hyperion-view/dialog-request.h), so a mistake is a Lisp
;;;; error where the page is built rather than a refusal in the user's window.
;;;;
;;;; THE PAGE RECEIVES THE PATH. A file path says something about the user's machine, and the
;;;; page's own script gets it. hyperion-view offers the function only to the app's own origin, in
;;;; the top-level frame, and only during a user action where the webview can tell. An app that
;;;; shows third-party content in its window should still run with RUN-APP :DIALOGS NIL.

(in-package #:hyperion/desktop)

;;; --- checking a request -------------------------------------------------------------------

(defparameter +dialog-kinds+ '(:open :open-many :save :folder))

(define-condition dialog-request-refused (error)
  ((reason :initarg :reason :reader dialog-request-refused-reason)
   (detail :initarg :detail :reader dialog-request-refused-detail))
  (:report (lambda (c stream)
             (format stream "hyperion/desktop: ~A" (dialog-request-refused-detail c))))
  (:documentation "Signalled where a page is built, by DIALOG-REQUEST-JSON and DIALOG-ONCLICK, for
a dialog request hyperion-view would refuse. REASON is the keyword whose name is the reason
hyperion-view gives for the same request (dialog-request.h): :KIND, :TITLE, :FOLDER, :NAME,
:FILTERS, :FILTER-LABEL, :FILTER-PATTERNS or :PATTERN. The report says what was wrong."))

(defun %dialog-refuse (reason control &rest args)
  (error 'dialog-request-refused :reason reason :detail (format nil "~?" control args)))

(defun %dialog-text (reason what text max)
  (unless (stringp text) (%dialog-refuse reason "~A must be a string, not ~S" what text))
  (when (> (length (sb-ext:string-to-octets text :external-format :utf-8)) max)
    (%dialog-refuse reason "~A is longer than ~D bytes" what max))
  (when (find-if (lambda (c) (let ((code (char-code c))) (or (< code 32) (= code 127)))) text)
    (%dialog-refuse reason "~A holds a control character" what))
  text)

(defun %dialog-pattern-p (pattern)
  "\"*\", or \"*.\" and 1 to 16 ASCII letters, digits, _, + or -. ASCII only, as hyperion-view
checks it: CHAR-DOWNCASE would let a character such as KELVIN SIGN through here that the view
refuses."
  (and (stringp pattern)
       (or (string= pattern "*")
           (and (<= 3 (length pattern) 18)
                (string= "*." (subseq pattern 0 2))
                (every (lambda (c) (or (char<= #\a c #\z) (char<= #\A c #\Z) (char<= #\0 c #\9)
                                       (find c "_+-")))
                       (subseq pattern 2))))))

(defun %dialog-folder-root-ok-p (parts)
  "Whether the components PARTS of an absolute macOS path stay out of /net and /Network, with or
without the /System/Volumes/Data prefix. A name the check compares must be ASCII."
  (loop for part in parts
        for i from 0
        for expected in '("System" "Volumes" "Data" nil)
        do (unless (every (lambda (c) (< (char-code c) 128)) part)
             (return nil))
           (unless (and expected (string-equal part expected))
             (return (not (and (member i '(0 3))
                               (member part '("net" "Network") :test #'string-equal)))))
        finally (return t)))

(defun %dialog-folder-ok-p (folder)
  "Whether hyperion-view accepts FOLDER on this operating system (dialog_folder_ok in
dialog-request.h).

On macOS (#1423): an absolute path with no empty, \".\" or \"..\" component, which is not under
/net or /Network, or /System/Volumes/Data/net or /System/Volumes/Data/Network. A path there names
the server the automounter mounts when the path is looked up, which sends the user's credentials
to it. The names the rule compares, the first component and the ones after a System, Volumes and
Data prefix, are compared without case when they are ASCII and refused otherwise: APFS folds case
the Unicode way, so a KELVIN SIGN, a LONG S or the ligature st can spell /Network or /System.

Elsewhere: a local drive path, a letter, a colon, then a backslash or a slash. The Windows dialog
opens FOLDER as a shell parsing name, so \\\\host\\share, file://host/share and
\\??\\UNC\\host\\share all reach a network share, which makes Windows send the user's
credentials to that host."
  #+darwin
  (and (plusp (length folder))
       (char= (char folder 0) #\/)
       (let* ((body (string-right-trim "/" (subseq folder 1)))
              (parts (if (string= body "") '() (uiop:split-string body :separator "/"))))
         (and (not (search "//" folder))
              (notany (lambda (p) (member p '("" "." "..") :test #'string=)) parts)
              (%dialog-folder-root-ok-p parts))))
  #-darwin
  (and (>= (length folder) 3)
       (or (char<= #\A (char folder 0) #\Z) (char<= #\a (char folder 0) #\z))
       (char= (char folder 1) #\:)
       (find (char folder 2) "\\/")
       t))

(defun %check-dialog-request (kind title filters folder name)
  (unless (member kind +dialog-kinds+)
    (%dialog-refuse :kind "the dialog KIND must be one of ~{~S~^, ~}, not ~S" +dialog-kinds+ kind))
  (when title (%dialog-text :title "the dialog's TITLE" title 200))
  (when folder
    (%dialog-text :folder "the dialog's FOLDER" folder 4096)
    (unless (%dialog-folder-ok-p folder)
      (%dialog-refuse :folder #+darwin "FOLDER must be an absolute path such as /Users/me/Documents, not under /net or /Network, not ~S"
                              #-darwin "FOLDER must be a local drive path such as C:\\Users, not ~S"
                      folder)))
  (when name
    (unless (eq kind :save) (%dialog-refuse :name "NAME is for a :SAVE dialog only"))
    (%dialog-text :name "the dialog's NAME" name 260)
    (when (find-if (lambda (c) (find c "/\\")) name)
      (%dialog-refuse :name "NAME is a file name, not a path: ~S" name)))
  (when filters
    (when (eq kind :folder) (%dialog-refuse :filters "a :FOLDER dialog takes no FILTERS"))
    (unless (and (listp filters) (<= (length filters) 32))
      (%dialog-refuse :filters "FILTERS must be a list of at most 32 filters"))
    (dolist (filter filters)
      (destructuring-bind (label &rest patterns)
          (if (consp filter)
              filter
              (%dialog-refuse :filters "a filter is (LABEL PATTERN ...), not ~S" filter))
        (unless (and (stringp label) (plusp (length label)))
          (%dialog-refuse :filter-label "a filter's LABEL must be a non-empty string, not ~S" label))
        (%dialog-text :filter-label "a filter's LABEL" label 100)
        (unless (and patterns (<= (length patterns) 32))
          (%dialog-refuse :filter-patterns "a filter has 1 to 32 patterns, not ~S" patterns))
        (dolist (pattern patterns)
          (unless (%dialog-pattern-p pattern)
            (%dialog-refuse :pattern "a filter's pattern is \"*\" or \"*.EXT\", not ~S" pattern)))))))

;;; --- rendering the call -------------------------------------------------------------------

(defun %json-string (text)
  (with-output-to-string (out)
    (write-char #\" out)
    (loop for c across text
          for code = (char-code c)
          do (cond ((char= c #\") (write-string "\\\"" out))
                   ((char= c #\\) (write-string "\\\\" out))
                   ;; <, >, & and ' as escapes too, so the JSON can sit inside a script element
                   ;; without closing it. Its " stays a JSON escape, \", so in an HTML attribute
                   ;; it is safe only because Spinneret escapes attribute values, as
                   ;; DIALOG-ONCLICK's attribute is.
                   ((or (< code 32) (char= c #\<) (char= c #\>) (char= c #\&) (char= c #\'))
                    (format out "\\u~(~4,'0x~)" code))
                   (t (write-char c out))))
    (write-char #\" out)))

(defun dialog-request-json (&key (kind :open) title filters folder name)
  "The request object WINDOW.HYPERIONDIALOG takes, as JSON, after checking it.

KIND is :OPEN, :OPEN-MANY, :SAVE or :FOLDER. TITLE is the dialog's title. FILTERS is a list of
(LABEL PATTERN ...), each PATTERN \"*\" or \"*.EXT\", such as ((\"Databases\" \"*.accdb\" \"*.mdb\")
(\"All files\" \"*\")); a :FOLDER dialog takes none. On macOS an open dialog accepts the files any
filter accepts, or any file when one is \"*\", because its panel has no list of filters; a save
dialog adds the first filter's first extension to a name typed without one. FOLDER is where it
opens; without it, the folder last used, else Documents. On Windows, FOLDER must be a local drive
path: a letter, a colon, then a backslash or a slash (\"C:\\\\Users\", \"c:/data\"), because the
other forms a folder can take include ones that reach a network share, and opening one makes
Windows send the user's credentials to that host. On macOS it must be an absolute path that is not
under /net or /Network, where a path names the server to mount (%DIALOG-FOLDER-OK-P). NAME is a
:SAVE dialog's suggested file name.
Signals an error for anything hyperion-view would refuse."
  (%check-dialog-request kind title filters folder name)
  (with-output-to-string (out)
    (format out "{\"kind\":~A" (%json-string (string-downcase (symbol-name kind))))
    (when title (format out ",\"title\":~A" (%json-string title)))
    (when folder (format out ",\"folder\":~A" (%json-string folder)))
    (when name (format out ",\"name\":~A" (%json-string name)))
    (when filters
      (format out ",\"filters\":[~{~A~^,~}]"
              (mapcar (lambda (f)
                        (format nil "[~A,~A]" (%json-string (first f))
                                (%json-string (format nil "~{~A~^;~}" (rest f)))))
                      filters)))
    (write-char #\} out)))

(defun dialog-onclick (post &rest request &key (kind :open) title filters folder name
                                               (target "this"))
  "JavaScript for a button's onclick: show the dialog REQUEST describes (see DIALOG-REQUEST-JSON)
and, when the user chooses, post the choice to the app's route POST with htmx, swapping the
answer into TARGET (a CSS selector, or \"this\"). The route receives the field `path`, or for
:OPEN-MANY the field `paths`, a JSON array of paths. Nothing is posted on cancel. When the page
has no dialog (see DIALOGS-AVAILABLE-P), the handler does nothing, so render a pasted-path field
for that case.

THE PAGE RECEIVES THE PATH; see this file's header."
  (declare (ignore kind title filters folder name))
  (let ((json (apply #'dialog-request-json (loop for (k v) on request by #'cddr
                                                 unless (eq k :target) append (list k v)))))
    ;; EL is taken before the promise: inside .then(function(r){...}), `this' is the window, not
    ;; the button.
    (format nil "var el=this;if(window.hyperionDialog){window.hyperionDialog(~A).then(function(r){if(r&&(r.path||r.paths)){htmx.ajax('POST',~A,{target:~A,values:r.paths?{paths:JSON.stringify(r.paths)}:{path:r.path}});}});}"
            json (%json-string post)
            (if (string= target "this") "el" (%json-string target)))))
