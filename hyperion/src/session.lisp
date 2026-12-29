;;;; session.lisp --- cookie-based HTTP sessions (generic web infra)
;;;;
;;;; A session is an id + a thread-safe key/value bag, opaque to Hyperion: the app
;;;; stores whatever it needs (e.g. which agent/conversation session this browser is
;;;; attached to). Backends live behind a small STORE protocol; MEMORY-STORE is the
;;;; in-memory default (a mnemosyne-backed store lands later). ENSURE-SESSION is the
;;;; request seam. Plus dev/REPL management: list, inspect, reset, and kill sessions.
;;;;
;;;; This is the HTTP layer of the two-layer session design (see the Elise session
;;;; architecture): N HTTP sessions attach to one praxeon agent/conversation session.

(cl:in-package #:hyperion/session)

;;; ------------------------------------------------------------------------
;;; A session.
;;; ------------------------------------------------------------------------
(defstruct (content (:constructor %make-content) (:copier nil))
  "What a session holds, apart from its id: the DATA bag, its lock, and the CREATED/ACCESSED
universal-time stamps. Every request that is working with one session shares one CONTENT when the store
keeps sessions in memory, so each sees what the others change."
  (data (make-hash-table :test 'equal))
  (lock (bt:make-lock "hyperion-session"))
  (created 0 :type unsigned-byte)
  (accessed 0 :type unsigned-byte)
  ;; What WRAP-SESSION needs to know to write a session back (#230). DIRTY is set by every
  ;; change to the data bag; SAVED-ACCESSED is the ACCESSED value the store last received.
  (dirty nil)
  (saved-accessed 0 :type unsigned-byte)
  ;; The sessions this one became, one for each request that rotated it, so that a request still holding
  ;; the old id can end them (KILL-SESSION).
  (next '() :type list))

(defstruct (session (:constructor %session (%id content)) (:copier nil))
  "One browser's session as one request holds it: an ID, a thread-safe data bag (arbitrary app keys), and
CREATED/ACCESSED universal-time stamps.

EACH REQUEST HAS AN OBJECT OF ITS OWN, made by ENSURE-SESSION, and shares its CONTENT with the others
(#1505). When they shared the object, a rotation in one request changed the id and the data that every
other request saw. A person who had planted a session id in someone's browser, and kept a slow request
open on it, was then sent the new id when that someone signed in. Now ROTATE-SESSION changes only the
object of the request that calls it, and gives that object a CONTENT of its own. A request that still
holds the old id has a session that is no longer in the store: what it writes there is lost. The values
in the data bag are not copied, so a value that both change in place, such as a hash table, stays shared.

THE ID IS READ-ONLY TO EVERYONE OUTSIDE THIS FILE, and deliberately not a `:read-only'
slot. ROTATE-SESSION has to change it IN PLACE, because a rotation that returned a fresh
object would leave every reference already taken in that request -- the one on the request env, the one a
handler bound at the top of its login -- pointing at a session that is no longer in the
store. Writes through those references would then vanish without a word, which is the
same class of silent defect rotation exists to close (pre-publication issue 207).

So: the slot is writable, SESSION-ID is a plain reader with NO SETF expander, and nothing
outside ROTATE-SESSION ever assigns it. `%ID' rather than `ID' so that the generated
accessor is SESSION-%ID and cannot be reached by accident from a caller who meant the
reader."
  (%id "" :type string)
  (content (%make-content) :type content))

(defmacro %define-content-accessors (&rest names)
  "Define SESSION-NAME, and its SETF, to reach the slot NAME of a session's CONTENT."
  `(progn
     ,@(loop for name in names
             for outer = (intern (format nil "SESSION-~A" name))
             for inner = (intern (format nil "CONTENT-~A" name))
             collect `(defun ,outer (session) (,inner (session-content session)))
             collect `(defun (setf ,outer) (value session) (setf (,inner (session-content session)) value)))))

(%define-content-accessors data lock created accessed dirty saved-accessed)

(defun %make-session (&key %id created accessed (saved-accessed accessed))
  (%session %id (%make-content :created created :accessed accessed :saved-accessed saved-accessed)))

(defun %own (session &optional (id (session-%id session)))
  "Another object for SESSION, with ID and the same content."
  (%session id (session-content session)))

(defun %copied-content (session)
  "A CONTENT of its own holding what SESSION holds now. The values themselves are not copied."
  (bt:with-lock-held ((session-lock session))
    (let ((data (make-hash-table :test 'equal)))
      (maphash (lambda (k v) (setf (gethash k data) v)) (session-data session))
      (%make-content :data data :created (session-created session) :accessed (session-accessed session)
                     :dirty (session-dirty session) :saved-accessed (session-saved-accessed session)))))

(defun session-id (session)
  "SESSION's id -- the bearer credential the browser holds in its cookie.

Changes only through ROTATE-SESSION, and there is no `(setf session-id)' to change it
any other way."
  (session-%id session))

(defun session-get (session key &optional default)
  "The value under KEY in SESSION's data bag, or DEFAULT."
  (bt:with-lock-held ((session-lock session))
    (gethash key (session-data session) default)))

(defun session-set (session key value)
  "Set KEY to VALUE in SESSION's data bag; return VALUE."
  (bt:with-lock-held ((session-lock session))
    (setf (session-dirty session) t)
    (setf (gethash key (session-data session)) value)))

(defun session-del (session key)
  "Remove KEY from SESSION's data bag."
  (bt:with-lock-held ((session-lock session))
    (setf (session-dirty session) t)
    (remhash key (session-data session))))

(defun session-keys (session)
  "The keys currently set in SESSION's data bag."
  (bt:with-lock-held ((session-lock session))
    (loop for k being the hash-keys of (session-data session) collect k)))

(defun reset-session (session)
  "Clear SESSION's data bag but keep its id (a 'restart' at the HTTP layer -- the
browser stays attached; the app-level state is wiped). Returns SESSION.

THIS IS NOT SESSION-FIXATION DEFENCE, and it reads exactly as though it were. The id is
KEPT, deliberately: this is a restart of app state for a browser that stays attached, not
a new credential. Calling it at sign-in leaves the visitor holding the same session id
after authenticating that they held before -- which is the whole of session fixation, and
a reviewer skimming the handler sees a reset and moves on (pre-publication issue 207).

At a privilege boundary -- sign-in above all -- you want ROTATE-SESSION."
  (bt:with-lock-held ((session-lock session))
    (setf (session-dirty session) t)
    (clrhash (session-data session)))
  session)

(defun restore-session (id &key (created 0) (accessed 0) (data nil))
  "Reconstruct a SESSION from persisted parts -- for a pluggable STORE backend loading a
row (e.g. a mnemosyne-backed store). DATA is an alist of (key . value) copied into a fresh
data bag. The in-memory store never needs this; a DB store does.

Pass the stored CREATED and ACCESSED. Left at their defaults of 0, the session reads as
created and last used in 1900, and ENSURE-SESSION refuses it as expired (#121)."
  (let ((s (%make-session :%id id :created created :accessed accessed
                          :saved-accessed accessed)))
    (loop for (k . v) in data do (setf (gethash k (session-data s)) v))
    s))

(defun session-alist (session)
  "SESSION's data bag as an alist of (key . value) -- the inverse of RESTORE-SESSION's
:data, for a store backend serialising a session."
  (bt:with-lock-held ((session-lock session))
    (loop for k being the hash-keys of (session-data session) using (hash-value v)
          collect (cons k v))))

;;; ------------------------------------------------------------------------
;;; Server-side expiry (#121).
;;;
;;; The cookie's Max-Age tells the browser when to stop sending an id; it does nothing to the
;;; store. These are the server's own limits. ENSURE-SESSION refuses a session past either of
;;; them, whether or not a sweep has run, and STORE-SWEEP reclaims the storage.

(defparameter *session-idle-timeout* 86400
  "Seconds a session may go unused before it expires, or NIL for no idle limit. Default 24 h.
Measured against the ACCESSED the store holds, which ENSURE-SESSION writes at most once per
*ACCESSED-SAVE-INTERVAL* (60 s) whether or not WRAP-SESSION is in use (#243): a limit much
shorter than a few minutes should lower that interval too.

The browser does not enforce this limit. The session cookie lasts as long as
*SESSION-ABSOLUTE-TIMEOUT* (see *COOKIE-MAX-AGE*), and it is never renewed, so this limit is
the only thing that ends an unused session before the absolute one does (#244).")

(defparameter *session-absolute-timeout* 604800
  "Seconds a session may exist, however active, before it expires, or NIL for no absolute
limit. Default 7 days. Counted from CREATED, which SIGN-IN! resets: a new authentication
starts a new window. A sensitive application shortens both, for example an hour idle and
twelve hours absolute.

Unless *COOKIE-MAX-AGE* is set, this is also the session cookie's Max-Age, so the browser
keeps the cookie for as long as the server could accept the session (#244). With this NIL
and *COOKIE-MAX-AGE* NIL, the cookie has no Max-Age and the browser drops it when it
closes.")

(defparameter *accessed-save-interval* 60
  "Seconds ACCESSED may advance before ENSURE-SESSION writes it to the store through
STORE-TOUCH (#243). A store that hands out a fresh session from every STORE-REF, as the
database store does, would otherwise keep ACCESSED at its last explicit save, and the idle
limit would count from then. Writing at most this often means a database store does not take
a write on every request just to record that the visitor is still there; it is enough for an
idle timeout measured in minutes. A change to the data bag is written by WRAP-SESSION after
the request that made it, always (#230).")

(defun session-expired-p (session &optional (now (get-universal-time)))
  "Whether SESSION is past *SESSION-IDLE-TIMEOUT* or *SESSION-ABSOLUTE-TIMEOUT* at NOW."
  (or (and *session-idle-timeout*
           (> (- now (session-accessed session)) *session-idle-timeout*))
      (and *session-absolute-timeout*
           (> (- now (session-created session)) *session-absolute-timeout*))))

;;; The store protocol: interchangeable backends (id -> session).
;;; ------------------------------------------------------------------------
(defgeneric store-ref (store id)
  (:documentation "The session under ID in STORE, or NIL."))
(defgeneric store-add (store session)
  (:documentation "Put SESSION into STORE; return SESSION."))
(defgeneric store-del (store id)
  (:documentation "Remove the session under ID from STORE; return T if present, and NIL if not.

The result matters. When two requests remove one id at the same moment, exactly one of them must get T:
ROTATE-SESSION keeps the session it made only when it was the one that removed the old id."))
(defgeneric store-count (store)
  (:documentation "How many sessions STORE holds."))
(defgeneric store-list (store)
  (:documentation "All sessions in STORE, as a list (order unspecified)."))
(defgeneric store-save (store session)
  (:documentation "Write SESSION's current data and ACCESSED to STORE if STORE still holds a
session under its id, and return T; if it does not, write nothing and return NIL.

WRAP-SESSION calls this after the handler (#230). A store that hands out a fresh object
from every STORE-REF, as a database-backed one does, loses every change a handler makes to
its session unless it is written back here. It must NOT insert: a handler that removed its
session (KILL-SESSION, at sign-out) must not have it restored by the write-back."))

(defmethod store-save (store session)
  "The default, for a store that defines only the other methods: write through STORE-ADD, but
only when the session is still present, so a removed session stays removed. A store can do
better (the DB store updates the row in place), but one written before STORE-SAVE existed
keeps working without change."
  (when (store-ref store (session-id session))
    (store-add store session)
    t))

(defgeneric store-sweep (store now)
  (:documentation "Remove every session in STORE that SESSION-EXPIRED-P says is expired at NOW,
and return how many were removed (#121)."))

(defgeneric store-touch (store id accessed)
  (:documentation "Write ACCESSED as the stored ACCESSED of the session under ID, and nothing
else, and return T; if STORE holds no session under ID, write nothing and return NIL.

ENSURE-SESSION calls this, at most once per *ACCESSED-SAVE-INTERVAL* (#243). Only ACCESSED is
written, so a concurrent request's change to the data bag is not overwritten by this
request's older copy. Like STORE-SAVE, it must NOT insert."))

(defmethod store-touch (store id accessed)
  "The default, for a store that defines only the other methods: load the session, set its
ACCESSED, and write it back through STORE-SAVE. This writes the whole session, so a store
that can write one field should implement STORE-TOUCH, as the DB store does."
  (let ((session (store-ref store id)))
    (when session
      (setf (session-accessed session) accessed)
      (store-save store session))))

(defmethod store-sweep (store now)
  "The default, for a store that defines only the other methods: load every session and
delete the expired ones. Correct, but it reads the whole store; a store should do better."
  (loop for s in (store-list store)
        when (and (session-expired-p s now) (store-del store (session-id s)))
          count t))

;;; --- the in-memory store ---
(defclass memory-store ()
  ((table :initform (make-hash-table :test 'equal) :reader ms-table)
   (lock  :initform (bt:make-lock "hyperion-session-store") :reader ms-lock))
  (:documentation "A thread-safe in-memory session store (id -> session)."))

(defun make-memory-store ()
  "A fresh in-memory session store."
  (make-instance 'memory-store))

(defmethod store-ref ((s memory-store) id)
  (bt:with-lock-held ((ms-lock s)) (values (gethash id (ms-table s)))))
(defmethod store-add ((s memory-store) session)
  (bt:with-lock-held ((ms-lock s))
    (setf (gethash (session-id session) (ms-table s)) session))
  session)
(defmethod store-del ((s memory-store) id)
  (bt:with-lock-held ((ms-lock s)) (remhash id (ms-table s))))
(defmethod store-count ((s memory-store))
  (bt:with-lock-held ((ms-lock s)) (hash-table-count (ms-table s))))
(defmethod store-save ((s memory-store) session)
  ;; The table's object and SESSION normally have the same CONTENT, so every change is already in the
  ;; store. Write only when they do not, and never when nothing is under the id.
  (bt:with-lock-held ((ms-lock s))
    (let ((current (gethash (session-id session) (ms-table s))))
      (when current
        (unless (eq (session-content current) (session-content session))
          (setf (gethash (session-id session) (ms-table s)) (%own session)))
        t))))
(defmethod store-touch ((s memory-store) id accessed)
  ;; ENSURE-SESSION has already set this in the CONTENT the table's object shares. Set it anyway, so a
  ;; caller that passed only an id gets what the protocol promises.
  (bt:with-lock-held ((ms-lock s))
    (let ((current (gethash id (ms-table s))))
      (when current
        (setf (session-accessed current) accessed)
        t))))
(defmethod store-sweep ((s memory-store) now)
  (bt:with-lock-held ((ms-lock s))
    (let ((expired (loop for id being the hash-keys of (ms-table s) using (hash-value v)
                         when (session-expired-p v now) collect id)))
      (dolist (id expired (length expired))
        (remhash id (ms-table s))))))
(defmethod store-list ((s memory-store))
  (bt:with-lock-held ((ms-lock s))
    (loop for v being the hash-values of (ms-table s) collect v)))

;;; ------------------------------------------------------------------------
;;; Session ids.
;;;
;;; A SESSION ID IS A BEARER CREDENTIAL. Whoever holds it is the user, so it must be
;;; unguessable -- and it is handed to the viewer as a cookie, which means an attacker can
;;; observe as much output as they care to collect.
;;;
;;; This used to be `cl:random' over an OS-seeded state, with a comment saying a CSPRNG was
;;; needed "before anything security-sensitive". SBCL's `cl:random' is MT19937, whose
;;; internal state is RECOVERABLE from observed output; after that, every future id is
;;; known. Seeding does not help, because the attack is on the output. That is a session
;;; hijacking primitive, and every consuming app inherited it (pre-publication issue 95).
;;;
;;; The docstring below said "*ID-BITS* of entropy" throughout, which was the more dangerous
;;; half: a reader auditing this file found a reassuring number sitting directly above the
;;; problem.
;;; ------------------------------------------------------------------------
(defparameter *id-bits* 128
  "Bits of entropy in a session id. Must be a multiple of 8 -- AION/RANDOM:RANDOM-HEX
refuses a width it cannot render honestly.")

(defun new-id ()
  "A fresh session id: *ID-BITS* of cryptographically secure entropy, as lowercase hex.

The bytes come from the OS (aion/random), not from `cl:random'. No lock and no generator
state here any more: the OS generator is the shared, thread-safe one, so there is nothing
of ours for two threads to race over."
  (rnd:random-hex *id-bits*))

;;; ------------------------------------------------------------------------
;;; The HTTP seam: cookie <-> session.
;;; ------------------------------------------------------------------------
(defparameter *cookie-name* "hyperion-session" "Name of the session cookie.")
(defparameter *cookie-max-age* nil
  "Session cookie Max-Age in seconds, or NIL to use *SESSION-ABSOLUTE-TIMEOUT* (the default).

The cookie is sent only when a session is created or rotated, and a browser counts Max-Age
from then, so the cookie cannot be what ends an active session: it would end it that many
seconds after sign-in however much the visitor used it. Until #244 the default was 86400, and
every signed-in visitor was signed out 24 hours after signing in. The server enforces both
limits itself (ENSURE-SESSION), so the cookie only has to last as long as the longest of
them, which is the absolute one.

A number is used exactly. With this NIL and *SESSION-ABSOLUTE-TIMEOUT* NIL, the cookie has
no Max-Age: the browser keeps it until it closes, which can end a session sooner than an
application with no absolute limit might expect. The server still enforces
*SESSION-IDLE-TIMEOUT*.")

(defun %cookie-max-age (max-age)
  "The Max-Age a session cookie carries: MAX-AGE when it is a number, otherwise the absolute
limit as it is when the header is built, or NIL for none."
  (or max-age *session-absolute-timeout*))

(defun set-cookie-header (id &key (name *cookie-name*) (max-age *cookie-max-age*)
                                  (path "/") (http-only t) (same-site "Lax") secure)
  "A Set-Cookie header *value* binding cookie NAME to session ID. HttpOnly and
SameSite=Lax by default; pass SECURE for HTTPS-only. MAX-AGE NIL means
*SESSION-ABSOLUTE-TIMEOUT*, and when that is NIL too the header has no Max-Age (see
*COOKIE-MAX-AGE*)."
  (with-output-to-string (s)
    (format s "~A=~A; Path=~A" name id path)
    (let ((seconds (%cookie-max-age max-age)))
      (when seconds (format s "; Max-Age=~D" seconds)))
    (format s "; SameSite=~A" same-site)
    (when http-only (write-string "; HttpOnly" s))
    (when secure (write-string "; Secure" s))))

(defun %touch (store session now)
  "Set SESSION's ACCESSED to NOW, and write it through STORE-TOUCH when it is at least
*ACCESSED-SAVE-INTERVAL* past what the store last received."
  (let ((due (bt:with-lock-held ((session-lock session))
               (setf (session-accessed session) now)
               (>= (- now (session-saved-accessed session)) *accessed-save-interval*))))
    (when (and due (store-touch store (session-id session) now))
      (bt:with-lock-held ((session-lock session))
        (setf (session-saved-accessed session) now)))))

(defconstant +session-key+ :hyperion.session
  "Clack env key carrying this request's session, put there by WRAP-SESSION. Handlers keep
the plain (env -> response) shape; REQUEST-SESSION reads it.")

(defun request-session (env)
  "This request's session, or NIL when the app is not wrapped in WRAP-SESSION."
  (getf env +session-key+))

(defconstant +source-key+ :hyperion.session-source
  "Clack env key saying where WRAP-SESSION took this request's session from: (STORE . COOKIE-NAME).")

(defun ensure-session (env store &key (cookie-name *cookie-name* cookie-name-given-p) (create t))
  "Resolve the browser's session for Clack request ENV against STORE. Returns
 (values SESSION SET-COOKIE): the session named by the request's cookie, or -- when
absent/unknown and CREATE is true -- a freshly minted one; SET-COOKIE is a
Set-Cookie header string to emit when a new session was created, else NIL.

Sets the resolved session's ACCESSED to now, and writes it to STORE through STORE-TOUCH when
it is at least *ACCESSED-SAVE-INTERVAL* past what the store holds (#243). This happens here
rather than in WRAP-SESSION so that an application calling this directly keeps its idle limit
counting from the last request. Before, ACCESSED was only set on the object, and a store that
hands out fresh objects (the DB store) kept the value from the last explicit save.

NOT FOR SIGN-IN. This returns the session the request already has, so a sign-in built on
it keeps the id the visitor held before authenticating, which is session fixation (#120).
To sign a visitor in, call SIGN-IN!, which rotates the id and discards privilege-scoped
keys as part of the same call.

Inside WRAP-SESSION with the same STORE, this returns the request's own session, the one REQUEST-SESSION
returns, unless COOKIE-NAME is given and is not the cookie that session came from. Without WRAP-SESSION every call returns another object, and a rotation through one of them does
not reach the others: after SIGN-IN!, use the session SIGN-IN! returns."
  (let* ((source (getf env +source-key+))
         (mine (and source (eq store (car source))
                    (or (not cookie-name-given-p) (equal cookie-name (cdr source)))
                    (request-session env))))
    (when (and mine (store-ref store (session-id mine)))
      (return-from ensure-session (values mine nil))))
  (let* ((id (http:cookie env cookie-name))
         (existing (and id (store-ref store id))))
    ;; AN EXPIRED SESSION IS NOT A SESSION (#121). It is deleted and treated exactly as an
    ;; unknown cookie, so no handler is ever given one, whether or not a sweep has run. The
    ;; sweep only reclaims storage; this is what makes expiry true.
    (when (and existing (session-expired-p existing))
      (store-del store id)
      (setf existing nil))
    (cond
      (existing
       ;; An object of this request's own, under the id the cookie named (#1505).
       (let ((session (%own existing id)))
         (%touch store session (get-universal-time))
         (values session nil)))
      (create
       (let* ((new (new-id))
              (now (get-universal-time))
              (session (%make-session :%id new :created now :accessed now
                                      :saved-accessed now)))
         (store-add store (%own session))
         (values session (set-cookie-header new :name cookie-name))))
      (t (values nil nil)))))

(defun %rekey (store session content &key reset-created even-if-ended)
  "Give SESSION a new id and CONTENT, which must be its own already, and put it in STORE in place of the
old id. Returns true, or NIL when the old id was not in STORE any more and EVEN-IF-ENDED is false; SESSION
is then unchanged and STORE does not hold the new id."
  (let* ((now (get-universal-time))
         (old-id (session-id session))
         (old (session-content session))
         (fresh (new-id)))
    (setf (content-accessed content) now)
    (when reset-created (setf (content-created content) now))
    ;; Recorded before it is stored, so that a KILL-SESSION through the old id finds it.
    (let ((new (%session fresh content)))
      (bt:with-lock-held ((content-lock old)) (push new (content-next old)))
      (store-add store new))
    ;; The new id goes in before the old one comes out. Only one request can remove the old id, so a
    ;; session that was ended or rotated in the meantime is noticed here.
    (cond ((or (store-del store old-id) even-if-ended)
           (setf (session-content session) content
                 (session-%id session) fresh)
           t)
          (t (store-del store fresh)
             (bt:with-lock-held ((content-lock old))
               (setf (content-next old) (delete fresh (content-next old) :key #'session-%id :test #'string=)))
             nil))))

(defun rotate-session (store session &key (cookie-name *cookie-name*)
                                          (max-age *cookie-max-age*)
                                          (path "/") (http-only t)
                                          (same-site "Lax") secure reset-created)
  "Give SESSION a NEW id, keep its data, and re-key it in STORE. Returns
 (values SESSION SET-COOKIE) -- the SAME session object, now under a fresh id, and the
Set-Cookie header value that tells the browser about it.

CALL THIS AT EVERY PRIVILEGE CHANGE, sign-in above all. An id minted before the visitor
authenticated is an id an attacker may have chosen and may still hold; rotating it is what
makes session fixation fail. RESET-SESSION does NOT do this and is the inviting wrong
answer next door -- see its docstring (pre-publication issue 207).

Before this existed, an app wanting rotation had to assemble it from NEW-ID,
RESTORE-SESSION, STORE-ADD and STORE-DEL -- four calls to get right independently, with
nothing checking that it had.

THE OBJECT IS MUTATED, NOT REPLACED, and that is the point: this request's env, and any handler in it
that already bound this session, keep working. A version returning a new object would leave
those references pointing at something no longer in the store, and writes through them
would be lost in silence.

ONLY THIS REQUEST'S OBJECT CHANGES (#1505). Another request that came in with the old id, and is still
running, keeps the old id and what the session held before; it sees none of what is stored after the
rotation, and is sent no new cookie. Its session is no longer in the store, so what it writes is lost.

A SESSION THAT IS NO LONGER IN THE STORE IS NOT PUT BACK (#1505). When another request ended it or
rotated it first, SESSION is left as it is and the second value is NIL, so there is no cookie to send.
Before, a request still running when END-SESSIONS revoked its session could bring it back, signed in, by
rotating it. SIGN-IN! does make a session then, because it is a new authentication.

THE STORE IS NEVER WITHOUT THE SESSION. The new key goes in before the old one comes out,
so a concurrent lookup finds one or the other and never a hole.

RESET-CREATED starts a new absolute-timeout window (#121) by setting CREATED to now. It is off
by default: a rotation for a role change is not a new authentication, and must not extend a
session past *SESSION-ABSOLUTE-TIMEOUT*. SIGN-IN! passes it, and so should a step-up
re-authentication."
  (when (%rekey store session (%copied-content session) :reset-created reset-created)
    (values session
            (set-cookie-header (session-id session)
                               :name cookie-name :max-age max-age :path path
                               :http-only http-only :same-site same-site
                               :secure secure))))

(defparameter *privilege-scoped-keys* '()
  "Session keys DISCARDED at a privilege change, by SIGN-IN!.

A module that keeps a credential in the session bag registers its key here at load time,
and sign-in stops depending on anyone remembering that it exists. HYPERION/CSRF registers
its token key, so a token minted before the visitor authenticated cannot survive into the
session that authenticated (ADR-0019 decision 6).

DISCARDED rather than re-minted, deliberately: a key can be removed without knowing how to
make a new one, so registering costs nothing and this file stays ignorant of what any of
these values mean. Whoever owns the key mints a fresh one lazily, next time it is needed.")

(defun sign-in! (store env &rest data &key &allow-other-keys)
  "Authenticate this request\'s session: rotate its id, discard its privilege-scoped keys,
and store DATA. Returns (values SESSION SET-COOKIE).

    (sign-in! store env :user-id (user-id user))

THE ROTATION CANNOT BE SEPARATED FROM THE PRIVILEGE CHANGE. That is the whole reason this
exists (#120). ENSURE-SESSION is the function whose NAME sounds like what a sign-in wants
and is the wrong one: it REUSES the id the request arrived with, so the id a visitor held
before authenticating is the id they hold after. That reads correctly, works, and passes
tests -- a consuming app shipped exactly it.

A docstring on ROTATE-SESSION was not enough, and it is worth recording why. The textbook
attack FAILS here: the store honours only ids it minted, so an invented cookie is ignored,
and anyone reasoning about \"attacker plants a cookie\" correctly concludes it does not
work. The version that works needs one more move -- the attacker signs in AS THEMSELVES to
mint a store-valid id, donates that cookie, and waits. Reasoning stops one move early and
the conclusion flips. A reader who checks is not protected by being told to check.

ALWAYS ROTATES, including when the request carried no session at all. A branch would mean
one path through here that does not rotate, and the invariant worth having is that there is
no such path.

WHEN THE SESSION IS NO LONGER IN THE STORE, the new one holds DATA and nothing older (#1505). END-SESSIONS
may have revoked it while this request was running, and what it held, a :USER-ID above all, must not come
back with a step-up that does not pass one. A sign-in that finished in another tab first has the same
effect.

The SET-COOKIE returned carries this function\'s defaults. Under WRAP-SESSION it is
redundant -- the middleware sees the id change and emits the cookie with ITS options, which
is where cookie policy belongs; this value is for an app driving sessions without it."
  (%sign-in store env data nil))

(defun sign-in-anew! (store env &rest data &key &allow-other-keys)
  "SIGN-IN!, but the session keeps nothing it held before: afterwards it holds DATA and nothing else. For
a sign-in that may replace another user's in the same browser. Calling RESET-SESSION and then SIGN-IN!
is not the same, because another request with the old id can store something between the two."
  (%sign-in store env data t))

(defun %sign-in (store env data anew)
  (let ((session (or (request-session env)
                     (ensure-session env store))))
    ;; The content is this request's own before anything is removed from it, so another request that holds
    ;; the old id cannot put a key back, and it is stored with DATA already in it.
    (flet ((rekey (content even-if-ended)
             (let ((bag (content-data content)))
               (dolist (k *privilege-scoped-keys*) (remhash k bag))
               (loop for (k v) on data by #'cddr do (setf (gethash k bag) v)))
             (setf (content-dirty content) t)
             (%rekey store session content :reset-created t :even-if-ended even-if-ended)))
      (or (and (not anew) (rekey (%copied-content session) nil))
          (rekey (%make-content) t)))
    (values session (set-cookie-header (session-id session)))))

;;; ------------------------------------------------------------------------
;;; The middleware: a Set-Cookie a handler cannot drop.
;;;
;;; ENSURE-SESSION returns the cookie as a SECOND VALUE, and a second value is a contract
;;; nothing enforces. Ignore it and every request mints a fresh session: nothing persists,
;;; sign-in does nothing, and every handler still reads correctly on its own. That failure
;;; is invisible at the call site and cost a consuming app real time (pre-publication issue 207).
;;;
;;; So the house move rather than a docstring: WRAP-SESSION holds the header itself and the
;;; application never touches it. There is no second value to drop because the app is not
;;; given one -- the wrong thing is unrepresentable rather than discouraged, as with
;;; AION/RANDOM shadowing CL:RANDOM (pre-publication issue 95) and payments having no operation that accepts a
;;; card number (pre-publication issue 48).
;;;
;;; It also covers rotation without being told about it: the id is read on the way in and
;;; compared on the way out, so a handler that calls ROTATE-SESSION gets the new cookie
;;; emitted whether or not it remembered that one was owed.
;;; ------------------------------------------------------------------------

(define-condition session-cookie-not-attachable (error)
  ((response :initarg :response :reader session-cookie-not-attachable-response))
  (:report
   (lambda (c stream)
     (format stream "hyperion/session: a Set-Cookie is owed for this request but the handler returned ~S, which is not a (status headers body) response and cannot carry it."
             (session-cookie-not-attachable-response c))))
  (:documentation
   "Signalled when WRAP-SESSION owes the browser a session cookie and the handler's
response cannot carry one. It SIGNALS rather than passing the response through, because
dropping the header quietly here would reinstate exactly the defect this middleware
exists to remove."))

(defun %ring-response-p (response)
  "True for a proper (status headers body) list whose headers are a list."
  (and (consp response) (consp (cdr response)) (consp (cddr response))
       (null (cdddr response)) (listp (second response))))

(defun %attach-set-cookie (response value)
  "RESPONSE with VALUE added as a Set-Cookie header. Appended, not merged: more than one
Set-Cookie on a response is ordinary HTTP, and ours going last is what a client keeps."
  (unless (%ring-response-p response)
    (error 'session-cookie-not-attachable :response response))
  (destructuring-bind (status headers body) response
    (list status (append headers (list :set-cookie value)) body)))

(defun %save-if-changed (store session)
  "Write SESSION back through STORE-SAVE when its data changed, then mark it saved. ACCESSED
alone is not a reason to write here: ENSURE-SESSION already wrote it through STORE-TOUCH when
it was due (#243)."
  (let ((due (bt:with-lock-held ((session-lock session))
               (session-dirty session))))
    (when (and due (store-save store (%own session)))
      (bt:with-lock-held ((session-lock session))
        (setf (session-dirty session) nil
              (session-saved-accessed session) (session-accessed session))))))

(defparameter *session-sweep-interval* 300
  "Seconds between the sweeps WRAP-SESSION runs, or NIL to never sweep from WRAP-SESSION (an
app that sweeps on its own schedule calls SWEEP-SESSIONS). The sweep runs in the request that
finds it due, after the handler; there is no background thread (#121).")

(defun sweep-sessions (store &optional (now (get-universal-time)))
  "Remove every expired session from STORE now; return how many were removed. For an app that
sweeps on its own schedule, with *SESSION-SWEEP-INTERVAL* set to NIL."
  (store-sweep store now))

(defun %secure-flag-p (secure env)
  "Whether the cookie for ENV's response gets the Secure attribute, under the SECURE option of
WRAP-SESSION (#300)."
  (cond ((eq secure :auto) (eq :https (proxy:request-scheme env)))
        ((functionp secure) (and (funcall secure env) t))
        (t (and secure t))))

(defun wrap-session (app store &key (cookie-name *cookie-name*)
                                    (max-age *cookie-max-age*)
                                    (path "/") (http-only t)
                                    (same-site "Lax") secure)
  "Ring middleware giving APP a session from STORE and owning the cookie for it.

Resolves the browser's session (minting one when there is none), puts it on the env under
+SESSION-KEY+ where REQUEST-SESSION reads it, and attaches the Set-Cookie the response
owes -- on a mint, and on a ROTATE-SESSION performed anywhere inside the handler.

    (wrap-session (to-app router) store :secure t)

    (defun sign-in (env)
      (session:sign-in! store env :user-id id)    ; the cookie is not yours to emit
      (list 200 () (list \"welcome\")))

The cookie options are this middleware's, applied to both cases, so `:secure t' holds for
a rotation as much as for a mint.

SECURE IS DECIDED PER REQUEST WHEN IT NEEDS TO BE (#300). It is T or NIL for every response,
or:
  :AUTO     Secure when the request came over https: the env's :URL-SCHEME, or
            X-Forwarded-Proto when the request came through a proxy the app trusts
            (HYPERION/PROXY:*TRUSTED-PROXY*, the setting CLIENT-ADDRESS also reads). A client
            cannot turn it on or off by sending the header itself.
  FUNCTION  called with the env; Secure when it returns true.
So one middleware serves a site that runs on plain http in development and behind a TLS
proxy in production. Anything else signals an error when the middleware is built.

EXPIRED SESSIONS ARE SWEPT FROM HERE (#121), at most once per *SESSION-SWEEP-INTERVAL*, after
the handler of the request that finds a sweep due. Correctness does not depend on it:
ENSURE-SESSION refuses an expired session whether or not a sweep has run."
  (unless (or (member secure '(t nil :auto)) (functionp secure))
    (error "hyperion/session: :secure must be T, NIL, :AUTO or a function of the env, not ~S"
           secure))
  (let ((last-sweep nil)
        (sweep-lock (bt:make-lock "hyperion-session-sweep")))
  (lambda (env)
    (multiple-value-bind (session minted) (ensure-session env store :cookie-name cookie-name)
      (let* ((entry-id (session-id session))
             (response (funcall app (list* +session-key+ session +source-key+ (cons store cookie-name) env)))
             (owed (or (and minted t)
                       (not (string= entry-id (session-id session))))))
        ;; WRITE BACK WHAT THE HANDLER CHANGED (#230). A store that returns a fresh object
        ;; from STORE-REF (the DB store) otherwise keeps the session as it was at mint or at
        ;; the last rotation, and loses every SESSION-SET, SESSION-DEL and RESET-SESSION made
        ;; since. STORE-SAVE never inserts, so a session the handler killed stays killed.
        (%save-if-changed store session)
        (let ((interval *session-sweep-interval*)
              (now (get-universal-time)))
          (when (and interval
                     (bt:with-lock-held (sweep-lock)
                       (when (or (null last-sweep) (>= (- now last-sweep) interval))
                         (setf last-sweep now))))
            (store-sweep store now)))
        (if owed
            (%attach-set-cookie
             response
             (set-cookie-header (session-id session)
                                :name cookie-name :max-age max-age :path path
                                :http-only http-only :same-site same-site
                                :secure (%secure-flag-p secure env)))
            response))))))

;;; ------------------------------------------------------------------------
;;; Dev / REPL session management (introspect, reset, kill). Data/render split:
;;; SESSION-SUMMARY returns a plist (the structured hook), DESCRIBE-SESSIONS prints.
;;; ------------------------------------------------------------------------
(defun sessions (store)
  "All sessions in STORE (a list) -- for REPL inspection."
  (store-list store))

(defun session-summary (session)
  "A plist summary of SESSION: :id, :created, :accessed, :keys (data-bag keys)."
  (list :id (session-id session)
        :created (session-created session)
        :accessed (session-accessed session)
        :keys (session-keys session)))

(defun describe-sessions (store &optional (stream *standard-output*))
  "Print STORE's active sessions to STREAM (dev DX). Returns the session count."
  (let ((all (sessions store)))
    (format stream "~&~D active session~:P:~%" (length all))
    (dolist (s all)
      (let ((sum (session-summary s)))
        (format stream "  ~A  created ~A  accessed ~A  keys ~S~%"
                (getf sum :id) (getf sum :created) (getf sum :accessed)
                (getf sum :keys))))
    (length all)))

(defun kill-session (store id-or-session)
  "Evict a session from STORE by id or by the session object. Returns T if present.

Given a session OBJECT, this also evicts what that session became when another request rotated it, so a
sign-out reaches the user's session although a sign-in or a rotation gave it a new id while the sign-out
was running (#1505). It reaches one that had stored its new session by then. A sign-in that stores it
afterwards stays signed in, as one made after the sign-out does.

The link is known only when the requests share one memory store. With a store that builds an object for
each request, such as the database store, only the object's own id is evicted."
  (if (session-p id-or-session)
      (let ((present nil) (waiting (list id-or-session)))
        ;; A loop, because a session can have been rotated any number of times.
        (loop while waiting
              do (let* ((session (pop waiting)) (content (session-content session)))
                   (when (store-del store (session-id session)) (setf present t))
                   (dolist (next (bt:with-lock-held ((content-lock content)) (copy-list (content-next content))))
                     (push next waiting))))
        present)
      (store-del store id-or-session)))

(defun kill-sessions (store &optional predicate)
  "Evict sessions from STORE: all of them, or -- when PREDICATE is supplied -- only
those for which (PREDICATE session) is true. Returns the number evicted.

A session that was rotated after the store was read is found again under its new id: when an id to evict
has gone already, the store is read once more."
  (let ((seen (make-hash-table :test 'equal)) (evicted 0))
    (loop
      (let ((gone nil))
        (dolist (s (sessions store))
          (let ((id (session-id s)))
            (when (and (not (gethash id seen))
                       (or (null predicate) (funcall predicate s)))
              (setf (gethash id seen) t)
              (if (store-del store id) (incf evicted) (setf gone t)))))
        (unless gone (return evicted))))))

(defun end-sessions (store key value &key except)
  "Evict every session in STORE whose data holds VALUE under KEY (compared with EQUAL), except
EXCEPT (a session or a session id), and return how many were evicted. This is how an app ends
one user's sessions: KEY is the key it gave SIGN-IN!, usually :USER-ID, and VALUE the user's id
(#690). To keep the current session, first give it a new id with ROTATE-SESSION, and then pass it as EXCEPT.
In the other order, another request that holds the same id can rotate it in between and stay signed in.

VALUE must not be NIL: every session that never had KEY set would match it.

It reads STORE-LIST, a full scan of the store, which is acceptable for an action a user takes
a few times a year and is not for a request path."
  (when (null value)
    (error "hyperion/session: END-SESSIONS needs a value; NIL would match every session without ~S"
           key))
  (let ((keep (if (session-p except) (session-id except) except)))
    (kill-sessions store
                   (lambda (s)
                     (and (not (equal (session-id s) keep))
                          (equal (session-get s key) value))))))
