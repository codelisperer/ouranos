;;;; kit-tests.lisp --- hyperion/kit's components, read back from the markup they write (#981)
;;;;
;;;; The markup is parsed with Plump rather than searched as a string, so a test asks for an
;;;; element and its attributes, the way assistive technology reads them, and does not depend
;;;; on whether Spinneret quoted an attribute value.

(cl:defpackage #:hyperion/kit/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:page #:hyperion/kit/page)
                    (#:toggle #:hyperion/kit/toggle)
                    (#:dlg #:hyperion/kit/dialog)
                    (#:tb #:hyperion/kit/toolbar)
                    (#:panel #:hyperion/kit/panel)
                    (#:dock #:hyperion/kit/dock)
                    (#:pane #:hyperion/kit/pane)
                    (#:picker #:hyperion/kit/appearance)
                    (#:form #:hyperion/kit/form)
                    (#:app #:hyperion/appearance)
                    (#:http #:hyperion/http)
                    (#:csrf #:hyperion/csrf)
                    (#:list #:hyperion/list)
                    (#:spin #:spinneret))
  (:export #:run-tests))

(in-package #:hyperion/kit/tests)

(def-suite kit :description "hyperion/kit: roles, names and pressed state.")
(in-suite kit)

(defun run-tests ()
  "Run the kit suite; true when every check passes."
  (run! 'kit))

(defparameter *closes-p*
  '("address" "article" "aside" "div" "footer" "form" "h1" "h2" "h3" "h4" "h5" "h6"
    "header" "nav" "ol" "p" "section" "table" "ul")
  "Start tags that end an open <p>, from HTML5's rules for optional end tags.")

(defun %close-optional-tags (html)
  "HTML with the </li>, </option> and </p> end tags that Spinneret leaves out written back in,
by HTML5's rules: an <li> ends at the next <li> or at its list's end, an <option> at the next
<option> or at its select's end, and a <p> ends at a block start tag or at its parent's end. Plump does not apply these rules, and without them it
nests the next item inside the open one."
  (let ((stack '()) (out (make-string-output-stream)) (i 0))
    (labels ((close-to (pred)
               ;; Close open li/option/p elements above the first element satisfying PRED.
               (loop while (and stack (member (first stack) '("li" "option" "p") :test #'string=)
                                (not (funcall pred (first stack))))
                     do (format out "</~A>" (pop stack))))
             (name-of (tag start)
               (let ((end (position-if (lambda (c) (member c '(#\Space #\Newline #\> #\/)))
                                       tag :start start)))
                 (string-downcase (subseq tag start end)))))
      (loop for lt = (position #\< html :start i)
            while lt
            do (write-string html out :start i :end lt)
               (let* ((gt (position #\> html :start lt))
                      (tag (subseq html lt (1+ gt))))
                 (if (char= #\/ (char tag 1))
                     (let ((name (name-of tag 2)))
                       (close-to (lambda (open) (string= open name)))
                       (when (and stack (string= (first stack) name)) (pop stack)))
                     (let ((name (name-of tag 1)))
                       (cond ((string= name "li")
                              (close-to (lambda (open) (member open '("ol" "ul") :test #'string=)))
                              (when (and stack (string= (first stack) "li"))
                                (write-string "</li>" out) (pop stack)))
                             ((string= name "option")
                              (close-to (lambda (open) (string= open "select")))
                              (when (and stack (string= (first stack) "option"))
                                (write-string "</option>" out) (pop stack)))
                             ((member name *closes-p* :test #'string=)
                              (when (and stack (string= (first stack) "p"))
                                (write-string "</p>" out) (pop stack))))
                       (unless (member name '("br" "hr" "img" "input" "meta" "link")
                                       :test #'string=)
                         (push name stack))))
                 (write-string tag out)
                 (setf i (1+ gt))))
      (write-string html out :start i)
      (loop while stack do (let ((open (pop stack)))
                             (when (member open '("li" "p") :test #'string=)
                               (format out "</~A>" open))))
      (get-output-stream-string out))))

(defun %dom (thunk)
  "The Plump document for what THUNK writes into SPINNERET:*HTML*, with the optional end
tags written back in first."
  (plump:parse (%close-optional-tags (spin:with-html-string (funcall thunk)))))

(defun %all (node tag)
  (coerce (plump:get-elements-by-tag-name node tag) 'list))

(defun %one (node tag)
  "The only TAG element under NODE, or NIL when there is none or more than one."
  (let ((found (%all node tag)))
    (and (= 1 (length found)) (first found))))

(defun %attr (element name)
  (and element (plump:attribute element name)))

(defun %text (element)
  (and element (string-trim '(#\Space #\Newline #\Tab) (plump:text element))))

(test the-test-parser-closes-what-spinneret-leaves-open
  "The helper every other test reads through: an unclosed <li> ends at the next one or at
the list's end, an unclosed <option> at the next one or at the select's end, and an unclosed
<p> ends at a block or at its parent's end."
  (is (equal "<ol><li>a</li><li>b</li></ol>" (%close-optional-tags "<ol><li>a<li>b</ol>")))
  (is (equal "<select><option>a</option><option>b</option></select>"
             (%close-optional-tags "<select><option>a<option>b</select>")))
  (is (equal "<div><p>t</p><div>x</div><p>u <a href=/>l</a></p></div>"
             (%close-optional-tags "<div><p>t<div>x</div><p>u <a href=/>l</a></div>"))))

;;; --- breadcrumbs ----------------------------------------------------------------

(defun %crumbs (&rest args)
  (%dom (lambda ()
          (apply #'page:breadcrumbs '(("Home" . "/") ("Drafts" . "/drafts") ("Chapter one" . "/drafts/1"))
                 args))))

(test breadcrumbs-are-an-ordered-list-in-a-named-nav
  (let* ((dom (%crumbs))
         (nav (%one dom "nav")))
    (is (equal "Breadcrumb" (%attr nav "aria-label")))
    (is (not (null (%one nav "ol"))))
    (is (= 3 (length (%all nav "li"))))))

(test the-last-breadcrumb-is-the-current-page-and-not-a-link
  (let* ((dom (%crumbs))
         (items (%all dom "li"))
         (last (car (last items))))
    (is (null (%all last "a")))
    (is (equal "page" (%attr (%one last "span") "aria-current")))
    (is (equal "Chapter one" (%text last)))
    (is (= 1 (length (remove-if-not (lambda (e) (%attr e "aria-current")) (%all dom "span"))))
        "only the current page is marked")))

(test earlier-breadcrumbs-are-links-or-text
  (let* ((dom (%dom (lambda ()
                      (page:breadcrumbs '(("Home" . "/") ("Archive" . nil) ("Now" . "/now"))))))
         (items (%all dom "li")))
    (is (equal "/" (%attr (%one (first items) "a") "href")))
    (is (null (%all (second items) "a")) "an item with no href is text")
    (is (null (%attr (%one (second items) "span") "aria-current")))))

(test breadcrumbs-use-htmx-only-with-a-target
  (let ((plain (%one (first (%all (%crumbs) "li")) "a"))
        (hx (%one (first (%all (%crumbs :hx-target "#main") "li")) "a")))
    (is (null (%attr plain "hx-get")))
    (is (equal "/" (%attr hx "hx-get")))
    (is (equal "#main" (%attr hx "hx-target")))
    (is (equal "true" (%attr hx "hx-push-url")))))

;;; An href goes into the page only with http, https or no scheme at all (#1005's review).
(defparameter *unsafe-hrefs*
  (list "javascript:alert(1)" " JavaScript:alert(1)"
        (format nil "java~Cscript:alert(1)" #\Tab)
        (format nil "java~Cscript:alert(1)" #\Newline)
        "data:text/html,<b>x</b>" "vbscript:msgbox(1)")
  "Hrefs that must not become links, including the spellings a browser reads as javascript:.")

(test a-script-href-is-written-as-text-and-not-as-a-link
  (dolist (href *unsafe-hrefs*)
    (let* ((crumbs (%dom (lambda ()
                           (page:breadcrumbs (list (cons "Home" href) (cons "Now" "/now"))))))
           (empty (%dom (lambda ()
                          (page:empty-state "No drafts" :action-label "New draft"
                                                        :action-href href)))))
      (is (null (%all crumbs "a")) "breadcrumb ~S became a link" href)
      (is (equal "Home" (%text (first (%all crumbs "li")))))
      (is (null (%all empty "a")) "empty-state action ~S became a link" href)
      (is (equal "New draft" (%text (%one empty "span"))))
      (is (null (%attr (%one empty "span") "class"))
          "the text does not keep the button's class"))))

(test http-https-and-relative-hrefs-stay-links
  ;; //host is a link to another host with the page's own scheme, http or https, so it is as
  ;; safe as an https link written out.
  (dolist (href '("/drafts" "drafts?a=b:c" "#top" "https://example.com/x" "HTTP://example.com"
                  "//example.com/x"))
    (is (equal href (%attr (%one (%dom (lambda ()
                                         (page:breadcrumbs (list (cons "Home" href)
                                                                 (cons "Now" "/now")))))
                                 "a")
                           "href")))))

(test a-character-reference-in-an-href-stays-five-characters
  "javascript&#58; has no colon for the scheme check to find. It is safe only because
Spinneret writes the ampersand as &amp;, so the browser reads the href as those characters
and not as javascript:."
  (let ((html (spin:with-html-string
                (page:breadcrumbs '(("Home" . "javascript&#58;alert(1)") ("Now" . "/now"))))))
    (is-true (search "javascript&amp;#58;alert(1)" html))
    (is (null (search "javascript&#58;" html)))))

(test breadcrumbs-take-a-translated-label
  (is (equal "Fil d'Ariane" (%attr (%one (%crumbs :label "Fil d'Ariane") "nav") "aria-label"))))

;;; --- page header ----------------------------------------------------------------

(test the-page-header-has-one-h1-and-its-parts
  (let* ((dom (%dom (lambda ()
                      (page:page-header "Drafts"
                                        :subtitle "Everything not yet published"
                                        :breadcrumbs '(("Home" . "/") ("Drafts" . "/drafts"))
                                        :actions (lambda ()
                                                   (spin:with-html
                                                     (:button :class "button" "New draft")))))))
         (header (%one dom "header")))
    (is (equal "Drafts" (%text (%one header "h1"))))
    (is (equal "Everything not yet published" (%text (%one header "p"))))
    (is (equal "New draft" (%text (%one header "button"))))
    (is (equal "Breadcrumb" (%attr (%one header "nav") "aria-label")))))

(test the-page-header-leaves-out-what-it-is-not-given
  (let* ((dom (%dom (lambda () (page:page-header "Drafts"))))
         (header (%one dom "header")))
    (is (not (null (%one header "h1"))))
    (is (null (%all header "nav")))
    (is (null (%all header "p")))
    (is (null (%all header "button")))))

;;; --- empty state ----------------------------------------------------------------

(test the-empty-state-has-a-heading-a-line-and-one-action
  (let* ((dom (%dom (lambda ()
                      (page:empty-state "No drafts yet" :text "Start one to see it here."
                                        :action-label "New draft" :action-href "/drafts/new"))))
         (link (%one dom "a")))
    (is (equal "No drafts yet" (%text (%one dom "h2"))))
    (is (equal "Start one to see it here." (%text (%one dom "p"))))
    (is (equal "/drafts/new" (%attr link "href")))
    (is (equal "New draft" (%text link)))
    (is (search "is-primary" (%attr link "class")))))

(test the-empty-state-heading-level-is-the-app-s-choice
  (is (not (null (%one (%dom (lambda () (page:empty-state "None" :heading-level 3))) "h3"))))
  (signals error (page:empty-state "None" :heading-level 7)))

(test the-empty-state-has-no-action-without-both-label-and-href
  (is (null (%all (%dom (lambda () (page:empty-state "None" :action-label "Add"))) "a")))
  (is (null (%all (%dom (lambda () (page:empty-state "None" :action-href "/add"))) "a"))))

;;; --- segmented control and toggle group ------------------------------------------

(defparameter *views*
  '(("list" "List" "/drafts?view=list")
    ("grid" "Grid" "/drafts?view=grid")
    ("board" "Board" "/drafts?view=board")))

(defun %pressed (dom)
  "The value of every button, with its aria-pressed, in order."
  (mapcar (lambda (b) (list (%attr b "data-value") (%attr b "aria-pressed")))
          (%all dom "button")))

(test a-segmented-control-is-a-named-group-of-buttons
  (let* ((dom (%dom (lambda () (toggle:segmented-control "View" *views* :selected "grid"))))
         (group (%one dom "div")))
    (is (equal "group" (%attr group "role")))
    (is (equal "View" (%attr group "aria-label")))
    (is (= 3 (length (%all group "button"))))
    (is (every (lambda (b) (equal "button" (%attr b "type"))) (%all group "button"))
        "type=button, so a press inside a form does not submit it")))

(test a-segmented-control-presses-exactly-the-selected-option
  (is (equal '(("list" "false") ("grid" "true") ("board" "false"))
             (%pressed (%dom (lambda ()
                               (toggle:segmented-control "View" *views* :selected "grid")))))))

(test a-segmented-control-refuses-a-selection-it-cannot-show
  (signals error (toggle:segmented-control "View" *views* :selected "table"))
  (signals error (toggle:segmented-control "View" *views*))
  (signals error (toggle:segmented-control "View" (cons '("grid" "Grid again" "/g") *views*)
                                           :selected "grid"))
  (signals error (toggle:segmented-control "View" '(("list" "List")) :selected "list"))
  (signals error (toggle:segmented-control "View" '(("list" "List" nil)) :selected "list")
    "an option without an href could not be pressed")
  (signals error (toggle:toggle-group "Show" '((:list "List" "/l")))))

(test no-button-has-a-tabindex-or-is-disabled
  "Nothing takes a button out of the tab order: no button has a tabindex or is disabled.
Enter and Space are the browser's own behaviour for a <button>, which this does not test."
  (let ((dom (%dom (lambda ()
                     (toggle:segmented-control "View" *views* :selected "list")
                     (toggle:toggle-group "Show" *views* :pressed '("grid"))))))
    (is (= 6 (length (%all dom "button"))))
    (is (notany (lambda (b) (%attr b "tabindex")) (%all dom "button")))
    (is (notany (lambda (b) (%attr b "disabled")) (%all dom "button")))))

(test a-button-loads-its-href-into-the-target
  (let* ((body (first (%all (%dom (lambda ()
                                    (toggle:segmented-control "View" *views* :selected "list")))
                            "button")))
         (list (first (%all (%dom (lambda ()
                                    (toggle:segmented-control "View" *views* :selected "list"
                                                              :hx-target "#drafts")))
                            "button"))))
    (is (equal "/drafts?view=list" (%attr body "hx-get")))
    (is (equal "body" (%attr body "hx-target")))
    (is (equal "innerHTML" (%attr body "hx-swap")))
    (is (equal "true" (%attr body "hx-push-url")))
    (is (equal "#drafts" (%attr list "hx-target")))
    (is (equal "outerHTML" (%attr list "hx-swap")))))

(test a-toggle-group-presses-each-option-independently
  (let ((dom (%dom (lambda () (toggle:toggle-group "Show" *views* :pressed '("list" "board"))))))
    (is (equal "group" (%attr (%one dom "div") "role")))
    (is (equal "Show" (%attr (%one dom "div") "aria-label")))
    (is (equal '(("list" "true") ("grid" "false") ("board" "true")) (%pressed dom))))
  (is (equal '(("list" "false") ("grid" "false") ("board" "false"))
             (%pressed (%dom (lambda () (toggle:toggle-group "Show" *views*)))))
      "none pressed is allowed"))


;;; --- escaping -------------------------------------------------------------------

(defparameter *hostile* "<script>alert(1)</script>\" onmouseover=\"x"
  "Text that would add an element, or end an attribute and add another, if it were not
escaped.")

(defun %shown (element)
  "ELEMENT's text as a browser shows it: each run of whitespace is one space. Spinneret
breaks a long text onto a new line, which renders as a space."
  (let ((text (%text element)))
    (and text
         (with-output-to-string (out)
           (loop with gap = nil
                 for c across text
                 do (if (member c '(#\Space #\Newline #\Tab #\Return))
                        (setf gap t)
                        (progn (when gap (write-char #\Space out) (setf gap nil))
                               (write-char c out))))))))

(test text-and-attributes-are-escaped
  "A title, a label and an attribute value come back from the parsed page exactly as given,
and add no element and no attribute."
  (let ((dom (%dom (lambda ()
                     (page:page-header *hostile* :subtitle *hostile*
                                                 :breadcrumbs (list (cons *hostile* "/a")
                                                                    (cons "Now" "/now")))
                     (toggle:segmented-control *hostile*
                                               (list (list "list" *hostile* "/l?q=\"x"))
                                               :selected "list")))))
    (is (null (%all dom "script")))
    (is (equal *hostile* (%shown (%one dom "h1"))) "the title")
    (is (equal *hostile* (%shown (%one dom "p"))) "the subtitle")
    (is (equal *hostile* (%shown (%one dom "a"))) "a breadcrumb's label")
    (is (equal *hostile* (%shown (%one dom "button"))) "an option's label")
    (is (equal *hostile* (%attr (find "group" (%all dom "div")
                                      :key (lambda (d) (%attr d "role")) :test #'equal)
                                "aria-label"))
        "an attribute")
    (is (equal "/l?q=\"x" (%attr (%one dom "button") "hx-get")) "a quote in an href")
    (is (notany (lambda (e) (%attr e "onmouseover"))
                (append (%all dom "a") (%all dom "button") (%all dom "div") (%all dom "h1"))))))

;;; --- dialogs, the confirm and the undo notice ----------------------------------
;;;
;;; What these components do in a browser (focus, Escape, closing on success) is checked by
;;; kit-browser-tests in hyperion/assets/tests. These check the markup that behaviour reads.

(defun %by-id (dom id)
  (plump:get-element-by-id dom id))

(test a-dialog-is-named-by-its-title-and-has-a-named-close-button
  (let* ((dom (%dom (lambda () (dlg:dialog "create" "New draft" :close-label "Fermer"))))
         (d (%one dom "dialog"))
         (close (%one dom "button")))
    (is (equal "create" (%attr d "id")))
    (is (null (%attr d "open")) "a dialog is written closed")
    (is (equal "create-title" (%attr d "aria-labelledby")))
    (is (equal "New draft" (%text (%by-id dom "create-title"))))
    (is (equal "button" (%attr close "type")) "the close button never submits a form")
    (is (equal "Fermer" (%attr close "aria-label")))
    (is (%attr close "data-hy-dialog-close"))
    (is (%by-id dom "create-body") "the body has the id an opener loads into")))

(test a-dialog-writes-the-body-it-is-given
  (let ((dom (%dom (lambda ()
                     (dlg:dialog "create" "New draft"
                                 :body (lambda () (spin:with-html (:input :id "name"))))))))
    (is (eq (%by-id dom "create-body") (plump:parent (%by-id dom "name"))))))

(test an-opener-names-its-dialog-and-loads-only-with-an-href
  (let ((plain (%one (%dom (lambda () (dlg:dialog-opener "create" "New draft"))) "button"))
        (loads (%one (%dom (lambda () (dlg:dialog-opener "create" "New draft" :href "/new")))
                     "button")))
    (is (equal "dialog" (%attr plain "aria-haspopup")))
    (is (equal "create" (%attr plain "aria-controls")))
    (is (equal "create" (%attr plain "data-hy-dialog-open")))
    (is (equal "button" (%attr plain "type")))
    (is (equal "New draft" (%text plain)))
    (is (null (%attr plain "hx-get")) "no href, no request")
    (is (equal "/new" (%attr loads "hx-get")))
    (is (equal "#create-body" (%attr loads "hx-target")))
    (is (equal "innerHTML" (%attr loads "hx-swap")))))

(defun %confirm (&rest args)
  (%dom (lambda ()
          (apply #'dlg:confirm-dialog "confirm" "Delete 3 drafts?" "They go to the trash."
                 (append args '(:action-href "/drafts/delete" :action-label "Delete 3 drafts"))))))

(test the-confirm-puts-cancel-first-with-focus-and-the-named-action-last
  (let* ((dom (%confirm))
         (form (%one dom "form"))
         (buttons (%all form "button"))
         (cancel (first buttons))
         (action (car (last buttons))))
    (is (= 2 (length buttons)))
    (is (equal "confirm-cancel" (%attr cancel "id")))
    (is (equal "button" (%attr cancel "type")) "Cancel never submits")
    (is (%attr cancel "autofocus") "Cancel has the initial focus, so Enter cancels")
    (is (%attr cancel "data-hy-dialog-close"))
    (is (equal "confirm-action" (%attr action "id")))
    (is (equal "submit" (%attr action "type")))
    (is (equal "Delete 3 drafts" (%text action)))
    (is (search "is-danger" (%attr action "class")))
    (is (null (%attr action "autofocus")))
    (is (equal "They go to the trash." (%text (%one dom "p"))))))

(test the-confirm-posts-and-closes-on-success
  (let ((form (%one (%confirm) "form"))
        (targeted (%one (%confirm :hx-target "#drafts") "form"))
        (swapped (%one (%confirm :hx-target "#drafts" :hx-swap "innerHTML") "form")))
    (is (equal "/drafts/delete" (%attr form "hx-post")))
    (is (equal "/drafts/delete" (%attr form "action")) "the form still posts without htmx")
    (is (%attr form "data-hy-close-on-success"))
    (is (equal "find [type=submit]" (%attr form "hx-disabled-elt"))
        "the action is disabled while its request is in flight")
    (is (equal "none" (%attr form "hx-swap")) "with no target the response goes nowhere")
    (is (equal "#drafts" (%attr targeted "hx-target")))
    (is (equal "outerHTML" (%attr targeted "hx-swap")))
    (is (equal "innerHTML" (%attr swapped "hx-swap")))))

(test the-confirm-refuses-to-be-written-without-its-action
  (signals error (spin:with-html-string
                   (dlg:confirm-dialog "c" "Delete?" "Sure?" :action-href "/d")))
  (signals error (spin:with-html-string
                   (dlg:confirm-dialog "c" "Delete?" "Sure?" :action-label "Delete"))))

(test the-confirm-refuses-an-action-with-a-script-scheme
  "The confirm's action is a form's action, which a browser without htmx submits to, so an
unsafe one is refused rather than written. A safe one is written as given."
  (dolist (href *unsafe-hrefs*)
    (signals error (spin:with-html-string
                     (dlg:confirm-dialog "c" "Delete?" "Sure?" :action-href href
                                                               :action-label "Delete"))
      "the confirm was written with action ~S" href))
  (dolist (href '("/drafts/delete" "https://example.com/d"))
    (let ((form (%one (%dom (lambda ()
                              (dlg:confirm-dialog "c" "Delete?" "Sure?" :action-href href
                                                                        :action-label "Delete")))
                      "form")))
      (is (equal href (%attr form "action")))
      (is (equal href (%attr form "hx-post"))))))

(test the-notice-region-is-a-polite-status-region-that-starts-empty
  (let ((region (%one (%dom (lambda () (dlg:notice-region))) "div")))
    (is (equal dlg:*notice-region-id* (%attr region "id")))
    (is (equal "status" (%attr region "role")))
    (is (equal "polite" (%attr region "aria-live")))
    (is (zerop (length (plump:children region))))))

(test an-undo-notice-has-its-text-an-undo-and-a-named-dismiss
  (let* ((dom (%dom (lambda () (dlg:undo-notice "Moved to trash" :undo-href "/undo"
                                                                  :dismiss-label "Fermer"))))
         (notice (find-if (lambda (d) (%attr d "data-hy-notice")) (%all dom "div")))
         (buttons (%all notice "button")))
    (is (search "Moved to trash" (%text notice)))
    (is (= 2 (length buttons)))
    (is (equal "/undo" (%attr (first buttons) "hx-post")))
    (is (equal "closest [data-hy-notice]" (%attr (first buttons) "hx-target")))
    (is (equal "outerHTML" (%attr (first buttons) "hx-swap")))
    (is (equal "Undo" (%text (first buttons))))
    (is (equal "Fermer" (%attr (second buttons) "aria-label")))
    (is (%attr (second buttons) "data-hy-dismiss")))
  (is (= 1 (length (%all (%dom (lambda () (dlg:undo-notice "Saved"))) "button")))
      "no undo href, only the dismiss button"))

(defun %children (node)
  (coerce (plump:child-elements node) 'list))

(test an-out-of-band-undo-notice-is-appended-to-its-region
  (let* ((dom (%dom (lambda () (dlg:undo-notice "Moved" :undo-href "/u" :oob t :region "n2"))))
         (wrapper (first (%children dom))))
    (is (equal "beforeend:#n2" (%attr wrapper "hx-swap-oob")))
    (is (= 1 (length (%children wrapper))))
    (is (%attr (first (%children wrapper)) "data-hy-notice")
        "the notice is the wrapper's one child, which is what beforeend appends"))
  (is (null (%attr (first (%children (%dom (lambda () (dlg:undo-notice "Moved")))))
                   "hx-swap-oob"))))

(test the-dialog-script-is-guarded-and-listens-for-htmx
  "The compiled script sets a window flag before installing its listeners, so a page can
include it twice, and listens for the two htmx events the opener and the confirm need. What
the listeners do is checked in a browser by kit-browser-tests."
  (let ((js (dlg:dialog-js)))
    (is (search "hyKitDialogs" js) "guarded so a page can include it twice")
    (is (search "showModal" js))
    (is (search "htmx:afterSettle" js))
    (is (search "htmx:afterRequest" js))))
;;; --- the list toolbar -------------------------------------------------------------

(defparameter *drafts*
  (list:make-list-spec :id "drafts"
                       :sorts '((:title :column :title) (:updated :column :updated_at :direction :desc))
                       :tiebreak :id
                       :filters '((:q :text t) (:status :values ("draft" "sent"))
                                  (:where :values ("active" "trash")))
                       :page-sizes '(25 50) :hx-target "#drafts"))

(defun %drafts (query)
  (list:read-list-state *drafts* (list :query-string query)))

(defun %toolbar (query &rest args)
  (%dom (lambda ()
          (apply #'tb:list-toolbar (%drafts query)
                 (or args '(:search :q :filters ((:status "Status" (("draft" . "Draft"))))
                            :sorts ((:title "Title") (:updated "Updated")) :trash :where))))))

(defun %fields (dom)
  "The (name . value) of every hidden field in DOM, in order."
  (loop for i in (%all dom "input")
        when (equal "hidden" (%attr i "type"))
          collect (cons (%attr i "name") (%attr i "value"))))

(test the-toolbar-is-a-named-search-form-that-works-without-script
  (let* ((dom (%toolbar "q=memo"))
         (form (%one dom "form")))
    (is (equal "search" (%attr form "role")))
    (is (equal "List controls" (%attr form "aria-label")))
    (is (equal "get" (%attr form "method")) "submitting it loads the page with its fields")
    (is (null (%attr form "action")) "to the page it is on")
    (is (equal "submit" (%attr (car (last (%all form "button"))) "type")))))

(test the-toolbar-carries-the-rest-of-the-list-and-starts-on-page-one
  (is (equal '(("tab" . "2") ("size" . "50") ("dir" . "asc"))
             (%fields (%toolbar "tab=2&page=3&size=50&sort=updated&dir=asc&q=memo&status=sent")))
      "page, and the fields the toolbar shows, are not hidden fields")
  (is (%attr (find "dir" (%all (%toolbar "sort=updated&dir=asc") "input")
                   :key (lambda (i) (%attr i "name")) :test #'equal)
             "data-hy-dir")
      "the direction is marked for the script that drops it on a new sort key"))

(test the-search-field-shows-the-current-search-and-is-marked-to-be-kept-by-htmx
  (let ((search (find "search" (%all (%toolbar "q=memo") "input")
                      :key (lambda (i) (%attr i "type")) :test #'equal)))
    (is (equal "q" (%attr search "name")))
    (is (equal "memo" (%attr search "value")))
    (is (equal "Search" (%attr search "aria-label")))
    (is (equal "hy-toolbar-search" (%attr search "id")) "htmx restores focus by id")
    (is (equal "Apply" (%text (car (last (%all (%one (%toolbar "q=memo") "form") "button")))))
        "the submit button's label is not the field's")
    (is (%attr search "hx-preserve"))))

(test a-filter-select-starts-with-all-and-marks-the-current-value
  (let* ((select (find "status" (%all (%toolbar "status=draft") "select")
                       :key (lambda (s) (%attr s "name")) :test #'equal))
         (options (%all select "option")))
    (is (equal '("" "draft" "sent") (mapcar (lambda (o) (%attr o "value")) options)))
    (is (equal '("All" "Draft" "sent") (mapcar #'%text options)) "labels, or the value itself")
    (is (equal '(nil t nil) (mapcar (lambda (o) (and (%attr o "selected") t)) options))))
  (is (%attr (first (%all (find "status" (%all (%toolbar "") "select")
                                :key (lambda (s) (%attr s "name")) :test #'equal)
                          "option"))
             "selected")
      "All is selected when the filter is not set"))

(test a-filter-select-shows-this-request-s-choices
  "A :values filter whose choices are a function of the request shows the choices for this
request, and the trash toggle's value is looked up the same way."
  (let* ((spec (list:make-list-spec
                :id "drafts" :tiebreak :id
                :filters (list (list :project :values (lambda (env) (getf env :projects)))
                               (list :where :values (lambda (env)
                                                      (declare (ignore env))
                                                      '("active" "trash"))))))
         (dom (%dom (lambda ()
                      (tb:list-toolbar (list:read-list-state
                                        spec (list :query-string "project=p2"
                                                   :projects '("p1" "p2")))
                                       :filters '((:project "Project")) :trash :where))))
         (options (%all (find "project" (%all dom "select")
                              :key (lambda (s) (%attr s "name")) :test #'equal)
                        "option")))
    (is (equal '("" "p1" "p2") (mapcar (lambda (o) (%attr o "value")) options)))
    (is (equal '(nil nil t) (mapcar (lambda (o) (and (%attr o "selected") t)) options)))
    (let ((trash (find "trash" (%all dom "button")
                       :key (lambda (b) (%attr b "data-value")) :test #'equal)))
      (is-true trash "the trash toggle was written from this request's choices")
      (is (equal "false" (%attr trash "aria-pressed"))))))

(test the-toolbar-signals-for-a-request-whose-choices-lack-the-trash-value
  "TRASH-VALUE has to be among the trash filter's choices for each request, so a :values function
that leaves it out for some requests makes LIST-TOOLBAR signal on those requests only."
  (let ((spec (list:make-list-spec
               :id "drafts" :tiebreak :id
               :filters (list (list :where :values (lambda (env) (getf env :wheres)))))))
    (flet ((writes (wheres)
             (spin:with-html-string
               (tb:list-toolbar (list:read-list-state spec (list :query-string "" :wheres wheres))
                                :trash :where))))
      (is (search "data-value=trash" (remove #\" (writes '("active" "trash"))))
          "a request whose choices have it")
      ;; The message is checked, so an error from somewhere else in the toolbar does not pass.
      (let ((message (handler-case (progn (writes '("active" "archived")) nil)
                       (error (e) (princ-to-string e)))))
        (is (and message (search "\"trash\" is not a value of filter :WHERE" message))
            "a request whose choices lack it: ~S" message)))))

(test the-sort-select-marks-the-current-key
  (let ((select (find "sort" (%all (%toolbar "sort=title") "select")
                      :key (lambda (s) (%attr s "name")) :test #'equal)))
    (is (%attr select "data-hy-sort"))
    (is (equal "title" (%attr select "data-hy-default")) "the key LIST-HREF leaves out")
    (is (equal '("title" "updated") (mapcar (lambda (o) (%attr o "value")) (%all select "option"))))
    (is (equal "title" (%attr (find-if (lambda (o) (%attr o "selected")) (%all select "option"))
                              "value")))))

(test the-trash-toggle-links-are-the-lists-own
  (let* ((state (%drafts "q=memo&where=trash"))
         (buttons (%all (%dom (lambda () (tb:list-toolbar state :trash :where))) "button"))
         (active (find "active" buttons :key (lambda (b) (%attr b "data-value")) :test #'equal))
         (trash (find "trash" buttons :key (lambda (b) (%attr b "data-value")) :test #'equal)))
    (is (equal (list:list-href state :filters '(:where nil)) (%attr active "hx-get")))
    (is (equal (list:list-href state :filters '(:where "trash")) (%attr trash "hx-get")))
    (is (equal "true" (%attr trash "aria-pressed")))
    (is (equal "false" (%attr active "aria-pressed")))
    (is (equal "#drafts" (%attr trash "hx-target")))))

(test the-toolbar-uses-htmx-only-with-a-target
  (let ((with (%one (%toolbar "") "form"))
        (without (%one (%dom (lambda ()
                               (tb:list-toolbar
                                (list:read-list-state
                                 (list:make-list-spec :id "x" :filters '((:q :text t)))
                                 '(:query-string ""))
                                :search :q)))
                       "form")))
    (is (equal "#drafts" (%attr with "hx-target")))
    (is (equal "true" (%attr with "hx-push-url")))
    (is (search "delay:300ms" (%attr with "hx-trigger")))
    (is (null (%attr without "hx-get")))
    (is (null (%attr without "hx-trigger")))))

(test the-toolbar-refuses-names-the-spec-does-not-have
  (flet ((writes (&rest args)
           (spin:with-html-string (apply #'tb:list-toolbar (%drafts "") args))))
    (signals error (writes :search :status) "a values filter as the search")
    (signals error (writes :filters '((:q "Q"))) "a text filter as a select")
    (signals error (writes :filters '((:nope "N"))))
    (signals error (writes :sorts '((:nope "N"))))
    (signals error (writes :trash :status) "a filter without the trash value")))

(test the-toolbar-script-is-guarded-and-rewrites-the-request
  "What the script does to a request is checked in a browser by kit-browser-tests."
  (let ((js (tb:toolbar-js)))
    (is (search "hyKitToolbar" js))
    (is (search "htmx:configRequest" js))
    (is (search "location.pathname" js))))

;;; --- rows and the properties panel ------------------------------------------------

(test a-selectable-row-is-chosen-by-its-button-and-by-a-click-on-the-row
  "The row is not a tab stop and has no role: the button in its first cell is the control a
keyboard reaches, and Enter and Space press it because it is a <button>. The row loads the same
panel on a click that did not come from a control inside it."
  (let* ((dom (%dom (lambda ()
                      (spin:with-html
                        (:table (:tr :attrs (panel:selectable-row 7 "/drafts/7/panel")
                                  (:td (panel:row-activator 7 "/drafts/7/panel" "Memo"))
                                  (:td (:button :type "button" "Star"))))))))
         (row (%one dom "tr"))
         (open (%by-id dom "row-7-open")))
    (is (equal "row-7" (%attr row "id")))
    (is (null (%attr row "tabindex")) "the row is not a tab stop")
    (is (null (%attr row "role")))
    (is (equal "/drafts/7/panel" (%attr row "hx-get")))
    (is (equal "#hy-panel" (%attr row "hx-target")))
    (is (equal "hy-panel" (%attr row "aria-controls")))
    (is (null (%attr row "aria-current")))
    (let ((trigger (%attr row "hx-trigger")))
      (is (search "click[" trigger) "the row answers a click")
      (is (search "!target.closest('a, button, input, select, textarea" trigger)
          "a click from an inner link, button or field is not the row's: ~S" trigger)
      (is (null (search "keydown" trigger)) "keys are the button's"))
    (is-true open "the button is in the first cell")
    (is (equal "button" (plump:tag-name open)))
    (is (equal "button" (%attr open "type")))
    (is (equal "Memo" (%text open)))
    (is (equal "/drafts/7/panel" (%attr open "hx-get")))
    (is (equal "#hy-panel" (%attr open "hx-target")))
    (is (equal "hy-panel" (%attr open "aria-controls")))
    (is (%attr open "data-hy-row-activator"))))

(test the-selected-row-is-current
  (is (equal "true" (getf (panel:selectable-row 7 "/p" :selected t) :aria-current)))
  (is (equal "side" (getf (panel:selectable-row 7 "/p" :panel-id "side") :aria-controls))))

(test the-panel-region-is-a-named-empty-landmark
  (let ((region (%one (%dom (lambda () (panel:panel-region :label "Draft details"))) "section")))
    (is (equal panel:*panel-id* (%attr region "id")))
    (is (equal "Draft details" (%attr region "aria-label")))
    (is (zerop (length (plump:children region))))))

(test the-properties-panel-is-named-by-its-title-and-has-a-close-button
  (let* ((dom (%dom (lambda ()
                      (panel:properties-panel "Memo" :close-label "Fermer"
                                              :body (lambda () (spin:with-html (:p :id "b" "x")))))))
         (aside (%one dom "aside"))
         (close (%one dom "button")))
    (is (equal "hy-properties-title" (%attr aside "aria-labelledby")))
    (is (equal "Memo" (%text (%by-id dom "hy-properties-title"))))
    (is (equal "button" (%attr close "type")))
    (is (equal "Fermer" (%attr close "aria-label")))
    (is (%attr close "data-hy-panel-close"))
    (is (%by-id dom "b"))))

;;; The dock panel (#67).

(test the-dock-panel-is-a-named-region-that-loads-its-contents-from-a-route
  (let* ((dom (%dom (lambda () (dock:dock-panel "/chat/panel" "Assistant"))))
         (section (%one dom "section"))
         (loading (%one dom "p")))
    (is (equal "hy-dock" (%attr section "id")))
    (is (equal "Assistant" (%attr section "aria-label")))
    (is (equal "/chat/panel" (%attr section "hx-get")))
    (is (equal "load" (%attr section "hx-trigger")))
    (is (equal "innerHTML" (%attr section "hx-swap")))
    (is (null (%attr section "hidden")))
    (is (null (%attr section "style")) "the panel sets no size of its own")
    (is (equal "status" (%attr loading "role")))
    (is (equal "Loading…" (%text loading)))))

(test a-dock-panel-can-wait-until-it-is-opened-and-start-hidden
  (let* ((dom (%dom (lambda () (dock:dock-panel "/help" "Help" :id "help" :load :on-open
                                                               :hidden t
                                                               :loading-text "Chargement…"))))
         (section (%one dom "section")))
    (is (equal "help" (%attr section "id")))
    (is (equal "hy-dock-open once" (%attr section "hx-trigger")))
    (is-true (%attr section "hidden"))
    (is (equal "Chargement…" (%text (%one dom "p"))))))

(test the-dock-panel-refuses-what-it-cannot-write
  (signals error (%dom (lambda () (dock:dock-panel nil "Help"))))
  (signals error (%dom (lambda () (dock:dock-panel "/help" nil))))
  (signals error (%dom (lambda () (dock:dock-panel "/help" "Help" :load :later))))
  (signals error (%dom (lambda () (dock:dock-panel "javascript:alert(1)" "Help"))))
  (signals error (%dom (lambda () (dock:dock-panel "JavaScript:alert(1)" "Help"))))
  (signals error (%dom (lambda () (dock:dock-panel "data:text/html,<script>alert(1)</script>"
                                                   "Help"))))
  (finishes (%dom (lambda () (dock:dock-panel "https://chat.example.com/panel" "Help")))))

(test the-dock-launcher-controls-its-panel-and-says-whether-it-is-open
  (let ((closed (%one (%dom (lambda () (dock:dock-launcher "Chat" :dock-id "chat"))) "button"))
        (open (%one (%dom (lambda () (dock:dock-launcher "Chat" :open t))) "button")))
    (is (equal "button" (%attr closed "type")))
    (is (equal "chat" (%attr closed "aria-controls")))
    (is (equal "false" (%attr closed "aria-expanded")))
    (is-true (%attr closed "data-hy-dock-toggle"))
    (is (equal "Chat" (%text closed)))
    (is (equal "hy-dock" (%attr open "aria-controls")))
    (is (equal "true" (%attr open "aria-expanded")))))

(test the-compiled-dock-script-has-no-text-that-replaces-htmx-or-defines-a-module
  "A check of the script's text only. That a host page keeps its window.htmx is shown by
the-dock-panel-in-a-real-browser."
  (let ((js (remove #\Space (dock:dock-js))))
    (is (null (search "window.htmx=" js)))
    (is (null (search "define" js)))
    (is (null (search "<script" js)))))

;;; --- the appearance picker ----------------------------------------------------------

(defun %picker (appearance &rest args)
  (%dom (lambda () (apply #'picker:appearance-picker appearance "/appearance" args))))

(defun %groups (dom)
  "Each of the picker's groups as (ARIA-LABEL (NAME VALUE TEXT PRESSED) ...)."
  (mapcar (lambda (g)
            (cons (%attr g "aria-label")
                  (mapcar (lambda (b) (list (%attr b "name") (%attr b "value") (%text b)
                                            (%attr b "aria-pressed")))
                          (%all g "button"))))
          (remove-if-not (lambda (d) (equal "group" (%attr d "role"))) (%all dom "div"))))

(test the-appearance-picker-is-a-post-form-of-three-named-groups
  "Without script the form posts the one button pressed, so every button is a submit button
named after its setting, and the form has method post and an action. With htmx it posts the
same, swaps nothing, and disables the fieldset holding the buttons until the answer arrives."
  (let* ((dom (%picker (app:make-appearance) :id "ap"))
         (form (%one dom "form")))
    (is (equal "post" (%attr form "method")))
    (is (equal "/appearance" (%attr form "action")))
    (is (equal "/appearance" (%attr form "hx-post")))
    (is (equal "none" (%attr form "hx-swap")))
    (is (equal "ap" (%attr form "id")))
    (is (equal "Appearance" (%attr form "aria-label")))
    (is (equal '("Theme" "Contrast" "Look") (mapcar #'first (%groups dom))))
    (is (equal '((("theme" "system" "System") ("theme" "light" "Light") ("theme" "dark" "Dark"))
                 (("contrast" "system" "System") ("contrast" "normal" "Normal")
                  ("contrast" "high" "High"))
                 (("look" "flat" "Flat") ("look" "gradient" "Gradient")))
               (mapcar (lambda (g) (mapcar (lambda (b) (subseq b 0 3)) (rest g))) (%groups dom))))
    (is (every (lambda (b) (equal "submit" (%attr b "type"))) (%all dom "button")))
    (is (= 8 (length (%all (%one form "fieldset") "button")))
        "every button is in the one fieldset")
    (is (equal ".hy-appearance-fields" (%attr form "hx-disabled-elt"))
        "every picker's fieldset, and so every button, is disabled while a request is in flight
(#1138)")
    (is (equal "hy-appearance-fields" (%attr (%one form "fieldset") "class"))
        "the selector names the fieldset")))

(test the-appearance-picker-presses-the-current-setting-in-each-group
  "System for a theme or contrast that follows the system, and Flat for the default look."
  (flet ((pressed (appearance)
           (mapcar (lambda (g) (second (find "true" (rest g) :key #'fourth :test #'equal)))
                   (%groups (%picker appearance)))))
    (is (equal '("system" "system" "flat") (pressed (app:make-appearance))))
    (is (equal '("dark" "high" "gradient")
               (pressed (app:make-appearance :theme :dark :contrast :high :look :gradient))))
    (is (equal '("light" "system" "flat")
               (pressed (app:make-appearance :theme :light :look :flat))))
    (is (every (lambda (g) (= 1 (count "true" (rest g) :key #'fourth :test #'equal)))
               (%groups (%picker (app:make-appearance :theme :dark))))
        "exactly one button pressed in each group")))

(test the-appearance-picker-takes-its-text-from-the-labels-plist
  "A key the plist leaves out takes the default text."
  (let ((dom (%picker (app:make-appearance)
                      :labels '(:picker "Darstellung" :theme "Farbschema" :dark "Dunkel"))))
    (is (equal "Darstellung" (%attr (%one dom "form") "aria-label")))
    (is (equal '("Farbschema" "Contrast" "Look") (mapcar #'first (%groups dom))))
    (is (equal '("System" "Light" "Dunkel")
               (mapcar #'third (rest (first (%groups dom))))))))

(test the-appearance-picker-refuses-an-unsafe-action
  (signals error (picker:appearance-picker (app:make-appearance) "javascript:alert(1)"))
  (signals error (picker:appearance-picker (app:make-appearance) nil))
  (signals error (picker:appearance-picker (app:make-appearance) "/a" :labels '(:theme 3)))
  ;; A label is checked before anything is written, so a refused picker leaves no part of a
  ;; form behind, including for a label the picker writes last.
  (dolist (labels '((:theme 3) (:gradient 3) (:picker 3)))
    (let ((html (with-output-to-string (spin:*html*)
                  (ignore-errors
                   (picker:appearance-picker (app:make-appearance) "/a" :labels labels)))))
      (is (string= "" html) "a refused picker wrote ~S for the labels ~S" html labels)))
  (finishes (spin:with-html-string
              (picker:appearance-picker (app:make-appearance) "https://example.com/a"))))

(test the-appearance-picker-carries-the-csrf-token-outside-the-fieldset
  "The request's CSRF token reaches the picker's form as the hidden field, outside the
fieldset, so disabling the fieldset during a request does not stop it being posted."
  (let* ((dom (let ((csrf:*token-thunk* (lambda () "tok-981")))
                (%picker (app:make-appearance))))
         (form (%one dom "form"))
         (fields (remove-if-not (lambda (i) (equal csrf:*field-name* (%attr i "name")))
                                (%all form "input"))))
    (is (= 1 (length fields)) "the form has one token field: ~S" (length fields))
    (is (equal "tok-981" (%attr (first fields) "value")))
    (is (equal "hidden" (%attr (first fields) "type")))
    (is (null (%all (%one form "fieldset") "input")) "the token field is inside the fieldset")))

(defun %form (&rest pairs)
  "A urlencoded body of PAIRS, alternating names and values, as a browser posts it."
  (http:form-urlencode (loop for (k v) on pairs by #'cddr collect (cons k v))))

(test appearance-from-form-reads-the-one-setting-posted
  (is (equal '(:theme :dark) (picker:appearance-from-form (%form "theme" "dark"))))
  (is (equal '(:theme nil) (picker:appearance-from-form (%form "theme" "system"))))
  (is (equal '(:contrast :high) (picker:appearance-from-form (%form "contrast" "high"))))
  (is (equal '(:contrast nil) (picker:appearance-from-form (%form "contrast" "system"))))
  (is (equal '(:look :gradient) (picker:appearance-from-form (%form "look" "gradient"))))
  (is (equal '(:look nil) (picker:appearance-from-form (%form "look" "flat")))
      "flat is the default look, which is NIL")
  (is (equal '(:theme :light :look :gradient)
             (picker:appearance-from-form (%form "look" "gradient" "theme" "light")))
      "more than one setting is read in the fixed order")
  (is (equal '(:theme :dark)
             (picker:appearance-from-form (%form "_csrf" "t0k" "theme" "dark")))
      "fields with other names, such as a CSRF token, are ignored"))

(test appearance-from-form-refuses-anything-outside-the-closed-set
  "Every value is checked against hyperion/appearance's values, and a refused form returns NIL,
not a plist with the value left out, so nothing from it reaches the page."
  (dolist (body (list (%form "theme" "purple")
                      (%form "theme" "Dark")
                      (%form "theme" "dark ")
                      (%form "theme" "")
                      (%form "theme" "\"><script>alert(1)</script>")
                      (%form "look" "system")
                      (%form "contrast" "low")
                      (%form "theme" "dark" "contrast" "bogus")
                      (%form "theme" "dark" "theme" "light")
                      (%form "theme" "dark" "theme" "dark")
                      (%form "other" "dark")
                      ""
                      nil
                      "theme=%4"))
    (is (null (picker:appearance-from-form body)) "accepted ~S" body)))

(test merge-appearance-puts-the-change-over-the-old-settings
  (let ((old (app:make-appearance :theme :dark :contrast :high :look :gradient)))
    (flet ((settings (a)
             (list (app:appearance-theme a) (app:appearance-contrast a) (app:appearance-look a))))
      (is (equal '(:light :high :gradient)
                 (settings (picker:merge-appearance old '(:theme :light)))))
      (is (equal '(nil :high :gradient) (settings (picker:merge-appearance old '(:theme nil))))
          "NIL in the change means follow the system, not keep the old value")
      (is (equal '(:dark :high nil) (settings (picker:merge-appearance old '(:look nil)))))
      (is (equal '(:dark :high :gradient) (settings (picker:merge-appearance old '())))))))

(test the-appearance-response-sets-the-cookie-and-triggers-the-event
  "The headers persist the choice through the store and name every setting in the event's
detail, with null for one that follows the system."
  (let* ((store (app:make-cookie-appearance-store))
         (appearance (app:make-appearance :theme :dark :look :gradient))
         (headers (picker:appearance-response-headers store appearance))
         (detail (gethash "hy-appearance"
                          (com.inuoe.jzon:parse (getf headers :hx-trigger)))))
    (is (equal (getf (app:persist-appearance store appearance) :set-cookie)
               (getf headers :set-cookie)))
    (is (equal "dark" (gethash "theme" detail)))
    (is (eq 'null (gethash "contrast" detail)) "contrast follows the system: ~S"
        (gethash "contrast" detail))
    (is (equal "gradient" (gethash "look" detail)))
    (is (equal "hy-appearance" picker:*appearance-event*))))

(test the-apply-appearance-script-is-guarded-and-listens-for-the-event
  "What the listener does is checked in a browser by kit-browser-tests."
  (let ((js (picker:apply-appearance-js)))
    (is (search "hyKitAppearance" js) "guarded so a page can include it twice")
    (is (search "'hy-appearance'" js))
    (is (search "removeAttribute" js))
    (is (search "aria-pressed" js))))

;;; The pane that docks, floats and minimizes (#1544). What it does in a page is tested in a
;;; browser, in pane-browser-tests.

(defun %pane (&rest options)
  "The document for a pane with an empty body and OPTIONS."
  (%dom (lambda ()
          (apply #'pane:pane "help" "Help"
                 (append options (list :body (lambda () (spin:with-html (:div :id "contents")))))))))

(defun %pane-root (dom) (plump:get-element-by-id dom "help"))

(test the-pane-writes-what-the-app-saved-within-bounds
  (flet ((saved (&rest saved)
           (let ((root (%pane-root (%pane :saved saved))))
             (mapcar (lambda (name) (%attr root name))
                     '("data-posture" "data-reopen" "data-x" "data-y" "data-w" "data-h")))))
    (is (equal '("docked" "docked" nil nil "380" "520") (saved)))
    (is (equal '("floating" "floating" "10" "20" "400" "300")
               (saved :posture :floating :x 10 :y 20 :w 400 :h 300)))
    (is (equal '("minimized" "floating" nil nil "380" "520")
               (saved :posture "Minimized" :reopen "floating")))
    ;; The launcher never returns to :MINIMIZED.
    (is (equal '("minimized" "docked" nil nil "380" "520")
               (saved :posture "minimized" :reopen "minimized")))
    ;; A settings file a person edited: out of range, the wrong type, a word that is no posture.
    (is (equal '("docked" "docked" "0" "0" "260" "10000")
               (saved :posture "sideways" :reopen 7 :x -1d300 :y -5 :w 1 :h (expt 10 40))))
    (is (equal '("docked" "docked" nil nil "380" "520")
               (saved :posture 12 :x "10 px" :y '(1) :w nil :h "\"><script>")))
    (is (equal '("docked" "docked" "11" "4" "380" "520") (saved :x 10.6 :y 7/2 :w #c(1 2))))
    (is (equal '("docked" "docked" "120" "3" "400" "520")
               (saved :x "120" :y " 3.9 " :w "400" :h "1e3")))
    (is (equal '("docked" "docked" nil nil "380" "520") (saved :x))))
  ;; What is not a plist at all.
  (dolist (saved (list "floating" 7 '(:x . 1)))
    (is (equal "docked" (%attr (%pane-root (%pane :saved saved)) "data-posture"))))
  ;; A posture the app no longer offers is not used.
  (is (equal "docked" (%attr (%pane-root (%pane :postures '(:docked) :saved '(:posture :floating)))
                             "data-posture"))))

(test the-pane-s-controls-follow-the-postures-the-app-offers
  (flet ((has (dom name)
           (some (lambda (b) (%attr b name)) (%all dom "button"))))
    (let ((dom (%pane)))
      (is-true (has dom "data-hy-pane-toggle"))
      (is-true (has dom "data-hy-pane-minimize"))
      (is-true (has dom "data-hy-pane-open"))
      (is-true (has dom "data-hy-pane-resize")))
    (let ((dom (%pane :postures '(:docked))))
      (is (null (%all dom "button")) "a pane that only docks has a control"))
    (let ((dom (%pane :postures '(:floating :minimized))))
      (is-false (has dom "data-hy-pane-toggle"))
      (is-true (has dom "data-hy-pane-minimize"))
      (is (equal "floating" (%attr (%pane-root dom) "data-posture"))))))

(test the-pane-is-named-and-uses-none-of-bulma-s-class-names
  (let* ((dom (%pane :header (lambda () (spin:with-html (:span :id "slot" "x")))
                     :footer (lambda () (spin:with-html (:span :id "foot" "y")))
                     :texts '(:float "Detach") :launcher-label "Open help" :nonce "n1"))
         (root (%pane-root dom)))
    (is (equal "complementary" (%attr root "role")))
    (is (equal "Help" (string-trim '(#\Space #\Newline)
                                  (plump:text (plump:get-element-by-id
                                               dom (%attr root "aria-labelledby"))))))
    (is (equal "Open help" (%attr (plump:get-element-by-id dom "help-launcher") "aria-label")))
    (is (equal "help" (%attr (plump:get-element-by-id dom "help-launcher") "aria-controls")))
    (is-true (plump:get-element-by-id dom "slot"))
    (is-true (plump:get-element-by-id dom "foot"))
    (is (null (%all dom "section")))
    (is (equal "n1" (%attr (%one dom "script") "nonce")))
    (is (search "Detach" (plump:text root)))
    (dolist (tag '("div" "p" "button" "span"))
      (dolist (element (%all dom tag))
        (dolist (class (uiop:split-string (or (%attr element "class") "")))
          (is (or (string= class "") (eql 0 (search "hy-pane" class)))
              "<~A> has the class ~A" tag class))))))

(test the-pane-refuses-what-it-cannot-write
  (signals error (%dom (lambda () (pane:pane "help" "Help"))))    ; no body
  (signals error (%dom (lambda () (pane:pane "a b" "Help" :body (lambda ())))))
  (dolist (options '((:postures (:minimized)) (:postures (:docked :docked)) (:postures (:left))
                     (:postures (:docked) :posture :floating) (:dock-id "a\"]") (:min-width 10)
                     (:width 200) (:height 100) (:breakpoint "700") (:texts (:nope "x"))
                     (:texts (:float 1))))
    (signals error (apply #'%pane options))))

(test the-pane-s-script-keeps-nothing-in-the-browser-and-leaves-htmx-alone
  (let ((js (concatenate 'string (pane:pane-js) (plump:text (%one (%pane) "script")))))
    (is (null (search "localStorage" js)))
    (is (null (search "sessionStorage" js)))
    (is (null (search "htmx =" js)))
    (is (null (search "define(" js)))))

;;; --- form fields (#1547) ----------------------------------------------------------

(defun %post (&rest pairs)
  "A urlencoded body of PAIRS, a plist of names and values."
  (format nil "~{~A=~A~^&~}" (mapcar (lambda (s) (quri:url-encode s)) pairs)))

(test a-field-ties-its-label-help-and-problems-to-the-control
  (let* ((dom (%dom (lambda () (form:text-field "title[ru]" "Title" "A \"b\" <c>" :help "Shown in the list."
                                                :problems '((:error "It is too long.") (:warning "Odd."))))))
         (input (%one dom "input")))
    (is (equal "title[ru]" (%attr input "name")))
    (is (equal (%attr input "id") (%attr (%one dom "label") "for")))
    (is (equal "A \"b\" <c>" (plump:decode-entities (%attr input "value"))))
    (is (equal "true" (%attr input "aria-invalid")))
    (let ((notes (mapcar (lambda (id) (%text (%by-id dom id)))
                         (uiop:split-string (%attr input "aria-describedby") :separator " "))))
      (is (= 2 (length notes)))
      (is (search "Error: It is too long." (first notes)))
      (is (search "Warning: Odd." (first notes)))
      (is (equal "Shown in the list." (second notes))))))

(test a-warning-alone-does-not-mark-the-field-invalid
  (let ((input (%one (%dom (lambda () (form:text-field "a" "A" "" :problems '((:warning "Odd."))))) "input")))
    (is (null (%attr input "aria-invalid")))
    (is (not (null (%attr input "aria-describedby")))))
  (let ((input (%one (%dom (lambda () (form:text-field "a" "A" ""))) "input")))
    (is (null (%attr input "aria-describedby")) "control: no notes, nothing to name"))
  (signals error (%dom (lambda () (form:text-field "a" "A" "" :problems '("plain"))))))

(test a-text-area-holds-its-text-exactly
  "A parser drops one line break after <textarea>. What is left must be the text, and a long line must
not be broken."
  (let ((text (format nil "~%first~%~%  <b>two</b> & ~A~%" (make-string 300 :initial-element #\x))))
    (setf text (concatenate 'string text (format nil "~{~A ~}" (loop repeat 80 collect "word"))))
    (dolist (*print-pretty* '(t nil))
      (let* ((html (spin:with-html-string (:div (:section (form:text-area "b" "B" text)))))
             (start (1+ (position #\> html :start (search "<textarea" html))))
             (body (subseq html start (search "</textarea>" html))))
        (is (char= #\Newline (char body 0)))
        (is (equal text (plump:decode-entities (subseq body 1))))))))

(test lines-are-written-one-a-line-and-read-back
  (let ((dom (%dom (lambda () (form:lines-field "must-not" "Must not" '("Invent." "Rewrite."))))))
    (is (equal (format nil "Invent.~%Rewrite.") (%text (%one dom "textarea")))))
  (is (equal '("Invent." "Rewrite.")
             (form:form-lines (%post "must-not" (format nil " Invent. ~C~%~C~%Rewrite.~C~%" #\Return #\Return #\Return))
                              "must-not")))
  (is (null (form:form-lines (%post "other" "x") "must-not")))
  (signals error (%dom (lambda () (form:lines-field "a" "A" (list (format nil "x~%y")))))))

(test a-posted-text-has-lf-line-ends
  (is (equal (format nil "a~%~%b") (form:form-text (%post "t" (format nil "a~C~%~Cb" #\Return #\Return)) "t")))
  (is (equal "" (form:form-text (%post "t" "") "t")))
  (is (null (form:form-text (%post "u" "") "t"))))

(test a-select-has-its-choice-and-refuses-one-it-does-not-offer
  (let ((dom (%dom (lambda () (form:select-field "v" "V" '(("user" "User") ("operator" "Operator")) :selected "operator")))))
    (is (equal '("operator") (mapcar (lambda (o) (%attr o "value"))
                                     (remove-if-not (lambda (o) (%attr o "selected")) (%all dom "option"))))))
  (signals error (%dom (lambda () (form:select-field "v" "V" '(("user" "User")) :selected "other")))))

(test a-field-s-markup-is-what-the-stylesheets-expect
  (let ((dom (%dom (lambda () (form:checkbox-group "means" "Tools" '(("search" "Search")) :help "Choose.")))))
    ;; Inside the help text, a checkbox's text took its small size.
    (is (equal "fieldset" (plump:tag-name (plump:parent (%one dom "label"))))))
  (let ((dom (%dom (lambda () (form:select-field "lead" "Lead" '(("a" "A")))))))
    (is (equal "select" (%attr (plump:parent (%one dom "select")) "class")) "Bulma styles the element around it")))

(test checkboxes-share-a-name-in-a-named-group
  (let* ((dom (%dom (lambda () (form:checkbox-group "means" "Tools" '(("search" "Search") ("read" "Read"))
                                                    :checked '("read") :problems '((:error "No."))))))
         (group (%one dom "fieldset")))
    (is (equal "Tools" (%text (%one dom "legend"))))
    (is (equal "true" (%attr group "aria-invalid")))
    (is (equal '("search" "read") (mapcar (lambda (i) (%attr i "value")) (%all dom "input"))))
    (is (equal '("read") (mapcar (lambda (i) (%attr i "value"))
                                 (remove-if-not (lambda (i) (%attr i "checked")) (%all dom "input")))))))

(test a-colour-can-be-none
  (flet ((inputs (value)
           (let ((found (%all (%dom (lambda () (form:colour-field "accent" "Colour" value :fallback "#112233"))) "input")))
             (list (and (%attr (first found) "checked") t) (%attr (second found) "value")))))
    (is (equal '(nil "#3366cc") (inputs "#3366CC")))
    (is (equal '(t "#112233") (inputs "")))
    (is (equal '(t "#112233") (inputs "red"))))
  (is (equal "#3366cc" (form:form-colour (%post "accent" "#3366CC") "accent")))
  (is (equal "" (form:form-colour (%post "accent-none" "1" "accent" "#3366cc") "accent")))
  (is (null (form:form-colour (%post "accent" "red;x") "accent")))
  (is (null (form:form-colour "" "accent"))))

(test each-locale-has-its-own-control
  (let* ((locales '(("en" "English") ("ru" "Русский") ("de" "Deutsch")))
         (dom (%dom (lambda ()
                      (form:locale-fields "role" "Role" '(("en" . "You edit.") ("ru" . "Вы редактируете.")) locales
                                          :default "en" :problems '(("de" (:warning "Missing.")))))))
         (details (%all dom "details")))
    (is (equal '("role[en]" "role[ru]" "role[de]") (mapcar (lambda (e) (%attr e "name")) (%all dom "textarea"))))
    (is (equal '("en" "ru" "de") (mapcar (lambda (e) (%attr e "lang")) (%all dom "textarea"))))
    (is (= 3 (length (remove-duplicates (mapcar (lambda (e) (%attr e "id")) (%all dom "textarea")) :test #'equal))))
    (is (= 2 (length details)) "the default is shown, outside any")
    (is (equal '(nil t) (mapcar (lambda (d) (and (%attr d "open") t)) details)) "the one with a problem is open")
    (is (equal '(nil t) (mapcar (lambda (d) (and (search "(empty)" (%text (%one d "summary"))) t)) details)))
    (signals error (%dom (lambda () (form:locale-fields "r" "R" '(("fr" . "x")) locales)))
      "a value that would not be shown, and so would be lost on saving"))
  (let ((body (%post "role[en]" "You edit." "role[ru]" " " "role[fr]" "x" "not[en]" (format nil "a~C~%b" #\Return))))
    (is (equal '(("en" . "You edit.")) (form:form-locales body "role" '("en" "ru" "de"))))
    (is (equal '(("en" "a" "b")) (form:form-locales body "not" '("en" "ru") :kind :lines)))))
