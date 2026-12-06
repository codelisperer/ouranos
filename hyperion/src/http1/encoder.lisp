;;;; encoder.lisp --- a response head, framed by what is actually there (pre-publication issue 117, commit 2).
;;;;
;;;; The parser's mirror image, and it enforces the same rule in the other direction: NEVER
;;;; LET A HEADER DISAGREE WITH THE FRAMING. Inbound, that rule rejects Content-Length and
;;;; Transfer-Encoding together, because two framings that disagree are how a request gets
;;;; smuggled past one parser in a chain. Outbound, it means the Content-Length we write is
;;;; the byte count we COMPUTED, and any Content-Length a caller supplied is discarded rather
;;;; than trusted -- a handler that sets one and then returns a different number of bytes
;;;; would otherwise desync the connection for every request that follows on it.
;;;;
;;;; RESPONSE SPLITTING is the outbound twin of smuggling and the reason this refuses rather
;;;; than sanitises. A CR or LF inside a header value ends the header block early, and
;;;; everything after it is read by the client as more headers -- or as a second response.
;;;; The value usually comes from user input: a redirect Location built from a query
;;;; parameter, a cookie echoing a form field. Stripping the character quietly would leave a
;;;; handler shipping something subtly different from what it asked for; REFUSING makes it a
;;;; visible 500 in development, which is where you want to meet it.
;;;;
;;;; Same split as the parser: Coalton produces the HEAD as a String (ISO-8859-1, so one
;;;; character is one octet), and the CL shell concatenates head octets with body octets. The
;;;; body is never decoded and never copied through here.
;;;;
;;;; NO DATE HEADER, deliberately. RFC 9110 wants one on most responses, and it needs a clock
;;;; -- which is IO, which does not belong in Coalton. The shell adds it. Recorded here so it
;;;; reads as a decision rather than as an oversight.

