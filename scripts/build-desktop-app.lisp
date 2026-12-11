;;;; build-desktop-app.lisp --- dump a Hyperion desktop app to a native binary.
;;;;
;;;;     sbcl --dynamic-space-size 4096 --script scripts/build-desktop-app.lisp \
;;;;          --system hyperion/examples/coalton-repl \
;;;;          --entry  hyperion/examples/coalton-repl:main \
;;;;          --name   coalton-repl \
;;;;          --version 0.1.0 \
;;;;          [--out dist] [--icon path/to/app.ico] [--window-icon path/to/window.png]
;;;;          [--carry path/to/lib [--carry-license path/to/license] ...]
;;;;          [--product NAME] [--display-name TEXT] [--public-key-file PATH]
;;;;          [--update-source github=URL|s3=URL ...] [--default-channel NAME] [--release]
;;;;          [--compress]
;;;;
;;;; --compress dumps a zstd-compressed core, smaller on disk and slower to start, on every OS.
;;;; It needs an SBCL built with core compression (scripts/build-sbcl.sh builds one), and the
;;;; build stops at once, before loading the app, on an SBCL without it. On macOS the core stays
;;;; a separate file beside the runtime and the launcher, so the bundle can still be signed;
;;;; the runtime then links libzstd, which the build carries like any other library it links
;;;; (ADR-0014, #1428).
;;;;
;;;; --product, --display-name, --public-key-file, --update-source, --default-channel and
;;;; --release set hyperion/update's settings in the dumped image: its product name, signing
;;;; key, update sources and default channel, each only when given. See
;;;; scripts/release-settings.lisp (#408).
;;;;
;;;; --icon is used on Windows only: see "Windows: the executable's icon" below.
;;;; --window-icon is the icon for the app's window on every OS, carried in the bundle (#74).
;;;;
;;;; --carry, which may be given more than once, names a native library of the app's own
;;;; (outside this tree's vendor/) to copy into the bundle, with its license text. If the
;;;; image has the library open, the shipped app opens the copy beside its executable when it
;;;; starts. Its license text is found beside it or in the directory above; --carry-license,
;;;; after a --carry, names it instead, as for a public-domain library that ships none. See
;;;; scripts/carry-natives.lisp (#78).
;;;;
;;;; An app that loads cl-sqlite carries the tree's pinned SQLite without a --carry, and the
;;;; build stops, naming the command, when it has not been built:
;;;;     sbcl --script scripts/build-sqlite.lisp
;;;; An app that already passes --carry for its own sqlite3.dll or libsqlite3 keeps its own
;;;; (#899, ADR-0013's amendment of 2026-10-24).
;;;;
;;;; The command is IDENTICAL on Linux / macOS / Windows -- which is the whole point:
;;;; SBCL cannot cross-compile (save-lisp-and-die dumps an image for the HOST platform
;;;; only), so every OS builds its own on a native CI runner, and the only way that stays
;;;; maintainable is if the three runners invoke exactly the same thing.
;;;; See hyperion/docs/desktop-distribution-design.md and ADR-0010.
;;;;
;;;; Output: <out>/<name>-<version>-<os>-<arch>/ containing the dumped image, the native
;;;; hyperion-view beside it (where hyperion/desktop:default-launcher looks), and a
;;;; VERSION file. That directory is what the per-OS installer packages. On macOS the dumped
;;;; image is three files instead of one: <name> (a small launcher), sbcl (the runtime) and
;;;; sbcl.core (#98, #332; see the dump step at the end).
;;;;
;;;; This is scripting, not framework: `cons desktop build` absorbs it (ADR-0007).

;;; The contribs the app image carries; a contrib that does not load stops the build (#1099).
;;; Before (require :asdf), because ASDF is a contrib too and is on the list; see
;;; bake-contribs.lisp. Each re-exec'd child below runs this again, which takes a second.
(load (merge-pathnames "bake-contribs.lisp"
                       (make-pathname :name nil :type nil :version nil
                                      :defaults (or *load-truename* *load-pathname*))))
(funcall (read-from-string "ouranos-bake:bake-contribs-or-die")
         "build-desktop-app" "the app image")

(require :asdf)
(load (merge-pathnames "human-path.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))   ; how a path is printed (#168)
(load (merge-pathnames "fs.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))   ; aion/fs:delete-tree (#347)
(load (merge-pathnames "carry-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; an app's own libraries (#78)
(load (merge-pathnames "lazy-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; the tree's own libraries (#481)
(load (merge-pathnames "bundle-sources.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; a library that travels with its source (#429)
(load (merge-pathnames "tree-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; carrying them (#513)
(load (merge-pathnames "missing-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; a native file not found (#956)

;;; --- argv -------------------------------------------------------------------
(defun argv-value (name &optional default)
  (let ((tail (member name (rest sb-ext:*posix-argv*) :test #'string=)))
    (or (second tail) default)))

(defparameter *system*  (or (argv-value "--system")  (error "build-desktop-app: --system is required")))
(defparameter *entry*   (or (argv-value "--entry")   (error "build-desktop-app: --entry is required")))
(defparameter *name*    (or (argv-value "--name")    (error "build-desktop-app: --name is required")))
(defparameter *version* (or (argv-value "--version") "0.0.0"))
(defparameter *out*     (argv-value "--out" "dist"))
(defparameter *compress* (and (member "--compress" (rest sb-ext:*posix-argv*) :test #'string=) t)
  "Whether --compress was given: dump a compressed core (#1428).")
(defun compress-args ()
  "--compress again, for a build that re-runs itself as a child, which is the one that dumps."
  (and *compress* (list "--compress")))
;;; Checked here, before the minutes-long load, for the same reason as --carry below. The same
;;; test as ouranos-dump:compression-supported-p, which is loaded later and checks again.
(when (and *compress* (not (member :sb-core-compression *features*)))
  (format *error-output* "~&build-desktop-app: --compress needs an SBCL built with core compression, and this one (~A, ~A) was built without it. scripts/build-sbcl.sh builds one; or build without --compress.~%"
          (lisp-implementation-version) sb-ext:*runtime-pathname*)
  (sb-ext:exit :code 3))
;;; --allow-missing-natives: go on, with a warning, when hyperion-view or a library the runtime
;;; links against is missing. Without it the build stops and names the file (#956).
(defparameter *allow-missing-natives*
  (ouranos-missing-natives:allow-missing-p (rest sb-ext:*posix-argv*)))
(defun allow-missing-args ()
  "--allow-missing-natives again, for a build that re-runs itself as a child (#956): the child is
the one that carries the files and would otherwise stop."
  (and *allow-missing-natives* (list ouranos-missing-natives:+allow-option+)))
(defparameter *missing-natives* '()
  "The native files this build went on without, newest first, for the summary line.")

(defun %missing-native (name path build-command)
  "NAME, at PATH, should be carried and is not there. Stop the build, naming it and BUILD-COMMAND,
unless --allow-missing-natives was given; then warn and record it for the summary (#956)."
  (cond (*allow-missing-natives*
         (format *error-output* "~&~A" (ouranos-missing-natives:allowed-message
                                         name (human-path:human-path path)))
         (push name *missing-natives*))
        (t
         (format *error-output* "~&~A" (ouranos-missing-natives:refusal-message
                                         name (human-path:human-path path) build-command))
         (finish-output *error-output*)
         (sb-ext:exit :code 3))))

;;; The release settings (#408), parsed and checked here, before anything is built, so a bad one
;;; stops the build at once. They are set in the image just before the dump.
(load (merge-pathnames "release-settings.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
(defparameter *release-settings*
  (handler-case (ouranos-release-settings:parse-release-settings (rest sb-ext:*posix-argv*) :name *name*)
    (ouranos-release-settings:release-settings-refused (e)
      (format *error-output* "~&build-desktop-app: ~A~%" e)
      (sb-ext:exit :code 2))))

(defun release-args ()
  "The release options, for a re-run of this build to see the same ones."
  (ouranos-release-settings:release-settings-argv (rest sb-ext:*posix-argv*)))
(defparameter *carry*
  (handler-case (ouranos-carry:declared-carries (rest sb-ext:*posix-argv*))
    (ouranos-carry:carry-refused (e)
      (format *error-output* "~&build-desktop-app: ~A~%" e)
      (sb-ext:exit :code 3))))

;;; Checked here, before the minutes-long load, so a mistyped path is reported at once.
;;; CARRY-DECLARED-LIBRARIES checks it again, with the rest of its rules, before copying.
;;; Each path is the operating system's name for the file, so it is read with
;;; UIOP:PARSE-NATIVE-NAMESTRING: as a Lisp namestring, a folder named lib [x] is a wild
;;; pathname that PROBE-FILE refuses with an error (#1145).
(loop for (path . licenses) in *carry*
      do (dolist (file (cons path licenses))
           (unless (probe-file (uiop:parse-native-namestring file))
             (format *error-output* "~&build-desktop-app: ~:[--carry~;--carry-license~] ~A: no such file.~%"
                     (not (eq file path)) file)
             (sb-ext:exit :code 3))))

(defun carry-args ()
  "The --carry and --carry-license arguments again, for a build that re-runs itself under a
patched runtime."
  (ouranos-carry:carry-arguments *carry*))

;;; --window-icon: the icon for the app's WINDOW, carried into the bundle as
;;; `window-icon.<type>' so hyperion/desktop:run-app finds it beside the executable on any
;;; machine (#74). An app names its icon by a path in its source tree, and in a dumped image
;;; that is the build machine's path, so a friend's copy had no window icon and no message
;;; said so. Give the format the platform reads: .ico on Windows, .png on Linux and macOS.
;;; This is not --icon below, which sets only the .exe's own icon in Explorer.
(defparameter *window-icon*
  (let ((given (argv-value "--window-icon")))
    (when given
      (let ((found (probe-file given)))
        (unless found (error "build-desktop-app: no such window icon file: ~A" given))
        (namestring found)))))

(defun %window-icon-args ()
  "--window-icon for a re-run of this script, which has to carry the icon too."
  (when *window-icon* (list "--window-icon" *window-icon*)))

;; The repo root -- the PARENT of scripts/. NB: pathname-directory-pathname is idempotent
;; on a directory, so applying it twice does NOT go up a level; parent-directory-pathname does.
(defparameter *root*
  (uiop:pathname-parent-directory-pathname
   (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))

;;; --- macOS: the runtime's OWN linked libraries (ADR-0014) -----------------------
;;;
;;; ADR-0013 covers libraries the IMAGE opens with dlopen: they are resolved in Lisp, by
;;; absolute path, from beside the running image. It states that macOS needs no
;;; `install_name_tool`, and for that class it is right.
;;;
;;; It does not cover the libraries the SBCL RUNTIME ITSELF is linked against. A Homebrew
;;; SBCL carries `LC_LOAD_DYLIB /opt/homebrew/opt/zstd/lib/libzstd.1.dylib` (zstd, for core
;;; compression), and `save-lisp-and-die` prepends that runtime verbatim -- so every image
;;; we dump inherits a hard dependency on a Homebrew path. It is not weak and not lazy:
;;; dyld resolves it at process start, so a Mac without Homebrew zstd never reaches `main`.
;;; Invisible on any developer's Mac, which is exactly the shape of the libev bug.
;;;
;;; The obvious fix does not work. `install_name_tool` REFUSES a dumped image --
;;; "the __LINKEDIT segment does not cover the end of the file" -- because
;;; save-lisp-and-die appends the Lisp core past the end of the Mach-O. Nor does binding
;;; `sb-ext:*runtime-pathname*`: that is a Lisp special, while the prepended bytes come
;;; from the C runtime's own path.
;;;
;;; So we patch the runtime that PERFORMS the dump, before it dumps. A bare runtime is an
;;; ordinary Mach-O, so `install_name_tool` accepts it; the image then inherits
;;; `@executable_path/<lib>` and finds the copy we carry beside it. Verified in both
;;; directions: with the dylib present it runs, and with it removed dyld reports
;;; `Library not loaded: @executable_path/libzstd.1.dylib`.
;;;
;;; `install_name_tool`/`otool`/`codesign` are Xcode Command Line Tools -- the platform's
;;; own first-party toolchain, which the house rule allows on the BUILD path (it excludes
;;; third-party build drivers like patchelf, and anything on the LOAD path).

(defun run-capturing (program &rest args)
  "PROGRAM's stdout as a string, or NIL if it cannot be run."
  (handler-case
      (uiop:run-program (cons program args) :output :string :error-output nil)
    (error () nil)))

(defun non-system-linked-libraries (binary)
  "Absolute paths of BINARY's LC_LOAD_DYLIB entries that are not OS-provided.
/usr/lib and /System are present on every Mac by definition (and live in the dyld shared
cache); anything else came from the machine that built this SBCL and will not be there."
  (let ((out (run-capturing "otool" "-L" (namestring binary)))
        (found '()))
    (when out
      (with-input-from-string (in out)
        (read-line in nil)                      ; the file's own name
        (loop for line = (read-line in nil)
              while line
              do (let* ((trimmed (string-trim '(#\Space #\Tab #\Return) line))
                        (space (position #\Space trimmed))
                        (path (subseq trimmed 0 (or space (length trimmed)))))
                   (when (and (plusp (length path))
                              (eql #\/ (char path 0))
                              (not (uiop:string-prefix-p "/usr/lib/" path))
                              (not (uiop:string-prefix-p "/System/" path)))
                     (pushnew path found :test #'string=))))))
    (nreverse found)))

(defun patch-runtime (runtime dependencies target)
  "Copy RUNTIME to TARGET with each of DEPENDENCIES repointed at @executable_path, and
re-sign it. Returns TARGET, or NIL if any step failed.

Re-signing is not optional on Apple silicon: install_name_tool invalidates the signature,
and macOS refuses to execute an arm64 binary whose signature does not verify. Ad-hoc
(`-s -`) is what SBCL itself ships with."
  (ensure-directories-exist target)
  (when (probe-file target) (delete-file target))
  (uiop:copy-file runtime target)
  ;; copy-file carries neither the write bit (install_name_tool needs it) nor the execute
  ;; bit (we are about to run this thing).
  (uiop:run-program (list "chmod" "u+wx" (namestring target)) :ignore-error-status t)
  (handler-case
      (progn
        (dolist (dep dependencies)
          (uiop:run-program (list "install_name_tool" "-change" dep
                                  (format nil "@executable_path/~A" (file-namestring dep))
                                  (namestring target))
                            :error-output nil))
        (uiop:run-program (list "codesign" "--force" "--sign" "-" (namestring target))
                          :error-output nil)
        ;; The patched runtime now resolves these against ITS OWN directory, and we are
        ;; about to execute it -- so they have to sit beside it here too, not only in the
        ;; finished bundle.
        (dolist (dep dependencies)
          (let ((source (probe-file dep)))          ; resolve the symlink, keep its name
            (when source
              (uiop:copy-file source (merge-pathnames (file-namestring dep) target)))))
        target)
    (error (e)
      (warn "build-desktop-app: could not patch the runtime (~A); the image will keep its build-machine library paths." (type-of e))
      nil)))

;;; THE PATCHED RUNTIME IS A BUILD INTERMEDIATE (#270). Both re-runs below, macOS's for linked
;;; libraries and Windows's for the icon, build under a copy of the runtime in <out>/.runtime.
;;; The dump copies that runtime INTO the image, so nothing reads the copy once the child has
;;; exited. Left in <out> it rode along in every release artifact, which uploads all of dist/
;;; (2,404,352 bytes on Windows), and in any dist/ someone packaged by hand. So the parent
;;; removes it after the child exits, whatever the child's result.
(defun %remove-patched-runtime (patched)
  "Delete the .runtime directory holding PATCHED. A failure is reported, not raised: the build
itself already finished, and its exit code is what the caller returns."
  (let ((dir (uiop:pathname-directory-pathname patched)))
    (handler-case
        (progn
          (when (equal ".runtime" (car (last (pathname-directory dir))))
            (aion/fs:delete-tree dir :if-does-not-exist :ignore))
          (format t "~&build-desktop-app: removed the patched runtime (~A)~%" (uiop:native-namestring dir)))
      (error (e)
        (format t "~&build-desktop-app: could not remove the patched runtime ~A (~A); delete it before packaging ~A~%"
                (uiop:native-namestring dir) e *out*)))
    (finish-output)))

;;; --- the heap this bundle is born with (pre-publication issue 88) ---------------------------------
;;;
;;; A SHIPPED artifact, which is what makes this worse here than in bootstrap.lisp. The
;;; dumped app inherits the heap of the process that dumped it and cannot be given another
;;; afterwards, so every user of every bundle gets whatever heap CI happened to invoke SBCL
;;; with -- permanently, and with nothing about the artifact announcing it.
;;;
;;; desktop-release.yml passes --dynamic-space-size 4096 today, and an audit of the shipped
;;; macOS bundles confirmed 4096 MB in all three. So this is not a defect being fixed; it is
;;; a dependency on a flag in a workflow file that nobody checks. Drop it from that file and
;;; every published app silently gets 1 GB.
;;;
;;; DELIBERATELY BEFORE the patched-runtime re-exec below. That path already passes the
;;; right heap to its child, so macOS was incidentally covered while Windows and Linux --
;;; where *runtime-linked-deps* is empty and no re-exec happens -- were not. Running the
;;; heap guard first also means the expensive Coalton compile still happens exactly once, in
;;; whichever child ends up doing the work.
(load (merge-pathnames "heap-guard.lisp"
                       (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))

(ouranos-heap:ensure-heap (or *load-truename* *load-pathname*)
                          :reexec-var "OURANOS_DESKTOP_REEXEC"
                          :what "the app bundle")

;;; Set in the re-exec'd child so it does not patch and re-exec again.
(defparameter *patched-runtime-p* (uiop:getenv "OURANOS_PATCHED_RUNTIME"))

(defparameter *runtime-linked-deps*
  (when (and (uiop:os-macosx-p) (not *patched-runtime-p*))
    (non-system-linked-libraries sb-ext:*runtime-pathname*)))

(when *runtime-linked-deps*
  ;; Re-exec the whole build under a patched runtime. This happens BEFORE the system is
  ;; loaded, so the expensive Coalton compile runs exactly once, in the child.
  (let* ((patched (merge-pathnames (format nil "~A/.runtime/sbcl" *out*) *root*))
         (core (namestring sb-ext:*core-pathname*))
         (home (uiop:pathname-directory-pathname sb-ext:*core-pathname*)))
    (format t "~&build-desktop-app: the SBCL runtime links ~D non-system librar~:@P:~%"
            (length *runtime-linked-deps*))
    (dolist (d *runtime-linked-deps*) (format t "~&    ~A~%" d))
    (format t "~&build-desktop-app: re-running the build under a patched runtime so the dumped~%")
    (format t "~&                   image points at @executable_path instead (ADR-0014).~%")
    (finish-output)
    (if (patch-runtime sb-ext:*runtime-pathname* *runtime-linked-deps* patched)
        (let ((code (nth-value
                     2 (uiop:run-program
                        (append (list (namestring patched) "--core" core
                                      "--dynamic-space-size" (princ-to-string ouranos-heap:*wanted-heap-mb*)
                                      "--script" (namestring (or *load-truename* *load-pathname*)))
                                (list "--system" *system* "--entry" *entry*
                                      "--name" *name* "--version" *version* "--out" *out*)
                                (%window-icon-args)
                                (carry-args)
                                (release-args)
                                (allow-missing-args)
                                (compress-args))
                        :output t :error-output t :ignore-error-status t
                        ;; The child's own runtime now says @executable_path, so it cannot
                        ;; rediscover which files to carry -- it is told.
                        :environment (append (list (format nil "OURANOS_PATCHED_RUNTIME=~A" (namestring patched))
                                                   (format nil "OURANOS_CARRY_DYLIBS=~{~A~^:~}" *runtime-linked-deps*)
                                                   (format nil "SBCL_HOME=~A" (namestring home)))
                                             (remove-if (lambda (e)
                                                          (some (lambda (p) (uiop:string-prefix-p p e))
                                                                '("OURANOS_PATCHED_RUNTIME=" "OURANOS_CARRY_DYLIBS=" "SBCL_HOME=")))
                                                        (sb-ext:posix-environ)))))))
          (%remove-patched-runtime patched)
          (sb-ext:exit :code code))
        ;; Unpatched, the image still points at the build machine's copies, and none of them is
        ;; carried: OURANOS_CARRY_DYLIBS is set only for the child above. Each is therefore a
        ;; missing file the bundle needs, refused unless --allow-missing-natives (#963's review).
        (progn
          (format t "~&build-desktop-app: the runtime could not be patched, so the libraries it links against are not carried.~%")
          (dolist (dep *runtime-linked-deps*)
            (%missing-native (file-namestring dep) dep
                             "fix the install_name_tool or codesign error above, so the runtime can be patched (ADR-0014)"))))))

;;; --- Windows: the executable's icon (#72) ----------------------------------------
;;;
;;; The icon Explorer, the taskbar and shortcuts show for an .exe is a resource inside the
;;; file. It cannot be added to the dumped image: the Win32 resource-update API rewrites the
;;; file without the Lisp core that save-lisp-and-die appends after the PE, and the image
;;; then dies at start with "Can't find sbcl.core" (measured; windows-set-icon.ps1 has the
;;; numbers). So this does what the macOS block above does: put the change into a copy of
;;; the runtime and re-run the build under that copy, because the dump copies the running
;;; runtime into the image byte for byte.
;;;
;;; On Linux and macOS the icon belongs to the package rather than the binary, so
;;; build-appimage.sh and build-dmg.sh take it, and --icon here is ignored with a note.
(defparameter *icon* (argv-value "--icon"))

(when *icon*
  (unless (probe-file *icon*)
    (error "build-desktop-app: no such icon file: ~A" *icon*))
  (unless (uiop:os-windows-p)
    (format t "~&build-desktop-app: --icon applies on Windows only; on this OS build-appimage.sh or build-dmg.sh sets it.~%")))

;;; --- Windows: the build runs in a child, and this process finishes the bundle (#98) ------
;;;
;;; A Windows bundle is <name>.exe (the launcher), sbcl-runtime.exe and sbcl.core, and the
;;; launcher is compiled with sbcl.core's SHA-256 so it can refuse a core that was changed
;;; after the build (#98, step 2). The core exists only once SAVE-LISP-AND-DIE has run, and that
;;; ends the process that runs it, so the process that dumps cannot compile the launcher. On
;;; Windows this process therefore runs the build again as a child, which loads the app and
;;; dumps the core, and then hashes the core and compiles the launcher itself.
;;;
;;; The child runs under a copy of the runtime carrying --icon when one is given, because the
;;; child copies the runtime it runs under into the bundle as sbcl-runtime.exe (#72).

(defun %windows-child-runtime ()
  "The runtime the Windows child runs under, and whether it is a copy this build made: a copy
carrying --icon when one is given, otherwise this process's own runtime."
  (if (null *icon*)
      (values sb-ext:*runtime-pathname* nil)
      (let ((patched (merge-pathnames (format nil "~A/.runtime/sbcl.exe" *out*) *root*))
            (helper (merge-pathnames "scripts/windows-set-icon.ps1" *root*)))
        (handler-case
            (progn
              (ensure-directories-exist patched)
              (when (probe-file patched) (delete-file patched))
              (uiop:copy-file sb-ext:*runtime-pathname* patched)
              (uiop:run-program (list "powershell" "-NoProfile" "-ExecutionPolicy" "Bypass"
                                      "-File" (namestring helper)
                                      (namestring patched) (namestring (probe-file *icon*)))
                                :output t :error-output t)
              (values patched t))
          (error (e)
            (format t "~&build-desktop-app: could not set the icon on a copy of the runtime (~A); continuing WITHOUT an icon on the runtime.~%" e)
            (values sb-ext:*runtime-pathname* nil))))))

(defun %run-windows-child (runtime)
  "Run this build again under RUNTIME, as the child that loads the app and dumps the core.
Returns the child's exit code."
  (let ((home (uiop:pathname-directory-pathname sb-ext:*core-pathname*)))
    (format t "~&build-desktop-app: building in a child process, then compiling the launcher with the core's SHA-256 (#98)~%")
    (finish-output)
    (nth-value
     2 (uiop:run-program
        (append
         (list (namestring runtime) "--core" (namestring sb-ext:*core-pathname*)
               "--dynamic-space-size" (princ-to-string ouranos-heap:*wanted-heap-mb*)
               "--script" (namestring (or *load-truename* *load-pathname*))
               "--system" *system* "--entry" *entry*
               "--name" *name* "--version" *version* "--out" *out*)
         (%window-icon-args)
         (carry-args)
         (release-args)
         (allow-missing-args)
         (compress-args))
        :output t :error-output t :ignore-error-status t
        ;; A copied runtime sits in <out>/.runtime, away from SBCL's own directory, so it is
        ;; told where its contribs are. OURANOS_PATCHED_RUNTIME marks the child, which then
        ;; does not come back here.
        :environment (append (list (format nil "OURANOS_PATCHED_RUNTIME=~A" (namestring runtime))
                                   (format nil "SBCL_HOME=~A" (namestring home)))
                             (remove-if (lambda (e)
                                          (some (lambda (p) (uiop:string-prefix-p p e))
                                                '("OURANOS_PATCHED_RUNTIME=" "SBCL_HOME=")))
                                        (sb-ext:posix-environ)))))))

(defun %file-sha256 (path)
  "PATH's SHA-256 as 64 lowercase hex digits, from `certutil -hashfile', which is in System32
on every supported Windows. Not a Lisp library, because this runs before Quicklisp is loaded;
not PowerShell's Get-FileHash, because Windows PowerShell started from a PowerShell 7 session
inherits its module path and then does not find that cmdlet (measured while writing this).
certutil prints the file's name, the hash, and a status line; older Windows separated the hash's
bytes with spaces. Signals an error naming certutil's output when no line is a hash."
  (let* ((out (uiop:run-program (list "certutil" "-hashfile" (uiop:native-namestring path) "SHA256")
                                :output :string))
         (hash (find-if (lambda (line)
                          (and (= 64 (length line)) (every (lambda (c) (digit-char-p c 16)) line)))
                        (mapcar (lambda (line) (remove-if (lambda (c) (member c '(#\Space #\Return))) line))
                                (uiop:split-string out :separator '(#\Newline))))))
    (unless hash
      (error "build-desktop-app: certutil gave no SHA-256 for ~A:~%~A" path out))
    (string-downcase hash)))



;;; --- the platform key, from the library that also serves the client (pre-publication issue 206) -------
;;;
;;; NOT DEFINED HERE. The key names the artifact this script produces and the update client
;;; looks that name up; the two must agree exactly or no update is ever delivered. When this
;;; script owned the definition, a consuming app -- which cannot load a build script -- wrote
;;; a second copy, and the two halves of one contract drifted with nothing comparing them.
;;;
;;; The naive derivation is wrong in a way that is silent and permanent: UIOP:ARCHITECTURE
;;; says :X64 on SBCL/Windows and :X86-64 on Linux, so a client computing its own key gets
;;; `windows-x64' against a manifest keyed `windows-x86-64', misses, and reports itself up
;;; to date forever.
;;;
;;; The source registry is initialised HERE, earlier than it used to be, precisely so this
;;; can be loaded before the platform guard below runs. aion/platform depends on nothing but
;;; UIOP, so it loads without Quicklisp.
;;; --- discovery + load ---------------------------------------------------------
(asdf:initialize-source-registry
 `(:source-registry (:tree ,*root*) :inherit-configuration))
(asdf:load-system "aion/platform")

;;; --- refusing an unverified platform (pre-publication issue 145) -------------------------------------
;;;
;;; THE ALLOW-LIST IS NOT DEFINED HERE ANY MORE. It lives beside the key generator, in
;;;
;;;     aion/src/platform/platform.lisp  ->  aion/platform:*verified-platforms*
;;;
;;; and that is the ONLY place to edit it. The binding below is a local alias, so the rest
;;; of this script reads as it always did; editing it HERE would move this build's answer
;;; without moving the client's, which is precisely the split pre-publication issue 206 exists to close -- the
;;; builder and the updater disagreeing about what a platform is called, silently, with the
;;; client concluding it is up to date forever.
;;;
;;; Only those keys are BUILT and VERIFIED: they are exactly the desktop-release matrix
;;; (.github/workflows/desktop-release.yml), and no other key has ever been produced by a
;;; real build. normalize-arch is deliberately WIDER than the list -- it maps every
;;; plausible spelling an unverified host might report, so such a host arrives here with a
;;; NAMED key to be refused by, rather than a mystery string that flows onward into a
;;; bundle directory name.
(defparameter *verified-platforms* aion/platform:*verified-platforms*)

;;; A platform key is a PROMISE, not a label. It names the bundle directory, it is what
;;; the update manifest keys on, and it is what a client matches itself against to decide
;;; that an update applies to it. So emitting a key we have never built on is worse than
;;; refusing to build: the artifact is indistinguishable from a tested one at every point
;;; downstream -- it packages, it is published, and it is offered as an update to real
;;; machines -- and the first thing that reports the difference is a user whose app does
;;; not start.
;;;
;;; windows-arm64 is the live case. platform-key would happily emit it, SBCL has shipped
;;; an official arm64 Windows MSI since 2.6.2, and NOTHING on that path has been run:
;;; not MSVC discovery (every vswhere query here asks for the x64 component), not libuv,
;;; not hyperion-view, not signing. CI cannot close it either -- the runners are x86-64.
;;; linux-arm64 and macos-x86-64 are in the same position and refused for the same reason.
;;;
;;; The escape hatch is for the person doing the verifying, not a way to ship past this:
;;; set OURANOS_ALLOW_UNVERIFIED_PLATFORM=1, work the checklist in pre-publication issue 145, and then
;;; MOVE THE KEY INTO *verified-platforms* so the next person does not need the override.
(defun die-unverified-platform (key)
  (let ((*standard-output* *error-output*))
    (format t "~&build-desktop-app: refusing to build for ~A -- an UNVERIFIED platform.~%~%" key)
    (format t "Verified platforms: ~{~A~^, ~}~%" *verified-platforms*)
    (format t "This host reports: (uiop:architecture) = ~S, (machine-type) = ~S~%~%"
            (uiop:architecture) (machine-type))
    (format t "Nothing on the ~A path has ever been run -- not toolchain discovery, not~%" key)
    (format t "libuv, not hyperion-view, not signing. A bundle built here would carry a~%")
    (format t "platform key that the update manifest treats exactly like a tested one.~%~%")
    (format t "If you are the one verifying it: set OURANOS_ALLOW_UNVERIFIED_PLATFORM=1,~%")
    (format t "work the checklist in pre-publication issue 145, then add ~S to *verified-platforms* in~%" key)
    (format t "scripts/build-desktop-app.lisp so the next person needs no override.~%")
    (finish-output))
  (sb-ext:exit :code 2))

;;; The override is read AFFIRMATIVELY, not for mere presence. `uiop:getenv` returns ""
;;; for a name that is exported with an empty value, and "" is true in Lisp -- so a bare
;;; `(uiop:getenv "OURANOS_ALLOW_UNVERIFIED_PLATFORM")` is switched OFF by
;;; OURANOS_ALLOW_UNVERIFIED_PLATFORM= and by =0 alike, which is the opposite of what the
;;; refusal message four lines above promises. The realistic accident is not someone
;;; typing =0: it is a CI expression or a shell that exports the name with an empty value,
;;; which is routine. This guard exists precisely to not be bypassed silently, so it
;;; accepts only what the message documents. (`uiop:getenvp` closes the empty case and is
;;; the tree's usual idiom -- see bootstrap.lisp -- but it still treats "0" as true.)
(defun env-affirmative-p (name)
  "True only for an explicit affirmative. A guard that can be switched off by an
empty string or by \"0\" is a guard that will be switched off by accident."
  (let ((v (uiop:getenv name)))
    (and v
         (member (string-downcase (string-trim " " v))
                 '("1" "true" "yes" "on")
                 :test #'string=)
         t)))

;;; Computed HERE, before the contribs and the multi-minute quickload below, so an
;;; unsupported host is told in a second rather than after the Coalton compile.
(defparameter *platform* (aion/platform:platform-key))
(defparameter *platform-verified-p*
  (aion/platform:verified-platform-p *platform*))

(unless (or *platform-verified-p* (env-affirmative-p "OURANOS_ALLOW_UNVERIFIED_PLATFORM"))
  (die-unverified-platform *platform*))

(format t "~&build-desktop-app: platform ~A~A~%" *platform*
        (if *platform-verified-p*
            ""
            " -- UNVERIFIED, OURANOS_ALLOW_UNVERIFIED_PLATFORM override in effect"))

;;; --- contribs ---------------------------------------------------------------
;;; A dumped STANDALONE executable cannot pull contribs from SBCL_HOME at runtime, so
;;; bake in everything the stack loads on demand NOW, while they are still reachable.
;;; (bootstrap.lisp does the same for bin/cons and explains the failure mode: a later
;;; in-image `(require :sb-cltl2)` fails with "System sb-cltl2 not found".) A Coalton app
;;; needs sb-cltl2 in particular, and the Coalton REPL compiles code at RUNTIME.
;;; --- Windows: finish the bundle the child dumped (#98) ---------------------------------------
;;;
;;; The launcher (scripts/windows-launcher.c) is compiled with MSVC, found as build-libuv.lisp
;;; finds it (scripts/msvc.lisp), after the child has dumped the core, so that it can carry the
;;; core's SHA-256. See "Windows: the build runs in a child" above.
(load (merge-pathnames "windows-launcher.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))

(defun %bundle-directory ()
  "The bundle directory this build writes: <out>/<name>-<version>-<platform>/."
  (merge-pathnames (format nil "~A/~A-~A-~A/" *out* *name* *version* *platform*) *root*))

(defun %compile-windows-launcher (target heap-mb core-sha256)
  "Compile scripts/windows-launcher.c to TARGET, starting the runtime with HEAP-MB megabytes
after checking that sbcl.core has CORE-SHA256. Exits with code 3, naming the reason, if MSVC is
missing or the compile fails."
  (multiple-value-bind (ok output)
      (ouranos-windows-launcher:compile-launcher
       target heap-mb (merge-pathnames (format nil "~A/.launcher/" *out*) *root*) core-sha256)
    (unless ok
      (format t "~&build-desktop-app: could not compile the Windows launcher, scripts/windows-launcher.c:~%~A~%" output)
      (format t "~&A Windows desktop app needs MSVC for its launcher, as a macOS one needs cc. The Build Tools with the C++ workload are enough:~%")
      (format t "~&  winget install --id Microsoft.VisualStudio.2022.BuildTools --override \"--quiet --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended\"~%")
      (sb-ext:exit :code 3))))

(defun %set-windows-icon (exe icon)
  "Write ICON into EXE with scripts/windows-set-icon.ps1, as the child's runtime copy gets it."
  (uiop:run-program (list "powershell" "-NoProfile" "-ExecutionPolicy" "Bypass"
                          "-File" (namestring (merge-pathnames "scripts/windows-set-icon.ps1" *root*))
                          (namestring exe) (namestring icon))
                    :output t :error-output t))

(defun %finish-windows-bundle (bundle)
  "Compile the launcher into BUNDLE for the sbcl.core the child dumped there, with that core's
SHA-256 and the child's heap, and write --icon into it. The icon goes in before any signing, which
a later step does: a resource update rewrites the file and drops an Authenticode signature
(measured on #98)."
  (let ((launcher (merge-pathnames (format nil "~A.exe" *name*) bundle))
        (core (merge-pathnames "sbcl.core" bundle))
        (heap-mb ouranos-heap:*wanted-heap-mb*))
    (unless (probe-file core)
      (format t "~&build-desktop-app: the child finished but wrote no ~A~%" (human-path:human-path core))
      (sb-ext:exit :code 3))
    (let ((sha (%file-sha256 core)))
      (%compile-windows-launcher launcher heap-mb sha)
      (when *icon*
        (%set-windows-icon launcher (probe-file *icon*)))
      (format t "~&build-desktop-app: launcher -> ~A (heap ~D MB, core SHA-256 ~A)~%"
              (human-path:human-path launcher) heap-mb sha))))

(when (and (uiop:os-windows-p) (not *patched-runtime-p*))
  (multiple-value-bind (runtime copied) (%windows-child-runtime)
    (let ((code (%run-windows-child runtime)))
      (when copied (%remove-patched-runtime runtime))
      (unless (eql code 0) (sb-ext:exit :code code))
      (%finish-windows-bundle (%bundle-directory))
      (sb-ext:exit :code 0))))

(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))

(format t "~&build-desktop-app: loading ~A (first Coalton compile takes minutes)~%" *system*)
(finish-output)
(funcall (read-from-string "ql:quickload") *system*)

;;; NO CL+SSL IN A macOS IMAGE (#905). On macOS, aion/http-client makes https requests over
;;; aion/tls and checks certificates with Security.framework, so it loads no cl+ssl there. Woo
;;; still does unless :WOO-NO-SSL is on *FEATURES* (#1310), and so may an app's own dependency.
;;; An image that does hold it opens an OpenSSL from the build machine's path when
;;; it starts, which a Mac without Homebrew does not have (#191), so it is refused here, before
;;; anything is written, rather than found by verify-bundle-macos.sh afterwards.
(when (and (uiop:os-macosx-p) (find-package "CL+SSL"))
  (format *error-output* "~&build-desktop-app: ~A loaded cl+ssl, so the bundle would need an OpenSSL from this machine's path. On macOS aion/http-client uses aion/tls and needs no cl+ssl (#905). Find what loaded it with (asdf:system-depends-on ...) on ~A's dependencies, or, if dexador did, delete dexador's compiled files, as loading aion/http-client explains.~%"
          *system* *system*)
  (sb-ext:exit :code 3))

;;; --- the bundle ---------------------------------------------------------------
(defparameter *bundle* (%bundle-directory))
(defparameter *vendor* (merge-pathnames "vendor/" *root*))
(setf ouranos-tree-natives:*bundle* *bundle*
      ouranos-tree-natives:*vendor* *vendor*)
(ensure-directories-exist *bundle*)

;;; The native webview launcher belongs BESIDE the image -- that is the first place
;;; hyperion/desktop:default-launcher looks in a shipped app. Built separately, per OS,
;;; by hyperion/hyperion-view/build.{sh,ps1} (which CI runs before this script).
;;; Needed only when the image loads hyperion/desktop: an app that does not opens no window, as
;;; the sqlite and uv probes do not (#956).
(let* ((exe (if (uiop:os-windows-p) "hyperion-view.exe" "hyperion-view"))
       (src (merge-pathnames (format nil "hyperion/hyperion-view/~A" exe) *root*))
       (dst (merge-pathnames exe *bundle*)))
  (ecase (ouranos-missing-natives:decide :needed (and (find-package "HYPERION/DESKTOP") t)
                                         :present (probe-file src)
                                         :allow *allow-missing-natives*)
    (:carry
     (uiop:copy-file src dst)
     ;; copy-file does not carry the executable bit on Unix.
     (unless (uiop:os-windows-p)
       (ignore-errors (uiop:run-program (list "chmod" "+x" (namestring dst))
                                        :ignore-error-status t)))
     (format t "~&build-desktop-app: launcher -> ~A~%" (human-path:human-path dst)))
    (:not-needed
     (format t "~&build-desktop-app: no launcher carried -- this image does not load hyperion/desktop.~%"))
    ((:refuse :allowed-missing)
     (%missing-native "hyperion-view" src
                      (if (uiop:os-windows-p)
                          "powershell -File hyperion/hyperion-view/build.ps1"
                          "./hyperion/hyperion-view/build.sh")))))

;;; --- native libraries (ADR-0013) ----------------------------------------------
;;; A dumped image is self-contained Lisp, not self-contained native code: every CFFI
;;; binding resolves a shared library BY NAME on the user's machine. That is how the first
;;; Linux bundle shipped and died with `Error opening shared object "libev.so.4"`.
;;;
;;; The rule is: WE CARRY WHAT WE BUILD. A library under vendor/ was produced by this tree
;;; from a pinned source (libuv.pin), so we know its version, provenance and license -- it
;;; goes beside the binary, where the running image looks for it. Platform libraries (libc,
;;; the CRT) are present everywhere by definition. System libraries with their own packaging
;;; story -- WebKitGTK, reached by hyperion-view rather than by the image -- belong to the
;;; packaging layer (the AppImage, the .app, the installer), not in here.
;;;
;;; Everything loaded is REPORTED either way, carried or not, with the reason. "Did we bundle
;;; everything?" should be answerable by reading this log, not by shipping and waiting.

;;; Waking, checking and carrying this tree's lazily loaded libraries is in tree-natives.lisp,
;;; shared with the build script `cons bin' runs (#513).

(defun carry-runtime-linked-libraries ()
  "Copy the libraries the RUNTIME links against into the bundle (macOS, ADR-0014).

The image's load commands were rewritten to `@executable_path/<name>` before the dump, so
each file must land beside the binary under exactly the name in the load command -- which
is the SYMLINK's name (libzstd.1.dylib), while the bytes come from its target
(libzstd.1.5.7.dylib). Copying the resolved file under the resolved name would satisfy
nothing."
  (let ((spec (uiop:getenv "OURANOS_CARRY_DYLIBS")))
    (when (and spec (plusp (length spec)))
      (dolist (dep (uiop:split-string spec :separator ":"))
        (let ((source (probe-file dep)))            ; resolves the symlink
          (cond
            ((null source)
             (%missing-native (file-namestring dep) dep
                              (format nil "install ~A, which the SBCL runtime links against, on this machine" dep)))
            (t
             (let ((dst (merge-pathnames (file-namestring dep) *bundle*)))
               (uiop:copy-file source dst)
               (uiop:run-program (list "chmod" "+x" (namestring dst)) :ignore-error-status t)
               (format t "~&  carry     ~A  <- ~A~%" (file-namestring dst) (human-path:human-path source))
               (handler-case (ouranos-carry:stamp-install-name dst :source source) ; #957, #1130
                 (ouranos-carry:carry-refused (e)
                   (format *error-output* "~&build-desktop-app: ~A~%" e)
                   (sb-ext:exit :code 3)))
               ;; Homebrew keeps the license at the formula prefix: <prefix>/lib/x.dylib
               ;; -> <prefix>/LICENSE*. We ship the code, so we ship the license.
               (let* ((prefix (uiop:pathname-parent-directory-pathname
                               (uiop:pathname-directory-pathname dep)))
                      (licenses (append (directory (merge-pathnames "LICENSE*" prefix))
                                        (directory (merge-pathnames "COPYING*" prefix)))))
                 (dolist (license licenses)
                   (let ((ldst (merge-pathnames
                                (format nil "LICENSES/~A-~A"
                                        (pathname-name (pathname (file-namestring dep)))
                                        (file-namestring license))
                                *bundle*)))
                     (ensure-directories-exist ldst)
                     (uiop:copy-file license ldst)
                     (format t "~&            + LICENSES/~A~%" (file-namestring ldst)))))))))))))

(format t "~&build-desktop-app: native libraries~%")
;; wake -> verify -> carry, each step named for the one thing it does. The verify pass is
;; separate because a step called `wake-lazy-natives' is a step about waking, and hanging
;; the shipping gate off it is how the missing check hid inside a step named for the check
;; we wanted (pre-publication issue 325).
(ouranos-tree-natives:wake-lazy-natives)
(ouranos-tree-natives:verify-natives-will-be-carried)
;; The app's own libraries go first, then the tree's SQLite when the app loads cl-sqlite
;; (#899): cl-sqlite opens it at load time, so it is closed before the dump and reopened from
;; the bundle at startup, as a --carry is. The step closes each one it carries, so the step
;; after it does not also list them as system libraries that are left out.
(defparameter *tree-carried* 0
  "How many of this tree's libraries the step below carried, for the summary line (#912).")
(handler-case
    (multiple-value-bind (tree-carries note) (ouranos-carry:tree-sqlite-carry *vendor* *carry*)
      (when note (format t "~&  ~A~%" note))
      (ouranos-carry:carry-declared-libraries *carry* *bundle* :vendor *vendor*
                                                               :tree-carries tree-carries)
      (setf *tree-carried* (length tree-carries)))
  (ouranos-carry:carry-refused (e)
    (format *error-output* "~&build-desktop-app: ~A~%" e)
    (sb-ext:exit :code 3)))
(ouranos-tree-natives:carry-native-libraries :already-carried *tree-carried*)
(carry-runtime-linked-libraries)
;; Each step above relinks only its own files. A library one step carried can need one another
;; step carried, such as a --carry libarchive that links the runtime's libzstd, so the
;; bundle's dylibs are relinked against each other once all three have run (#958's review).
(handler-case (ouranos-carry:relink-bundle *bundle*)
  (ouranos-carry:carry-refused (e)
    (format *error-output* "~&build-desktop-app: ~A~%" e)
    (sb-ext:exit :code 3)))
(format t "~&~A~%" (ouranos-missing-natives:missing-summary (reverse *missing-natives*)))

;;; VERSION is what a fresh install reports before the app has ever run, and what the
;;; installer reads. The authoritative value is the one baked into the image by the app
;;; itself; this file exists for the installer's and the updater's benefit.
(with-open-file (out (merge-pathnames "VERSION" *bundle*)
                     :direction :output :if-exists :supersede :if-does-not-exist :create)
  (format out "~A~%" *version*))

;;; The window icon, beside the executable, under the name hyperion/desktop looks for (#74).
(when *window-icon*
  (let ((target (merge-pathnames (format nil "window-icon.~(~A~)" (pathname-type *window-icon*))
                                 *bundle*)))
    (uiop:copy-file *window-icon* target)
    (format t "~&build-desktop-app: window icon -> ~A~%" (human-path:human-path target))))

;;; --- dump ---------------------------------------------------------------------
;;; Through scripts/dump-image.lisp, which keeps :save-runtime-options t on Linux (so the
;;; app's OWN argv reaches it, and the heap size in effect here is baked in; on macOS and
;;; Windows the launcher does both, see below) and also runs UIOP's dump
;;; and restore hooks. Without them the app kept this machine's temporary directory and fasl
;;; cache: an app built with the CI runner's TEMP and run by another user reported
;;; `C:\Users\runneradmin\AppData\Local\Temp\' as its temporary directory, and the updater
;;; failed to stage with "Can't create directory C:\Users\runneradmin" (#107).
;;;
;;; ON MACOS THE BUNDLE IS A LAUNCHER, THE RUNTIME AND THE CORE, not one dumped image (#98,
;;; #332). codesign cannot sign a dumped image, so a downloaded copy was reported as damaged
;;; with no way past it but a terminal; split, the .app signs ad hoc in build-dmg.sh and
;;; Gatekeeper offers Open Anyway. See scripts/macos-launcher.c for why the launcher exists:
;;; a core dumped without its runtime cannot keep the heap size or the app's own arguments.
(load (merge-pathnames "dump-image.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))

(defun %compile-macos-launcher (target heap-mb)
  "Compile scripts/macos-launcher.c to TARGET, starting the runtime with HEAP-MB megabytes.
Exits with code 3, naming the compiler's output, if it does not compile."
  (let ((source (merge-pathnames "macos-launcher.c"
                                 (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*)))))
    (multiple-value-bind (out err code)
        (uiop:run-program (list "cc" "-O2" "-Wall" (format nil "-DOURANOS_HEAP_MB=~D" heap-mb)
                                "-o" (namestring target) (namestring source))
                          :output :string :error-output :string :ignore-error-status t)
      (unless (eql code 0)
        (format t "~&build-desktop-app: could not compile the macOS launcher (cc exited ~A):~%~A~A~%"
                code out err)
        (format t "~&The Xcode Command Line Tools provide cc: xcode-select --install~%")
        (sb-ext:exit :code 3)))))

;;; A desktop app never consults the source tree this build ran in, which exists here and on
;;; the CI runner that built it and nowhere else (aion/platform:*search-source-tree*, #472). Its
;;; loaders still honour AION_*_LIBRARY and the operating system's own search. Set in the image
;;; just before it is dumped, so the dumped image keeps it.
(setf aion/platform:*search-source-tree* nil)

;;; hyperion/update's settings, from the release options (#408). Set here, in the image that is
;;; about to be dumped, for the same reason. An app that does not load hyperion/update gets
;;; none, and is refused if a release option was given.
(when (handler-case
          (ouranos-release-settings:apply-release-settings
           *release-settings*
           :given (ouranos-release-settings:settings-given-p (rest sb-ext:*posix-argv*)))
        (ouranos-release-settings:release-settings-refused (e)
          (format *error-output* "~&build-desktop-app: ~A~%" e)
          (sb-ext:exit :code 3)))
  (format t "~&build-desktop-app: release settings: product ~A, channel ~A, ~:[no signing key~;signing key set~], ~D update source~:P (each left as the app set it where not given)~%"
          (or (getf *release-settings* :product) "-") (or (getf *release-settings* :channel) "-")
          (getf *release-settings* :public-key) (length (getf *release-settings* :sources)))
  ;; RELEASE, after the settings are in the image and nothing can refuse them any more, and only
  ;; for what was given: the product, its display name and the default channel, one "key value"
  ;; line each, with the version, for the installer and the dmg script to read (#408).
  (let ((text (ouranos-release-settings:release-file-text *release-settings* *version*)))
    (when text
      (with-open-file (out (merge-pathnames "RELEASE" *bundle*)
                           :direction :output :if-exists :supersede :if-does-not-exist :create)
        (write-string text out)))))

(cond
  ((uiop:os-macosx-p)
    (let ((launcher (merge-pathnames *name* *bundle*))
          (runtime (merge-pathnames "sbcl" *bundle*))
          (core (merge-pathnames "sbcl.core" *bundle*))
          (heap-mb (floor (sb-ext:dynamic-space-size) (* 1024 1024))))
      ;; The runtime this build is running under: the patched copy when the re-run above
      ;; happened, so its load commands already say @executable_path and it is already signed.
      (uiop:copy-file sb-ext:*runtime-pathname* runtime)
      (uiop:run-program (list "chmod" "755" (namestring runtime)))
      (format t "~&build-desktop-app: runtime  -> ~A~%" (human-path:human-path runtime))
      (%compile-macos-launcher launcher heap-mb)
      (format t "~&build-desktop-app: launcher -> ~A (heap ~D MB)~%" (human-path:human-path launcher) heap-mb)
      (format t "~&build-desktop-app: dumping ~A -> ~A~:[~; (compressed)~]~%" *entry* (human-path:human-path core) *compress*)
      (finish-output)
      (funcall (read-from-string "ouranos-dump:dump-core")
               core (fdefinition (read-from-string *entry*)) :compression *compress*)))
  ((uiop:os-windows-p)
   ;; This is the child (see "Windows: the build runs in a child"). It writes the runtime and
   ;; the core; the parent then compiles <name>.exe with the core's SHA-256.
   (let ((runtime (merge-pathnames "sbcl-runtime.exe" *bundle*))
         (core (merge-pathnames "sbcl.core" *bundle*)))
     ;; The runtime this build is running under: the copy that carries --icon when one was
     ;; given, so Task Manager shows the app's icon for it too.
     (uiop:copy-file sb-ext:*runtime-pathname* runtime)
     (format t "~&build-desktop-app: runtime  -> ~A~%" (human-path:human-path runtime))
     (format t "~&build-desktop-app: dumping ~A -> ~A~:[~; (compressed)~]~%" *entry* (human-path:human-path core) *compress*)
     (finish-output)
     (funcall (read-from-string "ouranos-dump:dump-core")
              core (fdefinition (read-from-string *entry*)) :compression *compress*)))
  (t
   (let ((bin (merge-pathnames *name* *bundle*)))
     (format t "~&build-desktop-app: dumping ~A -> ~A~:[~; (compressed)~]~%" *entry* (human-path:human-path bin) *compress*)
     (finish-output)
     (funcall (read-from-string "ouranos-dump:dump-executable")
              bin (fdefinition (read-from-string *entry*)) :compression *compress*))))
