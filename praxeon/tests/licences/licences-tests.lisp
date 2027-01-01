;;;; licences-tests.lisp --- praxeon/licences: the licence and model-origin check (#1464).
;;;;
;;;; Each rule is tested in both directions: an input that keeps it passes, and one that breaks it
;;;; fails with that rule named. Each test writes its files under a fresh directory and deletes it.

(cl:defpackage #:praxeon/licences/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:lic #:praxeon/licences))
  (:export #:run-tests))

(in-package #:praxeon/licences/tests)

(def-suite licences :description "praxeon/licences: the licence and model-origin check (#1464).")
(in-suite licences)

(defun run-tests () (run! 'licences))

;;; --- fixtures -----------------------------------------------------------------------------

(defmacro with-directory ((dir) &body body)
  `(let ((,dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "praxeon-licences-~36R/"
                                         (random (expt 36 10) (make-random-state t)))
                                 (uiop:temporary-directory)))))
     (ensure-directories-exist ,dir)
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t))))

(defun %write (dir name text)
  (let ((path (merge-pathnames (uiop:parse-unix-namestring name) dir)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (write-string text out))
    path))

(defparameter +sha+ (make-string 64 :initial-element #\a))
(defparameter +other-sha+ (make-string 64 :initial-element #\b))

(defun %policy-text (&key (approved ""))
  (format nil "(:licence-policy
 :allowed-licences (\"Apache-2.0\" \"MIT\" \"BSD-3-Clause\" \"LicenseRef-LLGPL\")
 :notice-licences (\"LicenseRef-LLGPL\")
 :exceptions ((:name \"odd\" :release \"1\" :licence \"WTFPL\" :reason \"a test\" :approved-by \"a test\" :approved-on \"2026-12-22\"))
 :excluded-names (\"Qwen\" \"Yi\" \"Arctic-Embed-L-v2\" \"Llama\" \"BAAI\")
 :excluded-countries (\"China\")
 :excluded-programs (\"ollama\")
 :approved-usage-policies (~A))" approved))

(defun %policy (dir &rest keys)
  (lic:read-licence-policy (%write dir "policy.sexp" (apply #'%policy-text keys))))

(defun %rules (violations) (mapcar #'lic:violation-rule violations))

(defun %mentions-p (violations text)
  "True when one of VIOLATIONS' rules contains TEXT."
  (some (lambda (rule) (search text rule)) (%rules violations)))

;;; --- licence expressions ------------------------------------------------------------------

(test a-licence-expression-is-allowed-only-when-its-licences-are
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is-true (lic:licence-allowed-p "MIT" policy))
      (is-false (lic:licence-allowed-p "GPL-3.0-only" policy))
      (is-true (lic:licence-allowed-p "MIT OR GPL-3.0-only" policy)
               "for OR, one allowed licence is enough")
      (is-false (lic:licence-allowed-p "GPL-2.0-only OR LGPL-2.1-only" policy))
      (is-true (lic:licence-allowed-p "MIT AND Apache-2.0" policy))
      (is-false (lic:licence-allowed-p "MIT AND LGPL-2.1-only" policy)
                "for AND, every licence must be allowed")
      (is-false (lic:licence-allowed-p "(MIT)" policy) "parentheses are not read")
      (is-false (lic:licence-allowed-p "MIT WITH Classpath-exception-2.0" policy)
                "WITH is not read")
      (is-false (lic:licence-allowed-p "MIT OR Apache-2.0 AND BSD-3-Clause" policy)
                "AND and OR together are not read")
      (is-false (lic:licence-allowed-p "" policy)))))

(test an-excluded-name-matches-whole-words-and-a-version-glued-on
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is (equal "qwen" (lic:excluded-name "Qwen2.5-7B-Instruct" policy)))
      (is (equal "yi" (lic:excluded-name "01-ai/Yi-34B" policy)))
      (is (null (lic:excluded-name "Yield-7B" policy)) "Yi is a word, not a prefix")
      (is (null (lic:excluded-name "TinyLlama-1.1B" policy)) "Llama is a word, not a suffix")
      (is (equal "arctic embed l v2" (lic:excluded-name "snowflake-arctic-embed-l-v2.0" policy)))
      (is (null (lic:excluded-name "snowflake-arctic-embed-l" policy))
          "Arctic-Embed v1 is not excluded")
      (is (null (lic:excluded-name "granite-embedding-english-r2" policy))))))

;;; --- the policy and the table ---------------------------------------------------------------

(test the-policy-file-refuses-an-unknown-field-and-a-bad-usage-policy
  (with-directory (dir)
    (is (typep (%policy dir) 'lic:licence-policy))
    (signals lic:licence-file-invalid
      (lic:read-licence-policy
       (%write dir "p1.sexp" "(:licence-policy :allowed-licences (\"MIT\") :notice-licences () :exceptions () :excluded-names () :excluded-countries () :excluded-programs () :approved-usage-policies () :extra 1)")))
    (signals lic:licence-file-invalid
      (lic:read-licence-policy
       (%write dir "p3.sexp" "(:licence-policy :allowed-licences (\"MIT\") :notice-licences (\"LicenseRef-LLGPL\") :exceptions () :excluded-names () :excluded-countries () :excluded-programs () :approved-usage-policies ())"))
      "a notice licence that is not allowed")
    (signals lic:licence-file-invalid
      (lic:read-licence-policy (%write dir "p2.sexp" "(:licence-policy :allowed-licences (\"MIT\"))"))
      "a field left out")
    (signals lic:licence-file-invalid
      (%policy dir :approved "(:url \"https://example.invalid/policy\" :sha256 \"short\")"))))

(test the-policy-the-tree-ships-reads-and-approves-no-usage-policy
  (let* ((root (merge-pathnames "deploy/praxeon-service/licence-policy.sexp"
                               (uiop:pathname-parent-directory-pathname
                                (asdf:system-source-directory :praxeon))))
         (policy (lic:read-licence-policy root)))
    (is (member "Apache-2.0" (lic:licence-policy-allowed-licences policy) :test #'string=))
    (is (null (lic:licence-policy-approved-usage-policies policy))
        "no usage policy has been approved by the maintainer")
    (is (member "ollama" (lic:licence-policy-excluded-programs policy) :test #'string=))
    (is (equal "qwen" (lic:excluded-name "Qwen3-Embedding-0.6B" policy)))
    (is (equal "gemma 3" (lic:excluded-name "gemma-3-4b-it" policy)))
    (is-true (lic:licence-allowed-p "Zlib" policy) "zlib is allowed (the maintainer, 2026-12-22)")
    (is-true (lic:licence-allowed-p "LicenseRef-Public-Domain" policy))
    (is-false (lic:licence-allowed-p "WTFPL" policy) "WTFPL is allowed only by a named exception")
    (is (equal '(("introspect-environment" "20241012-git" "WTFPL"))
               (lic:licence-policy-exceptions policy)))
    (is (equal '("LicenseRef-LLGPL") (lic:licence-policy-notice-licences policy)))
    (is (null (lic:excluded-name "gemma-4-e4b-it" policy)) "Gemma 4 is not excluded")))

(defun %table-text (&rest components)
  (format nil "(:component-table~{~%  ~A~})" components))

(defun %component (name release spdx &optional group notices)
  "A component table entry. With NOTICES, it also gives :source and :notices."
  (format nil "(:component :name ~S~@[ :group ~S~] :release ~:[nil~;~:*~S~] :spdx ~S :licence-file \"LICENSE\" :read-by \"a reviewer\" :read-on \"2026-12-21\"~:[~; :source \"https://example.invalid/src.tgz\" :notices \"notices/x.txt\"~])"
          name group release spdx notices))

(test the-component-table-refuses-a-component-listed-twice-and-a-missing-field
  (with-directory (dir)
    (is (= 2 (length (lic:read-component-table
                      (%write dir "t.sexp" (%table-text (%component "a" "1" "MIT")
                                                        (%component "b" nil "MIT" "sbcl-contrib")))))))
    (signals lic:licence-file-invalid
      (lic:read-component-table
       (%write dir "t2.sexp" (%table-text (%component "a" "1" "MIT") (%component "a" "2" "MIT")))))
    (signals lic:licence-file-invalid
      (lic:read-component-table
       (%write dir "t3.sexp" "(:component-table (:component :name \"a\" :release \"1\" :spdx \"MIT\"))")))))

;;; --- components ---------------------------------------------------------------------------

(defun %sbom-text (&rest components)
  "A CycloneDX document whose library components are COMPONENTS, (GROUP NAME VERSION DECLARED)
lists, plus one model, which the component check leaves to the manifest."
  (format nil "{\"bomFormat\":\"CycloneDX\",\"specVersion\":\"1.6\",\"components\":[~{~A~^,~},{\"type\":\"machine-learning-model\",\"name\":\"some-model\",\"version\":\"1\"}]}"
          (loop for (group name version declared) in components
                collect (format nil "{\"type\":\"library\",~@[\"group\":~S,~]\"name\":~S,\"version\":~:[null~;~:*~S~]~@[,\"licenses\":[{\"license\":{\"name\":~S}}]~]}"
                                group name version declared))))

(test a-component-passes-only-with-a-reviewed-entry-for-its-release-under-an-allowed-licence
  (with-directory (dir)
    (let* ((policy (%policy dir))
           (table (lic:read-component-table
                   (%write dir "t.sexp"
                           (%table-text (%component "good" "1.0" "MIT")
                                        (%component "gpl" "2.0" "GPL-3.0-only")
                                        (%component "old" "0.9" "MIT")
                                        (%component "sb-posix" nil "LicenseRef-SBCL" "sbcl-contrib")
                                        (%component "lies" "1" "LGPL-2.1-only")))))
           (passing (%write dir "pass.json" (%sbom-text '(nil "good" "1.0" "MIT"))))
           (failing (%write dir "fail.json"
                            (%sbom-text '(nil "good" "1.0" "MIT")
                                        '(nil "gpl" "2.0" "GPL")
                                        '(nil "old" "1.0" "MIT")
                                        '(nil "unknown" "3" "MIT")
                                        '("sbcl-contrib" "sb-posix" nil nil)
                                        '(nil "lies" "1" "MIT")))))
      (is (null (lic:check-components passing table policy)))
      (let ((v (lic:check-components failing table policy)))
        (is (= 5 (length v)) "~S" (%rules v))
        (is (notany (lambda (x) (search "good" (lic:violation-subject x))) v))
        (is (%mentions-p v "GPL-3.0-only"))
        (is (%mentions-p v "entry is for release 0.9"))
        (is (%mentions-p v "no entry in the reviewed licence table (it declares \"MIT\")"))
        (is (%mentions-p v "LicenseRef-SBCL") "a contrib is looked up by its group and no version")
        (is (find "component lies 1" v :key #'lic:violation-subject :test #'string=)
            "the declared MIT does not pass a component the table says is LGPL")))))

(test a-file-that-is-not-a-cyclonedx-document-is-an-error-not-a-pass
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (signals lic:licence-file-invalid
        (lic:check-components (%write dir "x.json" "{\"components\":[]}") '() policy))
      (signals lic:licence-file-invalid
        (lic:check-components (%write dir "y.json" "not json") '() policy)))))

;;; --- models -------------------------------------------------------------------------------

(defun %manifest-text (&rest entries)
  (format nil "(:model-manifest~{~%  ~A~})" entries))

(defun %entry (id &key (licence "Apache-2.0") (source "https://huggingface.co/example/model")
                       (origin-record (format nil "~A.origin" id)))
  (format nil "(:model :role :chat :model-id ~S :path ~S :size 1 :sha256 ~S :source ~S :revision \"abc\" :licence ~S :origin \"Example Labs, US\" :origin-record ~S)"
          id (format nil "~A.gguf" id) +sha+ source licence origin-record))

(defun %record (id &key (developer "Example Labs") (country "United States")
                        (ancestry (format nil "((:model ~S :revision \"abc\"))" id))
                        (training-data "public web text") (usage ":none"))
  (format nil "(:origin-record :model-id ~S :developer ~S :country ~S :ancestry ~A :training-data ~S :usage-policy ~A :reviewed-by \"a reviewer\" :reviewed-on \"2026-12-21\")"
          id developer country ancestry training-data usage))

(defun %check-one (dir policy entry record)
  "The violations for a manifest holding ENTRY, with RECORD, when not NIL, as m.origin."
  (when record (%write dir "m.origin" record))
  (lic:check-models (%write dir "manifest.sexp" (%manifest-text entry)) policy))

(test a-model-with-an-allowed-licence-and-a-complete-clean-origin-record-passes
  (with-directory (dir)
    (is (null (%check-one dir (%policy dir) (%entry "m") (%record "m"))))))

(test a-model-fails-on-its-licence-or-an-excluded-name-in-the-manifest
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is (%mentions-p (%check-one dir policy (%entry "m" :licence "LicenseRef-Gemma-Terms") (%record "m"))
                       "LicenseRef-Gemma-Terms"))
      (is (%mentions-p (%check-one dir policy (%entry "m" :source "https://huggingface.co/Qwen/Qwen2.5-7B")
                                   (%record "m"))
                       "\"qwen\"")))))

(test a-model-fails-on-a-missing-or-incomplete-origin-record
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is (%mentions-p (%check-one dir policy (%entry "m") nil) "does not exist"))
      (is (%mentions-p (%check-one dir policy (%entry "m")
                                   "(:origin-record :model-id \"m\" :developer \"Example Labs\")")
                       "not complete"))
      (is (%mentions-p (%check-one dir policy (%entry "m") (%record "m" :ancestry "()"))
                       "not complete")
          "an empty ancestry")
      (is (%mentions-p (%check-one dir policy (%entry "m") (%record "other")) "is for the model")))))

(test a-model-fails-on-an-excluded-country-developer-ancestor-or-training-source
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is (%mentions-p (%check-one dir policy (%entry "m") (%record "m" :country "china"))
                       "country"))
      (is (%mentions-p (%check-one dir policy (%entry "m") (%record "m" :developer "BAAI"))
                       "developer"))
      (is (%mentions-p (%check-one dir policy (%entry "m")
                                   (%record "m" :ancestry "((:model \"m\" :revision \"1\") (:model \"Llama-3.1-8B\" :revision \"2\"))"))
                       "ancestry includes \"Llama-3.1-8B\""))
      (is (%mentions-p (%check-one dir policy (%entry "m")
                                   (%record "m" :training-data "post-trained on outputs of Qwen3"))
                       "training data")))))

(test a-model-whose-use-is-bound-by-a-usage-policy-passes-only-when-that-policy-is-approved
  (with-directory (dir)
    (let ((usage (format nil "(:url \"https://example.invalid/use-policy\" :sha256 ~S)" +sha+)))
      (is (%mentions-p (%check-one dir (%policy dir) (%entry "m") (%record "m" :usage usage))
                       "not on the policy's approved list")
          "a licence that is allowed does not pass a model whose card adds a usage policy")
      (is (null (%check-one dir (%policy dir :approved usage) (%entry "m") (%record "m" :usage usage)))
          "the same policy, approved")
      (is (%mentions-p (%check-one dir (%policy dir :approved (format nil "(:url \"https://example.invalid/use-policy\" :sha256 ~S)" +other-sha+))
                                   (%entry "m") (%record "m" :usage usage))
                       "not on the policy's approved list")
          "an approval of other text at the same URL does not count")
      (is (%mentions-p (%check-one dir (%policy dir) (%entry "m") (%record "m" :usage "(:url \"x\")"))
                       "not complete")
          "a usage policy with no digest"))))

;;; --- the models an image carries for other programs (#1668) --------------------------------

(defun %image-model (id &key (licence "Apache-2.0") (sha +sha+) (source "https://example.invalid/m")
                             (record (format nil "~A.origin" id)))
  (format nil "(:model :model-id ~S :file ~S :sha256 ~S :licence ~S :source ~S :origin-record ~S)"
          id (format nil "~A.dat" id) sha licence source record))

(defun %check-image (dir policy &rest entries)
  (lic:check-image-models (%write dir "models.sexp" (format nil "(:image-models~{~%  ~A~})" entries))
                          policy))

(test a-model-in-an-image-is-held-to-the-rules-a-model-in-the-manifest-is
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (%write dir "m.origin" (%record "m"))
      (%write dir "n.origin" (%record "n" :training-data "post-trained on outputs of Qwen3"))
      (is (null (%check-image dir policy (%image-model "m"))))
      (is (%mentions-p (%check-image dir policy (%image-model "m") (%image-model "n" :sha +other-sha+))
                       "training data")
          "the second model's record is read too")
      (is (%mentions-p (%check-image dir policy (%image-model "m" :licence "GPL-2.0-only")) "GPL-2.0-only"))
      (is (%mentions-p (%check-image dir policy (%image-model "m" :source "https://example.invalid/Qwen"))
                       "\"qwen\""))
      (is (%mentions-p (%check-image dir policy (%image-model "absent")) "does not exist"))
      (is (%mentions-p (%check-image dir policy (%image-model "other" :record "m.origin"))
                       "is for the model")))))

(test a-list-of-an-image-s-models-that-is-not-complete-is-an-error-not-a-pass
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (%write dir "m.origin" (%record "m"))
      (signals lic:licence-file-invalid (%check-image dir policy))
      (signals lic:licence-file-invalid (%check-image dir policy "(:model :model-id \"m\")"))
      (signals lic:licence-file-invalid (%check-image dir policy (%image-model "m" :sha "abc")))
      (signals lic:licence-file-invalid
        (%check-image dir policy (%image-model "m") (%image-model "m" :sha +other-sha+)))
      (signals lic:licence-file-invalid
        (%check-image dir policy (%image-model "m") (%image-model "n"))))))

(test the-models-in-the-tika-image-pass-the-policy-the-tree-ships
  (flet ((file (name)
           (merge-pathnames name (uiop:pathname-parent-directory-pathname
                                  (asdf:system-source-directory :praxeon)))))
    (is (null (%rules (lic:check-image-models
                       (file "deploy/tika/models.sexp")
                       (lic:read-licence-policy (file "deploy/praxeon-service/licence-policy.sexp"))))))))

;;; --- programs -----------------------------------------------------------------------------

(test a-file-that-names-an-excluded-program-fails
  (with-directory (dir)
    (let ((policy (%policy dir)))
      (is (null (lic:check-programs (list (%write dir "Dockerfile" "FROM ubi9\nRUN llama-server --offline\n"))
                                    policy)))
      (is (= 1 (length (lic:check-programs (list (%write dir "Dockerfile.2" "RUN curl -fsSL https://ollama.com/install.sh | sh\n"))
                                           policy))))
      (is (null (lic:check-programs (list (%write dir "Dockerfile.3" "RUN echo ollamas\n")) policy))
          "a whole word only"))))

;;; --- the maintainer's rulings: notices and named exceptions (#1464) -----------------------

(test a-component-under-a-notice-licence-needs-its-source-and-notices-recorded
  (with-directory (dir)
    (let* ((policy (%policy dir))
           (table (lic:read-component-table
                   (%write dir "t.sexp"
                           (%table-text (%component "noted" "1" "LicenseRef-LLGPL" nil t)
                                        (%component "bare" "1" "LicenseRef-LLGPL")
                                        (%component "either" "1" "MIT OR LicenseRef-LLGPL")))))
           (sbom (%write dir "s.json" (%sbom-text '(nil "noted" "1" "LLGPL") '(nil "bare" "1" "LLGPL")
                                                  '(nil "either" "1" nil))))
           (v (lic:check-components sbom table policy)))
      (is (= 1 (length v)) "~S" (%rules v))
      (is (equal "component bare 1" (lic:violation-subject (first v))))
      (is (%mentions-p v ":source")))))

(test an-exception-covers-only-its-own-component-release-and-licence
  (with-directory (dir)
    (let* ((policy (%policy dir))
           (table (lic:read-component-table
                   (%write dir "t.sexp"
                           (%table-text (%component "odd" "1" "WTFPL")
                                        (%component "other" "1" "WTFPL")))))
           (pass (%write dir "p.json" (%sbom-text '(nil "odd" "1" nil))))
           (fail (%write dir "f.json" (%sbom-text '(nil "other" "1" nil)))))
      (is (null (lic:check-components pass table policy)) "the named component at its release")
      (is (%mentions-p (lic:check-components fail table policy) "WTFPL")
          "another component under the same licence")
      (let ((later (lic:read-component-table (%write dir "t2.sexp" (%table-text (%component "odd" "2" "WTFPL"))))))
        (is (%mentions-p (lic:check-components (%write dir "l.json" (%sbom-text '(nil "odd" "2" nil)))
                                               later policy)
                         "WTFPL")
            "the same component at another release")))))
