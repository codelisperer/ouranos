;;;; oidc-tests.lisp --- hyperion/oidc's routes, inside WRAP-SESSION, against aion/oidc's test provider

(cl:defpackage #:hyperion/oidc/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:web #:hyperion/oidc)
                    (#:oidc #:aion/oidc)
                    (#:at #:aion/oidc/tests)
                    (#:session #:hyperion/session))
  (:export #:run-tests))

(cl:in-package #:hyperion/oidc/tests)

(def-suite hyperion-oidc :description "hyperion/oidc: the sign-in, return and sign-out routes, and the checks.")
(in-suite hyperion-oidc)

(defun run-tests ()
  (let ((results (run 'hyperion-oidc)))
    (explain! results)
    (unless (results-status results)
      (error "hyperion/oidc tests failed: ~{~A~^, ~}"
             (remove-duplicates
              (mapcar (lambda (r) (fiveam::name (fiveam::test-case r)))
                      (remove-if-not #'fiveam::test-failure-p results)))))))

;;; A browser keeps one cookie and sends it; the app is the three routes and a page.

(defstruct browser cookie)

(defun %header (response name) (getf (second response) name))

(defun %get (app browser path &key (method :get))
  "BROWSER's request for PATH. The cookie a response sets is kept."
  (let* ((q (position #\? path)) (headers (make-hash-table :test 'equal)))
    (when (browser-cookie browser) (setf (gethash "cookie" headers) (browser-cookie browser)))
    (let* ((response (funcall app (list :request-method method :path-info (subseq path 0 q)
                                        :query-string (and q (subseq path (1+ q))) :headers headers)))
           (set (%header response :set-cookie)))
      (when set (setf (browser-cookie browser) (subseq set 0 (position #\; set))))
      response)))

(defun %app (provider store &rest options &key session-data at-provider &allow-other-keys)
  (declare (ignore at-provider))
  (let ((in (web:sign-in-handler provider))
        (back (web:sign-in-return-handler
               provider store
               :session-data (or session-data
                                 (lambda (env identity)
                                   (declare (ignore env))
                                   (values (list :user-id (oidc:identity-subject identity)) t)))))
        (out (web:sign-out-handler provider store :at-provider (getf options :at-provider t)))
        (page (lambda (env)
                (list 200 '() (list (princ-to-string
                                     (session:session-get (session:request-session env) :user-id)))))))
    (session:wrap-session
     (lambda (env)
       (let ((path (getf env :path-info)))
         (funcall (cond ((string= path "/sign-in") in)
                        ((string= path "/return") back)
                        ((string= path "/sign-out") out)
                        ((string= path "/reports")
                         (web:wrap-require page (lambda (env) (web:has-role-p env "auditor"))))
                        (t page))
                  env)))
     store)))

(defun %return-path (op start)
  "The path the provider sends the browser back to after START, the response that began a sign-in."
  (format nil "/return?~A" (quri:url-encode-params (at::%approve op (%header start :location)))))

(defun %user-of (app browser) (first (third (%get app browser "/"))))

(defmacro with-app ((app op store &key op-options provider-options app-options) &body body)
  `(at::with-op (,op ,@op-options)
     (let* ((,store (session:make-memory-store))
            (,app (%app (at::%provider ,op ,@provider-options) ,store ,@app-options)))
       ,@body)))

(at::oidc-test a-browser-signs-in-and-out
  (with-app (app op store :op-options (:twist (lambda (c) (setf (gethash "roles" c) #("auditor")))))
    (let* ((browser (make-browser)))
      (is (equal "NIL" (%user-of app browser)))
      (is (= 401 (first (%get app browser "/reports"))))
      (let* ((before (browser-cookie browser))
             (start (%get app browser "/sign-in?return_to=%2Freports%3Fyear%3D2026"))
             (path (%return-path op start)))
        (is (= 302 (first start)))
        (is (equal "no-store" (%header start :cache-control)))
        (let ((end (%get app browser path)))
          (is (= 302 (first end)))
          (is (equal "/reports?year=2026" (%header end :location))))
        (is (string/= before (browser-cookie browser)) "the session has a new id")
        (is (equal "user-7" (%user-of app browser)))
        (is (= 200 (first (%get app browser "/reports"))))
        (is (equal "NIL" (%user-of app (make-browser :cookie before)))
            "the id from before the sign-in is worth nothing")
        (testing-replay app browser path op))
      (let* ((signed-in (browser-cookie browser))
             (held (session:store-ref store (subseq signed-in (1+ (position #\= signed-in)))))
             (out (%get app browser "/sign-out" :method :post))
             (body (first (third out))))
        (is (= 200 (first out)))
        (is-true held "control: the store held the session")
        (is (null (session:store-ref store (subseq signed-in (1+ (position #\= signed-in)))))
            "the session is removed, not only emptied")
        (is-true (search (format nil "~A/logout?client_id=app&amp;id_token_hint=ey" (at::op-base op)) body))
        (is (equal "NIL" (%user-of app browser)))
        (is (equal "NIL" (%user-of app (make-browser :cookie signed-in))) "the session is gone from the store")))))

(defun testing-replay (app browser path op)
  "The same return a second time is refused, and sends nothing to the provider."
  (let ((exchanges (at::op-exchanges op)))
    (is (= 400 (first (%get app browser path))))
    (is (= exchanges (at::op-exchanges op)))
    (is (equal "user-7" (%user-of app browser)) "the sign-in that worked still stands")))

(at::oidc-test a-return-in-another-browser-is-refused
  "Someone who sends their own return address to a victim does not sign the victim in as themselves."
  (with-app (app op store)
    (let* ((mine (make-browser)) (theirs (make-browser))
           (path (%return-path op (%get app mine "/sign-in"))))
      (is (= 400 (first (%get app theirs path))))
      (is (equal "NIL" (%user-of app theirs)))
      (is (zerop (at::op-exchanges op)))
      (is (= 302 (first (%get app mine path))) "control: it works in the browser that started it"))))

(at::oidc-test two-tabs-can-sign-in-at-once-and-the-list-stays-short
  (with-app (app op store)
    (let* ((browser (make-browser))
           (paths (loop repeat 7 collect (%return-path op (%get app browser "/sign-in"))))
           (session (first (session:sessions store))))
      (is (= 5 (length (session:session-get session web::+pending-key+))))
      (is (= 400 (first (%get app browser (first paths)))) "the oldest was dropped")
      (is (= 302 (first (%get app browser (car (last paths 2))))))
      (is (= 302 (first (%get app browser (car (last paths)))))))))

(at::oidc-test only-a-path-on-this-site-is-returned-to
  (dolist (bad '("https://evil.example/" "//evil.example" "/\\evil.example" "javascript:alert(1)" "reports" ""
                 "/a%0d%0aSet-Cookie:%20x=1"))
    (with-app (app op store)
      (let* ((browser (make-browser))
             (start (%get app browser (format nil "/sign-in?return_to=~A" bad))))
        (is (equal "/" (%header (%get app browser (%return-path op start)) :location)) "~S" bad)))))

(at::oidc-test the-app-decides-who-may-sign-in
  (dolist (session-data (list (lambda (env identity) (declare (ignore env identity)) (values '(:user-id 1) nil))
                              ;; An app that forgets the second value lets nobody in.
                              (lambda (env identity) (declare (ignore env identity)) (values '(:user-id 1)))))
    (with-app (app op store :app-options (:session-data session-data))
      (let* ((browser (make-browser))
             (end (%get app browser (%return-path op (%get app browser "/sign-in")))))
        (is (= 403 (first end)))
        (is (equal "NIL" (%user-of app browser)))
        (is (= 401 (first (%get app browser "/reports"))) "not signed in here at all")))))

(at::oidc-test another-user-in-the-same-browser-gets-none-of-the-first-ones-data
  (let ((sub "user-7"))
    (with-app (app op store :op-options (:twist (lambda (c) (setf (gethash "sub" c) sub))))
      (let ((browser (make-browser)))
        (flet ((sign-in () (%get app browser (%return-path op (%get app browser "/sign-in"))))
               (draft () (session:session-get (first (session:sessions store)) :draft)))
          (sign-in)
          (session:session-set (first (session:sessions store)) :draft "theirs")
          (is (equal "theirs" (draft)) "control")
          (setf sub "user-8")
          (sign-in)
          (is (equal "user-8" (%user-of app browser)))
          (is (null (draft))))))))

(at::oidc-test a-sign-in-keeps-nothing-from-the-session-before-it
  "However the browser was signed in before, and whoever it was."
  (let ((admin t))
    (with-app (app op store :app-options (:session-data (lambda (env identity)
                                                          (declare (ignore identity))
                                                          (values (append (list :user-id 1 :basket (session:session-get (session:request-session env) :basket))
                                                                          (and admin '(:admin t)))
                                                                  t))))
      (let ((browser (make-browser)))
        (flet ((sign-in () (%get app browser (%return-path op (%get app browser "/sign-in"))))
               (held (key) (session:session-get (first (session:sessions store)) key)))
          (%get app browser "/")
          ;; A password sign-in the app does itself, which these routes know nothing of.
          (let ((s (first (session:sessions store))))
            (session:session-set s :admin t)
            (session:session-set s :draft "theirs")
            (session:session-set s :basket "apples"))
          (setf admin nil)
          (sign-in)
          (is (equal "1" (%user-of app browser)))
          (is (null (held :admin)))
          (is (null (held :draft)))
          (is (equal "apples" (held :basket)) "the app can carry a value over")
          (setf admin t)
          (sign-in)
          (is-true (held :admin) "control")
          (setf admin nil)
          (sign-in)
          (is (null (held :admin)) "the same user, who is no longer an administrator"))))))

(at::oidc-test a-user-the-app-refuses-is-signed-out
  (let ((allowed t))
    (with-app (app op store :app-options (:session-data (lambda (env identity)
                                                          (declare (ignore env identity))
                                                          (values '(:user-id 1) allowed))))
      (let ((browser (make-browser)))
        (flet ((return-path () (%return-path op (%get app browser "/sign-in"))))
          (%get app browser (return-path))
          (is (equal "1" (%user-of app browser)) "control")
          (is (= 400 (first (%get app browser "/return?state=made-up&code=x"))))
          (is (equal "1" (%user-of app browser)) "a made-up return signs nobody out")
          (setf allowed nil)
          (let ((path (return-path)) (before (browser-cookie browser)))
            (is (= 403 (first (%get app browser path))))
            (is (equal "NIL" (%user-of app browser)))
            (is (equal "NIL" (%user-of app (make-browser :cookie before))) "the session is gone from the store")))))))

(at::oidc-test a-group-list-the-provider-left-out-can-be-seen
  (dolist (left-out '(nil t))
    (with-app (app op store :op-options (:twist (lambda (c) (when left-out (setf (gethash "hasgroups" c) t)))))
      (let ((browser (make-browser)))
        (%get app browser (%return-path op (%get app browser "/sign-in")))
        (let ((env (list session:+session-key+ (first (session:sessions store)))))
          (is-true (web:signed-in-p env))
          (is (eq left-out (web:groups-left-out-p env))))))))

(at::oidc-test a-refused-token-signs-nobody-in-and-the-app-can-answer
  (at::with-op (op :twist (lambda (c) (setf (gethash "aud" c) "other")))
    (let* ((store (session:make-memory-store)) (provider (at::%provider op)) (seen nil)
           (in (web:sign-in-handler provider))
           (back (web:sign-in-return-handler
                  provider store
                  :session-data (lambda (env identity) (declare (ignore env identity)) (error "not reached"))
                  :on-failure (lambda (env e) (declare (ignore env))
                                (setf seen e) (list 418 '() '("no")))))
           (app (session:wrap-session
                 (lambda (env) (funcall (if (string= "/sign-in" (getf env :path-info)) in back) env)) store))
           (browser (make-browser)))
      (is (= 418 (first (%get app browser (%return-path op (%get app browser "/sign-in"))))))
      (is (eq :id-token (oidc:sign-in-refused-reason seen)))
      (is (null (session:session-get (first (session:sessions store)) web::+user-key+))))))

(at::oidc-test signing-out-works-when-the-provider-does-not-answer
  (with-app (app op store :provider-options (:metadata-lifetime 0))
    (let ((browser (make-browser)))
      (%get app browser (%return-path op (%get app browser "/sign-in")))
      (is (equal "user-7" (%user-of app browser)) "control")
      (setf (at::op-metadata op) (lambda (doc) (remhash "issuer" doc)))
      (let ((out (%get app browser "/sign-out" :method :post)))
        (is (equal '(303 "/") (list (first out) (%header out :location)))))
      (is (equal "NIL" (%user-of app browser)))))
  (with-app (app op store :app-options (:at-provider nil))
    (let ((browser (make-browser)))
      (%get app browser (%return-path op (%get app browser "/sign-in")))
      (is (= 303 (first (%get app browser "/sign-out" :method :post))))
      (is (equal "NIL" (%user-of app browser))))))

(at::oidc-test the-checks-read-what-the-provider-said
  (with-app (app op store :op-options (:twist (lambda (c)
                                                (setf (gethash "roles" c) #("Auditor")
                                                      (gethash "groups" c) #("/staff")
                                                      (gethash "organization" c) #("acme")))))
    (let ((browser (make-browser)))
      (%get app browser (%return-path op (%get app browser "/sign-in")))
      (is (= 403 (first (%get app browser "/reports"))) "signed in without the role; case counts")
      (let ((env (list session:+session-key+ (first (session:sessions store)))))
        (is-true (web:signed-in-p env))
        (is (equal (list "user-7" (at::op-base op)) (multiple-value-list (web:subject env))))
        (is-true (web:has-role-p env "Auditor"))
        (is (not (web:has-role-p env nil)))
        (is-true (web:in-group-p env "/staff"))
        (is (not (web:in-group-p env "/other")))
        (is-true (web:in-organization-p env "acme"))
        (is (not (web:in-organization-p env "other"))))))
  (is (not (web:signed-in-p '())))
  (is (not (web:has-role-p '() "auditor"))))

(test a-route-outside-wrap-session-says-so
  (let ((handler (web:sign-in-handler (oidc:make-provider :issuer "https://sso.example" :client-id "app"
                                                          :redirect-uri "https://app.example/return"))))
    (signals error (funcall handler '(:request-method :get :path-info "/sign-in")))))