(cl:in-package #:hyperion/http1)
(named-readtables:in-readtable coalton:coalton)

;;; CL helpers the encoder calls through `lisp' (#1238). Each takes and returns only the
;;; representations Coalton promises, a String and a List of Strings (coalton-patterns.md section 7),
;;; and allocates its result once: the head used to be built by nesting <>, which copies every
;;; part again at each level, and the profile put that, with the tuples it was built from, at
;;; most of the allocation of a request.

(cl:defun %framing-header-name-p (name)
  "Is NAME one of the headers the encoder writes from its arguments and drops from a caller's
list: Content-Length, Transfer-Encoding or Connection, in any case. The one place these names
are listed; FRAMING-HEADER? asks this too."
  (cl:and (cl:member name '("content-length" "transfer-encoding" "connection")
                     :test #'cl:string-equal)
          cl:t))

(cl:defun %join-strings (strings)
  "STRINGS, a list of strings, as one string."
  (cl:with-output-to-string (out)
    (cl:dolist (s strings) (cl:write-string s out))))

(coalton-toplevel

  ;; NUL, built from its code point. Not #\Nul: Common Lisp reads that name, but Coalton
  ;; installs its own readtable and does not, so the character literal is a compile error
  ;; here even though it works one file over in plain CL. CODE-CHAR-UNCHECKED is partial by
  ;; name and total at 0, which is the whole domain it is used on.
  (declare nul Char)
  (define nul
    (match (char:code-char 0)
      ((Some c) c)
      ;; Unreachable -- 0 is a code point on every implementation -- but MATCH makes the
      ;; total function total instead of asserting it, and CODE-CHAR-UNCHECKED is internal
      ;; to coalton/char and cannot be reached from here anyway.
      ((None) #\Space)))

  (define-type Encode-Result
    "A response head, or the reason it will not be written.

  Encoded s   the full head, terminator included, ready to become octets.
  Refused why the response is malformed IN A WAY THAT WOULD BE DANGEROUS TO SEND. The
              caller turns this into a 500; it is never a response body on its own, since
              the reason may quote the very header that was rejected."
    (Encoded String)
    (Refused String))

  ;;; --- status lines ---------------------------------------------------------

  (declare reason-phrase (UFix -> String))
  (define (reason-phrase status)
    "The reason phrase for STATUS: its description in the IANA HTTP Status Code Registry, as read
on 2026-09-29, or the empty string for a code the registry does not name or marks unused (306,
418). The one table in hyperion for this: the native server writes it, and
HYPERION/SERVER:COMPLETE-WOO-STATUS-LINES gives Woo the lines it lacks from it (#372).

A reason phrase carries no meaning to any client -- RFC 9110 says a client MUST NOT act on it --
and RFC 9112 makes it optional, so an unnamed code is served with an empty one rather than
refused, and the numeric status still means exactly what it means."
    (cond
      ((== status 100) "Continue")
      ((== status 101) "Switching Protocols")
      ((== status 102) "Processing")
      ((== status 103) "Early Hints")
      ((== status 104) "Upload Resumption Supported")
      ((== status 200) "OK")
      ((== status 201) "Created")
      ((== status 202) "Accepted")
      ((== status 203) "Non-Authoritative Information")
      ((== status 204) "No Content")
      ((== status 205) "Reset Content")
      ((== status 206) "Partial Content")
      ((== status 207) "Multi-Status")
      ((== status 208) "Already Reported")
      ((== status 226) "IM Used")
      ((== status 300) "Multiple Choices")
      ((== status 301) "Moved Permanently")
      ((== status 302) "Found")
      ((== status 303) "See Other")
      ((== status 304) "Not Modified")
      ((== status 305) "Use Proxy")
      ((== status 307) "Temporary Redirect")
      ((== status 308) "Permanent Redirect")
      ((== status 400) "Bad Request")
      ((== status 401) "Unauthorized")
      ((== status 402) "Payment Required")
      ((== status 403) "Forbidden")
      ((== status 404) "Not Found")
      ((== status 405) "Method Not Allowed")
      ((== status 406) "Not Acceptable")
      ((== status 407) "Proxy Authentication Required")
      ((== status 408) "Request Timeout")
      ((== status 409) "Conflict")
      ((== status 410) "Gone")
      ((== status 411) "Length Required")
      ((== status 412) "Precondition Failed")
      ((== status 413) "Content Too Large")
      ((== status 414) "URI Too Long")
      ((== status 415) "Unsupported Media Type")
      ((== status 416) "Range Not Satisfiable")
      ((== status 417) "Expectation Failed")
      ((== status 421) "Misdirected Request")
      ((== status 422) "Unprocessable Content")
      ((== status 423) "Locked")
      ((== status 424) "Failed Dependency")
      ((== status 425) "Too Early")
      ((== status 426) "Upgrade Required")
      ((== status 428) "Precondition Required")
      ((== status 429) "Too Many Requests")
      ((== status 431) "Request Header Fields Too Large")
      ((== status 451) "Unavailable For Legal Reasons")
      ((== status 500) "Internal Server Error")
      ((== status 501) "Not Implemented")
      ((== status 502) "Bad Gateway")
      ((== status 503) "Service Unavailable")
      ((== status 504) "Gateway Timeout")
      ((== status 505) "HTTP Version Not Supported")
      ((== status 506) "Variant Also Negotiates")
      ((== status 507) "Insufficient Storage")
      ((== status 508) "Loop Detected")
      ((== status 510) "Not Extended")
      ((== status 511) "Network Authentication Required")
      (True "")))

  (declare status-ok? (UFix -> Boolean))
  (define (status-ok? status)
    "Is STATUS a three-digit HTTP status? Bounded here so a caller cannot put an arbitrary
integer on the status line, which would make the rest of the message unparseable to the
client rather than merely wrong."
    (and (>= status 100) (<= status 599)))

  (declare status-line (UFix -> String))
  (define (status-line status)
    (<> "HTTP/1.1 "
        (<> (the String (into status))
            (<> " " (<> (reason-phrase status) crlf)))))

  ;;; --- header safety --------------------------------------------------------

  (declare header-value-safe? (String -> Boolean))
  (define (header-value-safe? v)
    "No CR, LF or NUL anywhere in the value.

An allow-everything-but-these check rather than a full field-value grammar: obs-text makes
most bytes legal in a value, and the three that end or truncate the header block are the
three that turn a value into a forged header."
    (not (any-char? (fn (c) (or (== c cr) (or (== c lf) (== c nul)))) v)))

  (declare framing-header? (String -> Boolean))
  (define (framing-header? name)
    "Is NAME a header this layer computes for itself? A caller-supplied one is DROPPED, not
merged and not honoured -- see the file header on why a supplied Content-Length is the
dangerous case."
    (lisp (-> Boolean) (name)
      (%framing-header-name-p name)))

  (declare flatten-pairs ((List (Tuple String String)) -> (List String)))
  (define (flatten-pairs headers)
    "HEADERS as a flat (name value name value ...) list, the form the checks and the renderer
work on (#1238)."
    (match headers
      ((Nil) Nil)
      ((Cons h rest)
       (match h
         ((Tuple name value) (Cons name (Cons value (flatten-pairs rest))))))))

  (declare check-flat ((List String) -> (Optional String)))
  (define (check-flat flat)
    "The reason the first unsafe header in FLAT, a flat name/value list, is unsafe, or None.
Checked BEFORE anything is rendered, so a refusal never leaves a half-written head. A trailing
name with no value is a reason too."
    (match flat
      ((Nil) None)
      ((Cons name (Cons value rest))
       (if (not (token? name))
           (Some (<> "header name is not a token: " name))
           (if (not (header-value-safe? value))
               (Some (<> "CR, LF or NUL in the value of header " name))
               (check-flat rest))))
      ((Cons _ _) (Some "header list has an odd number of elements"))))

  (declare check-headers ((List (Tuple String String)) -> (Optional String)))
  (define (check-headers headers)
    "The reason the first unsafe header is unsafe, or None: CHECK-FLAT on the pairs."
    (check-flat (flatten-pairs headers)))

  ;;; --- rendering ------------------------------------------------------------

  (declare flat-lines ((List String) -> (List String)))
  (define (flat-lines flat)
    "The header lines of FLAT, a checked flat name/value list, as the parts that make them up:
name, \": \", value and CRLF for each header, leaving out the ones FRAMING-HEADER? names. The
parts are FLAT's own strings, so nothing is copied (#1238). The one renderer: RENDER-FLAT and
HEAD-PARTS-FLAT both use it."
    (match flat
      ((Cons name (Cons value rest))
       (if (framing-header? name)
           (flat-lines rest)
           (Cons name (Cons ": " (Cons value (Cons crlf (flat-lines rest)))))))
      (_ Nil)))

  (declare join-parts ((List String) -> String))
  (define (join-parts parts)
    "PARTS as one string, allocated once."
    (lisp (-> String) (parts)
      (%join-strings parts)))

  (declare render-flat ((List String) -> String))
  (define (render-flat flat)
    "The header lines of FLAT in one string."
    (join-parts (flat-lines flat)))

  (declare render-headers ((List (Tuple String String)) -> String))
  (define (render-headers headers)
    (render-flat (flatten-pairs headers)))

  (declare encode-head (UFix * (List (Tuple String String)) * UFix * Boolean -> Encode-Result))
  (define (encode-head status headers body-length keep-alive)
    "The full response head for STATUS with HEADERS, framed for a body of exactly
BODY-LENGTH octets.

BODY-LENGTH is the number the caller MEASURED, not one it was told. Content-Length,
Transfer-Encoding and Connection are dropped from HEADERS and written from the arguments,
so the framing on the wire cannot disagree with the bytes that follow it.

A STATUS THAT CANNOT CARRY A BODY (BODY-FORBIDDEN?: 1xx, 204, 304) gets no Content-Length,
whatever BODY-LENGTH says. RFC 9110 forbids Content-Length on 1xx and 204, and allows it on a
304 only as the length the full response would have had, which this encoder does not know;
`Content-Length: 0' on a 304 says the resource is empty (#373, found by Clack's handler
suite). The caller writes no body after such a head: server-uv drops one a handler supplied."
    (encode-head-from-flat status (flatten-pairs headers) body-length keep-alive))

  (declare encode-head-from-flat (UFix * (List String) * UFix * Boolean -> Encode-Result))
  (define (encode-head-from-flat status flat body-length keep-alive)
    "ENCODE-HEAD on a flat name/value list FLAT: HEAD-PARTS-FLAT, joined once."
    (match (head-parts-flat status flat body-length keep-alive)
      ((HeadParts parts) (Encoded (join-parts parts)))
      ((HeadRefused why) (Refused why))))

  (declare encode-interim (UFix -> Encode-Result))
  (define (encode-interim status)
    "An INTERIM (1xx) response: a status line and the blank line, and nothing else.

NO CONTENT-LENGTH, and that is the entire subtlety. RFC 9110 forbids a body on a 1xx, so a
client that has read one goes on to read the NEXT message as the final response. A
Content-Length here would tell it to consume that many octets first -- it would eat the
real response's head as a body and the connection would desynchronise, which is a framing
bug that looks like a hung client.

That is also why this cannot be ENCODE-HEAD with an empty body: ENCODE-HEAD always frames,
because for a final response framing is exactly what it is for."
    (if (and (>= status 100) (<= status 199))
        (Encoded (<> (status-line status) crlf))
        (Refused (<> "not an interim (1xx) status: " (the String (into status))))))

  (declare names-header? (String * (List (Tuple String String)) -> Boolean))
  (define (names-header? wanted headers)
    "Whether HEADERS has a field named WANTED, which is lowercase, compared without case."
    (match headers
      ((Nil) False)
      ((Cons h rest)
       (match h
         ((Tuple name _)
          (if (== (str:downcase name) wanted)
              True
              (names-header? wanted rest)))))))

  (declare encode-switching-protocols ((List (Tuple String String)) -> Encode-Result))
  (define (encode-switching-protocols headers)
    "The head of a 101 Switching Protocols response with HEADERS (#376). After it the
connection carries the protocol the Upgrade header names, so there is no body and no
Content-Length, and the Connection header is written here as `Connection: Upgrade'.

HEADERS are checked as ENCODE-HEAD checks them, and Content-Length, Transfer-Encoding and
Connection are dropped from them. A 101 without an Upgrade header is refused, because RFC
9110 section 15.2.2 requires one: the client would not know what the connection now carries."
    (match (check-headers headers)
      ((Some why) (Refused why))
      ((None)
       (if (not (names-header? "upgrade" headers))
           (Refused "a 101 response needs an Upgrade header")
           (Encoded
            (<> (status-line 101)
                (<> (render-headers headers)
                    (<> "Connection: Upgrade" (<> crlf crlf)))))))))

  ;;; --- chunked framing, for a body whose length is not known up front (M2) ---
  ;;;
  ;;; ENCODE-HEAD frames by counting the bytes, which is the right answer whenever the bytes
  ;;; exist. A streamed body's do not: SSE, a progress feed and a long export all produce
  ;;; their content while the response is already on the wire, so there is nothing to count.
  ;;; Chunked transfer-encoding is HTTP/1.1's answer -- each piece carries its own length, so
  ;;; the message can end without anyone having known in advance where.
  ;;;
  ;;; THE FRAMING RULE IS THE SAME ONE, and it is the reason these live here rather than in
  ;;; the shell as string concatenation. A chunk size that disagrees with the octets after it
  ;;; desynchronises the connection exactly as a wrong Content-Length does -- and worse, the
  ;;; boundary is now attacker-adjacent per chunk rather than once per response. So the size
  ;;; line is COMPUTED from the length the caller measured, in the one place that also refuses
  ;;; the cases that cannot be framed at all.
  ;;;
  ;;; NO TRAILERS and no chunk extensions. Both are legal and neither is wanted: extensions
  ;;; are a parsing surface with no consumer, and trailers move headers after the body, where
  ;;; every intermediary in the path has already made its decisions. Their absence is a
  ;;; decision, recorded here so the next reader does not take it for an oversight.

  (declare body-forbidden? (UFix -> Boolean))
  (define (body-forbidden? status)
    "Statuses that MUST NOT carry a body at all: 1xx, 204 and 304 (RFC 9110).

Framing one of these as chunked is not a style error, it is a desynchronisation: the client
knows these have no body, so it reads the next message immediately -- and what it finds is
our terminating chunk, parsed as a status line. Every response after it on the connection is
then off by one message."
    (or (and (>= status 100) (<= status 199))
        (or (== status 204) (== status 304))))

  (declare hex-digit (UFix -> String))
  (define (hex-digit n)
    "One LOWERCASE hex digit for N < 16. Total: anything at or above 15 reads as \"f\",
which TO-HEX never asks for because it only ever passes a remainder."
    (cond
      ((== n 0) "0") ((== n 1) "1") ((== n 2) "2") ((== n 3) "3")
      ((== n 4) "4") ((== n 5) "5") ((== n 6) "6") ((== n 7) "7")
      ((== n 8) "8") ((== n 9) "9") ((== n 10) "a") ((== n 11) "b")
      ((== n 12) "c") ((== n 13) "d") ((== n 14) "e")
      (True "f")))

  (declare to-hex (UFix -> String))
  (define (to-hex n)
    "N in lowercase hex, no prefix, NO LEADING ZEROES and no padding.

Each of those is a smuggling vector rather than a formatting preference. Chunk sizes are
where parsers in a chain disagree: a leading `0x', a padded width, or an over-long field are
read differently by different implementations, and a request that two proxies frame
differently is the whole mechanism of smuggling. The minimal form is the one nothing
disagrees about."
    (if (< n 16)
        (hex-digit n)
        (<> (to-hex (math:quot n 16)) (hex-digit (math:mod n 16)))))

  (declare encode-head-chunked (UFix * (List (Tuple String String)) * Boolean
                                -> Encode-Result))
  (define (encode-head-chunked status headers keep-alive)
    "The response head for a STREAMED body: Transfer-Encoding: chunked, no Content-Length.

The mirror of ENCODE-HEAD, and it takes no length precisely because there is not one to
take. Content-Length, Transfer-Encoding and Connection are dropped from HEADERS and written
from here, so a handler cannot set a length beside a framing that contradicts it -- which is
the same rule ENCODE-HEAD enforces, in the case where the caller has more room to get it
wrong.

REFUSED for a status that cannot carry a body. See BODY-FORBIDDEN?: the failure is a
desynchronised connection, not a malformed response, so it must not reach the wire."
    (if (not (status-ok? status))
        (Refused (<> "status is not a three-digit HTTP status: " (the String (into status))))
        (if (body-forbidden? status)
            (Refused (<> "status cannot carry a body, so it cannot be chunked: "
                         (the String (into status))))
            (match (check-headers headers)
              ((Some why) (Refused why))
              ((None)
               (Encoded
                (<> (status-line status)
                    (<> (render-headers headers)
                        (<> (<> "Transfer-Encoding: chunked" crlf)
                            (<> (<> "Connection: "
                                    (<> (if keep-alive "keep-alive" "close") crlf))
                                crlf))))))))))

  (declare encode-head-close-delimited (UFix * (List (Tuple String String)) -> Encode-Result))
  (define (encode-head-close-delimited status headers)
    "The response head for a STREAMED body sent to an HTTP/1.0 client (#1244): no
Transfer-Encoding, no Content-Length, and Connection: close.

HTTP/1.0 has no chunked transfer coding, so an HTTP/1.0 client reads chunk-size lines as
part of the body. A body whose length is not known in advance is therefore delimited by the
server closing the connection (RFC 9112 6.3, rule 8), and this head says so. It takes no
KEEP-ALIVE because closing is how the body ends, whatever the request asked for.

Content-Length, Transfer-Encoding and Connection are dropped from HEADERS and written from
here, as ENCODE-HEAD-CHUNKED does. REFUSED for a status that cannot carry a body, for the
same reason."
    (if (not (status-ok? status))
        (Refused (<> "status is not a three-digit HTTP status: " (the String (into status))))
        (if (body-forbidden? status)
            (Refused (<> "status cannot carry a body, so it cannot be streamed: "
                         (the String (into status))))
            (match (check-headers headers)
              ((Some why) (Refused why))
              ((None)
               (Encoded
                (<> (status-line status)
                    (<> (render-headers headers)
                        (<> (<> "Connection: close" crlf) crlf)))))))))

  (declare encode-head-close-delimited-flat (UFix * (List String) -> Encode-Result))
  (define (encode-head-close-delimited-flat status flat)
    "ENCODE-HEAD-CLOSE-DELIMITED taking headers as a flat (\"name\" \"value\" ...) list."
    (match (pairs-from-flat flat Nil)
      ((None) (Refused "header list has an odd number of elements"))
      ((Some pairs) (encode-head-close-delimited status pairs))))

  (declare encode-chunk-header (UFix -> Encode-Result))
  (define (encode-chunk-header n)
    "The size line introducing a chunk of exactly N octets: the hex length and CRLF.

The DATA does not pass through here. A chunk body is octets -- an image, a compressed
segment, a UTF-8 fragment that may split a character -- and decoding it to a String to
re-encode it would be both wasteful and lossy. The shell writes size-line, then the octets,
then CRLF. Same split as the response head.

N = 0 IS REFUSED, and this is the one that would otherwise be found in production. A
zero-length chunk is not an empty piece of data, it IS the message terminator: writing one
mid-stream ends the response while the server believes it is still streaming, and everything
it writes afterwards is read by the client as the next response. That is response smuggling
with the server supplying both halves -- the same failure the once-only response guard
exists to prevent, one layer down. A handler yielding an empty string is an ordinary thing
to do by accident, so the empty case is made UNAVAILABLE here rather than left to every
caller to remember. Ending the message is LAST-CHUNK, which says so by name."
    (if (== n 0)
        (Refused "a zero-length chunk is the terminator; use LAST-CHUNK to end the message")
        (Encoded (<> (to-hex n) crlf))))

  ;; The terminating zero-length chunk plus the empty trailer section that closes the
  ;; message. Written exactly once, after the final data chunk.
  ;;
  ;; Its absence is not a missing byte, it is a HUNG CLIENT: the message never ends, so the
  ;; peer waits for a chunk that never comes until something times out. That is the failure
  ;; mode this whole file is arranged to make impossible, arriving through the one piece
  ;; that is easy to forget because it carries no data.
  ;;
  ;; A comment rather than a docstring, and a `define' rather than a function, matching
  ;; MAX-HEAD-OCTETS: a Coalton toplevel `define' of a non-function compiles to a global
  ;; lexical, so the shell reads it as (coalton h1:last-chunk) rather than by calling it.
  (declare last-chunk String)
  (define last-chunk (<> "0" (<> crlf crlf)))

  (declare encode-head-chunked-flat (UFix * (List String) * Boolean -> Encode-Result))
  (define (encode-head-chunked-flat status flat keep-alive)
    "ENCODE-HEAD-CHUNKED taking headers as a flat (\"name\" \"value\" ...) list."
    (match (pairs-from-flat flat Nil)
      ((None) (Refused "header list has an odd number of elements"))
      ((Some pairs) (encode-head-chunked status pairs keep-alive))))

  (declare encode-error (UFix -> String))
  (define (encode-error status)
    "A complete, self-framed error response -- head AND body -- for a request that never
became one. All ASCII, so unlike a normal response it is a single String and the shell has
no body to append.

IT DOES NOT TAKE THE PARSER'S REASON, and that is the point rather than an omission. The
reason is developer-facing text about a malformed message; echoing it would hand an
attacker a description of what the parser noticed, one probe at a time. The caller LOGS it
and sends this. The body is the reason PHRASE, which the client already knows from the
status. (It was a parameter first, and Coalton refused to build the file with it unused --
which is the rule in AGENTS.md doing exactly its job.)

Always Connection: close. Once a message could not be parsed, the position of the next one
in the stream is unknown, so reusing the connection would be guessing."
    (let ((body (<> (the String (into status)) (<> " " (reason-phrase status)))))
      (<> (status-line status)
          (<> (<> "Content-Type: text/plain; charset=utf-8" crlf)
              (<> (<> "Content-Length: " (<> (the String (into (str:length body))) crlf))
                  (<> (<> "Connection: close" crlf)
                      (<> crlf body)))))))

  ;;; --- the CL-facing surface ------------------------------------------------
  ;;;
  ;;; The shell passes headers as a FLAT list of strings, never as Tuples -- the same
  ;;; convention HEAD-HEADERS-FLAT uses in the other direction, and for the same reason: a
  (define-type Head-Parts
    "A response head as the strings that make it up, in order, or the reason it will not be
written (#1238). The CL shell copies the parts into one octet vector, so the head is never
built as a string first; ENCODE-HEAD-FLAT joins them into the String it has always returned."
    (HeadParts (List String))
    (HeadRefused String))

  (declare head-parts-flat (UFix * (List String) * UFix * Boolean -> Head-Parts))
  (define (head-parts-flat status flat body-length keep-alive)
    "The head ENCODE-HEAD-FLAT writes for STATUS, the flat name/value list FLAT and a body of
BODY-LENGTH octets, as its parts, with the same checks in the same order: a list of odd length,
then the status, then each header."
    (if (odd? (list:length flat))
        (HeadRefused "header list has an odd number of elements")
        (if (not (status-ok? status))
            (HeadRefused (<> "status is not a three-digit HTTP status: " (the String (into status))))
            (match (check-flat flat)
              ((Some why) (HeadRefused why))
              ((None)
               (HeadParts
                (Cons (status-line status)
                      (list:append (flat-lines flat)
                                   (if (body-forbidden? status)
                                       (make-list "Connection: " (if keep-alive "keep-alive" "close") crlf crlf)
                                       (make-list "Content-Length: " (the String (into body-length)) crlf
                                                  "Connection: " (if keep-alive "keep-alive" "close") crlf crlf))))))))))

  (declare head-parts-ok? (Head-Parts -> Boolean))
  (define (head-parts-ok? h)
    (match h ((HeadParts _) True) ((HeadRefused _) False)))

  (declare head-parts-list (Head-Parts -> (List String)))
  (define (head-parts-list h)
    "The parts to write, or Nil when the head was refused."
    (match h ((HeadParts parts) parts) ((HeadRefused _) Nil)))

  (declare head-parts-reason (Head-Parts -> String))
  (define (head-parts-reason h)
    "Why the head was refused, or \"\" when it was not."
    (match h ((HeadParts _) "") ((HeadRefused why) why)))

  ;;; Coalton Tuple is not a CL cons, so CL code that builds one by hand gets a pattern-match
  ;;; failure at runtime rather than a type error at compile time. (Found exactly that way:
  ;;; the first encoder suite passed `(cons name value)' and every refusal test died on
  ;;; "Pattern match not exhaustive" instead of asserting anything.)

  (declare pairs-from-flat ((List String) * (List (Tuple String String))
                            -> (Optional (List (Tuple String String)))))
  (define (pairs-from-flat xs acc)
    "Pair up a flat name/value list. None when it has an odd length -- dropped silently, a
trailing name would send a response missing the header the caller believed it set."
    (match xs
      ((Nil) (Some (list:reverse acc)))
      ((Cons k (Cons v rest)) (pairs-from-flat rest (Cons (Tuple k v) acc)))
      ((Cons _ _) None)))

  (declare encode-head-flat (UFix * (List String) * UFix * Boolean -> Encode-Result))
  (define (encode-head-flat status flat body-length keep-alive)
    "ENCODE-HEAD taking headers as a flat (\"name\" \"value\" \"name\" \"value\") list, with no
pairs built from it (#1238). A list of odd length is refused before the status is looked at, as
it was."
    (encode-head-from-flat status flat body-length keep-alive))


  (declare encode-switching-protocols-flat ((List String) -> Encode-Result))
  (define (encode-switching-protocols-flat flat)
    "ENCODE-SWITCHING-PROTOCOLS taking headers as a flat (\"name\" \"value\" ...) list."
    (match (pairs-from-flat flat Nil)
      ((None) (Refused "header list has an odd number of elements"))
      ((Some pairs) (encode-switching-protocols pairs))))

  (declare encode-ok? (Encode-Result -> Boolean))
  (define (encode-ok? r)
    (match r ((Encoded _) True) ((Refused _) False)))

  (declare encode-text (Encode-Result -> String))
  (define (encode-text r)
    "The head to write, or \"\" when the result was a refusal."
    (match r ((Encoded s) s) ((Refused _) "")))

  (declare encode-reason (Encode-Result -> String))
  (define (encode-reason r)
    "Why it was refused, or \"\" when it was not."
    (match r ((Encoded _) "") ((Refused why) why))))
