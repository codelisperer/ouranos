;;;; conform-tests.lisp --- tests for `cons conform` (the AI-conformance pack installer).

(in-package #:cons/tests)

(def-suite conform :description "The AI-conformance pack installer." :in all)
(in-suite conform)

(defun %clear-read-only (dir)
  "On Windows, clear the read-only attribute on everything under DIR.

Git writes its object files read-only, and Windows refuses to delete a read-only file, so a
temp directory in which a test made a commit could not be removed. Elsewhere a read-only file
in a writable directory can be deleted, so there is nothing to do."
  (when (uiop:os-windows-p)
    (uiop:run-program (list "attrib" "-R" (concatenate 'string (uiop:native-namestring dir) "*")
                            "/S" "/D")
                      :output nil :error-output nil :ignore-error-status t)))

(defmacro with-temp-dir ((var) &body body)
  "Bind VAR to a new, empty temp directory; remove it after.

The directory is created by CONS/TEMPDIR, which picks a random name and creates it
exclusively, so a directory left behind by an earlier run can never be handed back. The name
used to come from GENSYM, whose counter starts at the same value in every fresh image, so a
second run found the first run's directory, with the first run's files in it (#418)."
  `(let ((,var (tempdir:make-temporary-directory "conform")))
     (unwind-protect (progn ,@body)
       (%clear-read-only ,var)
       (aion/fs:delete-tree ,var :if-does-not-exist :ignore))))

(test with-temp-dir-never-reuses-a-directory-left-behind
  ;; The old macro named its directory cons-conform-T<n>/ from *GENSYM-COUNTER*. Pre-create
  ;; the directory it would pick for a known counter value, with a stale file in it, and check
  ;; that WITH-TEMP-DIR gives a different, empty directory instead.
  (let* ((*gensym-counter* 424242)
         (stale (merge-pathnames "cons-conform-T424242/" (uiop:temporary-directory))))
    (ensure-directories-exist stale)
    (with-open-file (o (merge-pathnames "left-behind.txt" stale) :direction :output
                                                                 :if-exists :supersede)
      (write-string "from an earlier run" o))
    (unwind-protect
         (with-temp-dir (root)
           (is (not (equal (namestring (truename root)) (namestring (truename stale)))))
           (is (null (uiop:directory-files root)))
           (is (null (uiop:subdirectories root))))
      (aion/fs:delete-tree stale :if-does-not-exist :ignore))))

(defun %exists (root rel) (probe-file (merge-pathnames rel root)))
(defun %slurp (root rel) (uiop:read-file-string (merge-pathnames rel root)))

(test installs-all-tools
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (is (%exists root "AGENTS.md"))
    (is (%exists root ".cursor/rules/codelisperer.mdc"))
    (is (%exists root ".claude/skills/coalton-core/SKILL.md"))
    (is (%exists root ".claude/skills/mnemosyne-data/SKILL.md"))
    (is (%exists root "CLAUDE.md"))))

(test agents-md-has-the-spec
  (with-temp-dir (root)
    (cons/conform:install-conformance root)
    (let ((agents (%slurp root "AGENTS.md")))
      (is (search "dependency DAG" agents))                    ; the DAG rule
      (is (search "No IO in Coalton" agents))                  ; the core split
      (is (search "(A * B -> C)" agents))                      ; the Coalton gotcha
      (is (search "data, not macros" agents))                  ; the query convention
      (is (search "No aphorisms" agents)))))                   ; the writing rule

(test claude-md-imports-agents-and-fills-name
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (let ((claude (%slurp root "CLAUDE.md")))
      (is (search "@AGENTS.md" claude))                        ; DRY import
      (is (search "widget" claude)))))                         ; name filled

(test tool-selection-is-respected
  (with-temp-dir (root)
    (cons/conform:install-conformance root :tools '(:codex))   ; AGENTS.md only
    (is (%exists root "AGENTS.md"))
    (is (not (%exists root ".cursor/rules/codelisperer.mdc")))
    (is (not (%exists root ".claude/skills/coalton-core/SKILL.md")))))

(test skips-existing-without-force
  (with-temp-dir (root)
    (with-open-file (s (merge-pathnames "AGENTS.md" root) :direction :output)
      (write-string "KEEP ME" s))
    (cons/conform:install-conformance root :tools '(:codex))       ; no force -> skip
    (is (string= "KEEP ME" (%slurp root "AGENTS.md")))
    (cons/conform:install-conformance root :tools '(:codex) :force t)  ; force -> overwrite
    (is (search "codelisperer" (%slurp root "AGENTS.md")))))

;;; --- the no-AI-trailer rule ------------------------------------------------
;;;
;;; This is the one house rule an agent harness actively works AGAINST: it injects the
;;; trailer and instructs the model to keep it, so a line in a document loses to the
;;; system prompt that contradicts it. The pack therefore ships a hook, and the hook is
;;; exercised in BOTH directions -- one that refuses everything and one that refuses
;;; nothing are indistinguishable if you only ever run the failing case.
;;;
;;; THE HOOK IS RUN BY GIT, THROUGH A REAL COMMIT, on every platform (#143). These tests used
;;; to run the file directly and skipped on Windows, on the grounds that that needs a POSIX sh
;;; and an executable bit. Git for Windows runs hooks through its own sh, so the rule was
;;; enforced on Windows and tested only on Linux and macOS. Committing in a temporary
;;; repository is also how the hook runs in real use, which running the file directly was not.

(defun %git-checked (root &rest args)
  "Run git in ROOT for fixture setup and signal if it fails, so a broken fixture cannot pass
for a working one."
  (let ((code (nth-value 2 (uiop:run-program
                            (append (list "git") +no-git-maintenance+
                                    (list "-C" (uiop:native-namestring root)) args)
                            :output nil :error-output nil :ignore-error-status t))))
    (unless (zerop code)
      (error "fixture setup failed: git ~{~a~^ ~} exited ~a" args code))))

(defun %conform-repo (root)
  "Make ROOT a repository with its own identity, then install the pack into it, so the
installer arms the hook and stages it the way it does for a real project."
  (%git-checked root "init" "-q")
  (%git-checked root "config" "user.name" "Hook Test")
  (%git-checked root "config" "user.email" "hook-test@example.invalid")
  (%git-checked root "config" "commit.gpgsign" "false")
  (cons/conform:install-conformance root)
  root)

(defun %commit-exit (root message)
  "Commit MESSAGE in ROOT with `git commit --allow-empty' and return git's exit code: 0 when
the commit-msg hook accepts it, 1 when the hook refuses it."
  (let ((msg-file (merge-pathnames "commit-message.txt" root)))
    (with-open-file (s msg-file :direction :output :if-exists :supersede
                                :if-does-not-exist :create)
      (write-string message s))
    (nth-value 2 (uiop:run-program (append (list "git") +no-git-maintenance+
                                           (list "-C" (uiop:native-namestring root)
                                                 "commit" "--allow-empty" "-q"
                                                 "-F" (uiop:native-namestring msg-file)))
                                   :ignore-error-status t
                                   :output nil :error-output nil))))

(test commits-made-by-the-conform-fixtures-start-no-maintenance
  "Each helper here that can commit, tried in a repository whose config makes maintenance repack
before the commit returns. A pack means the helper let git start maintenance (#579)."
  (with-temp-dir (root)
    (if (/= 1 (%plain-commit-packs (%repack-on-commit-repo (merge-pathnames "plain/" root))))
        (skip "this git does not repack when maintenance.geometric-repack.auto is -1")
        (flet ((try (name commit)
                 (let ((dir (%repack-on-commit-repo (merge-pathnames name root))))
                   (funcall commit dir)
                   (is (zerop (%packs-in dir))
                       "a commit through ~A ran automatic maintenance, which repacked"
                       (string-right-trim "/" name)))))
          (try "git-checked/" (lambda (dir) (%git-checked dir "commit" "-q" "--allow-empty"
                                                          "-m" "e")))
          (try "git-in/" (lambda (dir) (%git-in dir "commit" "-q" "--allow-empty" "-m" "e")))
          (try "commit-exit/" (lambda (dir) (%commit-exit dir "e")))))))

(test agents-md-forbids-ai-commit-trailers
  (with-temp-dir (root)
    (cons/conform:install-conformance root)
    (let ((agents (%slurp root "AGENTS.md")))
      (is (search "Co-Authored-By" agents))
      ;; The clause that makes the rule survive contact with a harness that says otherwise.
      (is (search "harness" agents))
      (is (search "even when your" agents)))))

(test the-commit-msg-hook-ships-with-the-spec-and-is-executable
  ;; The mode that matters is the one git RECORDS, because that is what a clone checks out.
  ;; On Windows `git add' records a new file as 100644 whatever the disk says, and a clone
  ;; then skips the hook in silence (#143). Reading the index checks the same thing on every
  ;; platform, where `test -x' only checked this machine's disk.
  (with-temp-dir (root)
    (%conform-repo root)
    (is (%exists root ".githooks/commit-msg"))
    ;; What a user does next. On Windows a plain `git add' of a new file records 100644, and
    ;; it keeps whatever mode an already-staged file has, so this checks that the mode the
    ;; installer staged survives the user's own add.
    (%git-checked root "add" "-A")
    (let* ((staged (%git-in root "ls-files" "-s" ".githooks/commit-msg"))
           (mode (subseq staged 0 (min 6 (length staged)))))
      (is (string= "100755" mode)
          "the hook must be recorded as 100755 so a clone runs it; git ls-files -s says: ~S"
          staged))))

(test the-hook-refuses-an-ai-trailer-and-passes-everything-else
  (with-temp-dir (root)
    (%conform-repo root)
    ;; Passes: an ordinary message.
    (is (= 0 (%commit-exit root (format nil "feat: a clean message~%"))))
    ;; Refuses: whatever the assistant is called, in whatever case.
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Co-Authored-By: Claude <x@anthropic.com>~%"))))
    (is (= 1 (%commit-exit root (format nil "fix: work~%~%co-authored-by: GPT-5 <x@openai.com>~%"))))
    ;; The `^' anchor earns its keep: prose ABOUT the rule is not a trailer.
    (is (= 0 (%commit-exit root (format nil "docs: say why we add no Co-Authored-By trailer~%"))))))

(test the-hook-refuses-assistants-not-humans-who-share-a-name
  ;; #311: the hook matched bare names, so it refused a human co-author called Claude Smith.
  ;; It now refuses an assistant's identity: its name alone or with model words, its
  ;; company's address, a [bot] account, or its GitHub noreply account.
  (with-temp-dir (root)
    (%conform-repo root)
    (dolist (human '("Claude Smith <claude.smith@example.com>"
                     "Devin Jones <devin@example.org>"
                     "Gemini Ortiz <g.ortiz@example.net>"))
      (is (= 0 (%commit-exit root (format nil "feat: work~%~%Co-Authored-By: ~A~%" human)))
          "a human co-author must commit: ~A" human))
    (dolist (bot '("Claude Opus 5.5 (1M context) <noreply@anthropic.com>"
                   "Claude <claude@example.org>"
                   "Copilot <175728472+Copilot@users.noreply.github.com>"
                   "Cursor Agent <cursoragent@cursor.com>"
                   "devin-ai-integration[bot] <158243242+devin-ai-integration[bot]@users.noreply.github.com>"
                   "Some Name <someone@anthropic.com>"))
      (is (= 1 (%commit-exit root (format nil "feat: work~%~%Co-Authored-By: ~A~%" bot)))
          "an assistant's trailer must be refused: ~A" bot))))

(defun %trailer-pattern-line (hook)
  "The line of HOOK that sets ai_trailer, or NIL."
  (find-if (lambda (line) (uiop:string-prefix-p "ai_trailer=" line))
           (uiop:split-string hook :separator (string #\Newline))))

(test the-generated-hook-refuses-with-the-tree-hooks-pattern
  ;; The patterns are shared word for word, as the refusal text is, so a change to one
  ;; copy alone fails here.
  (let ((tree (%trailer-pattern-line
               (uiop:read-file-string (merge-pathnames "../.githooks/commit-msg"
                                                       (asdf:system-source-directory :cons)))))
        (generated (%trailer-pattern-line cons/conform::*commit-msg-hook*)))
    (is-true tree "the tree hook has no ai_trailer line")
    (is (equal tree generated) "the generated hook's ai_trailer line differs from .githooks/commit-msg")))

(defun %refusal-text (hook)
  "The text between `cat >&2 <<'MSG'' and the closing `MSG' in HOOK, or NIL."
  (let* ((open-marker (format nil "cat >&2 <<'MSG'~%"))
         (start (search open-marker hook))
         (body (and start (+ start (length open-marker))))
         (end (and body (search (format nil "~%MSG~%") hook :start2 body))))
    (and end (subseq hook body end))))

(test the-generated-hook-refuses-with-the-tree-hooks-text
  ;; The two copies drifted once (#149): the generated one sent a refused agent to AGENTS.md,
  ;; which a project whose instruction file is only CLAUDE.md does not have, while this
  ;; tree's hook names the rule instead. Both files say "edit both, or neither"; this is
  ;; what makes that true rather than advice.
  (let* ((tree-hook (uiop:read-file-string
                     (merge-pathnames "../.githooks/commit-msg"
                                      (asdf:system-source-directory :cons))))
         (generated cons/conform::*commit-msg-hook*)
         (tree-text (%refusal-text tree-hook))
         (generated-text (%refusal-text generated)))
    (is-true tree-text "the tree hook's refusal text was not found")
    (is (equal tree-text generated-text)
        "the generated hook's refusal text differs from .githooks/commit-msg")
    (is (not (search "AGENTS.md" (or generated-text "")))
        "the refusal must name the rule, not a file a generated project may not have")
    ;; The tree hook ends with a private-names check. A generated project has no list, so
    ;; that part must never be copied into the generated hook.
    (is (not (search "private-names" generated))
        "the generated hook must not carry this tree's private-names check")))


;;; --- arming (#the hook that refuses nothing) --------------------------------
;;;
;;; A WRITTEN HOOK IS NOT AN ARMED HOOK. `core.hooksPath' is per-clone, is not carried by
;;; git, and defaults to `.git/hooks' -- so until it is set, `.githooks/commit-msg' is a
;;; file that reads as enforcement and refuses nothing. The installer used to PRINT the
;;; command and leave it to a human, which is how the rule broke in a satellite project
;;; while every doc in it said the right thing. These tests are about the wiring, not the
;;; text: the text was already correct when the rule broke.

(defun %git-in (root &rest args)
  "Run git in ROOT; return (values trimmed-output exit-code)."
  (let* ((out (make-string-output-stream))
         (code (nth-value 2 (uiop:run-program
                             (append (list "git") +no-git-maintenance+
                                     (list "-C" (uiop:native-namestring root)) args)
                             :output out :error-output nil :ignore-error-status t))))
    (values (string-trim '(#\Space #\Newline #\Return) (get-output-stream-string out)) code)))

(defun %init-repo (root)
  (%git-in root "init" "-q")
  root)

(defun %touch-hook (root)
  "Create .githooks/commit-msg, the precondition %ARM-HOOKS now insists on.

The installer always writes the file before arming, so a test that armed without one was
testing a call that cannot happen -- and once %ARM-HOOKS grew the guard, four of them were
asserting the old answer. The fixture has to match the real caller's order."
  (let ((path (merge-pathnames ".githooks/commit-msg" root)))
    (ensure-directories-exist path)
    (with-open-file (s path :direction :output :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string "#!/bin/sh" s))
    path))

(test installing-into-a-git-repo-arms-the-hook
  ;; The control is the CONFIG, not the file: the file was always written. What changed is
  ;; whether git has been told to look at it.
  (with-temp-dir (root)
    (%init-repo root)
    (is (string= "" (%git-in root "config" "--get" "core.hooksPath"))
        "precondition: a fresh repo points at .git/hooks")
    (cons/conform:install-conformance root)
    (is (string= ".githooks" (%git-in root "config" "--get" "core.hooksPath"))
        "the installer must arm the hook, not print how to arm it")))

(test arming-is-idempotent-and-reports-which-case-it-was
  (with-temp-dir (root)
    (%touch-hook root)
    (%init-repo root)
    (is (eq :armed (cons/conform::%arm-hooks root)))
    (is (eq :already (cons/conform::%arm-hooks root)))
    (is (string= ".githooks" (%git-in root "config" "--get" "core.hooksPath")))))

(test arming-refuses-to-hijack-another-hook-manager
  ;; Another hooksPath is a decision someone made. Redirecting it would disable THEIR
  ;; guards to install ours -- a worse outcome than leaving this one unenforced and saying
  ;; so. The assertion that matters is that the existing value survives.
  (with-temp-dir (root)
    (%touch-hook root)
    (%init-repo root)
    (%git-in root "config" "core.hooksPath" ".husky")
    (multiple-value-bind (status detail) (cons/conform::%arm-hooks root)
      (is (eq :foreign status))
      (is (string= ".husky" detail)))
    (is (string= ".husky" (%git-in root "config" "--get" "core.hooksPath"))
        "the foreign value must survive untouched")))

(test arming-before-the-hook-exists-is-refused
  ;; Git does not validate core.hooksPath. Pointed at a directory that is not there it
  ;; finds no hooks, says nothing, AND stops consulting .git/hooks -- so arming early is
  ;; strictly worse than not arming: the repo reads as enforced, refuses nothing, and has
  ;; lost whatever hooks it had. The assertion that matters is the SECOND one, that the
  ;; config was not written; :NO-HOOK alone would be satisfied by a function that returned
  ;; the right keyword and armed anyway.
  (with-temp-dir (root)
    (%init-repo root)
    (is (eq :no-hook (cons/conform::%arm-hooks root)))
    (is (string= "" (%git-in root "config" "--get" "core.hooksPath"))
        "an unarmed repo must stay unarmed, not point at a directory that does not exist")))

(test arming-outside-a-repo-says-so-instead-of-claiming-success
  ;; :NO-REPO and :ARMED must not be the same silence. `cons conform' runs before `git
  ;; init' often enough that this is the common path, and a project whose installer said
  ;; nothing would carry an inert hook with no way to notice.
  (with-temp-dir (root)
    (%touch-hook root)
    (is (eq :no-repo (cons/conform::%arm-hooks root)))))

(test arming-will-not-write-to-a-parent-repository
  ;; A generated project nested inside another checkout: `git rev-parse' succeeds there and
  ;; reports the PARENT. Arming would then edit a repo this installer was never pointed at,
  ;; and would silently take over its hooks.
  (with-temp-dir (root)
    (%touch-hook root)
    (%init-repo root)
    (let ((child (ensure-directories-exist (merge-pathnames "child/" root))))
      (%touch-hook child)
      (is (eq :no-repo (cons/conform::%arm-hooks child)))
      (is (string= "" (%git-in root "config" "--get" "core.hooksPath"))
          "the parent repo's config must be untouched"))))

(test a-message-that-describes-the-rule-is-not-a-message-that-breaks-it
  ;; The footer pattern was unanchored, so the commit introducing the hook was refused by
  ;; the hook, for saying what it refuses. A guard that cannot tell description from
  ;; violation punishes exactly the people who write the documentation.
  (with-temp-dir (root)
    (%conform-repo root)
    (is (= 0 (%commit-exit root (format nil "docs: explain why we strip the Generated with [Claude Code] footer~%"))))
    (is (= 0 (%commit-exit root (format nil "docs: a commit must not carry Co-Authored-By for an AI~%"))))
    ;; ...and the real footer, at the start of a line, still refused.
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Generated with [Claude Code](https://claude.com/claude-code)~%"))))))

(test the-hook-refuses-the-harness-pull-request-boilerplate-too
  ;; The trailer is not the only thing a harness injects; it also appends a `Generated
  ;; with Claude Code' line to pull-request bodies, which lands in a commit message
  ;; whenever someone squash-merges with the PR body as the message.
  (with-temp-dir (root)
    (%conform-repo root)
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Generated with [Claude Code](https://claude.com/claude-code)~%"))))
    ;; Both directions: a human co-author is not an AI, and must still commit.
    (is (= 0 (%commit-exit root (format nil "feat: work~%~%Co-Authored-By: Bob Calco <bob@example.com>~%"))))))

(test the-hook-refuses-session-trailers-and-session-links
  ;; The maintainer widened the rule on 2026-12-14: besides the co-author trailer and the
  ;; generated-with footer, a harness can add a Claude-Session trailer or a bare link to
  ;; the session. Each is refused; prose that mentions them is not.
  (with-temp-dir (root)
    (%conform-repo root)
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Claude-Session: https://claude.ai/code/session_01AbC~%"))))
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%https://claude.ai/code/session_01AbC~%"))))
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Session: https://claude.ai/code/session_01AbC~%"))))
    (is (= 1 (%commit-exit root (format nil "feat: work~%~%Generated by [Claude Code](https://claude.ai/code)~%"))))
    ;; Both directions: a message that describes the rule still commits.
    (is (= 0 (%commit-exit root (format nil "docs: no claude.ai/code/session links or Claude-Session trailers~%"))))
    (is (= 0 (%commit-exit root (format nil "docs: say why a Generated by line is refused~%"))))))

(test claude-md-stays-light-and-defers-to-agents-md
  ;; CLAUDE.md is always loaded, so it carries pointers rather than a second copy of the
  ;; spec. This is the check that catches the two files drifting back together.
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (let ((claude (%slurp root "CLAUDE.md")))
      (is (< (count #\Newline claude) 30))
      (is (not (search "2-space indent" claude)))    ; AGENTS.md owns house style
      (is (not (search "(A * B -> C)" claude))))))   ; AGENTS.md owns the Coalton gotchas

;;; --- the data doctrine the pack teaches (pre-publication issue 353) -----------------------------
;;; The generated text told every scaffolded project to write through `insert!'. Nothing in
;;; the tree called it, because `insert!' cannot stamp entity metadata yet (#93). The
;;; maintainer ruled that the text should say what is true today. These assert the generated
;;; files, not the source that generates them, because the file is what a reader gets.

(defun %doctrine-files ()
  "The three generated files that teach the changeset doctrine."
  (list "AGENTS.md"
        ".cursor/rules/codelisperer.mdc"
        ".claude/skills/mnemosyne-data/SKILL.md"))

(test the-pack-still-teaches-cast-and-validate
  "The doctrine is right and must not be deleted to make the discrepancy go away. `cast',
`validate-*' and `insert!' exist, are exported and are tested; what was missing was a caller."
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (dolist (f (%doctrine-files))
      (let ((text (%slurp root f)))
        (is (search "cast" text) "~A should still teach cast" f)
        (is (search "validate" text) "~A should still teach validate" f)))))

(test the-pack-does-not-tell-a-reader-to-write-through-insert
  "The unqualified rule. Every mention of `insert!' must now carry the qualification, so a
scaffolded project is not handed a rule the framework does not keep."
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (dolist (f (%doctrine-files))
      (let ((text (%slurp root f)))
        (is-false (search "validate -> insert!" text)
                  "~A states the unqualified rule" f)
        (is-false (search "then `insert!`" text)
                  "~A states the unqualified rule" f)))))

(test every-mention-of-insert-says-why-it-is-not-the-default
  "A qualification that appears in one file and not another is the same defect one copy over."
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (dolist (f (%doctrine-files))
      (let ((text (%slurp root f)))
        (when (search "insert!" text)
          (is (search "#93" text)
              "~A mentions insert! without naming what blocks it" f))))))

(test the-pack-names-the-builder-as-the-write-path
  (with-temp-dir (root)
    (cons/conform:install-conformance root :name "widget" :with-claude t)
    (dolist (f (%doctrine-files))
      ;; "builder", not "query builder": the generated files are hard-wrapped, so a
      ;; two-word phrase can land across a line break and the search fails while the text
      ;; is correct. AGENTS.md wrapped exactly there on the first run.
      (is (search "builder" (%slurp root f))
          "~A should name the builder as today's write path" f))))

;;; --- the hook's line endings (#194) ------------------------------------------
;;;
;;; A generated project had no .gitattributes, so a Windows clone with core.autocrlf=true
;;; checked the hook out with CRLF line endings. Linux git working in that checkout (WSL, a
;;; mounted container) then refused every commit: "env: 'sh\r': No such file or directory".

(defun %octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let* ((buf (make-array (file-length s) :element-type '(unsigned-byte 8)))
           (n (read-sequence buf s)))
      (subseq buf 0 n))))

(test a-hook-checked-out-with-autocrlf-has-no-carriage-returns
  ;; core.autocrlf=true is set on the CLONE, so this runs the Windows default on every
  ;; platform: git converts on checkout wherever the setting says to.
  (with-temp-dir (root)
    (%conform-repo root)
    (%git-checked root "add" "-A")
    (%git-checked root "commit" "-q" "-m" "generated")
    (with-temp-dir (clone-parent)
      (let ((clone (merge-pathnames "clone/" clone-parent)))
        (%git-checked clone-parent "clone" "-q" "-c" "core.autocrlf=true"
                      (uiop:native-namestring root) (uiop:native-namestring clone))
        ;; Both values are computed before asserting, so each check reports on its own: the
        ;; carriage-return count is the property, and it must show even when the attribute is
        ;; missing, which is exactly when it goes wrong.
        (let* ((attrs (merge-pathnames ".gitattributes" clone))
               (has-line (and (probe-file attrs)
                              (search ".githooks/* text eol=lf" (uiop:read-file-string attrs))
                              t))
               (crs (count 13 (%octets (merge-pathnames ".githooks/commit-msg" clone)))))
          (is-true has-line "the generated project must carry the attribute that keeps hooks LF")
          (is (zerop crs)
              "the hook was checked out with ~D carriage returns; a Linux sh cannot run it" crs))))))

(test an-existing-gitattributes-is-extended-not-replaced
  (with-temp-dir (root)
    (with-open-file (s (merge-pathnames ".gitattributes" root) :direction :output)
      (write-string "*.png binary" s))            ; no trailing newline, on purpose
    (cons/conform:install-conformance root)
    (cons/conform:install-conformance root :force t)
    (let ((lines (remove "" (uiop:split-string (%slurp root ".gitattributes")
                                               :separator '(#\Newline))
                         :test #'string=)))
      (is (equal "*.png binary" (first lines))
          "the project's own line must survive, on a line of its own: ~S" lines)
      (is (= 1 (count ".githooks/* text eol=lf" lines :test #'string=))
          "the hook line must be added exactly once, however often the pack is installed: ~S"
          lines))))

(test re-running-conform-repairs-a-project-generated-before-the-fixes
  "A project generated before #143 and #194 has its hook committed as 100644 and no eol line.
Re-running `cons conform' without --force is how it picks the fixes up, and that used to
change nothing, because the hook already existed and every step after writing it was skipped."
  (with-temp-dir (root)
    (%git-checked root "init" "-q")
    (%git-checked root "config" "user.name" "Hook Test")
    (%git-checked root "config" "user.email" "hook-test@example.invalid")
    (%git-checked root "config" "commit.gpgsign" "false")
    ;; The old state, built directly: a hook of the project's own, committed as 100644.
    (let ((hook (merge-pathnames ".githooks/commit-msg" root)))
      (ensure-directories-exist hook)
      (with-open-file (s hook :direction :output)
        (format s "#!/bin/sh~%# the project's own hook~%exit 0~%")))
    (%git-checked root "add" "-A")
    (%git-checked root "update-index" "--chmod=-x" ".githooks/commit-msg")
    (%git-checked root "commit" "-q" "-m" "generated before the fixes")
    (cons/conform:install-conformance root)                  ; no :force
    (let* ((staged (%git-in root "ls-files" "-s" ".githooks/commit-msg"))
           (mode (subseq staged 0 (min 6 (length staged))))
           (attrs (merge-pathnames ".gitattributes" root))
           ;; A missing file reads as empty, so the check below reports instead of erroring.
           (lines (uiop:split-string (if (probe-file attrs) (uiop:read-file-string attrs) "")
                                     :separator '(#\Newline))))
      (is (string= "100755" mode)
          "a re-run must record the existing hook as executable; git ls-files -s says: ~S" staged)
      (is (= 1 (count ".githooks/* text eol=lf" lines :test #'string=))
          "a re-run must add the eol line exactly once: ~S" lines)
      (is (search "the project's own hook" (%slurp root ".githooks/commit-msg"))
          "without --force the existing hook's content must be left alone"))))
