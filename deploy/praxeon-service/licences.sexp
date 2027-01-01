;;; The reviewed licence table of the Praxeon service image's Lisp components (#1464).
;;; One entry for each library component in the image's bill of materials, for its own release.
;;; Each licence was read from the file :licence-file names, in the Quicklisp release the
;;; component comes from, unless the entry says otherwise. A component that ships no licence file
;;; names where its licence was read instead. The check is praxeon/licences; the rules are in
;;; licence-policy.sexp beside this file.
(:component-table
 (:component :name "acclimation" :release "20241012-git" :spdx "BSD-2-Clause"
  :licence-file "acclimation-20241012-git/LICENSE.text"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "aion" :release "0.0.0" :spdx "MIT"
  :licence-file "LICENSE at the root of this tree"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "alexandria" :release "20241012-git" :spdx "LicenseRef-Public-Domain"
  :licence-file "alexandria-20241012-git/LICENCE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "array-utils" :release "20260101-git" :spdx "Zlib"
  :licence-file "array-utils-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "autoload" :release "20260101-git" :spdx "MIT"
  :licence-file "mgl-pax-20260101-git/COPYING (autoload ships in the mgl-pax release)"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "babel" :release "20260101-git" :spdx "MIT"
  :licence-file "babel-20260101-git/COPYRIGHT"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "bordeaux-threads" :release "v0.9.4" :spdx "MIT"
  :licence-file "bordeaux-threads-v0.9.4/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cffi" :release "20260101-git" :spdx "MIT"
  :licence-file "cffi-20260101-git/COPYRIGHT"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "chipz" :release "20230618-git" :spdx "BSD-3-Clause"
  :licence-file "chipz-20230618-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "chunga" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "chunga-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cl+ssl" :release "20260101-git" :spdx "MIT"
  :licence-file "cl+ssl-20260101-git/LICENSE (MIT-style since January 2007, as the file records)"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cl-base64" :release "20201016-git" :spdx "BSD-3-Clause"
  :licence-file "cl-base64-20201016-git/COPYING"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cl-cookie" :release "20241012-git" :spdx "BSD-2-Clause"
  :licence-file "cl-cookie-20241012-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cl-postgres" :release "20260101-git" :spdx "Zlib"
  :licence-file "postmodern-20260101-git/LICENSE (its other two licences are for files of postmodern, which is not loaded)"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "cl-ppcre" :release "20250622-git" :spdx "BSD-2-Clause"
  :licence-file "cl-ppcre-20250622-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cl-utilities" :release "1.2.4" :spdx "LicenseRef-Public-Domain"
  :licence-file "cl-utilities-1.2.4/README, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "closer-mop" :release "20260101-git" :spdx "MIT"
  :licence-file "closer-mop-20260101-git/LICENSE.md"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "coalton" :release "0.0.1" :spdx "MIT"
  :licence-file "LICENSE.txt in the Coalton checkout coalton.pin names"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "coalton-asdf" :release "0.0.1" :spdx "MIT"
  :licence-file "LICENSE.txt in the Coalton checkout coalton.pin names"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "coalton-compiler" :release "0.0.1" :spdx "MIT"
  :licence-file "LICENSE.txt in the Coalton checkout coalton.pin names"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "com.inuoe.jzon" :release "v1.1.4" :spdx "MIT"
  :licence-file "jzon-v1.1.4/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "concrete-syntax-tree" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "concrete-syntax-tree-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "cons" :release "0.0.0" :spdx "MIT"
  :licence-file "LICENSE at the root of this tree"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "dbd-postgres" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "cl-dbi-20260101-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "dbi" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "cl-dbi-20260101-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "dexador" :release "20260101-git" :spdx "MIT"
  :licence-file "dexador-20260101-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "documentation-utils" :release "20260101-git" :spdx "Zlib"
  :licence-file "documentation-utils-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "eclector" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "eclector-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "eclector-concrete-syntax-tree" :release "20260101-git" :spdx "BSD-2-Clause"
  :licence-file "eclector-20260101-git/LICENSE (it ships in the eclector release)"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "fast-http" :release "20241012-git" :spdx "MIT"
  :licence-file "fast-http-20241012-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "fast-io" :release "20221106-git" :spdx "MIT"
  :licence-file "fast-io-20221106-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "flexi-streams" :release "20241012-git" :spdx "BSD-2-Clause"
  :licence-file "flexi-streams-20241012-git/packages.lisp, the header of each source file; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "float-features" :release "20260101-git" :spdx "Zlib"
  :licence-file "float-features-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "global-vars" :release "20141106-git" :spdx "MIT"
  :licence-file "global-vars-20141106-git/global-vars.lisp, its header; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "hyperion" :release "0.0.0" :spdx "MIT"
  :licence-file "LICENSE at the root of this tree"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "idna" :release "20120107-git" :spdx "MIT"
  :licence-file "idna-20120107-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "ironclad" :release "v0.61" :spdx "BSD-3-Clause"
  :licence-file "ironclad-v0.61/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "local-time" :release "20260101-git" :spdx "MIT"
  :licence-file "local-time-20260101-git/COPYING"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "log4cl" :release "20230618-git" :spdx "Apache-2.0"
  :licence-file "log4cl-20230618-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "md5" :release "20210630-git" :spdx "LicenseRef-Public-Domain"
  :licence-file "md5-20210630-git/COPYING"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "mgl-pax-bootstrap" :release "20260101-git" :spdx "MIT"
  :licence-file "mgl-pax-20260101-git/COPYING"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "mgl-pax.asdf" :release "20260101-git" :spdx "MIT"
  :licence-file "mgl-pax-20260101-git/COPYING"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "mnemosyne" :release "0.0.0" :spdx "MIT"
  :licence-file "LICENSE at the root of this tree"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "named-readtables" :release "20260101-git" :spdx "BSD-3-Clause"
  :licence-file "named-readtables-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "plump" :release "20260101-git" :spdx "Zlib"
  :licence-file "plump-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "proc-parse" :release "20190813-git" :spdx "BSD-2-Clause"
  :licence-file "proc-parse-20190813-git/LICENSE.txt"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "quri" :release "20260101-git" :spdx "BSD-3-Clause"
  :licence-file "quri-20260101-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "smart-buffer" :release "20211020-git" :spdx "BSD-3-Clause"
  :licence-file "smart-buffer-20211020-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "split-sequence" :release "v2.0.1" :spdx "MIT"
  :licence-file "split-sequence-v2.0.1/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "static-vectors" :release "v1.9.3" :spdx "MIT"
  :licence-file "static-vectors-v1.9.3/LICENCE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "trivial-features" :release "20250622-git" :spdx "MIT"
  :licence-file "trivial-features-20250622-git/COPYRIGHT"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "trivial-garbage" :release "20231021-git" :spdx "LicenseRef-Public-Domain"
  :licence-file "trivial-garbage-20231021-git/trivial-garbage.lisp, its header, and README.md; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "trivial-gray-streams" :release "20241012-git" :spdx "MIT"
  :licence-file "trivial-gray-streams-20241012-git/COPYING"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "trivial-indent" :release "20260101-git" :spdx "Zlib"
  :licence-file "trivial-indent-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "trivial-mimes" :release "20260101-git" :spdx "Zlib"
  :licence-file "trivial-mimes-20260101-git/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "uax-15" :release "20241012-git" :spdx "MIT"
  :licence-file "uax-15-20241012-git/LICENSE"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "usocket" :release "0.8.9" :spdx "MIT"
  :licence-file "usocket-0.8.9/LICENSE"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "winhttp" :release "20241012-git" :spdx "MIT"
  :licence-file "winhttp-20241012-git/LICENSE (Windows only)"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "xsubseq" :release "20170830-git" :spdx "BSD-2-Clause"
  :licence-file "xsubseq-20170830-git/README.markdown, section License; no licence file ships"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 ;; SBCL's contribs. SBCL's COPYING (sbcl-2.6.11): its changes are in the public domain where that
 ;; is possible, under the FreeBSD licence where not. `cons sbom' describes a contrib in one of two
 ;; ways: as a system ASDF found in a directory, with no group and no version, or, when it is under
 ;; the running SBCL's own directory, with the group "sbcl-contrib" and SBCL's version. Both are
 ;; listed.
 (:component :name "sb-bsd-sockets" :release nil
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-bsd-sockets" :group "sbcl-contrib" :release "2.6.11"
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-cltl2" :release nil
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-cltl2" :group "sbcl-contrib" :release "2.6.11"
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-concurrency" :release nil
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "sb-concurrency" :group "sbcl-contrib" :release "2.6.11"
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Linux/WSL)" :read-on "2026-12-27")
 (:component :name "sb-posix" :release nil
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-posix" :group "sbcl-contrib" :release "2.6.11"
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-rotate-byte" :release nil
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22")
 (:component :name "sb-rotate-byte" :group "sbcl-contrib" :release "2.6.11"
  :spdx "LicenseRef-Public-Domain OR BSD-2-Clause"
  :licence-file "COPYING in SBCL's source at the tag sbcl-2.6.11"
  :read-by "Ouranos Claude (Windows)" :read-on "2026-12-22"))
