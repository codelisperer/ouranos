;;;; session-tests.lisp --- hyperion/session (store + cookie seam + dev mgmt).

(in-package #:hyperion/tests)

(def-suite session :description "Cookie-based HTTP sessions." :in hyperion)
(in-suite session)

(defun %env (&optional cookie)
  "A minimal Clack env carrying an optional Cookie header."
  (let ((h (make-hash-table :test 'equal)))
    (when cookie (setf (gethash "cookie" h) cookie))
    (list :headers h)))

(defun %cookie-for (id)
  (format nil "~A=~A" session:*cookie-name* id))

;;; --- minting + cookie -----------------------------------------------------
(defun %same-session-p (a b)
  "Whether A and B are the same session: each request has an object of its own (#1505)."
  (and a b (equal (session:session-id a) (session:session-id b))
       (eq (session::session-content a) (session::session-content b))))

(test new-session-mints-id-and-cookie
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (s set-cookie) (session:ensure-session (%env) store)
      (is (session:session-p s))
      (is (plusp (length (session:session-id s))))
      (is (stringp set-cookie))
      (is (search (session:session-id s) set-cookie))     ; cookie carries the id
      (is (search "HttpOnly" set-cookie))
      (is (= 1 (session:store-count store))))))

(test returning-cookie-reuses-session
  (let ((store (session:make-memory-store)))
    (let ((s1 (session:ensure-session (%env) store)))
      (multiple-value-bind (s2 sc2)
          (session:ensure-session (%env (%cookie-for (session:session-id s1))) store)
        (is (%same-session-p s1 s2))            ; same session object
        (is (null sc2))            ; no new cookie issued
        (is (= 1 (session:store-count store)))))))

(test unknown-cookie-mints-new
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (s sc) (session:ensure-session (%env (%cookie-for "deadbeef")) store)
      (is (session:session-p s))
      (is (stringp sc))                                    ; a fresh cookie
      (is (not (string= "deadbeef" (session:session-id s)))))))

(test no-create-returns-nil
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (s sc) (session:ensure-session (%env) store :create nil)
      (is (null s))
      (is (null sc))
      (is (= 0 (session:store-count store))))))

(test ids-are-distinct
  (let ((store (session:make-memory-store)))
    (let ((a (session:ensure-session (%env) store))
          (b (session:ensure-session (%env) store)))
      (is (not (string= (session:session-id a) (session:session-id b))))
      (is (= 2 (session:store-count store))))))

;;; --- the data bag ---------------------------------------------------------
(test session-data-roundtrips
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store)))
    (session:session-set s :conversation "abc123")
    (is (string= "abc123" (session:session-get s :conversation)))
    (is (eq :none (session:session-get s :missing :none)))
    (is (equal '(:conversation) (session:session-keys s)))
    (session:reset-session s)
    (is (null (session:session-keys s)))
    (is (string= (session:session-id s)                    ; id survives a reset
                 (session:session-id (session:store-ref store (session:session-id s)))))))

;;; --- dev/REPL management --------------------------------------------------
(test kill-and-list-sessions
  (let ((store (session:make-memory-store)))
    (let ((a (session:ensure-session (%env) store))
          (b (session:ensure-session (%env) store)))
      (is (= 2 (length (session:sessions store))))
      (is (session:kill-session store a))                  ; by object
      (is (= 1 (session:store-count store)))
      (is (null (session:store-ref store (session:session-id a))))
      (is (session:kill-session store (session:session-id b)))  ; by id
      (is (= 0 (session:store-count store))))))

(test kill-sessions-with-predicate
  (let ((store (session:make-memory-store)))
    (let ((keep (session:ensure-session (%env) store)))
      (session:session-set keep :keep t)
      (session:ensure-session (%env) store)
      (session:ensure-session (%env) store)
      ;; evict everything WITHOUT a :keep flag
      (let ((n (session:kill-sessions
                store (lambda (s) (not (session:session-get s :keep))))))
        (is (= 2 n))
        (is (= 1 (session:store-count store)))
        (is (%same-session-p keep (session:store-ref store (session:session-id keep))))))))

