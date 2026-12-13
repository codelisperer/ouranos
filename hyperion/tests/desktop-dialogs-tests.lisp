;;;; desktop-dialogs-tests.lisp --- the dialog call a page renders, checked as hyperion-view checks it (#986).
;;;;
;;;; These build the JSON and the onclick a page carries and never start hyperion-view. The checks
;;;; hyperion-view makes on the same request are in hyperion/view/tests.

(in-package #:hyperion/tests)

(def-suite desktop-dialogs :description "hyperion/desktop: the native dialogs' request (#986)." :in hyperion)
(in-suite desktop-dialogs)

(test dialog-request-json-writes-what-hyperion-view-reads
  (is (equal "{\"kind\":\"open\"}" (hyperion/desktop:dialog-request-json)))
  ;; A folder this OS accepts: a drive path on Windows and Linux, an absolute path on macOS (#1423).
  (is (equal #-darwin "{\"kind\":\"save\",\"title\":\"Save as\",\"folder\":\"C:\\\\Users\",\"name\":\"a.txt\",\"filters\":[[\"Text\",\"*.txt;*.md\"],[\"All files\",\"*\"]]}"
             #+darwin "{\"kind\":\"save\",\"title\":\"Save as\",\"folder\":\"/Users\",\"name\":\"a.txt\",\"filters\":[[\"Text\",\"*.txt;*.md\"],[\"All files\",\"*\"]]}"
             (hyperion/desktop:dialog-request-json
              :kind :save :title "Save as" :folder #-darwin "C:\\Users" #+darwin "/Users" :name "a.txt"
              :filters '(("Text" "*.txt" "*.md") ("All files" "*")))))
  (is (equal "{\"kind\":\"open-many\"}" (hyperion/desktop:dialog-request-json :kind :open-many)))
  (is (equal "{\"kind\":\"folder\"}" (hyperion/desktop:dialog-request-json :kind :folder))))

(test dialog-request-json-escapes-so-it-can-sit-in-an-attribute-or-a-script
  (is (equal "{\"kind\":\"open\",\"title\":\"a\\\"b\\\\c\\u003c/script\\u003e\\u0026\\u0027\"}"
             (hyperion/desktop:dialog-request-json :title "a\"b\\c</script>&'")))
  (is (equal (format nil "{\"kind\":\"open\",\"title\":\"caf~C\"}" (code-char #xe9))
             (hyperion/desktop:dialog-request-json :title (format nil "caf~C" (code-char #xe9))))
      "a character past ASCII is written as itself, which hyperion-view reads as UTF-8"))

(test dialog-request-json-refuses-what-hyperion-view-would-refuse
  "Each refusal is a DIALOG-REQUEST-REFUSED whose REASON is the reason hyperion-view gives for the
same request (the hub's review of #999)."
  (flet ((refused (reason &rest request)
           (is (eq reason (handler-case (progn (apply #'hyperion/desktop:dialog-request-json request)
                                               :accepted)
                            (hyperion/desktop:dialog-request-refused (c)
                              (hyperion/desktop:dialog-request-refused-reason c))))
               "~S" request)))
    (refused :kind :kind :delete)
    (refused :kind :kind "open")
    (refused :title :title (format nil "a~Cb" #\Tab))
    (refused :title :title (format nil "a~Cb" (code-char 127)))
    (refused :title :title (make-string 201 :initial-element #\a))
    (refused :title :title (make-string 101 :initial-element (code-char #xe9)))   ; 202 bytes
    (refused :title :title 12)
    (refused :folder :folder (concatenate 'string #-darwin "C:\\" #+darwin "/" (make-string #-darwin 4094 #+darwin 4096 :initial-element #\a)))   ; 4097 bytes
    ;; Refused on every OS: a network path in each of its forms, a relative path, an empty one.
    (dolist (folder '("\\\\server\\share" "//server/share" "file://host/share"
                      "\\??\\UNC\\h\\s" "\\\\?\\C:\\x" "Users\\me" "C:" "C:x" "1:\\x" ""))
      (refused :folder :folder folder))
    ;; On Windows and Linux only a local drive path. On macOS an absolute path, written plainly,
    ;; and not where a path names the server the automounter mounts (#1423).
    (dolist (folder #-darwin '("/\\server" "FILE:///C:/x" "/home/me")
                    #+darwin (list "C:\\Users" "c:/data" "/net/host" "/NET/host/x"
                                   "/Network/Servers/h" "/System/Volumes/Data/net/h"
                                   "/system/volumes/data/network"
                                   "/Users//me" "/Users/./me" "/Users/../net/h" "~/Documents"
                                   ;; APFS folds these onto ASCII: KELVIN SIGN is k, the
                                   ;; ligature st is st, LONG S is s.
                                   (format nil "/Networ~C/Servers/h" (code-char #x212A))
                                   (format nil "/Sy~Cem/Volumes/Data/net/h" (code-char #xFB06))
                                   (format nil "/System/Volume~C/Data/net/h" (code-char #x17F))))
      (refused :folder :folder folder))
    (refused :pattern :filters (list (list "Odd" (format nil "*.~C" (code-char #x212A)))))   ; KELVIN SIGN
    (refused :name :kind :open :name "a.txt")
    (refused :name :kind :save :name "dir/a.txt")
    (refused :name :kind :save :name "dir\\a.txt")
    (refused :filters :kind :folder :filters '(("All" "*")))
    (refused :filters :filters "*.txt")
    (refused :filters :filters '("*.txt"))
    (refused :filters :filters (loop repeat 33 collect '("All" "*")))
    (refused :filter-label :filters '(("" "*")))
    (refused :filter-label :filters '((nil "*")))
    (refused :filter-patterns :filters '(("All")))
    (refused :filter-patterns :filters (list (cons "Many" (loop for i below 33 collect (format nil "*.e~D" i)))))
    (dolist (pattern '("*." "a.txt" "*.t t" "*.*" "*.12345678901234567"))
      (refused :pattern :filters (list (list "Odd" pattern)))))
  #-darwin
  (progn
    (is (stringp (hyperion/desktop:dialog-request-json :folder "C:\\Users\\me" :filters '(("K" "*.K")))))
    (is (stringp (hyperion/desktop:dialog-request-json :folder "c:/data")) "a drive path with a slash"))
  #+darwin
  (progn
    (is (stringp (hyperion/desktop:dialog-request-json :folder "/Users/me/" :filters '(("K" "*.K"))))
        "an absolute path, with a trailing slash")
    (is (stringp (hyperion/desktop:dialog-request-json
                  :folder (format nil "/Users/Jos~C" (code-char #xE9))))
        "a name that is not ASCII below the first component")
    (is (stringp (hyperion/desktop:dialog-request-json :folder "/Volumes/USB/network"))
        "a component named network that is not the first"))
  (is (stringp (hyperion/desktop:dialog-request-json
                :folder (concatenate 'string #-darwin "C:\\" #+darwin "/" (make-string #-darwin 4093 #+darwin 4095 :initial-element #\a))))
      "a folder of 4096 bytes")
  (is (stringp (hyperion/desktop:dialog-request-json
                :kind :save :name "a.txt" :title (make-string 200 :initial-element #\a)
                :filters (list (cons "Many" (loop for i below 32 collect (format nil "*.e~D" i))))))
      "and takes what is at each limit"))

(test dialog-onclick-shows-the-dialog-and-posts-the-choice
  (let ((js (hyperion/desktop:dialog-onclick "/import" :kind :open
                                             :filters '(("Databases" "*.accdb")))))
    (is (search "window.hyperionDialog({\"kind\":\"open\",\"filters\":[[\"Databases\",\"*.accdb\"]]})" js) "~A" js)
    (is (search "htmx.ajax('POST',\"/import\",{target:el," js) "~A" js)
    ;; Inside .then(function(r){...}), `this' is the window, so the button is taken first.
    (is (eql 0 (search "var el=this;" js)) "the button is taken before anything else: ~A" js)
    (is (null (search "target:this" js)) "and `this' is not used inside the promise: ~A" js)
    (is (search "{path:r.path}" js) "a single choice is posted as the field path: ~A" js)
    (is (search "{paths:JSON.stringify(r.paths)}" js) "several as the field paths: ~A" js)
    (is (search "if(window.hyperionDialog)" js) "and with no dialog it does nothing: ~A" js))
  (is (search "target:\"#result\""
              (hyperion/desktop:dialog-onclick "/import" :target "#result"))
      "a selector TARGET is a JSON string")
  (is (search "\"/a\\u0027b\""
              (hyperion/desktop:dialog-onclick "/a'b"))
      "the route is escaped too")
  (signals error (hyperion/desktop:dialog-onclick "/import" :kind :folder :filters '(("All" "*")))
    "a bad request is refused where the page is built"))

(test the-launcher-is-asked-for-dialogs-only-when-run-app-wants-them
  ;; Only where the view shows a dialog: an older view elsewhere would exit 2 on the option
  ;; (the hub's review of #999).
  (is (equal #+(or win32 darwin) '("--dialogs") #-(or win32 darwin) nil (hyperion/desktop::%dialog-arguments t)))
  (is (null (hyperion/desktop::%dialog-arguments nil)))
  (is (eq #+(or win32 darwin) t #-(or win32 darwin) nil (hyperion/desktop::%dialog-platform-p))
      "Windows (#986) and macOS (#1423) show a dialog; Linux answers unavailable")
  (is-false (hyperion/desktop:dialogs-available-p) "with no window running, the page has no dialog"))
