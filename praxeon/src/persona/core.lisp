;;;; persona/core.lisp --- the typed core of praxeon/persona: findings, the structural rules and
;;;; the canonical text a version is taken over (#1547, ADR-0004).
;;;;
;;;; Pure. The CL shell reads a definition's file, builds the record and hands this file only
;;;; strings and lists of strings, which it checks with aion/boundary first (docs/coalton-patterns.md
;;;; sections 5y and 7). What comes back is a string, or a list of FINDING values the shell reads
;;;; through the accessors below.
;;;;
;;;; THE CANONICAL TEXT. Two editors that save the same persona must get the same version, so the
;;;; version is a hash of this text and not of whatever file was read:
;;;;   - line endings are LF, and trailing spaces and tabs are removed from every line;
;;;;   - a header value is trimmed; a section's leading and trailing blank lines are removed;
;;;;   - header fields come in FIELD-ORDER and sections in SECTION-ORDER, not as written;
;;;;   - within one field or section, the default locale comes first and the others follow by
;;;;     their tag, lowercased, in code-point order;
;;;;   - `means' and `corpora' are sorted and without duplicates, because order means nothing in
;;;;     an allowlist; the items of `must-not' and `samples' keep their order, and empty items are
;;;;     dropped;
;;;;   - the text ends with exactly one LF.
;;;; Unicode text is not normalised, so text that differs only in normal form has another version.

(cl:in-package #:praxeon/persona/core)
(named-readtables:in-readtable coalton:coalton)

(coalton-toplevel

  ;; How much a finding matters: a blocking finding stops a definition from loading or being
  ;; saved; an advisory one is shown and does not.
  (define-type Severity Blocking Advisory)

  ;; A finding: its severity, a code such as "bad-id", the field it is about, and a sentence
  ;; for the person editing the persona.
  (define-type Finding (Finding Severity String String String))

  (declare finding-blocking? (Finding -> Boolean))
  (define (finding-blocking? f)
    "True when F stops the definition from loading or being saved."
    (match f
      ((Finding s _ _ _)
       (match s
         ((Blocking) True)
         ((Advisory) False)))))

  (declare finding-code (Finding -> String))
  (define (finding-code f)
    "F's code, such as \"bad-id\"."
    (match f ((Finding _ c _ _) c)))

  (declare finding-field (Finding -> String))
  (define (finding-field f)
    "The field F is about."
    (match f ((Finding _ _ fld _) fld)))

  (declare finding-message (Finding -> String))
  (define (finding-message f)
    "F's sentence for the person editing the persona."
    (match f ((Finding _ _ _ m) m)))

  ;; --- text ------------------------------------------------------------------------------

  (declare normalize-text (String -> String))
  (define (normalize-text s)
    "S with LF line endings, no trailing spaces or tabs on any line, and no blank lines at its
start or end."
    (lisp (-> String) (s)
      (cl:let* ((lf (cl:string #\Newline))
                (unified (cl:with-output-to-string (out)
                           (cl:loop :with n := (cl:length s)
                                    :for i :from 0 :below n
                                    :for c := (cl:char s i)
                                    :do (cl:cond
                                          ((cl:char= c #\Return)
                                           (cl:write-char #\Newline out)
                                           (cl:when (cl:and (cl:< (cl:1+ i) n)
                                                            (cl:char= (cl:char s (cl:1+ i)) #\Newline))
                                             (cl:incf i)))
                                          (cl:t (cl:write-char c out))))))
                (lines (cl:loop :with start := 0
                                :for end := (cl:position #\Newline unified :start start)
                                :collect (cl:string-right-trim '(#\Space #\Tab)
                                                               (cl:subseq unified start end))
                                :while end
                                :do (cl:setf start (cl:1+ end))))
                (from (cl:position "" lines :test-not #'cl:string=))
                (upto (cl:position "" lines :test-not #'cl:string= :from-end cl:t)))
        (cl:if from
               (cl:format cl:nil (cl:concatenate 'cl:string "~{~A~^" lf "~}")
                          (cl:subseq lines from (cl:1+ upto)))
               ""))))

  (declare trim-value (String -> String))
  (define (trim-value s)
    "S without spaces or tabs at either end."
    (lisp (-> String) (s) (cl:string-trim '(#\Space #\Tab) s)))

  (declare canonical-list (String -> String))
  (define (canonical-list s)
    "S, a comma-separated list, with its items trimmed, empty items dropped, duplicates removed and
the rest sorted, joined with \", \"."
    (lisp (-> String) (s)
      (cl:let ((items (cl:loop :with start := 0
                               :for end := (cl:position #\, s :start start)
                               :for item := (cl:string-trim '(#\Space #\Tab) (cl:subseq s start end))
                               :unless (cl:string= item "") :collect item
                               :while end
                               :do (cl:setf start (cl:1+ end)))))
        (cl:format cl:nil "~{~A~^, ~}"
                   (cl:sort (cl:remove-duplicates items :test #'cl:string=) #'cl:string<)))))

  (declare item-lines (String -> String))
  (define (item-lines s)
    "S, one item per line, normalised, with empty lines dropped."
    (lisp (-> String) (s)
      (cl:let ((text (normalize-text s)))
        (cl:format cl:nil (cl:concatenate 'cl:string "~{~A~^" (cl:string #\Newline) "~}")
                   (cl:loop :with start := 0
                            :for end := (cl:position #\Newline text :start start)
                            :for line := (cl:subseq text start end)
                            :unless (cl:string= line "") :collect line
                            :while end
                            :do (cl:setf start (cl:1+ end)))))))

  ;; --- order -------------------------------------------------------------------------------

  (declare field-order (List String))
  (define field-order
    (make-list "format" "id" "locale" "name" "title" "summary" "accent" "icon" "visibility"
               "owner" "model" "means" "corpora"
               ;; A team's own fields. They come last, so that they change no persona's version.
               "members" "lead"))

  (declare section-order (List String))
  (define section-order
    (make-list "role" "expertise" "tone" "must-not" "brief" "samples"))

  (declare %rank (String * (List String) -> UFix))
  (define (%rank name names)
    (match (list:elemIndex name names)
      ((Some i) i)
      ((None) (list:length names))))

  (declare %sort-key (String * String * String * (List String) -> String))
  (define (%sort-key default-locale name locale names)
    ;; The field's rank, then the locale: the default first, then the others by lowercased tag.
    (let ((rank (%rank name names)))
      (lisp (-> String) (rank default-locale locale)
        (cl:format cl:nil "~6,'0D ~A" rank
                   (cl:if (cl:or (cl:string= locale "") (cl:string= locale default-locale))
                          ""
                          (cl:concatenate 'cl:string "~" (cl:string-downcase locale)))))))

  (declare %sorted ((List (Tuple String String)) -> (List String)))
  (define (%sorted keyed)
    (map snd (list:sortBy (fn (a b) (<=> (fst a) (fst b))) keyed)))

  (declare %localised (String * String * String -> String))
  (define (%localised default-locale name locale)
    ;; "name" for the default locale, otherwise "name[locale]".
    (if (or (== locale "") (== locale default-locale))
        name
        (lisp (-> String) (name locale) (cl:format cl:nil "~A[~A]" name locale))))

  (declare %header-line (String * String * String * String -> String))
  (define (%header-line default-locale key locale value)
    (let ((v (if (or (== key "means") (== key "corpora"))
                 (canonical-list value)
                 (trim-value value))))
      (lisp (-> String) (default-locale key locale v)
        (cl:format cl:nil "~A: ~A" (%localised default-locale key locale) v))))

  (declare %section-block (String * String * String * String -> String))
  (define (%section-block default-locale name locale body)
    (let ((text (if (or (== name "must-not") (== name "samples"))
                    (item-lines body)
                    (normalize-text body)))
          (heading (if (or (== locale "") (== locale default-locale))
                    name
                    (lisp (-> String) (name locale) (cl:format cl:nil "~A [~A]" name locale)))))
      (lisp (-> String) (heading text)
        (cl:format cl:nil "--- ~A~%~A" heading text))))

  (declare canonical-text (String * (List String) * (List String) * (List String)
                           * (List String) * (List String) * (List String) -> String))
  (define (canonical-text default-locale hkeys hlocales hvalues snames slocales sbodies)
    "The canonical text of a definition. The header is given as three parallel lists, HKEYS,
HLOCALES and HVALUES, where a locale of \"\" means the default; the sections likewise as SNAMES,
SLOCALES and SBODIES. A header entry with an empty value and a section with an empty body are
left out. See the file's commentary for the rules."
    (let ((header (%sorted
                   (list:filter
                    (fn (e) (not (== (snd e) "")))
                    (list:zipWith (fn (k lv)
                                    (let ((v (match lv ((Tuple _ v) v))))
                                      (Tuple (%sort-key default-locale k (fst lv) field-order)
                                             (if (== (trim-value v) "")
                                                 ""
                                                 (%header-line default-locale k (fst lv) v)))))
                                  hkeys (list:zip hlocales hvalues)))))
          (sections (%sorted
                     (list:filter
                      (fn (e) (not (== (snd e) "")))
                      (list:zipWith (fn (n lb)
                                      (let ((b (match lb ((Tuple _ b) b))))
                                        (Tuple (%sort-key default-locale n (fst lb) section-order)
                                               (if (== (normalize-text b) "")
                                                   ""
                                                   (%section-block default-locale n (fst lb) b)))))
                                    snames (list:zip slocales sbodies))))))
      (lisp (-> String) (header sections)
        (cl:format cl:nil "~{~A~%~}~:[~;~%~]~{~A~%~^~%~}" header sections sections))))

  ;; --- the structural rules ------------------------------------------------------------------

  (declare %id-ok? (String -> Boolean))
  (define (%id-ok? s)
    (lisp (-> Boolean) (s)
      (cl:and (cl:plusp (cl:length s))
              (cl:every (cl:lambda (c)
                          (cl:or (cl:char<= #\a c #\z) (cl:char<= #\A c #\Z)
                                 (cl:char<= #\0 c #\9) (cl:char= c #\_) (cl:char= c #\-)))
                        s))))

  (declare accent-ok? (String -> Boolean))
  (define (accent-ok? s)
    "True when S is a colour written as #rrggbb."
    (lisp (-> Boolean) (s)
      (cl:and (cl:= (cl:length s) 7)
              (cl:char= (cl:char s 0) #\#)
              (cl:every (cl:lambda (c) (cl:digit-char-p c 16)) (cl:subseq s 1)))))

  (declare %blocking (String * String * String -> Finding))
  (define (%blocking code field message)
    (Finding Blocking code field message))

  (declare %when (Boolean * Finding -> (List Finding)))
  (define (%when bad f)
    (if bad (make-list f) Nil))

  (declare %blank? (String -> Boolean))
  (define (%blank? s)
    "Whether the file would hold nothing for S: it is empty, or only white space."
    (== (normalize-text s) ""))

  (declare check-structure (String * String * String * String * String * String * String
                            * String * String * String -> (List Finding)))
  (define (check-structure format id locale name title summary accent role visibility owner)
    "The findings that stop a definition from loading: an unsupported format, an id outside
[A-Za-z0-9_-], no default locale, no name, title, summary or role in the default locale, an accent
that is not #rrggbb, and a visibility or owner that is not one of its values. Empty means absent, and so
does only white space in the name, title, summary or role."
    (list:concat
     (make-list
      (%when (not (== format "1"))
             (%blocking "bad-format" "format" "The format must be 1, the only version this release reads."))
      (%when (not (%id-ok? id))
             (%blocking "bad-id" "id" "The id must be letters, digits, '_' or '-', and not empty."))
      (%when (== locale "")
             (%blocking "missing-locale" "locale" "The definition must name its default locale."))
      (%when (%blank? name)
             (%blocking "missing-display" "name" "The persona needs a name."))
      (%when (%blank? title)
             (%blocking "missing-display" "title" "The persona needs a title in its default locale."))
      (%when (%blank? summary)
             (%blocking "missing-display" "summary" "The persona needs a summary in its default locale."))
      (%when (%blank? role)
             (%blocking "missing-role" "role" "The persona needs a role: what it is for, in its default locale."))
      (%when (and (not (== accent "")) (not (accent-ok? accent)))
             (%blocking "bad-accent" "accent" "The accent must be a colour written as #rrggbb."))
      (%when (not (or (== visibility "user") (== visibility "operator")))
             (%blocking "bad-visibility" "visibility" "The visibility must be user or operator."))
      (%when (not (or (== owner "system") (== owner "user")))
             (%blocking "bad-owner" "owner" "The owner must be system or user.")))))

  ;; --- what the file format can hold ----------------------------------------------------------
  ;;
  ;; A definition is kept as its canonical text, so a value the text cannot hold would read back as
  ;; something else: a name with a line break in it as a name and another field. These find each such
  ;; value. The arguments are parallel lists, one element for each value of the definition.

  (declare %each ((String * String -> Boolean) * String * String * (List String) * (List String)
                  -> (List Finding)))
  (define (%each bad? code message fields values)
    "A blocking finding for each of VALUES that BAD? is true of, on the field at its place in FIELDS."
    (list:concat
     (list:zipWith (fn (field value) (%when (bad? field value) (%blocking code field message)))
                   fields values)))

  (declare %line-break? (String -> Boolean))
  (define (%line-break? s)
    (lisp (-> Boolean) (s)
      (cl:and (cl:find-if (cl:lambda (c) (cl:or (cl:char= c #\Newline) (cl:char= c #\Return))) s)
              cl:t)))

  (declare check-lines ((List String) * (List String) -> (List Finding)))
  (define (check-lines fields values)
    "A finding for each value with a line break in it, where the file has one line."
    (%each (fn (_ v) (%line-break? v)) "line-break"
           "This must be one line, with no line break in it." fields values))

  (declare check-names ((List String) * (List String) -> (List Finding)))
  (define (check-names fields names)
    "A finding for each name with a comma in it, where the file separates names with commas."
    (%each (fn (_ n) (lisp (-> Boolean) (n) (cl:and (cl:find #\, n) cl:t)))
           "bad-name" "A name here must not have a comma in it." fields names))

  (declare check-bodies ((List String) * (List String) -> (List Finding)))
  (define (check-bodies fields bodies)
    "A finding for each section's text with a line that the file would read as the next section's head."
    (%each (fn (_ body)
             (let ((text (normalize-text body)))
               (lisp (-> Boolean) (text)
                 (cl:or (cl:eql 0 (cl:search "--- " text))
                        (cl:and (cl:search (cl:format cl:nil "~%--- ") text) cl:t)))))
           "section-line" "A line here must not begin with three hyphens and a space, which starts a section."
           fields bodies))

  (declare check-locales ((List String) * (List String) -> (List Finding)))
  (define (check-locales fields locales)
    "A finding for each locale that is not letters, digits, '_' or '-', and for each that a field has
twice."
    (<> (%each (fn (_ l) (not (%id-ok? l))) "bad-locale"
               "A locale must be letters, digits, '_' or '-', and not empty." fields locales)
        (map (fn (field) (%blocking "repeated-locale" field "This has two texts for one locale."))
             (map %until-space (%repeated (list:zipWith (fn (f l) (<> f (<> " " l))) fields locales))))))

  (declare %until-space (String -> String))
  (define (%until-space s)
    (lisp (-> String) (s) (cl:subseq s 0 (cl:position #\Space s))))

  ;; --- the quality checks -----------------------------------------------------------------
  ;;
  ;; What an editor shows before a definition is saved. The app's own facts, such as the means it
  ;; offers, come in as arguments.

  (declare %advisory (String * String * String -> Finding))
  (define (%advisory code field message)
    (Finding Advisory code field message))

  (declare %absent ((List String) * (List String) -> (List String)))
  (define (%absent wanted present)
    "The members of WANTED that PRESENT does not hold, in order."
    (list:filter (fn (w) (not (list:member w present))) wanted))

  (declare check-text (String * String * (List String) * (List String) -> (List Finding)))
  (define (check-text must-not samples locales role-locales)
    "Advice on a definition's text: no MUST-NOT, no SAMPLES, both given in the default locale, and
each of LOCALES, the locales the definition has any text in, that is not in ROLE-LOCALES."
    (list:concat
     (make-list
      (%when (== (item-lines must-not) "")
             (%advisory "empty-must-not" "must-not" "The persona does not say what it must not do."))
      (%when (== (item-lines samples) "")
             (%advisory "no-samples" "samples" "The persona has no sample prompts, so there is nothing to try it with."))
      (map (fn (l)
             (%advisory "locale-gap" "role"
                        (<> "The persona has some text in " (<> l " and no role in it, so an agent answering in that locale gets the role in the default one."))))
           (%absent locales role-locales)))))

  (declare check-offered (String * String * String * (List String) * (List String) -> (List Finding)))
  (define (check-offered code field what wanted offered)
    "A blocking finding with CODE for each name in WANTED, the allowlist in FIELD, that OFFERED does not
hold. WHAT is what a name stands for."
    (map (fn (name)
           (%blocking code field (<> "This app has no " (<> what (<> " named " (<> name "."))))))
         (%absent wanted offered)))

  (declare check-excluded ((List String) * (List String) -> (List Finding)))
  (define (check-excluded means excluded)
    "A blocking finding for each of MEANS that the app's rules exclude for every persona."
    (map (fn (name)
           (%blocking "means-excluded-by-rules" "means"
                      (<> "The app's rules let no persona use " (<> name "."))))
         (list:filter (fn (m) (list:member m excluded)) means)))

  (declare check-name (String * (List String) -> (List Finding)))
  (define (check-name name others)
    "Advice when NAME is one of OTHERS, the other personas' names, whatever the case."
    (let ((same (fn (other)
                  (lisp (-> Boolean) (name other)
                    (cl:string-equal (cl:string-trim " " name) (cl:string-trim " " other))))))
      (%when (and (not (== (trim-value name) "")) (list:any same others))
             (%advisory "duplicate-name" "name" "Another persona has this name."))))

  (declare check-length (Integer * Integer * Boolean * String -> (List Finding)))
  (define (check-length tokens budget estimated locale)
    "A finding when TOKENS, the length of the instructions an agent gets in LOCALE, is over BUDGET, or
advice when it is over four fifths of it. ESTIMATED says that no tokenizer counted them."
    (let ((over (> tokens budget))
          (message (lisp (-> String) (tokens budget estimated locale)
                     (cl:format cl:nil "The instructions in ~A are ~:[~;about ~]~D tokens long, with the app's rules, and the budget is ~D."
                                locale estimated tokens budget))))
      (%when (or over (> (* 5 tokens) (* 4 budget)))
             (if over
                 (%blocking "too-long" "brief" message)
                 (%advisory "too-long" "brief" message)))))

  ;; --- teams ------------------------------------------------------------------------------

  (declare %repeated ((List String) -> (List String)))
  (define (%repeated names)
    "Each of NAMES that is there more than once, once."
    (list:remove-duplicates
     (list:filter (fn (n) (> (list:length (list:filter (fn (m) (== m n)) names)) 1)) names)))

  (declare check-team-structure (String * String * String * String * String * String * String
                                 * (List String) * String -> (List Finding)))
  (define (check-team-structure format id locale name title summary accent members lead)
    "The findings that stop a team from loading: those a persona's own header has, no members, a member
named twice, and a LEAD that is not one of MEMBERS. Empty means absent."
    (list:concat
     (make-list
      ;; A team has no role, visibility or owner, so those are given as good ones.
      (check-structure format id locale name title summary accent "team" "user" "system")
      (%when (list:null? members)
             (%blocking "no-members" "members" "The team has no members."))
      (map (fn (m) (%blocking "repeated-member" "members" (<> m " is in the team twice.")))
           (%repeated members))
      (%when (and (not (== lead "")) (not (list:member lead members)))
             (%blocking "team-lead-not-member" "lead" (<> lead " leads the team and is not one of its members."))))))

  (declare check-members ((List String) * (List String) -> (List Finding)))
  (define (check-members members ids)
    "A blocking finding for each of MEMBERS that is not in IDS, the personas there are."
    (map (fn (m) (%blocking "team-member-missing" "members" (<> "There is no persona with the id " (<> m "."))))
         (%absent members ids))))
