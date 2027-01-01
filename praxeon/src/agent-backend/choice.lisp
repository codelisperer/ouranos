;;;; choice.lisp --- which agent backend an app runs on (#1546)
;;;;
;;;; One setting names the backend: its kind, a subscription through a vendor's CLI, an API key or a
;;;; model on this machine, and its vendor. BACKEND-SETTING reads it from code or from PRAXEON_AGENT_BACKEND, and
;;;; MAKE-BACKEND-FOR makes the backend it names, so the app's agent code is the same whichever
;;;; backend the setting names.
;;;;
;;;; DETECT-BACKENDS reports, for each vendor CLI praxeon knows, whether it is installed and
;;;; signed in, as data and as a sentence an app can show. It runs each CLI's BACKEND-STATUS, which
;;;; reads only whether the user is signed in: never the account's details or a credential.
;;;;
;;;; CHOOSE-BACKEND tries the backends in the order the framework sets, not the app:
;;;;   1. the backend the setting names, when it names one;
;;;;   2. each vendor's subscription CLI, in the order of +VENDORS+;
;;;;   3. each API key the app supplied, which the vendor bills per token.
;;;; A local model is tried only when the setting names it, never as a fallback or under auto: its
;;;; answers differ from a hosted model's, so the user picks it. Leaving it for a vendor needs the
;;;; consent to a change of vendor below, because the work then leaves this machine.
;;;; A setting that names an API key runs on that key only. Given in code, it needs no further
;;;; consent, because the app chose it; read from PRAXEON_AGENT_BACKEND, it still does, so a value
;;;; left in a shell profile cannot start billing on its own. Otherwise reaching an API key is a
;;;; fallback that starts billing, and CHOOSE-BACKEND does not take it
;;;; until the user's consent is recorded: CONSENT returns true for that vendor, or a handler of
;;;; BILLING-CONSENT-REQUIRED invokes the restart GIVE-BILLING-CONSENT. With neither, the
;;;; condition is an error, so an app that has not asked the user stops there.
;;;;
;;;; Moving from one vendor to another needs the user's consent too, whether to the other's
;;;; subscription or to its API key, because it puts the user's work on a different account. It is
;;;; a separate consent, and another vendor's API key needs both: VENDOR-CONSENT returns
;;;; true for the change, or a handler of VENDOR-CHANGE-CONSENT-REQUIRED invokes the restart
;;;; GIVE-VENDOR-CHANGE-CONSENT. The vendor moved from is the first in the order: the one the
;;;; setting names, or, when the setting is auto, the first of +VENDORS+. Auto is included because
;;;; a user who signs out of the first vendor would otherwise be moved to the second unasked.
;;;;
;;;; When the backend the setting names is not ready, CHOOSE-BACKEND does not go on to another: it
;;;; signals BACKEND-SETUP-REQUIRED, which says what is missing, and the change to that backend
;;;; waits until the user has set it up. To use another instead, name it in SKIP or invoke the
;;;; restart PASS-OVER-BACKEND; the consents above still apply.
;;;;
;;;; The events, for a UI (see event.lisp's list): :BACKEND-STATE for each backend CHOOSE-BACKEND
;;;; checks, and when a turn finds the user signed out or at a usage limit (protocol.lisp's
;;;; SEND-TURN :AROUND); :BACKEND-FALLBACK when the backend chosen is not the first in the order.

(cl:in-package #:praxeon/agent-backend/choice)

(defparameter +vendors+
  '((:claude :title "Claude Code" :kinds (:subscription :api-key))
    (:codex :title "Codex" :kinds (:subscription))
    (:llama-cpp :title "llama.cpp" :kinds (:local)))
  "The vendors praxeon knows, in the order CHOOSE-BACKEND tries their subscriptions, with the
name an app shows for each and the kinds of backend it has. llama.cpp is a model on this machine,
which is used only when the setting names it. Codex runs only on the user's own
ChatGPT sign-in, so it has no API-key kind (see codex.lisp's header).")

(defparameter +setting-variable+ "PRAXEON_AGENT_BACKEND"
  "The environment variable BACKEND-SETTING reads when it is given no value.")

(defun %vendor (vendor) (assoc vendor +vendors+))

(defun %title (vendor)
  "The name an app shows for VENDOR. A backend that names no vendor is its own (BACKEND-VENDOR), and
is shown by its name."
  (cond ((getf (cdr (%vendor vendor)) :title))
        ((typep vendor 'agent-backend) (backend-name vendor))
        (t (princ-to-string vendor))))

(define-condition invalid-backend-setting (backend-error)
  ((setting :initarg :setting :reader invalid-backend-setting-setting))
  (:documentation "A backend setting that names no kind and vendor praxeon has. SETTING is the
value as it was given."))

(defun %invalid (setting why)
  (error 'invalid-backend-setting :setting setting
                                  :detail (format nil "agent backend setting ~S: ~A" setting why)))

(defparameter +blank+ '(#\Space #\Tab #\Newline #\Return #\Page)
  "The characters trimmed from a setting given as a string.")

(defparameter +kinds+ '(("subscription" . :subscription) ("api-key" . :api-key) ("local" . :local))
  "Each kind's name in a setting string, and the kind.")

(defun %kind-named (string)
  (cdr (assoc (string-trim +blank+ string) +kinds+ :test #'string-equal)))

(defun %vendor-named (string)
  "The vendor STRING names, compared against +VENDORS+, so no keyword is made from it."
  (car (find (string-trim +blank+ string) +vendors+
             :key (lambda (entry) (symbol-name (car entry))) :test #'string-equal)))

(defun %from-environment-p (setting)
  "Whether CHOOSE-BACKEND reads SETTING from PRAXEON_AGENT_BACKEND: no SETTING was given."
  (null setting))

(defun backend-setting (&optional (value nil given))
  "The backend setting as a plist (:KIND kind :VENDOR vendor), or (:KIND :AUTO) to let the
framework choose. VALUE is the setting given in code; with none, PRAXEON_AGENT_BACKEND is read,
and when that is not set either the setting is :AUTO.

VALUE is :AUTO, a plist (:KIND kind :VENDOR vendor), or a string such as \"subscription:claude\",
\"subscription:codex\", \"api-key:claude\", \"local:llama-cpp\" or \"auto\", which is the form the
environment variable takes. Spaces, tabs and line ends around the string and its two parts are ignored, and an
empty string is :AUTO. KIND is :SUBSCRIPTION, the user's own sign-in to the vendor's CLI,
:API-KEY, or :LOCAL, a model on this machine. Signals INVALID-BACKEND-SETTING for a kind or vendor praxeon does not have."
  (let ((value (if given value (uiop:getenv +setting-variable+))))
    (multiple-value-bind (kind vendor)
        (cond ((or (null value) (eq value :auto)) (values :auto nil))
              ((stringp value)
               (let ((trimmed (string-trim +blank+ value))
                     (colon (position #\: value)))
                 (cond ((or (string= trimmed "") (string-equal trimmed "auto")) (values :auto nil))
                       ((null colon) (%invalid value "write it as KIND:VENDOR, such as subscription:claude, or auto"))
                       ((null (%kind-named (subseq value 0 colon)))
                        (%invalid value "the kind must be subscription, api-key or local"))
                       (t (values (%kind-named (subseq value 0 colon))
                                  (or (%vendor-named (subseq value (1+ colon)))
                                      (%invalid value (format nil "praxeon knows the vendors ~{~(~A~)~^, ~}"
                                                              (mapcar #'first +vendors+)))))))))
              ((and (consp value) (keywordp (first value)))
               (values (getf value :kind) (getf value :vendor)))
              (t (%invalid value "give :auto, a plist (:kind kind :vendor vendor) or a string")))
      (cond ((eq kind :auto) (list :kind :auto))
            ((not (member kind '(:subscription :api-key :local)))
             (%invalid value "the kind must be subscription, api-key or local"))
            ((null (%vendor vendor))
             (%invalid value (format nil "praxeon knows the vendors ~{~(~A~)~^, ~}"
                                     (mapcar #'first +vendors+))))
            ((not (member kind (getf (cdr (%vendor vendor)) :kinds)))
             (%invalid value (format nil "~A has no ~(~A~) backend" (%title vendor) kind)))
            (t (list :kind kind :vendor vendor))))))

(defun %backend-name (kind vendor)
  (if (eq kind :api-key)
      (format nil "~(~A~)-api-key" vendor)
      (string-downcase (symbol-name vendor))))

(defun make-backend-for (kind vendor &key api-key commands)
  "The backend of KIND for VENDOR: for :CLAUDE, the Claude Code CLI on the user's login
(:SUBSCRIPTION) or on API-KEY (:API-KEY); for :CODEX, codex app-server on the user's ChatGPT
sign-in; for :LLAMA-CPP, the model llama-server runs on this machine (:LOCAL). COMMANDS is a plist
from vendor to the program and its leading arguments, for a CLI that is not on PATH under its usual
name; for :LLAMA-CPP, which has no program to run, it is a provider for MAKE-LOCAL-BACKEND. The backend's name is the vendor's, such as \"claude\", or
\"claude-api-key\" for an API key."
  (backend-setting (list :kind kind :vendor vendor))   ; signals for a kind the vendor lacks
  (let ((command (getf commands vendor))
        (name (%backend-name kind vendor)))
    (ecase vendor
      (:claude (apply #'make-claude-backend :auth kind :name name
                      (append (and command (list :command command))
                              (and (eq kind :api-key) (list :api-key api-key)))))
      (:codex (apply #'make-codex-backend :name name (and command (list :command command))))
      (:llama-cpp (make-local-backend :name name :provider command)))))

;;; --- detection --------------------------------------------------------------------------------

(defstruct (detection (:constructor %make-detection))
  "What DETECT-BACKENDS found for one vendor's CLI. STATE is the CLI's BACKEND-STATUS state:
:READY (installed and signed in), :LOGGED-OUT (installed, not signed in), :NOT-INSTALLED,
:OFFLINE (not asked, because PRAXEON_OFFLINE is on) or :UNKNOWN. SENTENCE says that in words an app can show, and NOTE is the backend's own advice, such
as how to sign in, or NIL. Neither holds anything the CLI printed."
  (vendor nil :type keyword)
  (title "" :type string)
  (state :unknown)
  (version nil)
  (sentence "" :type string)
  (note nil))

(defun %sentence (vendor state &aux (title (%title vendor)))
  (when (eq vendor :llama-cpp)
    (return-from %sentence
      (ecase state
        (:ready (format nil "~A is running a model on this machine." title))
        (:not-installed (format nil "~A is not running." title))
        ((:logged-out :unknown) (format nil "~A is not ready." title)))))
  (ecase state
    (:ready (format nil "~A is signed in." title))
    (:logged-out (format nil "~A is installed but not signed in." title))
    (:offline (format nil "~A is not used while offline mode is on." title))
    (:not-installed (format nil "~A is not installed." title))
    (:unknown (format nil "~A did not say whether it is signed in." title))))

(defun %first-kind (vendor) (first (getf (cdr (%vendor vendor)) :kinds)))

(defun detect-backends (&key (vendors '(:claude :codex)) commands)
  "A DETECTION for each of VENDORS, in the order of +VENDORS+: the vendor's subscription CLI, or,
when VENDORS names :LLAMA-CPP, the model server on this machine. The default is the CLIs, so an app
that offers a local model asks for it. COMMANDS is as MAKE-BACKEND-FOR takes it. Each CLI is asked with BACKEND-STATUS, which runs no turn and reads no
credential, and takes up to *STATUS-SECONDS* for each program it runs."
  (loop for (vendor) in +vendors+
        when (member vendor vendors)
          collect (let* ((status (backend-status (make-backend-for (%first-kind vendor) vendor
                                                                   :commands commands)))
                         (state (status-state status)))
                    (%make-detection :vendor vendor :title (%title vendor) :state state
                                     :version (status-version status)
                                     :sentence (%sentence vendor state)
                                     :note (status-note status)))))

(defun detection-summary (detections &key setting api-keys)
  "One or two sentences for DETECTIONS as a whole, saying what CHOOSE-BACKEND would do with the same
SETTING, read from the environment when NIL, and the same API-KEYS: which CLI or API key will be
used, that the one the setting names must be set up first, that the user must agree to another
vendor or to per-token billing first, or that none is signed in. When DETECTIONS has nothing for
the first vendor in the order, it says only that the vendor will be used if it is set up. While
PRAXEON_OFFLINE is on, it says that no vendor's CLI or API key is used, whatever DETECTIONS hold."
  (when (and (llm:offline-p)
             (member (getf (if setting (backend-setting setting) (backend-setting)) :kind)
                     '(:auto :subscription :api-key)))
    (return-from detection-summary
      "Offline mode is on (PRAXEON_OFFLINE), so no vendor's CLI or API key is used."))
  (let* ((from-environment (%from-environment-p setting))
         (parsed (if setting (backend-setting setting) (backend-setting)))
         (named (getf parsed :vendor))
         (first-vendor (or named (first (first +vendors+))))
         (title (%title first-vendor))
         (preferred (find first-vendor detections :key #'detection-vendor))
         (state (and preferred (detection-state preferred)))
         ;; A local model is not a fallback, so it is not offered in another vendor's place.
         (ready (find-if (lambda (d) (and (eq (detection-state d) :ready)
                                          (eq (%first-kind (detection-vendor d)) :subscription)))
                         detections))
         (keyed (loop for (vendor . properties) in +vendors+
                      when (and (member :api-key (getf properties :kinds))
                                (not (member (getf api-keys vendor) '(nil "") :test #'equal)))
                        return vendor))
         (keyed-detection (find keyed detections :key #'detection-vendor)))
    (cond ((eq (getf parsed :kind) :api-key)
           (cond ((eq state :not-installed)
                  (format nil "~A Install it to use its API key." (detection-sentence preferred)))
                 ((member (getf api-keys named) '(nil "") :test #'equal)
                  (format nil "~A has no API key. Enter one to use it." title))
                 (from-environment
                  (format nil "~A's API key will be used once you agree to per-token billing." title))
                 (t (format nil "~A's API key will be used." title))))
          ((null preferred) (format nil "~A will be used if it is set up." title))
          ((eq state :ready) (format nil "~A will be used." title))
          (named
           (format nil "~A Set it up, or choose ~:[an API key~;~:*~A~] instead."
                   (detection-sentence preferred) (and ready (detection-title ready))))
          (ready (format nil "~A will be used once you agree to use it instead of ~A."
                         (detection-title ready) title))
          ((and keyed keyed-detection (eq (detection-state keyed-detection) :not-installed))
           (format nil "No signed-in CLI was found. Install ~A to use its API key." (%title keyed)))
          (keyed
           (format nil "No signed-in CLI was found. ~A's API key will be used once you agree to per-token billing."
                   (%title keyed)))
          (t "No signed-in CLI was found. Sign in to one, or enter an API key."))))

;;; --- the order, and consent to billing --------------------------------------------------------

(define-condition billing-consent-required (backend-error)
  ((vendor :initarg :vendor :reader billing-consent-required-vendor))
  (:documentation "CHOOSE-BACKEND reached an API key, which VENDOR bills per token, without the
user's consent to that billing. BACKEND is the backend's name. To go on, record the user's
consent and call CHOOSE-BACKEND again with CONSENT, or invoke the restart GIVE-BILLING-CONSENT
from a handler once the user has agreed."))

(define-condition vendor-change-consent-required (backend-error)
  ((from :initarg :from :reader vendor-change-consent-required-from)
   (to :initarg :to :reader vendor-change-consent-required-to))
  (:documentation "CHOOSE-BACKEND would move from vendor FROM to vendor TO, on its subscription or its
API key, without the user's consent to the change. BACKEND is the name of TO's backend. To go on,
record the user's consent and call CHOOSE-BACKEND again with VENDOR-CONSENT, or invoke the restart
GIVE-VENDOR-CHANGE-CONSENT from a handler once the user has agreed."))

(define-condition backend-setup-required (backend-error)
  ((vendor :initarg :vendor :reader backend-setup-required-vendor)
   (kind :initarg :kind :reader backend-setup-required-kind)
   (status :initarg :status :reader backend-setup-required-status))
  (:documentation "The backend the setting names is not ready: its CLI is not installed or not
signed in, its API key is missing, or it did not say. DETAIL says which, in words an app can show,
with the backend's advice, and STATUS is its BACKEND-STATUS. Once the user has set it up, call
CHOOSE-BACKEND again. To use another backend instead, add this one's name, BACKEND, to SKIP, or
invoke the restart PASS-OVER-BACKEND."))

(defun backend-candidates (&key setting api-keys commands)
  "The backends CHOOSE-BACKEND tries, in order, each as a plist (:BACKEND backend :KIND kind
:VENDOR vendor :BILLING billed-per-token :CONSENT-NEEDED consent-needed). SETTING is as
BACKEND-SETTING takes it, read from the environment when not given. API-KEYS is a plist from
vendor to its API key, in any form the vendor's backend takes; a vendor with no key in it has no
API-key candidate. See this file's header for the order. CONSENT-NEEDED is about billing only;
CHOOSE-BACKEND itself checks for a change of vendor, which depends on what it skips.

An API-key setting passed in SETTING needs no further consent, because the app chose it in code.
One read from PRAXEON_AGENT_BACKEND still needs it: a value left in a shell profile, an .env file
or a CI job must not start per-token billing without the app asking the user."
  (let* ((from-environment (%from-environment-p setting))
         (setting (if setting (backend-setting setting) (backend-setting)))
         (kind (getf setting :kind))
         (chosen (getf setting :vendor))
         (pairs (if (eq kind :api-key)
                    (list (cons :api-key chosen))
                    (remove-duplicates
                     (append (and chosen (list (cons kind chosen)))
                             (loop for (vendor . properties) in +vendors+
                                   when (member :subscription (getf properties :kinds))
                                     collect (cons :subscription vendor))
                             (loop for (vendor . properties) in +vendors+
                                   when (and (member :api-key (getf properties :kinds))
                                             (getf api-keys vendor))
                                     collect (cons :api-key vendor)))
                     :test #'equal :from-end t))))
    (loop for (k . vendor) in pairs
          collect (list :backend (make-backend-for k vendor :api-key (getf api-keys vendor)
                                                            :commands commands)
                        :kind k :vendor vendor
                        :billing (eq k :api-key)
                        :consent-needed (and (eq k :api-key)
                                             (or from-environment (not (eq kind :api-key))))))))

(defun %require-billing-consent (name vendor consent)
  (unless (and consent (funcall consent vendor))
    (restart-case
        (error 'billing-consent-required
               :backend name :vendor vendor
               :detail (format nil "~A's API key is billed per token, and the user has not agreed to that"
                               (%title vendor)))
      (give-billing-consent ()
        :report "The user has agreed to per-token billing; use the API key."
        nil))))

(defun %require-vendor-consent (name from to consent)
  (unless (and consent (funcall consent from to))
    (restart-case
        (error 'vendor-change-consent-required
               :backend name :from from :to to
               :detail (format nil "the user has not agreed to use ~A instead of ~A"
                               (%title to) (%title from)))
      (give-vendor-change-consent ()
        :report "The user has agreed to change vendor; use the other vendor."
        nil))))

(defun %require-consents (name from to &key billing consent vendor-consent)
  "The consents for using the backend NAME, of vendor TO, when the first in the order is of vendor
FROM: to the change of vendor when they differ, and to per-token billing when BILLING is true."
  (unless (equal from to) (%require-vendor-consent name from to vendor-consent))
  (when billing (%require-billing-consent name to consent)))

(defun require-move-consent (first backend &key consent vendor-consent first-needs-consent)
  "Signal VENDOR-CHANGE-CONSENT-REQUIRED or BILLING-CONSENT-REQUIRED unless the user has agreed to
run on BACKEND in place of FIRST, the first backend in the app's order. The rule is
CHOOSE-BACKEND's, for a caller that has the backends already, such as praxeon/assistant: another
vendor (BACKEND-VENDOR) needs VENDOR-CONSENT, and a backend billed per token (BACKEND-BILLED-P)
needs CONSENT, both as CHOOSE-BACKEND takes them. FIRST itself needs neither, because the app chose
it, unless FIRST-NEEDS-CONSENT is true: then it needs CONSENT when it is billed. That is for a FIRST
the app's code did not choose, such as an API key named by PRAXEON_AGENT_BACKEND, whose candidate
says :CONSENT-NEEDED (BACKEND-CANDIDATES). Returns BACKEND."
  (when (or first-needs-consent (not (eq first backend)))
    (%require-consents (backend-name backend) (backend-vendor first) (backend-vendor backend)
                       :billing (backend-billed-p backend)
                       :consent consent :vendor-consent vendor-consent))
  backend)

(defun %require-setup (name candidate status)
  "Signal that the backend the setting names, CANDIDATE, is not ready."
  (let ((title (%title (getf candidate :vendor))))
    (restart-case
        (error 'backend-setup-required
               :backend name :vendor (getf candidate :vendor) :kind (getf candidate :kind)
               :status status
               :detail (if (and (getf candidate :billing) (eq (status-state status) :logged-out))
                           (format nil "~A has no API key." title)
                           (format nil "~A~@[ ~A~]" (%sentence (getf candidate :vendor) (status-state status))
                                   (status-note status))))
      (pass-over-backend ()
        :report "Go on to the next backend in the order."
        nil))))

(defun choose-backend (&key setting api-keys commands consent vendor-consent skip)
  "The first backend in the framework's order that is ready, and its candidate plist (see
BACKEND-CANDIDATES). SETTING, API-KEYS and COMMANDS are as BACKEND-CANDIDATES takes them.

CONSENT, if given, is a function of a vendor that returns true when the user has agreed to that
vendor's per-token billing. Before choosing an API key the setting did not name, CHOOSE-BACKEND
signals BILLING-CONSENT-REQUIRED unless CONSENT says yes; it returns normally only if a handler
invokes the restart GIVE-BILLING-CONSENT.

VENDOR-CONSENT, if given, is a function of two vendors, from and to, that returns true when the
user has agreed to change from the first one to the second, on any kind of backend. Before such a change,
CHOOSE-BACKEND signals VENDOR-CHANGE-CONSENT-REQUIRED unless VENDOR-CONSENT says yes or a handler
invokes the restart GIVE-VENDOR-CHANGE-CONSENT. The vendor changed from is the first in the order,
whether the setting names it or is auto. An API key of another vendor needs both consents.

When the backend the setting names is not ready and not in SKIP, signals BACKEND-SETUP-REQUIRED
instead of going on to another.

SKIP is a list of backend names to pass over, such as a
subscription that has reached its usage limit.

Emits :BACKEND-STATE for each backend it checks, and :BACKEND-FALLBACK when the backend chosen is
not the first in the order. Signals NO-BACKEND-READY when none is ready.

While PRAXEON_OFFLINE is on, a vendor's CLI is never ready, and its status is :OFFLINE (#1459). No
program is started, and the DETAIL of the condition signalled says that offline mode is why."
  (let* ((candidates (backend-candidates :setting setting :api-keys api-keys :commands commands))
         (named-p (not (eq :auto (getf (if setting (backend-setting setting) (backend-setting)) :kind))))
         (first-vendor (getf (first candidates) :vendor))
         (first-name (and candidates (backend-name (getf (first candidates) :backend))))
         (statuses '()))
    (dolist (candidate candidates)
      (let* ((backend (getf candidate :backend))
             (name (backend-name backend))
             (vendor (getf candidate :vendor)))
        (unless (member name skip :test #'equal)
          (let ((status (backend-status backend)))
            (evt:emit :backend-state :backend name :vendor vendor :kind (getf candidate :kind)
                                     :state (status-state status))
            (push (cons name status) statuses)
            (when (eq (status-state status) :ready)
              (%require-consents name first-vendor vendor
                                 :billing (getf candidate :consent-needed)
                                 :consent consent :vendor-consent vendor-consent)
              (unless (equal name first-name)
                (evt:emit :backend-fallback :from first-name :to name
                                            :billing (getf candidate :billing)))
              (return-from choose-backend (values backend candidate)))
            (when (and named-p (eq candidate (first candidates)))
              (%require-setup name candidate status))))))
    (error 'no-backend-ready :statuses (nreverse statuses)
                             :detail (%none-ready-detail))))
