;;;; hardening-manifest.lisp --- the resources list of an Iron Bank hardening_manifest.yaml (#1462)
;;;;
;;;;   sbcl --script scripts/hardening-manifest.lisp SOURCES-DIR MANIFEST          check
;;;;   sbcl --script scripts/hardening-manifest.lisp SOURCES-DIR MANIFEST --write  rewrite
;;;;
;;;; SOURCES-DIR is a directory scripts/offline-sources.lisp filled: its URLS file names each file
;;;; it fetched and where from, and its SHA256SUMS file gives each file's SHA-256. MANIFEST is a
;;;; hardening_manifest.yaml. Its `resources:' section is the list of those files, one entry per
;;;; file in URLS, in the form Iron Bank's manifest documentation gives:
;;;;
;;;;   - url: "https://..."
;;;;     filename: "name"
;;;;     validation:
;;;;       type: "sha256"
;;;;       value: "<lowercase hex>"
;;;;
;;;; Iron Bank downloads each one, checks it, and gives it to the build under FILENAME; the image's
;;;; Containerfile copies them into one directory and builds with OURANOS_SOURCES_DIR set to it
;;;; (#1469). So the manifest names exactly the files an offline build of this tree reads.
;;;;
;;;; Without --write the script compares MANIFEST's section with the one SOURCES-DIR gives, prints
;;;; each file that was added, removed or changed, and exits 1 when they differ. With --write it
;;;; replaces the section and leaves the rest of MANIFEST as it is. The section runs from the line
;;;; `resources:' to the next line that starts a top-level key.
;;;;
;;;; Exit 0 when the section matches (or was written), 1 when it differs, 2 on a usage error or a
;;;; SOURCES-DIR whose URLS and SHA256SUMS do not cover each other.

(require :asdf)
(require :uiop)

(defun fail-usage (control &rest args)
  (format *error-output* "~&hardening-manifest: ~?~%" control args)
  (uiop:quit 2))

(defun read-pairs (file)
  "Each line of FILE split at its first run of spaces, as (FIRST . REST), skipping blank lines."
  (with-open-file (in file)
    (loop for line = (read-line in nil)
          while line
          for trimmed = (string-trim '(#\Space #\Tab #\Return) line)
          for space = (position #\Space trimmed)
          when (and (plusp (length trimmed)) space)
            collect (cons (subseq trimmed 0 space)
                          (string-left-trim " *" (subseq trimmed space))))))

(defun resources (dir)
  "(NAME URL SHA256) for each file DIR/URLS names, sorted by name."
  (let ((urls (merge-pathnames "URLS" dir))
        (sums (merge-pathnames "SHA256SUMS" dir)))
    (dolist (file (list urls sums))
      (unless (probe-file file)
        (fail-usage "~A is missing; run scripts/offline-sources.lisp ~A first"
                    (uiop:native-namestring file) (uiop:native-namestring dir))))
    (let ((by-name (make-hash-table :test 'equal)))
      ;; SHA256SUMS lines are "HEX  NAME".
      (loop for (hex . name) in (read-pairs sums) do (setf (gethash name by-name) hex))
      (let ((entries (loop for (name . url) in (read-pairs urls)
                           for hex = (gethash name by-name)
                           unless hex do (fail-usage "~A is in URLS but not in SHA256SUMS" name)
                           do (remhash name by-name)
                           collect (list name url (string-downcase hex)))))
        ;; The other direction: a file SHA256SUMS lists and URLS does not would otherwise be
        ;; left out of the manifest with nothing said.
        (let ((left (sort (loop for name being the hash-keys of by-name collect name) #'string<)))
          (when left
            (fail-usage "~{~A~^, ~} ~:[is~;are~] in SHA256SUMS but not in URLS"
                        left (rest left))))
        (sort entries #'string< :key #'first)))))

(defun section-text (entries)
  (with-output-to-string (out)
    (format out "resources:~%")
    (loop for (name url hex) in entries
          do (when (search "github.com/" url)
               ;; Iron Bank's example asks that a file from GitHub say it is the project's own
               ;; repository.
               (format out "  # From the project's official repository on GitHub.~%"))
             (format out "  - url: ~S~%    filename: ~S~%    validation:~%      type: \"sha256\"~%      value: ~S~%"
                     url name hex))))

(defun top-level-key-p (line)
  (and (plusp (length line))
       (alpha-char-p (char line 0))
       (find #\: line)))

(defun split-manifest (lines)
  "LINES as three lists: before `resources:', the section, and from the next top-level key on.
The section starts at a line `resources:', or `resources: []' in a manifest that lists none yet."
  (let ((start (position-if (lambda (line)
                              (member (string-right-trim " " line) '("resources:" "resources: []")
                                      :test #'string=))
                            lines)))
    (unless start (fail-usage "the manifest has no line `resources:' or `resources: []'"))
    (let ((end (or (position-if #'top-level-key-p lines :start (1+ start)) (length lines))))
      (values (subseq lines 0 start) (subseq lines start end) (subseq lines end)))))

(defun entry-names (section-lines)
  "NAME -> the entry text, for each `filename:' in SECTION-LINES."
  (let ((table (make-hash-table :test 'equal)) (current nil) (text '()))
    (flet ((close-entry () (when current (setf (gethash current table) (format nil "~{~A~^~%~}" (reverse text))))))
      (dolist (line section-lines)
        (let ((trimmed (string-trim " " line)))
          (cond ((and (>= (length trimmed) 2) (string= "- " trimmed :end2 2))
                 (close-entry) (setf current nil text (list line)))
                (t (push line text)
                   (when (and (> (length trimmed) 9) (string= "filename:" trimmed :end2 9))
                     (setf current (string-trim " \"" (subseq trimmed 9))))))))
      (close-entry))
    table))

(defun report-differences (have want)
  (let ((have (entry-names have)) (want (entry-names want)))
    (loop for name being the hash-keys of want
          do (multiple-value-bind (text present) (gethash name have)
               (cond ((not present) (format t "~&  added    ~A~%" name))
                     ((string/= text (gethash name want)) (format t "~&  changed  ~A~%" name)))))
    (loop for name being the hash-keys of have
          unless (nth-value 1 (gethash name want))
            do (format t "~&  removed  ~A~%" name))))

(defun main (args)
  (let ((write (member "--write" args :test #'string=))
        (paths (remove "--write" args :test #'string=)))
    (unless (= (length paths) 2)
      (fail-usage "usage: sbcl --script scripts/hardening-manifest.lisp SOURCES-DIR MANIFEST [--write]"))
    (let* ((dir (uiop:ensure-directory-pathname (uiop:parse-native-namestring (first paths))))
           (manifest (uiop:parse-native-namestring (second paths)))
           (entries (resources dir))
           (want (uiop:split-string (string-right-trim '(#\Newline) (section-text entries))
                                    :separator '(#\Newline)))
           (lines (uiop:read-file-lines manifest)))
      (multiple-value-bind (before have after) (split-manifest lines)
        (cond ((equal have want)
               (format t "~&hardening-manifest: ~A lists the ~D file~:P in ~A.~%"
                       (uiop:native-namestring manifest) (length entries) (uiop:native-namestring dir))
               (uiop:quit 0))
              (write
               (with-open-file (out manifest :direction :output :if-exists :supersede)
                 (format out "~{~A~%~}" (append before want after)))
               (format t "~&hardening-manifest: wrote ~D resource~:P into ~A.~%"
                       (length entries) (uiop:native-namestring manifest))
               (uiop:quit 0))
              (t
               (format t "~&hardening-manifest: ~A does not list the files in ~A:~%"
                       (uiop:native-namestring manifest) (uiop:native-namestring dir))
               (report-differences have want)
               (format t "~&Rewrite it with: sbcl --script scripts/hardening-manifest.lisp ~A ~A --write~%"
                       (uiop:native-namestring dir) (uiop:native-namestring manifest))
               (uiop:quit 1)))))))

(main (uiop:command-line-arguments))
