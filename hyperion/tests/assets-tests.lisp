;;;; assets-tests.lisp --- the vendored-asset embedding and Bulma theming.
;;;;
;;;; The test that actually earns its place is EMBEDDED-BYTES-MATCH-THE-PIN. Checking
;;;; that an asset is "non-empty" proves nothing -- it passes just as happily with a
;;;; stale fasl, a truncated download, or the wrong version of Bulma. So the suite
;;;; hashes the bytes that are IN THE IMAGE and compares them to the sha256 recorded in
;;;; ASSETS.pin. That is the claim worth making: what the running image will serve is
;;;; the reviewed, pinned content, not merely something.
;;;;
;;;; Its counterpart, `scripts/check-assets.lisp`, checks the files on DISK against the
;;;; same pin. Two different failures: this catches a stale build, that catches a
;;;; tampered or half-updated source tree.
;;;;
;;;; Own package (not hyperion/tests) because hyperion/assets is a separate opt-in
;;;; system and must not make the core test suite depend on it.

(cl:defpackage #:hyperion/assets/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router)
                    (#:http #:hyperion/http)
                    (#:ports #:hyperion/test-ports)
                    (#:appr #:hyperion/appearance)
                    (#:pane #:hyperion/kit/pane)))

(in-package #:hyperion/assets/tests)

(def-suite hyperion-assets
  :description "Vendored browser assets: embedding, serving, and Bulma theming.")

(defun run-tests () (run! 'hyperion-assets))

(in-suite hyperion-assets)

;;; --- the embedding ------------------------------------------------------------

(defun %pin-hashes ()
  "Asset name -> sha256, parsed from assets/vendor/ASSETS.pin."
  (let ((table (make-hash-table :test #'equal)))
    (with-open-file (in (asdf:system-relative-pathname
                         "hyperion" "assets/vendor/ASSETS.pin"))
      (loop for line = (read-line in nil)
            while line
            do (let ((words (loop with start = 0
                                  for pos = (position #\Space line :start start)
                                  for word = (string-trim " " (subseq line start pos))
                                  unless (string= word "") collect word
                                  while pos do (setf start (1+ pos)))))
                 ;; "<name> <version> sha256 <hex>"
                 (when (and (= 4 (length words))
                            (string= "sha256" (third words))
                            (not (eql #\# (char line 0))))
                   (setf (gethash (first words) table) (fourth words))))))
    table))

(defun %sha256-hex (octets)
  (string-downcase
   (with-output-to-string (s)
     (loop for b across (ironclad:digest-sequence :sha256 octets)
           do (format s "~2,'0x" b)))))

(test every-declared-asset-is-present
  "The five vendored assets (htmx's SSE extension since #1479, its WebSocket extension since
#1551), the calendar stylesheet (#489) and the kit stylesheet (#981) exist, are keyed as
expected, and carry bytes."
  (is (= 7 (length (assets:assets))))
  (is (equal '(:calendar :kit) (mapcar #'assets:asset-key
                                       (remove-if-not #'assets:first-party-p (assets:assets)))))
  (dolist (key '(:htmx :alpine :bulma :htmx-sse :htmx-ws :calendar :kit))
    (let ((a (assets:asset key)))
      (is (not (null a)) "no asset ~S" key)
      (is (plusp (length (assets:asset-bytes a))) "~S is empty" key))))

(test embedded-bytes-match-the-pin
  "The bytes compiled INTO the image hash to the sha256 recorded in ASSETS.pin.
This is what makes the pin meaningful: it fails on a stale fasl or a swapped file,
where a mere non-emptiness check would pass."
  (let ((pinned (%pin-hashes)))
    (is (= 5 (hash-table-count pinned)) "ASSETS.pin should record five hashes")
    (dolist (a (remove-if #'assets:first-party-p (assets:assets)))
      (let* ((name (string-downcase (symbol-name (assets:asset-key a))))
             ;; :alpine and htmx's extensions are recorded under their npm names.
             (name (cond ((string= name "alpine") "alpinejs")
                         ((string= name "htmx-sse") "htmx-ext-sse")
                         ((string= name "htmx-ws") "htmx-ext-ws")
                         (t name)))
             (want (gethash name pinned)))
        (is (not (null want)) "ASSETS.pin has no entry for ~a" name)
        (when want
          (is (string= want (%sha256-hex (assets:asset-bytes a)))
              "~a: embedded bytes do not match the pinned sha256" name))))))

(test fingerprint-is-the-head-of-the-hash
  "The URL fingerprint is derived from the real checksum, so the URL changes when --
and only when -- the content does."
  (dolist (a (remove-if #'assets:first-party-p (assets:assets)))
    (let ((hex (%sha256-hex (assets:asset-bytes a))))
      (is (string= (assets:asset-fingerprint a) (subseq hex 0 8))
          "~S fingerprint ~a is not the head of ~a"
          (assets:asset-key a) (assets:asset-fingerprint a) hex))))

(test a-first-party-asset-is-the-file-in-the-tree-and-is-fingerprinted-by-its-bytes
  "The calendar stylesheet in the image is the file in the tree, byte for byte, and its URL
carries the FNV-1a hash of those bytes, so the URL changes when the file does. CONTROL: one
byte changed gives another fingerprint."
  (let* ((a (assets:asset :calendar))
         (file (asdf:system-relative-pathname "hyperion" "assets/components/calendar.css"))
         (on-disk (with-open-file (in file :element-type '(unsigned-byte 8))
                    (let ((v (make-array (file-length in) :element-type '(unsigned-byte 8))))
                      (subseq v 0 (read-sequence v in)))))
         (changed (copy-seq (assets:asset-bytes a))))
    (is (equalp on-disk (assets:asset-bytes a)))
    (is (string= (assets::%fnv1a-hex (assets:asset-bytes a)) (assets:asset-fingerprint a)))
    (is (search (assets:asset-fingerprint a) (assets:url :calendar)))
    (setf (aref changed 0) (logxor 1 (aref changed 0)))
    (is (string/= (assets::%fnv1a-hex changed) (assets:asset-fingerprint a)))))

(test content-types-are-right
  (is (search "javascript" (assets:asset-content-type (assets:asset :htmx))))
  (is (search "javascript" (assets:asset-content-type (assets:asset :alpine))))
  (is (search "javascript" (assets:asset-content-type (assets:asset :htmx-sse))))
  (is (search "javascript" (assets:asset-content-type (assets:asset :htmx-ws))))
  (is (search "text/css" (assets:asset-content-type (assets:asset :bulma))))
  (is (search "text/css" (assets:asset-content-type (assets:asset :calendar)))))

(test unknown-asset-signals
  (signals error (assets:url :tailwind)))

;;; --- serving ------------------------------------------------------------------

(test url-is-content-addressed
  (is (string= "/_hyperion/assets/htmx-d6fdc75f.min.js" (assets:url :htmx)))
  (is (string= "/_hyperion/assets/bulma-67fa26df.min.css" (assets:url :bulma))))

(test prefix-is-honoured-by-both-url-and-mount
  "URL and MOUNT read the same special, so they cannot disagree -- rebinding it moves
the served path and the emitted href together."
  (let ((assets:*prefix* "/static/v"))
    (is (string= "/static/v/htmx-d6fdc75f.min.js" (assets:url :htmx)))
    (let* ((app (router:router (assets:mount)))
           (res (router:dispatch app (list :request-method :get
                                           :path-info (assets:url :htmx)))))
      (is (= 200 (first res))))))

(test mounted-assets-dispatch-and-are-immutable
  (let* ((app (router:router (assets:mount)))
         (res (router:dispatch app (list :request-method :get
                                         :path-info (assets:url :bulma)))))
    (is (= 200 (first res)))
    (is (search "text/css" (getf (second res) :content-type)))
    (is (search "immutable" (getf (second res) :cache-control)))
    (is (= (length (assets:asset-bytes (assets:asset :bulma)))
           (getf (second res) :content-length)))
    ;; The BODY ITSELF is the octet vector -- not a list containing one. This asserted
    ;; `(first (third res))` until pre-publication issue 148, which is why the suite stayed green while every
    ;; asset served empty: it was written against the implementation's shape rather than
    ;; the Clack contract, so it locked the defect in instead of catching it.
    (is (equalp (assets:asset-bytes (assets:asset :bulma))
                (third res)))))

(test a-wrong-fingerprint-is-not-served
  "Content addressing has to actually address content: an old fingerprint must 404
rather than quietly serve the current bytes."
  (let* ((app (router:router (assets:mount)))
         (res (router:dispatch app (list :request-method :get
                                         :path-info "/_hyperion/assets/bulma-deadbeef.min.css"))))
    (is (= 404 (first res)))))

;;; --- Bulma theming --------------------------------------------------------------

(test hsl-converts-known-colours
  (flet ((triple (hex)
           (multiple-value-bind (h s l) (assets:hsl hex)
             (list (round h) (round s) (round l)))))
    (is (equal '(0 0 0)     (triple "#000000")))
    (is (equal '(0 0 100)   (triple "#ffffff")))
    (is (equal '(0 100 50)  (triple "#ff0000")))
    (is (equal '(120 100 50) (triple "#00ff00")))
    (is (equal '(240 100 50) (triple "#0000ff")))
    ;; Bulma's own primary. Its docs give 171deg 100% 41%, which is the check that
    ;; matters -- it says our conversion agrees with the numbers Bulma was built from.
    (is (equal '(171 100 41) (triple "#00d1b2")))
    ;; The leading # is optional.
    (is (equal (triple "#00d1b2") (triple "00d1b2")))))

(test hsl-rejects-nonsense
  (signals error (assets:hsl "#fff"))
  (signals error (assets:hsl "#gggggg"))
  (signals error (assets:hsl "")))

(test theme-emits-hsl-triples-for-colours
  (let ((css (assets:theme :primary "#00d1b2")))
    (is (search ":root {" css))
    (is (search "--bulma-primary-h: 171." css))
    (is (search "--bulma-primary-s: 100.0%;" css))
    (is (search "--bulma-primary-l: 41." css))
    ;; The point of the upgrade: no Sass, no build step -- this is just text.
    (is (search "}" css))))

(test theme-passes-non-colour-knobs-through
  (let ((css (assets:theme :family-primary "Inter, sans-serif" :radius-large "8px")))
    (is (search "--bulma-family-primary: Inter, sans-serif;" css))
    (is (search "--bulma-radius-large: 8px;" css))
    (is (not (search "-h:" css)) "a non-colour key must not be expanded to HSL")))

(test theme-handles-several-colours-at-once
  (let ((css (assets:theme :primary "#7048e8" :link "#1d72aa" :danger "#ff0000")))
    (dolist (name '("primary" "link" "danger"))
      (is (search (format nil "--bulma-~a-h:" name) css))
      (is (search (format nil "--bulma-~a-s:" name) css))
      (is (search (format nil "--bulma-~a-l:" name) css)))))

;;; --- over the wire ------------------------------------------------------------
;;;
;;; Everything above proves the bytes are correct IN THE IMAGE. pre-publication issue 148 was a bug in
;;; getting them OUT of it: `%respond` returned `(list bytes)` -- a list whose single
;;; element is an octet vector, which is not a Clack body -- so every asset served as
;;; 200 with a correct Content-Length and no content. htmx and Bulma silently failed to
;;; load, and both example apps were dead in the browser while every test here passed.
;;;
;;; The suite could not see it because it never asked the question: the module that
;;; generates the URL is the module that serves it, so a test comparing them agrees
;;; with itself. So this section starts a real server and reads a real socket.
;;;
;;; The client is raw sb-bsd-sockets rather than an HTTP library ON PURPOSE. The claim
;;; is byte-for-byte identity, and a client that decodes the body to a string would
;;; destroy exactly the evidence the test exists to gather -- a latin-1 round-trip was
;;; one of the candidate fixes and it corrupts every byte above 127. HTTP/1.0 with no
;;; keep-alive, so EOF ends the body and a SHORT body (the bug) reads as short rather
;;; than hanging.

(defun %raw-get (port path)
  "GET PATH from 127.0.0.1:PORT over a raw socket. Returns the whole response as
octets -- headers and body -- with no decoding anywhere."
  (let ((sock (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-connect sock #(127 0 0 1) port)
           (let ((stream (sb-bsd-sockets:socket-make-stream
                          sock :input t :output t :element-type '(unsigned-byte 8))))
             (write-sequence
              (sb-ext:string-to-octets
               (format nil "GET ~A HTTP/1.0~A~AHost: 127.0.0.1:~D~A~A~A~A"
                       path #\Return #\Newline port #\Return #\Newline #\Return #\Newline)
               :external-format :latin-1)
              stream)
             (finish-output stream)
             (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                                      :adjustable t :fill-pointer 0)))
               (loop for b = (read-byte stream nil nil)
                     while b do (vector-push-extend b out))
               (coerce out '(simple-array (unsigned-byte 8) (*))))))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defun %split-response (octets)
  "Split a raw response into (values header-string body-octets) at CRLF CRLF."
  (let ((n (length octets)))
    (loop for i from 0 below (max 0 (- n 3))
          when (and (= 13 (aref octets i)) (= 10 (aref octets (+ i 1)))
                    (= 13 (aref octets (+ i 2))) (= 10 (aref octets (+ i 3))))
            do (return (values (sb-ext:octets-to-string (subseq octets 0 i)
                                                        :external-format :latin-1)
                               (subseq octets (+ i 4))))
          finally (return (values (sb-ext:octets-to-string octets :external-format :latin-1)
                                  #())))))

(defmacro %with-asset-server ((port) &body body)
  "Run BODY against a live server mounting the vendored assets, with PORT bound to its port.

HYPERION/SERVER:START returns once the port is listening, and signals PORT-IN-USE if the
candidate port was taken, in which case PORTS:CALL-WITH-PORT tries another (#159). The
teardown waits until the port stops accepting, as the server-tests teardowns do."
  (let ((handler (gensym "HANDLER")))
    `(let* ((app (router:to-app (router:router (assets:mount))))
            (,port nil)
            (,handler (ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start app :port p :host "127.0.0.1" :log nil)
                           (setf ,port p))))))
       (unwind-protect (progn ,@body)
         (ignore-errors (hyperion/server:stop ,handler))
         (is (ports:await-released ,port)
             "the port was still accepting after teardown")))))

(test every-asset-arrives-byte-for-byte-over-http
  ;; The regression test for pre-publication issue 148, and the one that would have caught it. Not "the
  ;; response is non-empty" -- the served bytes must EQUAL the embedded bytes, which is
  ;; the only statement that rules out both truncation and re-encoding.
  (%with-asset-server (port)
    (dolist (a (assets:assets))
      (multiple-value-bind (headers body)
          (%split-response (%raw-get port (assets:url (assets:asset-key a))))
        (is (search "200" headers)
            "~A: expected 200, got header block: ~A" (assets:asset-key a)
            (subseq headers 0 (min 40 (length headers))))
        (is (= (length (assets:asset-bytes a)) (length body))
            "~A: Content-Length promised ~D bytes, ~D arrived."
            (assets:asset-key a) (length (assets:asset-bytes a)) (length body))
        (is (equalp (assets:asset-bytes a) body)
            "~A: served bytes differ from the embedded bytes." (assets:asset-key a))))))

(test bulma-survives-the-wire-unencoded
  ;; Called out separately because it is the case a latin-1 or UTF-8 body would break:
  ;; bulma.min.css is ~678 KB and the largest, so any per-byte re-encoding shows up here
  ;; as a length mismatch even if the small JS files happen to be pure ASCII.
  (%with-asset-server (port)
    (let ((bulma (assets:asset :bulma)))
      (multiple-value-bind (headers body)
          (%split-response (%raw-get port (assets:url :bulma)))
        (declare (ignore headers))
        (is (equalp (assets:asset-bytes bulma) body))))))

(test an-unknown-asset-name-is-not-served
  (%with-asset-server (port)
    (multiple-value-bind (headers body)
        (%split-response (%raw-get port "/_hyperion/assets/nope-00000000.min.js"))
      (declare (ignore body))
      (is (search "404" headers)))))

(test the-kit-stylesheet-uses-the-text-roles-and-the-focus-ring
  "kit.css sizes its text with the --hy-text-* roles, not Bulma's sizes, and its buttons, whose
`background' replaces the one Bulma changes on hover, have hover, press and focus rules."
  (let ((css (sb-ext:octets-to-string (assets:asset-bytes (assets:asset :kit))
                                      :external-format :utf-8)))
    (is (null (search "--bulma-size-" css)) "kit.css still uses a Bulma size")
    (dolist (role '("title" "body" "meta" "heading"))
      (is (search (format nil "var(--hy-text-~A," role) css) "--hy-text-~A is not used" role))
    (dolist (selector '(".hy-segmented > .button" ".hy-toggle-group > .button"
                        ".hy-toolbar-submit" ".hy-confirm-actions .is-danger"))
      (is (search (format nil "~A:hover" selector) css) "~A has no hover" selector)
      (is (search (format nil "~A:active" selector) css) "~A has no press state" selector)
      (is (search (format nil "~A:focus-visible" selector) css) "~A has no focus rule" selector))
    (is (= 2 (%occurrences "outline: 2px solid var(--hy-focus-ring," css))
        "the row and the buttons should both draw the focus ring")))

(defun %occurrences (needle text)
  (loop with start = 0 for at = (search needle text :start2 start)
        while at count t do (setf start (1+ at))))

(test the-kit-stylesheet-draws-the-hover-layer-and-press-filter-the-contrast-check-models
  "kit.css cannot read hyperion/appearance's values, so it writes them out. Every hover layer in
it is *HOVER-OVERLAY* and every press filter is *PRESSED-BRIGHTNESS*, the values
APPEARANCE-CONTRAST-FAILURES checks the button text against."
  (let ((css (sb-ext:octets-to-string (assets:asset-bytes (assets:asset :kit))
                                      :external-format :utf-8))
        (layer (format nil "linear-gradient(~A, ~A)" appr::*hover-overlay* appr::*hover-overlay*))
        (press (format nil "filter: brightness(~,2F);" appr::*pressed-brightness*)))
    (is (plusp (%occurrences "linear-gradient(" css)))
    (is (= (%occurrences "linear-gradient(" css) (%occurrences layer css))
        "a hover layer in kit.css is not ~A" layer)
    (is (plusp (%occurrences "filter: brightness(" css)))
    (is (= (%occurrences "filter: brightness(" css) (%occurrences press css))
        "a press filter in kit.css is not ~A" press)))