(test end-sessions-ends-one-user-s-sessions-except-the-one-named
  "#690: after a change of address the app ends the user's other sessions and keeps the current
one."
  (let* ((store (session:make-memory-store))
         (current (session:ensure-session (%env) store))
         (other (session:ensure-session (%env) store))
         (someone-else (session:ensure-session (%env) store))
         (anonymous (session:ensure-session (%env) store)))
    (declare (ignore anonymous))
    (session:session-set current :user-id "u1")
    (session:session-set other :user-id "u1")
    (session:session-set someone-else :user-id "u2")
    (is (= 1 (session:end-sessions store :user-id "u1" :except current)))
    (is (null (session:store-ref store (session:session-id other))))
    (is (%same-session-p current (session:store-ref store (session:session-id current))))
    (is (= 3 (session:store-count store)) "the other user's and the anonymous session stay")
    (is (= 1 (session:end-sessions store :user-id "u1" :except "not-a-session-id"))
        "EXCEPT names a session by id too, and an id that matches none keeps none")
    (is (= 2 (session:store-count store)))))

(test end-sessions-refuses-nil
  "A NIL value would match every session that never had the key, the anonymous ones included."
  (let* ((store (session:make-memory-store)))
    (session:ensure-session (%env) store)
    (signals error (session:end-sessions store :user-id nil))
    (is (= 1 (session:store-count store)))))

