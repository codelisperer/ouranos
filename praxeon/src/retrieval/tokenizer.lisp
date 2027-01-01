;;;; retrieval/tokenizer.lisp --- a model's tokens from llama-server's /tokenize (#1457).
;;;;
;;;; STRUCTURE-CHUNKER measures its budget in the embedding model's own tokens. llama.cpp's
;;;; llama-server reports them at POST /tokenize; with "with_pieces" each token comes back with
;;;; its text, and the text of the pieces, in order, is the text that was sent. Walking the
;;;; pieces through the text gives each token's start offset, which is what the chunker cuts at.

(in-package #:praxeon/retrieval)

(define-condition tokenizer-mismatch (retrieval-error)
  ((url :initarg :url :reader tokenizer-mismatch-url)
   (offset :initarg :offset :reader tokenizer-mismatch-offset))
  (:report (lambda (c s)
             (format s "The tokens from ~A do not spell the text that was sent: they differ from it at character ~D. The chunker cuts at token offsets, so it cannot use them."
                     (tokenizer-mismatch-url c) (tokenizer-mismatch-offset c))))
  (:documentation "The pieces llama-server returned, joined, are not the text sent to it. The
report gives the offset where they part, never the text."))

(defclass llama-server-tokenizer (rc:model-tokenizer)
  ((base-url :initarg :base-url :reader tokenizer-base-url)
   (id :initarg :id :reader rc:model-tokenizer-id)
   (stay-local :initarg :stay-local :initform nil :reader tokenizer-stay-local)
   (api-key :initarg :api-key :initform nil :reader tokenizer-api-key))
  (:documentation "The tokens of the model llama-server at BASE-URL has loaded, from its POST
/tokenize. ID names that model, for STRUCTURE-CHUNKER's id; the server does not report it in
the reply, so the app says which model it started the server with. STAY-LOCAL is passed to the
request, as with an embedding provider's PROVIDER-STAY-LOCAL (#1293). API-KEY is sent as a Bearer
token when set: a llama-server started with --api-key or --api-key-file answers /tokenize only with
one of its keys (#1517)."))

;; Checked when made, while PRAXEON_OFFLINE is on (#1459), as a provider is.
(defmethod initialize-instance :after ((tokenizer llama-server-tokenizer) &key)
  (llm:check-provider-url (tokenizer-base-url tokenizer)))

(defun make-llama-server-tokenizer (base-url id &key stay-local api-key)
  "A LLAMA-SERVER-TOKENIZER for the server at BASE-URL, for example \"http://127.0.0.1:8080\",
whose model is named ID. API-KEY is one of the server's keys, when it was started with any."
  (check-type base-url string)
  (check-type id string)
  (make-instance 'llama-server-tokenizer
                 :base-url (string-right-trim "/" base-url) :id id :stay-local stay-local
                 :api-key api-key))

(defgeneric tokenize-post (tokenizer body)
  (:documentation "Send BODY, a JSON string, to TOKENIZER's /tokenize and return the reply's
body, as octets or as a string. The transport, as a generic function so a test can answer in its place."))

(defun %tokenize-url (tokenizer)
  (concatenate 'string (tokenizer-base-url tokenizer) "/tokenize"))

(defmethod tokenize-post ((tokenizer llama-server-tokenizer) body)
  ;; The request carries the section's text, so it is made as a provider's is (#1341): at a
  ;; loopback URL it uses no proxy and follows no redirect, and with STAY-LOCAL a redirect off
  ;; the machine signals STAY-LOCAL-REFUSED.
  (let ((url (%tokenize-url tokenizer))
        (stay-local (tokenizer-stay-local tokenizer))
        (api-key (tokenizer-api-key tokenizer)))
    (handler-case
        (http:response-bytes
         (http:send-request
          (apply #'http:make-request :method :post :url url
                                     :headers (append '(("content-type" . "application/json"))
                                                     (when api-key
                                                       (list (cons "authorization"
                                                                   (format nil "Bearer ~A" api-key)))))
                                     :content body
                                     :connect-timeout llm:*connect-timeout*
                                     :read-timeout llm:*read-timeout*
                                     (llm:local-request-arguments url stay-local))
          (list (http:ensure-2xx url) (llm:stay-local-redirect-interceptor url stay-local))))
      ;; Both are signalled as themselves, not as a failed request: the second is the offline
      ;; refusal (#1459), and wrapping it would put the URL it leaves out into the message.
      (http:stay-local-refused (e) (error e))
      (praxeon/conditions:offline-host-refused (e) (error e))
      (error (e)
        (error (llm:request-failure (format nil "tokenize request to ~A failed" url) e))))))

(defun %utf-8-length (lead)
  "The number of octets in the UTF-8 sequence that starts with the octet LEAD."
  (cond ((< lead #x80) 1) ((< lead #xE0) 2) ((< lead #xF0) 3) (t 4)))

(defun %piece-starts (next-piece text url)
  "The offset in TEXT at which each piece starts. NEXT-PIECE is a function that returns the next
piece, and :END after the last, so that a long text's pieces are never all held at once. A piece is a
string, or a vector of
octets when the token is part of a character; the octets of consecutive such pieces are put
together until they make whole characters. A first piece with a space TEXT does not start with
is the model's space prefix, and the space is not counted."
  (let ((starts (make-array 1024 :adjustable t :fill-pointer 0))
        (pos 0) (octets '()) (n (length text)))
    (flet ((match (piece)
             (when (and (zerop pos) (plusp (length piece)) (char= #\Space (char piece 0))
                        (or (zerop n) (char/= #\Space (char text 0))))
               (setf piece (subseq piece 1)))
             (let ((end (+ pos (length piece))))
               (unless (and (<= end n) (string= piece text :start2 pos :end2 end))
                 (error 'tokenizer-mismatch
                        :url url :offset (+ pos (or (mismatch piece text :start2 pos) 0))))
               (setf pos end))))
      (loop for piece = (funcall next-piece)
            until (eq piece :end)
            do (cond
                 ((and (stringp piece) (null octets)) (vector-push-extend pos starts) (match piece))
                 ((and (vectorp piece) (plusp (length piece))
                       (every (lambda (o) (typep o '(unsigned-byte 8))) piece))
                  ;; Every token of a split character starts where the character does. The
                  ;; whole characters in OCTETS are matched as soon as they are complete, and
                  ;; only an unfinished one is kept for the next piece.
                  (vector-push-extend pos starts)
                  (setf octets (append octets (coerce piece 'list)))
                  (let ((complete
                          (loop with i = 0
                                while (< i (length octets))
                                do (let ((size (%utf-8-length (nth i octets))))
                                     (if (<= (+ i size) (length octets)) (incf i size) (return i)))
                                finally (return i))))
                    (when (plusp complete)
                      (match (sb-ext:octets-to-string
                              (coerce (subseq octets 0 complete) '(vector (unsigned-byte 8)))
                              :external-format :utf-8))
                      (setf octets (nthcdr complete octets)))))
                 (t (error 'tokenizer-mismatch :url url :offset pos))))
      (unless (and (null octets) (= pos n))
        (error 'tokenizer-mismatch :url url :offset pos)))
    (coerce starts 'simple-vector)))

(defun %tokenize-body (text)
  "The JSON object of a /tokenize request for TEXT: its pieces, and no special tokens added."
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "content" body) text
          (gethash "add_special" body) nil      ; jzon writes NIL as false
          (gethash "with_pieces" body) t)
    body))

(defun %next-piece-function (parser)
  "A function that returns the piece of the next token in the array PARSER is at the start of, and :END
after the last. A token that is not an object with a piece gives NIL."
  (lambda ()
    (case (jzon:parse-next parser)
      (:end-array :end)
      (:begin-object
       (let ((piece nil))
         (loop
           (multiple-value-bind (event key) (jzon:parse-next parser)
             (unless (eq event :object-key) (return piece))
             (let ((value (jzon:parse-next-element parser)))
               (when (equal key "piece") (setf piece value)))))))
      (t nil))))

(defmethod rc:token-starts ((tokenizer llama-server-tokenizer) text)
  (if (zerop (length text))
      (vector)
      ;; Read as a stream of tokens: a document of a few megabytes has millions, and each would
      ;; otherwise be a hash table until the last was read.
      (jzon:with-parser (parser (tokenize-post tokenizer (jzon:stringify (%tokenize-body text))))
        (when (eq :begin-object (jzon:parse-next parser))
          (loop
            (multiple-value-bind (event key) (jzon:parse-next parser)
              (cond ((not (eq event :object-key)) (return))
                    ((not (equal key "tokens")) (jzon:parse-next-element parser))
                    ((eq :begin-array (jzon:parse-next parser))
                     (return-from rc:token-starts
                       (%piece-starts (%next-piece-function parser) text (%tokenize-url tokenizer))))
                    (t (return))))))
        (error 'praxeon/conditions:deliberation-failure
               :detail (format nil "the /tokenize reply from ~A carried no tokens array"
                               (%tokenize-url tokenizer))))))
