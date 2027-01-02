;;;; check-licences.lisp --- the licence and model-origin check of the offline service (#1464)
;;;;
;;;;   sbcl --script scripts/check-licences.lisp --policy POLICY
;;;;        [--sbom SBOM --components TABLE] [--manifest MANIFEST] [--image-models LIST]
;;;;        [--programs FILE ...]
;;;;
;;;; POLICY is the rules file, deploy/praxeon-service/licence-policy.sexp in this tree. Each other
;;;; option adds one check; at least one is required:
;;;;   --sbom SBOM --components TABLE  every library component in SBOM, a CycloneDX bill of materials
;;;;                                   from `cons sbom`, against TABLE, the reviewed licence table;
;;;;   --manifest MANIFEST             every model in MANIFEST, a model manifest (#1458), against its
;;;;                                   origin record;
;;;;   --image-models LIST             every model in LIST, the models an image carries for other programs,
;;;;                                   such as deploy/tika/models.sexp, against its origin record;
;;;;   --programs FILE ...             each FILE, such as a Dockerfile, for a program the policy
;;;;                                   excludes. Every argument after --programs is a file.
;;;; praxeon/docs/licence-policy.md gives the rules and the forms of these files; the check itself is
;;;; the system praxeon/licences.
;;;;
;;;; Prints one FAIL line per violation, naming what breaks the policy and the rule. Exit 0 when
;;;; nothing does, 1 when something does, 2 on a usage error or a file that cannot be read in the
;;;; form the check needs.

(require :asdf)
(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))
(funcall (read-from-string "ql:quickload") '(:praxeon/licences) :silent t)

(defun fail-usage (control &rest args)
  (format *error-output* "~&check-licences: ~?~%" control args)
  (uiop:quit 2))

(defun option (args name)
  (let ((tail (member name args :test #'string=)))
    (when tail
      (unless (and (second tail) (not (eql 0 (search "--" (second tail)))))
        (fail-usage "~A needs a value" name))
      (second tail))))

(let* ((args (uiop:command-line-arguments))
       (programs-tail (member "--programs" args :test #'string=))
       (options (ldiff args programs-tail))
       (policy-path (option options "--policy"))
       (sbom (option options "--sbom"))
       (table (option options "--components"))
       (manifest (option options "--manifest"))
       (image-models (option options "--image-models"))
       (programs (rest programs-tail)))
  (let ((known '("--policy" "--sbom" "--components" "--manifest" "--image-models")))
    (loop for (arg value) on options by #'cddr
          unless (member arg known :test #'string=)
            do (fail-usage "unknown argument ~S" arg)))
  (unless policy-path (fail-usage "--policy is required"))
  (when (and programs-tail (null programs)) (fail-usage "--programs needs at least one file"))
  (unless (eq (null sbom) (null table)) (fail-usage "--sbom and --components go together"))
  (unless (or sbom manifest image-models programs)
    (fail-usage "give at least one of --sbom with --components, --manifest, --image-models, or --programs"))
  (handler-case
      (let* ((policy (praxeon/licences:read-licence-policy policy-path))
             (violations
               (append (when sbom
                         (praxeon/licences:check-components
                          sbom (praxeon/licences:read-component-table table) policy))
                       (when manifest (praxeon/licences:check-models manifest policy))
                       (when image-models (praxeon/licences:check-image-models image-models policy))
                       (when programs (praxeon/licences:check-programs programs policy))))
             (count (praxeon/licences:report-violations violations)))
        (format t "~&check-licences: ~:[~D violation~:P~;~*no violations~] (~{~A~^, ~})~%"
                (zerop count) count
                (remove nil (list (and sbom (format nil "components in ~A" sbom))
                                  (and manifest (format nil "models in ~A" manifest))
                                  (and image-models (format nil "models in ~A" image-models))
                                  (and programs (format nil "~D program file~:P" (length programs))))))
        (uiop:quit (if (zerop count) 0 1)))
    (error (c)
      (format *error-output* "~&check-licences: ~A~%" c)
      (uiop:quit 2))))
