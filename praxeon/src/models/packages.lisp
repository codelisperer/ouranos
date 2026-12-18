;;;; packages.lisp --- praxeon/models: the model manifest, verified at startup (#1458).

(cl:defpackage #:praxeon/models
  (:use #:cl)
  (:local-nicknames (#:evp #:aion/evp)
                    (#:sexp #:aion/sexp)
                    (#:llm #:praxeon/llm)
                    (#:cnd #:praxeon/conditions)
                    (#:log #:aion/log))
  (:export #:read-model-manifest #:verify-model-manifest #:verify-model-manifest-from-env
           #:manifest-path #:manifest-directory #:manifest-models
           #:model-entry #:model-role #:model-path #:model-size #:model-sha256 #:model-source
           #:model-revision #:model-licence #:model-origin #:model-origin-record #:model-width
           #:model-id #:model-file
           #:model-manifest-invalid #:model-manifest-invalid-path #:model-manifest-invalid-entry
           #:model-manifest-invalid-field #:model-manifest-invalid-detail
           #:model-file-mismatch #:model-file-mismatch-file #:model-file-mismatch-field
           #:model-file-mismatch-expected #:model-file-mismatch-actual
           #:unlisted-model-file #:unlisted-model-file-file)
  (:documentation
   "The model manifest of an offline deployment, and the check made at startup (#1458).

Every model file the service may load is listed in a manifest, an s-expression file named by
PRAXEON_MODEL_MANIFEST, with its role, path, size and SHA-256, where it came from and under what
licence. VERIFY-MODEL-MANIFEST reads the manifest, refuses any file in the model directory that
it does not list, and checks each listed file's size and SHA-256. The SHA-256 is computed by the
system's OpenSSL (AION/EVP), because the check decides whether a file may be loaded (#1463). The
reason for the check: llama.cpp's GGUF parser has had repeated memory-safety advisories, so a
model file is trusted input, and only a reviewed one may be loaded.

After the check, each listed model id's digest is recorded with PRAXEON/LLM:SET-MODEL-FILE-DIGESTS,
and PRAXEON/RETRIEVAL:DERIVER-OF adds it to an embedding's deriver."))