(test session-summary-shape
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store)))
    (session:session-set s :x 1)
    (let ((sum (session:session-summary s)))
      (is (string= (session:session-id s) (getf sum :id)))
      (is (integerp (getf sum :created)))
      (is (equal '(:x) (getf sum :keys))))))

;;; --- rotation: the privilege-boundary primitive (pre-publication issue 207) --------------------
;;;
;;; The defect these guard is not a missing feature but an INVITING WRONG ANSWER:
;;; RESET-SESSION sits where rotation should be, reads like fixation defence, and keeps
;;; the id. So the pair of tests that matters most is "rotate changes it" next to
;;; "reset does not" -- the second one documents the trap by failing if it ever moves.

(defun %cookie-id (set-cookie)
  "The session id out of a Set-Cookie header value."
  (let* ((prefix (concatenate 'string session:*cookie-name* "="))
         (start (+ (search prefix set-cookie) (length prefix)))
         (end (or (position #\; set-cookie :start start) (length set-cookie))))
    (subseq set-cookie start end)))

(test rotate-session-changes-the-id
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store))
         (before (session:session-id s)))
    (session:rotate-session store s)
    (is (not (string= before (session:session-id s))))
    (is (plusp (length (session:session-id s))))))

(test rotate-session-keeps-the-data
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store)))
    (session:session-set s :user-id 42)
    (session:rotate-session store s)
    (is (= 42 (session:session-get s :user-id))
        "rotation is a new credential, not a new session -- the bag survives")))

(test a-request-that-came-in-with-the-old-id-gets-nothing-of-the-sign-in
  "#1505: someone plants their own session id in a browser and keeps a slow request open on it. When the
person at that browser signs in, the slow request must get neither the new id nor what the sign-in stored."
  (let* ((store (session:make-memory-store))
         (entered (sb-thread:make-semaphore)) (go-on (sb-thread:make-semaphore))
         (slow-saw :nothing)
         (app (session:wrap-session
               (lambda (env)
                 (let ((s (session:request-session env)))
                   (cond ((equal "/slow" (getf env :path-info))
                          (sb-thread:signal-semaphore entered)
                          (sb-thread:wait-on-semaphore go-on :timeout 10)
                          (setf slow-saw (session:session-get s :user-id))
                          (session:session-set s :user-id 666))
                         ((equal "/sign-in" (getf env :path-info))
                          (session:session-set s :before "kept")
                          (session:sign-in! store env :user-id 42)))
                   (list 200 '() (list (princ-to-string (session:session-get s :user-id))))))
               store)))
    (flet ((request (path &optional id)
             (funcall app (list* :path-info path (and id (%env (format nil "hyperion-session=~A" id))))))
           (cookie-id (response)
             (let ((set (getf (second response) :set-cookie)))
               (and set (subseq set (1+ (position #\= set)) (position #\; set))))))
      (let* ((planted (cookie-id (request "/")))
             (slow (sb-thread:make-thread (lambda () (request "/slow" planted)))))
        (is-true (sb-thread:wait-on-semaphore entered :timeout 10))
        (let ((new (cookie-id (request "/sign-in" planted))))
          (is-true (and new (string/= new planted)) "control: the sign-in's own response has the new id")
          (sb-thread:signal-semaphore go-on)
          (is (null (cookie-id (sb-thread:join-thread slow :timeout 10))) "the slow request is sent no cookie")
          (is (null slow-saw) "it saw ~S" slow-saw)
          (is (equal '("42") (third (request "/" new))) "and what it wrote did not reach the new session")
          (is (equal "kept" (session:session-get (session:store-ref store new) :before)))
          (is (null (session:store-ref store planted))))))))

(defclass interrupted-store (session:memory-store)
  ((after-add :initform nil :accessor after-add)
   (after-list :initform nil :accessor after-list))
  (:documentation "A memory store that calls a function once, at a chosen moment, as another request could."))

(defmethod session:store-add :after ((store interrupted-store) session)
  (declare (ignore session))
  (let ((f (shiftf (after-add store) nil))) (when f (funcall f))))

(defmethod session:store-list :around ((store interrupted-store))
  (prog1 (call-next-method)
    (let ((f (shiftf (after-list store) nil))) (when f (funcall f)))))

(defun %two-requests (store &rest data)
  "Two requests of one session holding DATA: (values ONE TWO)."
  (let ((one (session:ensure-session (%env) store)))
    (loop for (k v) on data by #'cddr do (session:session-set one k v))
    (values one (session:ensure-session (%env (%cookie-for (session:session-id one))) store))))

(defun %signed-in (session) (list session:+session-key+ session))

(test a-key-another-request-stores-during-a-sign-in-does-not-reach-the-new-session
  "#1505: the scoped keys were removed while the data was still shared, so another request could put one
back before the copy was taken."
  (let ((session:*privilege-scoped-keys* '(:token)) (store (session:make-memory-store))
        (target nil) (stop nil))
    (let ((writer (sb-thread:make-thread
                   (lambda () (loop until stop do (let ((s target)) (when s (session:session-set s :token 666))))))))
      (unwind-protect
           (dolist (sign-in (list #'session:sign-in! #'session:sign-in-anew!))
             (is (= 0 (loop repeat 3000
                            count (multiple-value-bind (one two) (%two-requests store)
                                    (setf target two)
                                    (funcall sign-in store (%signed-in one) :user-id 42)
                                    (session:session-get one :token))))))
        (setf stop t)
        (sb-thread:join-thread writer :timeout 10)))))

(test sign-in-anew-keeps-nothing-the-session-held
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (one two) (%two-requests store :basket 1)
      (session:sign-in-anew! store (%signed-in one) :user-id 42)
      (let ((stored (session:store-ref store (session:session-id one))))
        (is (equal '((:user-id . 42)) (session:session-alist stored))))
      (is (= 1 (session:session-get two :basket)) "the other request keeps what it had"))))

(test a-sign-out-ends-what-its-session-became
  "#1505: a sign-out that came in with the old id, while another request rotated it."
  (dolist (rotate (list (lambda (store s) (session:rotate-session store s))
                        (lambda (store s) (session:sign-in! store (%signed-in s) :user-id 42))
                        (lambda (store s) (session:rotate-session store s) (session:rotate-session store s))))
    (let ((store (session:make-memory-store)))
      (multiple-value-bind (one two) (%two-requests store :user-id 42)
        (funcall rotate store one)
        (is (= 1 (session:store-count store)) "control")
        (is-true (session:kill-session store two))
        (is (= 0 (session:store-count store)))))))

(test a-session-that-was-ended-is-not-put-back-by-a-rotation
  "#1505: END-SESSIONS revokes a session while one of its requests is running, and that request rotates it."
  (flet ((check (store session set-cookie before)
           (is (null set-cookie))
           (is (equal before (session:session-id session)) "so WRAP-SESSION sends no cookie")
           (is (= 0 (session:store-count store)))))
    (let* ((store (make-instance 'interrupted-store))
           (s (%two-requests store :user-id 42)) (id (session:session-id s)))
      (is (= 1 (session:end-sessions store :user-id 42)))
      (check store s (nth-value 1 (session:rotate-session store s)) id)
      ;; ... and a new sign-in in that request does work.
      (is (stringp (nth-value 1 (session:sign-in! store (%signed-in s) :user-id 43))))
      (is (= 43 (session:session-get (session:store-ref store (session:session-id s)) :user-id))))
    ;; Ended while the rotation has stored the new id and not yet removed the old one.
    (let* ((store (make-instance 'interrupted-store))
           (s (%two-requests store :user-id 42)) (id (session:session-id s)))
      (setf (after-add store) (lambda () (session:end-sessions store :user-id 42)))
      (check store s (nth-value 1 (session:rotate-session store s)) id))
    ;; Rotated after END-SESSIONS read the store and before it removed the old id.
    (let* ((store (make-instance 'interrupted-store)) (s (%two-requests store :user-id 42)))
      (setf (after-list store) (lambda () (session:rotate-session store s)))
      (is (= 1 (session:end-sessions store :user-id 42)))
      (is (= 0 (session:store-count store))))))

(test ensure-session-inside-wrap-session-returns-the-request-s-session
  (let* ((store (session:make-memory-store))
         (app (session:wrap-session
               (lambda (env)
                 (let ((s (session:ensure-session env store)))
                   (is (eq s (session:request-session env)))
                   (session:sign-in! store env :user-id 42)
                   (session:session-set s :later 1)
                   (is (not (eq s (session:ensure-session env (session:make-memory-store)))) "another store")
                   (list 200 '() (list (session:session-id s)))))
               store))
         (id (first (third (funcall app (%env))))))
    (is (= 1 (session:store-count store)))
    (is (= 1 (session:session-get (session:store-ref store id) :later)))))

(test two-cookies-on-one-store-are-two-sessions
  "The admin part of a site has a cookie of its own, with stricter options, on the same store."
  (let* ((store (session:make-memory-store)) (inner-id nil)
         (admin (session:wrap-session
                 (lambda (env)
                   (let ((s (session:request-session env)))
                     (is (eq s (session:ensure-session env store)) "no name given")
                     (is (eq s (session:ensure-session env store :cookie-name "admin")))
                     (session:sign-in! store env :user-id 1)
                     (setf inner-id (session:session-id s))
                     (list 200 '() '("ok"))))
                 store :cookie-name "admin" :same-site "Strict" :path "/admin"))
         (site-id nil)
         (site (session:wrap-session
                (lambda (env)
                  (setf site-id (session:session-id (session:request-session env)))
                  (funcall admin env))
                store :cookie-name "site"))
         (cookies (loop for (k v) on (second (funcall site (%env))) by #'cddr when (eq k :set-cookie) collect v)))
    (is (string/= site-id inner-id))
    (is (= 2 (length cookies)))
    (is (equal (list "admin") (loop for c in cookies when (search inner-id c)
                                    collect (subseq c 0 (position #\= c))))
        "the admin sign-in is sent only in the admin cookie")
    (is (null (session:session-get (session:store-ref store site-id) :user-id)))))

(test a-step-up-in-a-request-whose-session-was-revoked-keeps-no-user
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (one two) (%two-requests store :user-id 42 :basket 1)
      (session:sign-in! store (%signed-in two) :level 2)
      (is (= 1 (session:session-get two :basket)) "control: a live session keeps what it held")
      (session:end-sessions store :user-id 42)
      (dolist (s (list one two))
        (session:sign-in! store (%signed-in s) :level 3)
        (is (equal '((:level . 3)) (session:session-alist (session:store-ref store (session:session-id s)))))))))

(test a-sign-out-follows-any-number-of-rotations
  (let ((store (session:make-memory-store)))
    (multiple-value-bind (one two) (%two-requests store)
      (loop repeat 300000 do (session:rotate-session store one))
      (is-true (session:kill-session store two))
      (is (= 0 (session:store-count store))))))

(test requests-at-the-same-time-share-one-session
  (let* ((store (session:make-memory-store))
         (id (session:session-id (session:ensure-session (%env) store)))
         (env (%env (format nil "hyperion-session=~A" id)))
         (one (session:ensure-session env store)) (two (session:ensure-session env store)))
    (is (not (eq one two)))
    (session:session-set one :k 1)
    (is (= 1 (session:session-get two :k)))
    (session:reset-session two)
    (is (null (session:session-get one :k)))))

(test rotate-session-rekeys-the-store
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store))
         (before (session:session-id s)))
    (session:rotate-session store s)
    (is (null (session:store-ref store before))
        "the OLD id must stop resolving -- an id that still works was not rotated")
    (is (%same-session-p s (session:store-ref store (session:session-id s))))
    (is (= 1 (session:store-count store)) "re-keyed, not duplicated")))

(test rotate-session-returns-a-cookie-for-the-new-id
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store)))
    (multiple-value-bind (same set-cookie) (session:rotate-session store s)
      (is (eq s same))
      (is (stringp set-cookie))
      (is (string= (session:session-id s) (%cookie-id set-cookie))))))

(test rotate-session-mutates-in-place-so-references-stay-live
  ;; The reason the id slot is not :read-only. A caller that bound the session before
  ;; rotating -- the env does exactly this -- must still be writing into the stored
  ;; session afterwards, not into an orphan.
  (let* ((store (session:make-memory-store))
         (held (session:ensure-session (%env) store)))
    (session:rotate-session store held)
    (session:session-set held :written-after :rotation)
    (is (eq :rotation
            (session:session-get (session:store-ref store (session:session-id held))
                                 :written-after)))))

(test rotate-session-honours-cookie-options
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store)))
    (multiple-value-bind (ignored set-cookie)
        (session:rotate-session store s :secure t :max-age 60)
      (declare (ignore ignored))
      (is (search "; Secure" set-cookie))
      (is (search "Max-Age=60" set-cookie)))))

(test reset-session-keeps-the-id-and-that-is-the-trap
  ;; Not a wish -- the documented behaviour. If this ever starts failing, RESET-SESSION
  ;; has silently become rotation and its docstring is now a lie.
  (let* ((store (session:make-memory-store))
         (s (session:ensure-session (%env) store))
         (before (session:session-id s)))
    (session:session-set s :user-id 7)
    (session:reset-session s)
    (is (string= before (session:session-id s)))
    (is (null (session:session-get s :user-id)))))

;;; --- the cookie lasts as long as the absolute limit (#244) ----------------------------
;;;
;;; The cookie is sent only at a mint or a rotation, and a browser counts Max-Age from then.
;;; With the old fixed 86400 every signed-in visitor was signed out 24 hours after signing in,
;;; however active. The server enforces both limits, so the cookie only has to outlive them.

(defun %max-age (set-cookie)
  "The Max-Age a Set-Cookie value carries, as a string, or NIL when it has none."
  (let ((at (search "Max-Age=" set-cookie)))
    (and at (subseq set-cookie (+ at 8) (position #\; set-cookie :start at)))))

(defun %every-session-cookie (store)
  "The Set-Cookie of each way a session cookie is made: a mint, a rotation, SIGN-IN!, and a
mint under WRAP-SESSION."
  (list (nth-value 1 (session:ensure-session (%env) store))
        (nth-value 1 (session:rotate-session store (session:ensure-session (%env) store)))
        (nth-value 1 (session:sign-in! store (%env) :user-id 1))
        (getf (second (funcall (%wrapped store #'%ok) (%env))) :set-cookie)))

(test the-session-cookie-lasts-as-long-as-the-absolute-limit
  (let ((store (session:make-memory-store)))
    (is (equal '("604800" "604800" "604800" "604800")
               (mapcar #'%max-age (%every-session-cookie store)))
        "the default Max-Age is the default absolute limit, 7 days")
    (let ((session:*session-absolute-timeout* 3600))
      (is (equal '("3600" "3600" "3600" "3600")
                 (mapcar #'%max-age (%every-session-cookie store)))
          "and follows the absolute limit as it is when the header is built"))))

(test a-cookie-max-age-that-is-set-is-used-exactly
  (let ((store (session:make-memory-store))
        (session:*cookie-max-age* 1234))
    (is (equal '("1234" "1234" "1234" "1234")
               (mapcar #'%max-age (%every-session-cookie store))))))

(test with-no-absolute-limit-and-no-max-age-the-cookie-has-none
  (let ((store (session:make-memory-store))
        (session:*cookie-max-age* nil)
        (session:*session-absolute-timeout* nil))
    (let ((cookies (%every-session-cookie store)))
      (is (every #'null (mapcar #'%max-age cookies)) "no Max-Age: ~S" cookies)
      (is (every (lambda (c) (and (search "; Path=/" c) (search "; SameSite=Lax" c)
                                  (search "; HttpOnly" c)))
                 cookies)
          "the rest of the header is intact: ~S" cookies))))

;;; --- the middleware: a Set-Cookie a handler cannot drop (pre-publication issue 207) ------------

(defun %wrapped (store handler &rest options)
  (apply #'session:wrap-session handler store options))

(defun %ok (env)
  (declare (ignore env))
  (list 200 '(:content-type "text/plain") (list "ok")))

(test wrap-session-puts-the-session-on-the-env
  (let* ((store (session:make-memory-store))
         (seen nil)
         (app (%wrapped store (lambda (env)
                                (setf seen (session:request-session env))
                                (%ok env)))))
    (funcall app (%env))
    (is (session:session-p seen))
    (is (%same-session-p seen (session:store-ref store (session:session-id seen))))))

(test wrap-session-emits-set-cookie-on-a-mint
  (let* ((store (session:make-memory-store))
         (app (%wrapped store #'%ok))
         (response (funcall app (%env))))
    (let ((sc (getf (second response) :set-cookie)))
      (is (stringp sc))
      (is (session:store-ref store (%cookie-id sc))))))

(test wrap-session-is-quiet-for-a-returning-browser
  (let* ((store (session:make-memory-store))
         (app (%wrapped store #'%ok))
         (r1 (funcall app (%env)))
         (id (%cookie-id (getf (second r1) :set-cookie)))
         (r2 (funcall app (%env (%cookie-for id)))))
    (is (null (getf (second r2) :set-cookie))
        "nothing changed, so nothing is owed")
    (is (= 1 (session:store-count store)))))

(test a-handler-that-ignores-the-session-entirely-still-persists
  ;; The pre-publication issue 207 second defect, from the other side. With ENSURE-SESSION the app must
  ;; remember to emit a second value; forget, and every request mints afresh while each
  ;; handler still reads correctly. Here the handler is given no opportunity to forget.
  (let* ((store (session:make-memory-store))
         (app (%wrapped store #'%ok))
         (r1 (funcall app (%env)))
         (id (%cookie-id (getf (second r1) :set-cookie))))
    (funcall app (%env (%cookie-for id)))
    (funcall app (%env (%cookie-for id)))
    (is (= 1 (session:store-count store))
        "three requests, one session -- the cookie was never the app's to drop")))

(test wrap-session-emits-the-new-cookie-after-a-rotation
  (let* ((store (session:make-memory-store))
         (app (%wrapped store #'%ok))
         (r1 (funcall app (%env)))
         (id (%cookie-id (getf (second r1) :set-cookie)))
         (rotating (%wrapped store (lambda (env)
                                     (session:rotate-session
                                      store (session:request-session env))
                                     (%ok env))))
         (response (funcall rotating (%env (%cookie-for id)))))
    (let ((sc (getf (second response) :set-cookie)))
      (is (stringp sc) "a rotation inside the handler still owes the browser a cookie")
      (is (not (string= id (%cookie-id sc))))
      (is (session:store-ref store (%cookie-id sc)))
      (is (null (session:store-ref store id))))))

(test wrap-session-applies-its-cookie-options-to-a-rotation
  (let* ((store (session:make-memory-store))
         (rotating (%wrapped store (lambda (env)
                                     (session:rotate-session
                                      store (session:request-session env))
                                     (%ok env))
                             :secure t))
         (response (funcall rotating (%env))))
    (is (search "; Secure" (getf (second response) :set-cookie))
        ":secure must hold for the rotated cookie too, not just the minted one")))

(test wrap-session-signals-rather-than-dropping-the-cookie
  ;; Passing an unusable response through would put the silent failure back exactly
  ;; where it was removed from.
  (let* ((store (session:make-memory-store))
         (app (%wrapped store (lambda (env) (declare (ignore env)) :not-a-response))))
    (signals session:session-cookie-not-attachable (funcall app (%env)))))

;;; --- SIGN-IN!: the privilege change, rotation included (#120) --------------
;;;
;;; The reported incident, reproduced in both directions. The control below runs the
;;; pattern the consuming app actually shipped and shows the donated id surviving; the
;;; test above it shows SIGN-IN! killing it. Without the control, "the donated id is
;;; gone" proves nothing -- it would also pass if the donation had never worked.

(test the-shipped-pattern-leaves-a-donated-id-alive-and-authenticated
  ;; THE CONTROL. ensure-session + session-set is what reads correctly, works, passes
  ;; tests, and is wrong. If this test ever goes green-by-failing, the attack it models
  ;; stopped being possible and the test below is no longer evidence of anything.
  (let* ((store (session:make-memory-store))
         ;; The attacker signs in AS THEMSELVES to mint a STORE-VALID id. This is the move
         ;; the textbook version misses: an INVENTED cookie is ignored by this store, so
         ;; anyone reasoning about "attacker plants a cookie" correctly concludes it fails.
         (donated (session:session-id (session:ensure-session (%env) store)))
         (env (%env (%cookie-for donated))))
    (let ((s (session:ensure-session env store)))     ; what the app wrote
      (session:session-set s :user-id 42))
    (let ((reached (session:store-ref store donated)))
      (is (session:session-p reached)
          "the donated id still resolves after sign-in")
      (is (equal 42 (session:session-get reached :user-id))
          "and it now reaches an AUTHENTICATED session -- the attacker is signed in as the victim"))))

(test sign-in-kills-the-donated-id
  (let* ((store (session:make-memory-store))
         (donated (session:session-id (session:ensure-session (%env) store)))
         (env (%env (%cookie-for donated))))
    (is (session:session-p (session:store-ref store donated))
        "precondition: the donated id resolves BEFORE sign-in, or this test asserts nothing")
    (let ((s (session:sign-in! store env :user-id 42)))
      (is (not (equal donated (session:session-id s)))
          "the post-sign-in id must not be the one the request arrived with")
      (is (null (session:store-ref store donated))
          "and the donated id must no longer resolve -- the attacker's cookie is dead")
      (is (equal 42 (session:session-get s :user-id))
          "while the session that authenticated keeps its data"))))

(test sign-in-rotates-even-when-the-request-carried-no-session
  ;; No branch through here may skip the rotation.
  (let* ((store (session:make-memory-store))
         (env (%env)))
    (multiple-value-bind (s set-cookie) (session:sign-in! store env :user-id 7)
      (is (session:session-p s))
      (is (plusp (length (session:session-id s))))
      (is (search (session:session-id s) set-cookie)
          "the returned Set-Cookie names the id the session actually has")
      (is (equal 7 (session:session-get s :user-id))))))

(test sign-in-stores-every-pair-it-is-given
  (let* ((store (session:make-memory-store))
         (s (session:sign-in! store (%env) :user-id 1 :role :admin :tenant "acme")))
    (is (equal 1 (session:session-get s :user-id)))
    (is (eq :admin (session:session-get s :role)))
    (is (equal "acme" (session:session-get s :tenant)))))

(test sign-in-under-wrap-session-emits-the-cookie-without-the-handler-returning-it
  ;; The middleware detects the id change, so an app never handles the header. The handler
  ;; here deliberately DISCARDS sign-in!'s second value, which is the mistake pre-publication issue 207 is about.
  (let* ((store (session:make-memory-store))
         (app (lambda (env)
                (session:sign-in! store env :user-id 99)     ; second value dropped on purpose
                (list 200 (list :content-type "text/plain") (list "ok"))))
         (wrapped (session:wrap-session app store))
         (response (funcall wrapped (%env))))
    (let ((set-cookie (getf (second response) :set-cookie)))
      (is (stringp set-cookie) "the middleware emitted a Set-Cookie the handler dropped")
      (is (search session:*cookie-name* set-cookie)))))

;;; --- :secure decided per request (#300) -----------------------------------------------

(defun %scheme-env (scheme peer &rest headers)
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on headers by #'cddr do (setf (gethash (string-downcase k) h) v))
    (list :headers h :url-scheme scheme :remote-addr peer)))

(defun %secure-cookie-p (app env)
  (let ((sc (getf (second (funcall app env)) :set-cookie)))
    (and (stringp sc) (search "; Secure" sc) t)))

(test secure-auto-follows-the-request-s-scheme
  (let ((app (%wrapped (session:make-memory-store) #'%ok :secure :auto)))
    (is (%secure-cookie-p app (%scheme-env "https" "203.0.113.9")) "Secure over https")
    (is (not (%secure-cookie-p app (%scheme-env "http" "203.0.113.9")))
        "and not over plain http, so development sign-in keeps working")))

(test secure-auto-believes-x-forwarded-proto-only-through-a-trusted-proxy
  (let ((app (%wrapped (session:make-memory-store) #'%ok :secure :auto)))
    (is (not (%secure-cookie-p app (%scheme-env "http" "10.0.0.1" "X-Forwarded-Proto" "https")))
        "with no trusted proxy the header is ignored")
    (let ((hyperion/proxy:*trusted-proxy* (hyperion/proxy:make-proxy-trust :cidrs '("10.0.0.0/8"))))
      (is (%secure-cookie-p app (%scheme-env "http" "10.0.0.1" "X-Forwarded-Proto" "https"))
          "from the TLS-terminating proxy it decides")
      (is (not (%secure-cookie-p app (%scheme-env "http" "6.6.6.6" "X-Forwarded-Proto" "https")))
          "a client that sends it itself changes nothing")
      (is (not (%secure-cookie-p app (%scheme-env "https" "10.0.0.1" "X-Forwarded-Proto" "http")))
          "and the proxy's http is believed too"))))

(test secure-can-be-a-function-of-the-env-and-t-and-nil-are-unchanged
  (let ((store (session:make-memory-store)))
    (let ((app (%wrapped store #'%ok :secure (lambda (env) (getf env :secure-please)))))
      (is (%secure-cookie-p app (list* :secure-please t (%scheme-env "http" "1.1.1.1"))))
      (is (not (%secure-cookie-p app (%scheme-env "https" "1.1.1.1")))))
    (is (%secure-cookie-p (%wrapped store #'%ok :secure t) (%scheme-env "http" "1.1.1.1")))
    (is (not (%secure-cookie-p (%wrapped store #'%ok :secure nil) (%scheme-env "https" "1.1.1.1"))))
    (is (not (%secure-cookie-p (%wrapped store #'%ok) (%scheme-env "https" "1.1.1.1")))
        "the default is still NIL")))

(test secure-auto-applies-to-a-rotation-as-to-a-mint
  (let* ((store (session:make-memory-store))
         (rotate (%wrapped store (lambda (env)
                                   (session:rotate-session store (session:request-session env))
                                   (%ok env))
                           :secure :auto))
         (first (funcall (%wrapped store #'%ok :secure :auto) (%scheme-env "https" "1.1.1.1")))
         (cookie (%cookie-for (%cookie-id (getf (second first) :set-cookie))))
         (env (%scheme-env "https" "1.1.1.1" "Cookie" cookie)))
    (is (%secure-cookie-p rotate env) "the cookie a rotation owes is Secure over https")))

(test secure-that-is-not-a-flag-or-a-function-is-refused
  (signals error (session:wrap-session #'%ok (session:make-memory-store) :secure :always)))
