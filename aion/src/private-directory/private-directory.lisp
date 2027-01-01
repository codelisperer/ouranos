;;;; private-directory.lisp --- a directory that only the user running this process can open
;;;;
;;;; MAKE-DIRECTORY-PRIVATE takes a directory's permissions away from everybody else and then reads
;;;; them back; it signals DIRECTORY-NOT-PRIVATE when they are not as asked. On Windows a grant can
;;;; do nothing without an error, for example on a file system that keeps no access lists, so setting
;;;; them without looking would prove nothing. MAKE-PRIVATE-DIRECTORY makes a new directory and does
;;;; the same.
;;;;
;;;; The Windows half was written for hyperion/update's staging directory (pre-publication issue 264)
;;;; and moved here for the file that lets a CLI's tool server ask the app a question (#1618).

(defpackage #:aion/private-directory
  (:use #:cl)
  (:local-nicknames (#:rand #:aion/random))
  (:documentation "Directories that only the user running this process can open, checked after they are made.")
  (:export #:make-private-directory #:make-directory-private
           #:directory-not-private #:directory-not-private-detail #:directory-not-private-listing))

(in-package #:aion/private-directory)

(define-condition directory-not-private (error)
  ((detail :initarg :detail :reader directory-not-private-detail
           :documentation "What is wrong, starting with the directory's name.")
   (listing :initarg :listing :initform nil :reader directory-not-private-listing
            :documentation "On Windows, what icacls prints about the directory, or NIL."))
  (:report (lambda (c s) (format s "The directory ~A." (directory-not-private-detail c))))
  (:documentation "A directory could not be made private to this user, or that could not be checked."))

#+win32
(defparameter +acl-allowed-aliases+ '("BA" "SY")
  "SDDL aliases for Administrators and LocalSystem, which are allowed to open a
private directory.

Not a concession. Both already own the machine: Administrators can take ownership of any
object and rewrite its DACL, and LocalSystem is the OS. Denying them would be theatre --
the DACL that excluded them would be one `takeown' away -- and would break backup and
anti-malware software that legitimately needs to read there.

THIS LIST IS NOT WHERE A NEW ALIAS GOES. When pre-publication issue 446 found the check refusing `LA', adding it
here would have made both symptoms disappear and left the actual defect -- a SID compared
against an alias -- in place for every aliased account. An alias that turns up unexpectedly
is a question about `%principal-sids', not an entry here.")

#+win32
(defparameter +acl-allowed-sids+ '("S-1-5-32-544" "S-1-5-18")
  "The same two principals as `+ACL-ALLOWED-ALIASES+', as the SIDs those aliases denote.

Both lists, because the comparison happens in SID space and the DACL may spell these either
way, and because a host that cannot resolve an alias must still accept what it always did.
These two are absolute -- the same SID on every Windows machine -- which is why they can be
written down here and `LA' cannot.")

#+win32
(defun %run-capture (program args)
  "Run PROGRAM with ARGS and return stdout as a string, or NIL if it could not be run."
  (handler-case
      (uiop:run-program (cons program args) :output '(:string :stripped t)
                        :error-output nil :ignore-error-status t)
    (error () nil)))

#+win32
(defun %current-user-sid ()
  "This process's user SID as a string, or NIL when it cannot be determined.

The SID rather than the name, because the name is not stable to compare against: `whoami'
prints DOMAIN\\user, icacls prints a localised BUILTIN\\..., and the two agree only on the
machine the code was written on."
  (let ((out (%run-capture "whoami" '("/user" "/fo" "csv" "/nh"))))
    (when out
      (let* ((comma (position #\, out))
             (sid (and comma (string-trim '(#\" #\Space #\Tab #\Return #\Newline)
                                          (subseq out (1+ comma))))))
        (when (and sid (uiop:string-prefix-p "S-1-" sid)) sid)))))

#+win32
(defun %acl-path (directory)
  "DIRECTORY as a native namestring WITHOUT its trailing separator -- icacls treats a
trailing backslash as part of a quoted argument and reports the path as not found."
  (string-right-trim '(#\\ #\/) (uiop:native-namestring directory)))

#+win32
(defun %sddl-dacl-principals (sddl)
  "The account of every ACE in SDDL's DACL, as the SDDL spells it: `BA', `SY', `WD', or a
raw `S-1-…'. NIL when there is no DACL section to read.

An SDDL ACE is `(type;flags;rights;object;inherit-object;account)', so the account is the
sixth field. Only the D: section is read -- an S: (audit) section says who is WATCHED, not
who may write, and treating it as a DACL would refuse machines with auditing configured."
  (let* ((d (search "D:" sddl))
         (s (and d (search "S:" sddl :start2 d)))
         (dacl (and d (subseq sddl d (or s (length sddl)))))
         (principals '()))
    (when dacl
      ;; `lparen'/`rparen' rather than the obvious `open'/`close': those name CL functions,
      ;; and a lexical binding that shadows one is the silent-collision hazard this tree has
      ;; a rule about. SBCL happened not to object here; the next reader should not have to
      ;; check whether it would.
      (let ((i 0))
        (loop for lparen = (position #\( dacl :start i)
              while lparen
              do (let ((rparen (position #\) dacl :start lparen)))
                   (unless rparen (return))
                   (let ((fields (uiop:split-string (subseq dacl (1+ lparen) rparen)
                                                    :separator ";")))
                     (when (>= (length fields) 6)
                       (push (string-trim " " (nth 5 fields)) principals)))
                   (setf i (1+ rparen))))))
    (nreverse principals)))

#+win32
(defun %directory-dacl (directory)
  "DIRECTORY's DACL principals, read back from the filesystem. NIL when it could not be read.

NIL MEANS \"COULD NOT LOOK\", NOT \"NOBODY IS GRANTED ANYTHING\", and the caller must not
confuse them -- an empty DACL and an unreadable one are different answers and only one of
them is safe.

icacls PRINTS LOCALISED NAMES: `BUILTIN\\Administrators' is `VORDEFINIERT\\Administratoren'
on a German install, so a check comparing those strings would pass on the machine it was
written on and refuse on every other. `/save' emits SDDL instead, whose well-known aliases
are fixed regardless of locale. It writes UTF-16LE."
  (let ((out (merge-pathnames (format nil "ouranos-acl-~A.sddl" (rand:random-hex 32))
                              (uiop:temporary-directory))))
    (unwind-protect
         (let ((code (nth-value 2
                      (uiop:run-program (list "icacls" (%acl-path directory)
                                              "/save" (uiop:native-namestring out))
                                        :output nil :error-output nil
                                        :ignore-error-status t))))
           (when (and (zerop code) (probe-file out))
             (let ((text (handler-case
                             (uiop:read-file-string out :external-format :utf-16le)
                           (error () nil))))
               (and text (%sddl-dacl-principals text)))))
      (ignore-errors (delete-file out)))))

#+win32
(defun %sddl-alias-p (principal)
  "True when PRINCIPAL is an SDDL alias rather than a SID, and safe to hand to a shell.

THE SECOND HALF IS NOT PARANOIA ABOUT OUR OWN DIRECTORY. This string was parsed out of a
file, and the next caller of `%principal-sids' may hold a DACL from somewhere we did not
create. An allowlist of the characters an SDDL account field can contain is cheaper than
reasoning about where each one came from."
  (and (stringp principal)
       (plusp (length principal))
       (not (uiop:string-prefix-p "S-1-" principal))
       (every (lambda (c) (or (alphanumericp c) (char= c #\-))) principal)))

#+win32
(defun %principal-sids (principals)
  "PRINCIPALS that are SDDL aliases, paired with the SID each one denotes. An alist; an alias
that could not be resolved is simply absent.

WHY THIS IS NEEDED AT ALL (pre-publication issue 446). `%current-user-sid' returns a SID, always. `icacls /save'
emits SDDL, and SDDL spells some accounts with an alias instead of a SID -- the built-in
Administrator is `LA', not `S-1-5-21-…-500'. So the two sides of the comparison are not
in the same alphabet, and a process running as an account that HAS an alias was told its own
directory belonged to a stranger. That is what the Windows CI leg had been reporting
since the check landed in pre-publication issue 264: `grants access to LA', where the resolved name printed
directly underneath it was the account the runner was running as.

THE ALIAS IS MACHINE-RELATIVE, WHICH IS WHY THIS ASKS WINDOWS INSTEAD OF TABULATING IT.
`BA' and `SY' are the same SID everywhere; `LA' is the local domain's RID 500 and `DA' the
domain's 512, so a table would have to derive a domain SID -- and deriving it from the
current user's is wrong for exactly the domain-joined machine where it matters.

ABSENT RATHER THAN NIL-MAPPED, so the caller cannot mistake `could not resolve' for
`resolved to nothing' and let something through. Unresolvable stays unexpected."
  (let ((aliases (remove-duplicates (remove-if-not #'%sddl-alias-p principals)
                                    :test #'string-equal)))
    (when aliases
      (let ((out (%run-capture
                  "powershell"
                  (list "-NoProfile" "-Command"
                        (format nil "foreach ($a in ~{'~A'~^,~}) { try { Write-Output ($a + ' ' + (New-Object System.Security.Principal.SecurityIdentifier($a)).Value) } catch { } }"
                                aliases)))))
        (when out
          (loop for line in (uiop:split-string out :separator '(#\Newline #\Return))
                for space = (position #\Space line)
                for alias = (and space (string-trim " " (subseq line 0 space)))
                for sid = (and space (string-trim " " (subseq line (1+ space))))
                when (and alias sid (uiop:string-prefix-p "S-1-" sid))
                  collect (cons alias sid)))))))

#+win32
(defun %unexpected-acl-principals (directory user-sid)
  "The DACL principals of DIRECTORY that are neither USER-SID nor a well-known machine
owner. :UNREADABLE when the DACL could not be read at all.

NAMED IN THE SPELLING THE DACL USED, compared in SIDs. Those are different jobs: the
comparison has to be exact, and the refusal has to be actionable to somebody reading it
without this file in front of them -- which means the string they will see again when they
go and look.

FAILS CLOSED. A principal whose alias could not be resolved is left unexpected, so a machine
where the resolution is unavailable refuses exactly as it did before rather than newly
accepting something."
  (let ((principals (%directory-dacl directory)))
    (if (null principals)
        :unreadable
        (let ((resolved (%principal-sids principals)))
          (flet ((sid-of (p)
                   (if (uiop:string-prefix-p "S-1-" p)
                       p
                       (cdr (assoc p resolved :test #'string-equal)))))
            (remove-if (lambda (p)
                         (let ((sid (sid-of p)))
                           (or
                            ;; The alias spellings, as before. Kept rather than replaced by
                            ;; their SIDs: it costs nothing and it means a host where the
                            ;; resolution cannot run still accepts the two principals that
                            ;; were always accepted, instead of starting to refuse them.
                            (member p +acl-allowed-aliases+ :test #'string-equal)
                            (and sid (member sid +acl-allowed-sids+ :test #'string-equal))
                            (and user-sid (string-equal p user-sid))
                            ;; THE FIX. The user's own ACE, spelled as the alias that
                            ;; `icacls /save' chose for it.
                            (and user-sid sid (string-equal sid user-sid)))))
                       principals))))))

(defun make-directory-private (directory)
  "Let only the user running this process open DIRECTORY, and check that it is so. Returns
DIRECTORY, or signals DIRECTORY-NOT-PRIVATE.

On Unix its mode becomes 700. On Windows it gets an access list of its own, which inherits nothing
and names this user, LocalSystem and Administrators; the last two can open any file on the machine
whatever a list says. Files made in it afterwards inherit that list. On Windows this starts whoami
and icacls, and sometimes PowerShell, so it can take a second or two."
  #+win32
  (let ((sid (%current-user-sid)) (path (%acl-path directory)))
    ;; Without a SID we cannot name ourselves to icacls, and a grant naming only the
    ;; machine owners would lock this process out of its own directory.
    (when sid
      (uiop:run-program (list "icacls" path
                              "/inheritance:r"
                              "/grant:r" (format nil "*~A:(OI)(CI)F" sid)
                              "/grant:r" "*S-1-5-18:(OI)(CI)F"
                              "/grant:r" "*S-1-5-32-544:(OI)(CI)F")
                        :output nil :error-output nil :ignore-error-status t))
    (let ((unexpected (%unexpected-acl-principals directory sid)))
      (when unexpected
        (error 'directory-not-private
               :detail (if (eq unexpected :unreadable)
                           (format nil "~A has permissions that could not be read" path)
                           (format nil "~A grants access to ~{~A~^, ~}" path unexpected))
               :listing (%run-capture "icacls" (list path))))))
  #-win32
  (let ((name (uiop:native-namestring directory)))
    (handler-case (sb-posix:chmod name #o700)
      (sb-posix:syscall-error (e)
        (error 'directory-not-private
               :detail (format nil "~A could not be made private to this user (~A)" name e))))
    (let ((st (sb-posix:stat name)))
      (unless (and (= (sb-posix:stat-uid st) (sb-posix:getuid))
                   (zerop (logand (sb-posix:stat-mode st) #o077)))
        (error 'directory-not-private
               :detail (format nil "~A is not private to this user (mode ~O)"
                               name (logand (sb-posix:stat-mode st) #o7777))))))
  directory)

(defun make-private-directory (prefix &key (in (uiop:temporary-directory)))
  "Make a new directory under IN that only the user running this process can open
(MAKE-DIRECTORY-PRIVATE), and return its pathname. Its name is PREFIX, letters, digits and `-', and a
random part that nobody can guess. The caller deletes it when done."
  (unless (and (stringp prefix) (plusp (length prefix))
               (every (lambda (c) (and (< (char-code c) 128) (or (alphanumericp c) (char= c #\-))))
                      prefix))
    (error "make-private-directory: the prefix must be ASCII letters, digits and `-', not ~S" prefix))
  (let ((dir (merge-pathnames
              (make-pathname :directory (list :relative (format nil "~A-~A" prefix (rand:random-hex 128))))
              (uiop:ensure-directory-pathname in)))
        (kept nil))
    #-win32 (sb-posix:mkdir (uiop:native-namestring dir) #o700)
    #+win32 (unless (nth-value 1 (ensure-directories-exist dir))
              (error 'directory-not-private
                     :detail (format nil "~A was there already" (uiop:native-namestring dir))))
    (unwind-protect (prog1 (make-directory-private dir) (setf kept t))
      (unless kept (ignore-errors (uiop:delete-empty-directory dir))))))
