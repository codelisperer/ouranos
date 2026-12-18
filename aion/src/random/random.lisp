;;;; random.lisp --- the CSPRNG, in the CL shell because entropy is IO (pre-publication issue 95).

(in-package #:aion/random)

(defun random (&rest args)
  "Shadows CL:RANDOM inside this package, and refuses.

Not a joke and not defensive programming: pre-publication issue 95 was a placeholder that a comment promised to
replace, and the comment did not stop anyone for months. A name that ERRORS stops the next
person at the moment they reach for it, and says what to use instead in the same breath."
  (declare (ignore args))
  (error "aion/random: CL:RANDOM is not a secret generator -- SBCL's is MT19937, whose state is recoverable from observed output. Use RANDOM-OCTETS, RANDOM-HEX or RANDOM-INTEGER. If you genuinely want a non-cryptographic PRNG, write CL:RANDOM explicitly and say why."))

(defvar *prng* nil
  "The OS PRNG, created on first use.

Lazily rather than at load time so that a dumped image does not carry one: ironclad's
:os generator holds an open /dev/urandom stream on Unix, and a stream captured before
SAVE-LISP-AND-DIE is a closed file descriptor in the restarted image. Every executable in
this tree is dumped, so this is the ordinary case and not a corner one.")

(defvar *prng-lock* (bt:make-lock "aion-random")
  "Guards the lazy creation of *PRNG*. The generator itself is internally locked; this
only stops two threads racing to build one on the first call.")

(defun %prng ()
  (or *prng*
      (bt:with-lock-held (*prng-lock*)
        (or *prng* (setf *prng* (crypto:make-prng :os))))))

;;; --- the source the octets come from (#1484) ------------------------------------------------

(define-condition random-source-failed (error)
  ((source :initarg :source :reader random-source-failed-source)
   (reason :initarg :reason :reader random-source-failed-reason))
  (:report (lambda (c stream)
             (format stream "aion/random: the random source ~S failed, so no octets were returned: ~A" (random-source-failed-source c) (random-source-failed-reason c))))
  (:documentation "Signalled when the source RANDOM-OCTETS uses cannot produce the octets asked
for. There is no fallback to another source and no shorter result: a caller minting a secret gets
either the octets it asked for or this condition."))

(defstruct (%source (:constructor %make-source (name function)))
  "One source: its NAME and its FUNCTION, published together and never changed afterwards.

ONE VALUE, READ ONCE PER DRAW (#1487's review). With the name and the function in two variables, a
thread switching back to :OS between RANDOM-OCTETS's test of the function and its call made the
call reach NIL, and two threads installing sources at once could leave the name of one beside the
function of the other. USE-RANDOM-SOURCE replaces the whole value in one write, and RANDOM-OCTETS
reads *SOURCE* once and uses only what it read."
  (name :os :type keyword :read-only t)
  (function nil :type (or null function) :read-only t))

(defvar *os-source* (%make-source :os nil)
  "The operating system's generator, through Ironclad: the source until USE-RANDOM-SOURCE is called.")

(defvar *source* *os-source*
  "The source RANDOM-OCTETS draws from, a %SOURCE. Its FUNCTION is NIL for :OS. Otherwise it takes a
count N and returns a fresh (simple-array (unsigned-byte 8) (*)) of exactly N octets, or signals
RANDOM-SOURCE-FAILED.")

(defun random-source ()
  "The name of the source RANDOM-OCTETS draws from now: :OS, or the name given to
USE-RANDOM-SOURCE, such as :OPENSSL from aion/random/openssl."
  (%source-name *source*))

(defun use-random-source (name function)
  "Make RANDOM-OCTETS, and so RANDOM-HEX and RANDOM-INTEGER, draw from FUNCTION, under NAME.
FUNCTION takes a count N and returns exactly N octets as a fresh (simple-array (unsigned-byte 8)
(*)), or signals RANDOM-SOURCE-FAILED. NAME :OS with FUNCTION NIL restores the operating system's
generator. The change is global: every thread draws from the new source. A draw already under way
finishes with the source it started with."
  (check-type name keyword)
  (check-type function (or null function))
  (when (and (eq name :os) function)
    (error "aion/random: the name :OS is the operating system's generator and takes no function"))
  (when (and (not (eq name :os)) (null function))
    (error "aion/random: the source ~S needs a function" name))
  (setf *source* (if (eq name :os) *os-source* (%make-source name function)))
  name)

(defun %from-source (source n)
  (let ((octets (funcall (%source-function source) n)))
    (unless (and (typep octets '(simple-array (unsigned-byte 8) (*)))
                 (= (length octets) n))
      (error 'random-source-failed
             :source (%source-name source)
             :reason (format nil "it returned ~S instead of ~D octets" (type-of octets) n)))
    octets))

(defun random-octets (n)
  "N cryptographically secure random octets, as an (unsigned-byte 8) vector.

The primitive; everything else here is a rendering of it. The octets come from the source
RANDOM-SOURCE names. A source that fails, or returns anything but N octets, signals
RANDOM-SOURCE-FAILED."
  (check-type n (integer 0 *))
  (let ((source *source*))
    (cond ((zerop n) (make-array 0 :element-type '(unsigned-byte 8)))
          ((%source-function source) (%from-source source n))
          (t (crypto:random-data n (%prng))))))

(defun random-hex (bits)
  "BITS of entropy as a lowercase hex string, zero-padded to the full width.

BITS must be a positive multiple of 8, so that the string is exactly the entropy it
claims: asking for 130 bits and rendering 33 nibbles would produce a string whose length
implies 132. A caller who wants an odd width should say which they meant."
  (check-type bits (integer 8 *))
  (unless (zerop (mod bits 8))
    (error "aion/random: BITS must be a multiple of 8 -- got ~D" bits))
  (let ((octets (random-octets (floor bits 8))))
    (string-downcase
     (with-output-to-string (out)
       (loop for b across octets do (format out "~2,'0X" b))))))

(defun random-integer (bound)
  "A uniformly distributed integer in [0, BOUND).

REJECTION SAMPLING, not modulo. Taking `(mod n bound)' over random bytes biases the low
values whenever BOUND is not a power of two -- small, but it is a bias in exactly the
values an attacker would try first, and it costs nothing to avoid."
  (check-type bound (integer 1 *))
  (if (= bound 1)
      0
      (let* ((bits (integer-length (1- bound)))
             (bytes (ceiling bits 8))
             (limit (ash 1 bits)))
        (loop
          (let ((n (logand (1- limit)
                           (loop with acc = 0
                                 for b across (random-octets bytes)
                                 do (setf acc (+ (ash acc 8) b))
                                 finally (return acc)))))
            (when (< n bound) (return n)))))))
