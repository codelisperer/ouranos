;;;; unsaved.lisp --- an unsaved-changes guard for pages that autosave (#982).
;;;;
;;;; A form that autosaves sends its fields to the server a short time after the user types,
;;;; through htmx. If the user follows a link while that save is waiting to be sent, or while it
;;;; is still in flight, or after it failed, the change can be lost without the user knowing.
;;;; This module holds the navigation until the save settles, and asks the user when it cannot.
;;;;
;;;; WHAT A PAGE WRITES. AUTOSAVE-ATTRIBUTES gives the attributes for the autosaving form; the app
;;;; adds its own hx-post (or hx-put) and hx-swap. UNSAVED-CHANGES-GUARD writes the guard's bar
;;;; and its script, once per page. The guard uses the notice region of hyperion/notice (#980)
;;;; to show failures, so a page that has the guard should also have NOTICE-REGION.
;;;;
;;;; THE STATES. Each autosaving form carries data-hyperion-save-state, with one of four values:
;;;; - clean: nothing typed since the last save that succeeded, or since the page loaded;
;;;; - pending: the user typed, and the save has not been sent yet (htmx is waiting out the
;;;;   delay);
;;;; - saving: the save was sent and has not been answered;
;;;; - failed: the last save failed (an error response, no response, a timeout or an abort).
;;;; The guard draws no indicator of its own. An app shows "Saving…" or "Not saved" with CSS on
;;;; this attribute, for example
;;;;   form[data-hyperion-save-state="failed"] .save-status::after { content: "Not saved"; }
;;;; How the state changes is +TRANSITIONS+, a table of (state event next-state). The script's
;;;; table is generated from it, so the two cannot disagree.
;;;;
;;;; WHAT IS HELD. While every autosaving form is clean, the guard does nothing. Otherwise:
;;;; - A click on a link, or a submit of a form, that loads a new page. The guard cancels it, sends
;;;;   any pending save at once (the hyperion:save-now trigger), and follows the link or submits
;;;;   the form when every form is clean. Clicks with a modifier key, links with a target other
;;;;   than _self, downloads, links to another part of the same page, and links and forms that
;;;;   htmx handles itself are left alone; the last kind is held as below. If the replayed submit
;;;;   is cancelled by another submit listener, or the form no longer passes validation, the page
;;;;   stays open and the beforeunload warning below stays on.
;;;; - An htmx request whose target contains an autosaving form that is not clean, such as a
;;;;   boosted link or a button that replaces the main content. The guard cancels it in
;;;;   htmx:confirm and issues it when the forms are clean. The autosave request itself is never
;;;;   held, and nor is a request whose target does not contain the form.
;;;; - Closing the tab, reloading, or typing an address. A page cannot hold these; it can only
;;;;   ask. The guard's beforeunload listener sends any pending save and asks the browser to show
;;;;   its own dialog. A request sent while the page unloads is not sure to finish, so the dialog
;;;;   is what protects the change.
;;;;
;;;; A HOLD ENDS. When every form is clean, the held navigation goes ahead. When a form has failed
;;;; and none is still saving, or when the hold has lasted HOLD-TIMEOUT seconds (10 by default),
;;;; the guard shows its bar, role="alertdialog", with focus on its Stay button:
;;;; - Leave without saving: carries out the held navigation.
;;;; - Stay: closes the bar and keeps the page. A form still saving is marked failed.
;;;; Escape is Stay. While the bar is shown, a save that then succeeds still ends the hold, and the
;;;; navigation goes ahead. So a save that never finishes cannot keep the user on the page.
;;;; A save whose swap replaces its own form (hx-swap="outerHTML") counts as answered: the guard
;;;; reads the element that sent the request from the event's requestConfig, because htmx reports
;;;; the event on a surviving ancestor once that element has left the page.
;;;;
;;;; BACK AND FORWARD ARE NOT HELD. htmx restores a page from its history in its own onpopstate
;;;; handler, after the address has already changed, and the guard does not wrap it (the hub's
;;;; ruling on #982: wrapping it would depend on htmx's internals). On popstate the guard sends any
;;;; pending save at once, and the page changes. A save already sent keeps going: the browser does
;;;; not abort a request when the element that sent it leaves the page. If such a save fails, the
;;;; guard adds an error notice, :guard/lost, to the notice region; the change is reported, and
;;;; not retried. For that notice to be seen, the notice region must be outside the element htmx's
;;;; history restore replaces: give the page's main content hx-history-elt and put NOTICE-REGION
;;;; outside it. One case loses the change: a form that was saving when the user typed again, so
;;;; that its next save waited behind the first. htmx drops a waiting request whose element has
;;;; left the page, so the guard reports :guard/lost for that form when the first save ends.
;;;; A navigation the guard was holding when the user went back is dropped, and the bar hidden.
;;;; Going forward again restores the page from htmx's cache, which htmx wrote when the user went
;;;; back, while the form still read saving. The guard keeps the outcome of each form's last save,
;;;; and marks a restored form clean or failed from it; a restored form whose save is still in
;;;; flight reads saving until the save is answered. So that an outcome is applied only to the
;;;; form and the edit it was for, the guard writes two attributes on an autosaving form, which
;;;; htmx's cache keeps: data-hyperion-save-key, a key the guard makes for that form when it first
;;;; sends a save, and data-hyperion-save-edits, the number of edits typed into it. An outcome is
;;;; kept under the form's key, with the number of edits its save carried. A restored form is
;;;; clean only when that save succeeded and carried every edit the restored form counts; otherwise
;;;; it is failed, because the newest change was not saved. A restored form the user types in, or
;;;; that sends a save of its own, no longer waits for the old outcome. A form's id and its save URL
;;;; are not used as the key, because two forms can share either, as two forms with no id that
;;;; post to one URL do.
;;;;
;;;; FAILURES ARE SHOWN. A save that fails puts the form in failed. NOTICE-REGION's script already
;;;; shows a notice for an htmx error response, a request with no response and a timeout, but not
;;;; for an abort (htmx:sendAbort). For an abort, and for any failure where the region would not
;;;; show one, because the form is inside data-hyperion-notices="off" or the region has
;;;; data-htmx-errors="off", the guard adds its own error notice, :guard/failed, so that a failed
;;;; save is not silent. The next keystroke in the form sends a new save; the bar has no retry
;;;; button.
;;;;
;;;; TEXT. The bar's text and the notices' text are :guard/unsaved, :guard/failed, :guard/lost,
;;;; :guard/leave and :guard/stay, looked up in LOCALE and SOURCE as hyperion/notice does, in
;;;; English when a key is missing. They are written into the bar's attributes, so the script
;;;; holds no text to translate.
;;;;
;;;; CONTENT-SECURITY-POLICY. UNSAVED-CHANGES-GUARD takes :NONCE for a policy that uses nonces, and
;;;; :SCRIPT NIL for an app that serves GUARD-SCRIPT itself. No element the guard writes has an
;;;; inline event handler.

(in-package #:hyperion/unsaved)

(defparameter +states+ '(:clean :pending :saving :failed)
  "The values of data-hyperion-save-state, in the order this file's header describes them.")

(defparameter +events+ '(:input :request :success :failure :stay)
  "What happens to an autosaving form: :INPUT, the user changed a field; :REQUEST, htmx sent the
save (htmx:beforeRequest from the form); :SUCCESS and :FAILURE, the save was answered
(htmx:afterRequest, with detail.successful true or not); :STAY, the user chose Stay on the bar.")

(defparameter +transitions+
  '((:clean   :input :pending) (:clean   :request :saving) (:clean   :success :clean)
    (:clean   :failure :failed) (:clean   :stay :clean)
    (:pending :input :pending) (:pending :request :saving) (:pending :success :pending)
    (:pending :failure :pending) (:pending :stay :pending)
    (:saving  :input :pending) (:saving  :request :saving) (:saving  :success :clean)
    (:saving  :failure :failed) (:saving  :stay :failed)
    (:failed  :input :pending) (:failed  :request :saving) (:failed  :success :clean)
    (:failed  :failure :failed) (:failed  :stay :failed))
  "Every (STATE EVENT NEXT-STATE) of an autosaving form, one row per state and event. A save
answered while the user has typed again (pending) leaves the form pending, whatever the answer,
because the newer change has still to be sent. Stay marks a form that is still saving failed,
because the user chose to stop waiting for it.")

(defun save-states ()
  "The four values of data-hyperion-save-state, as keywords."
  (copy-list +states+))

(defun transition (state event)
  "The state an autosaving form in STATE moves to on EVENT; see +TRANSITIONS+. Signals an error
for a state or event that is not in the table."
  (let ((row (find-if (lambda (row) (and (eq (first row) state) (eq (second row) event)))
                      +transitions+)))
    (unless row
      (error "hyperion/unsaved: no transition for state ~S and event ~S" state event))
    (third row)))

(defun %js-name (keyword)
  (string-downcase (symbol-name keyword)))

(defun transition-table-js ()
  "+TRANSITIONS+ as a JavaScript object literal, {\"state\":{\"event\":\"next\",...},...}, which
is also JSON. GUARD-SCRIPT holds it as its table."
  (with-output-to-string (out)
    (write-char #\{ out)
    (loop for (state . more-states) on +states+
          do (write-char #\" out)
             (write-string (%js-name state) out)
             (write-string "\":{" out)
             (loop for (event . more-events) on +events+
                   do (write-char #\" out)
                      (write-string (%js-name event) out)
                      (write-string "\":\"" out)
                      (write-string (%js-name (transition state event)) out)
                      (write-char #\" out)
                      (when more-events (write-char #\, out)))
             (write-char #\} out)
             (when more-states (write-char #\, out)))
    (write-char #\} out)))

(defparameter +english+
  '(:guard/unsaved "Your latest changes have not been saved yet."
    :guard/failed "Your latest changes could not be saved."
    :guard/lost "Your last change on the previous page was not saved."
    :guard/leave "Leave without saving"
    :guard/stay "Stay")
  "The English text for every key this package looks up; used when there is no source, or when
the source has the key in neither the requested nor its default locale.")

(defun %text (locale key source)
  (if (and source (i18n:translation-exists-p source locale key))
      (i18n:translate source locale key)
      (getf +english+ key)))

(defparameter +bar-id+ "hyperion-unsaved-bar")

(defparameter +script-start+
  "(function(){
if(window.hyperionUnsaved)return;
var T=")

(defparameter +script-end+
  ";
var A='data-hyperion-autosave',S='data-hyperion-save-state',K='data-hyperion-save-key',R='data-hyperion-save-edits';
var G=window.hyperionUnsaved={table:T,held:null,leaving:false,bypass:false,outcomes:{},keys:0};
function bar(){return document.getElementById('hyperion-unsaved-bar');}
function forms(){return Array.prototype.slice.call(document.querySelectorAll('['+A+']'));}
function state(f){var s=f.getAttribute(S);return T[s]?s:'clean';}
function autosave(el){return !!(el&&el.nodeType===1&&el.hasAttribute(A));}
function owner(el){return el&&el.closest?el.closest('['+A+']'):null;}
function step(f,ev){var to=T[state(f)][ev];f.setAttribute(S,to);if(G.held)check();return to;}
function saveNow(f){if(window.htmx)window.htmx.trigger(f,'hyperion:save-now');}
function reqElt(d){return d?(d.requestConfig&&d.requestConfig.elt)||d.elt:null;}
function key(f){
  var k=f.getAttribute(K);
  if(!k){k='k'+(++G.keys)+'-'+Math.random().toString(36).slice(2,10);f.setAttribute(K,k);}
  return k;}
function edits(f){return parseInt(f.getAttribute(R),10)||0;}
function reconcile(){
  forms().forEach(function(f){
    if(!f.hyperionRestored)return;var k=f.getAttribute(K),o=k&&G.outcomes[k];if(!o)return;
    f.hyperionRestored=false;f.setAttribute(S,o.ok&&o.edits===edits(f)?'clean':'failed');});
  if(G.held)check();}
function finish(f,d){
  if(f.hyperionXhr===d.xhr)return null;f.hyperionXhr=d.xhr;
  var ok=d.successful===true;G.outcomes[key(f)]={ok:ok,edits:f.hyperionSent||0};
  var to=step(f,ok?'success':'failure');reconcile();return to;}
function failedNotice(){var b=bar();addNotice(b&&b.getAttribute('data-failed'),dismissLabel());}
function dirty(){return forms().some(function(f){return state(f)!=='clean';});}
function htmxHandles(el){
  var verbs=['get','post','put','patch','delete'];
  for(var i=0;i<verbs.length;i++){if(el.hasAttribute('hx-'+verbs[i])||el.hasAttribute('data-hx-'+verbs[i]))return true;}
  var b=el.closest('[hx-boost],[data-hx-boost]');
  return !!(b&&(b.getAttribute('hx-boost')||b.getAttribute('data-hx-boost'))==='true');}
function addNotice(text,dismiss){
  var box=document.getElementById('hyperion-notices-alert');if(!box||!text)return;
  var n=document.createElement('div');n.className='hyperion-notice hyperion-notice-error';
  n.setAttribute('data-hyperion-notice','error');
  var p=document.createElement('p');p.textContent=text;n.appendChild(p);
  var b=document.createElement('button');b.type='button';b.className='hyperion-notice-dismiss';
  b.textContent=dismiss||'';n.appendChild(b);box.appendChild(n);}
function dismissLabel(){var r=document.getElementById('hyperion-notices');return r?r.getAttribute('data-dismiss'):'';}
function noticesWillShow(f){
  var r=document.getElementById('hyperion-notices');
  return !!(r&&r.getAttribute('data-htmx-errors')!=='off'&&!f.closest('[data-hyperion-notices=\"off\"]'));}
function hideBar(){var b=bar();if(b)b.hidden=true;}
function showBar(){
  var h=G.held,b=bar();if(!h)return;
  if(!b){leave();return;}
  var failed=forms().some(function(f){return state(f)==='failed';});
  var p=b.querySelector('.hyperion-unsaved-text');
  if(p)p.textContent=b.getAttribute(failed?'data-failed':'data-unsaved')||'';
  b.hidden=false;
  var stay=b.querySelector('.hyperion-unsaved-stay');if(stay)stay.focus();}
function release(){var h=G.held;if(!h)return;clearTimeout(h.timer);G.held=null;hideBar();h.go();}
function leave(){release();}
function stay(){var h=G.held;if(h){clearTimeout(h.timer);G.held=null;}hideBar();forms().forEach(function(f){step(f,'stay');});}
function check(){
  var fs=forms();
  if(fs.every(function(f){return state(f)==='clean';})){release();return;}
  var busy=fs.some(function(f){var s=state(f);return s==='saving'||s==='pending';});
  if(!busy&&fs.some(function(f){return state(f)==='failed';}))showBar();}
function hold(go){
  if(G.held){G.held.go=go;check();return;}
  var b=bar(),ms=b?parseInt(b.getAttribute('data-hold-timeout'),10):10000;
  G.held={go:go,timer:setTimeout(showBar,isNaN(ms)?10000:ms)};
  forms().forEach(function(f){if(state(f)==='pending')saveNow(f);});
  check();}
document.addEventListener('input',function(e){
  G.leaving=false;var f=owner(e.target);if(!f)return;
  f.hyperionRestored=false;f.setAttribute(R,String(edits(f)+1));step(f,'input');},true);
document.addEventListener('htmx:beforeRequest',function(e){
  var f=reqElt(e.detail);if(!autosave(f))return;
  f.hyperionRestored=false;f.hyperionSent=edits(f);delete G.outcomes[key(f)];step(f,'request');});
document.addEventListener('htmx:afterRequest',function(e){
  var f=reqElt(e.detail);if(!autosave(f))return;
  if(finish(f,e.detail)==='failed'&&!noticesWillShow(f))failedNotice();});
document.addEventListener('htmx:sendAbort',function(e){
  var f=reqElt(e.detail);if(autosave(f)&&f.isConnected&&noticesWillShow(f))failedNotice();});
document.addEventListener('htmx:historyRestore',function(e){
  var h=(e.detail&&e.detail.historyElt)||document.body;
  Array.prototype.slice.call(h.querySelectorAll('['+A+']')).forEach(function(f){
    var s=state(f);if(s==='saving'||s==='pending'){f.hyperionRestored=true;f.setAttribute(S,'saving');}});
  reconcile();});
document.addEventListener('click',function(e){
  var t=e.target,b=t&&t.closest?t.closest('.hyperion-unsaved-leave,.hyperion-unsaved-stay'):null;
  if(b&&b.closest('#hyperion-unsaved-bar')){
    if(b.classList.contains('hyperion-unsaved-leave'))leave();else stay();return;}
  if(e.defaultPrevented||G.bypass||e.button!==0||e.metaKey||e.ctrlKey||e.shiftKey||e.altKey)return;
  var a=t&&t.closest?t.closest('a[href]'):null;if(!a)return;
  var target=a.getAttribute('target');if(target&&target!=='_self')return;
  if(a.hasAttribute('download')||htmxHandles(a))return;
  var u=new URL(a.href,location.href);if(u.protocol!=='http:'&&u.protocol!=='https:')return;
  if(u.origin===location.origin&&u.pathname===location.pathname&&u.search===location.search&&u.hash)return;
  if(!dirty())return;
  e.preventDefault();
  hold(function(){G.leaving=true;location.assign(a.href);});},true);
document.addEventListener('submit',function(e){
  var f=e.target,s=e.submitter;
  if(e.defaultPrevented||G.bypass||!f||autosave(f)||htmxHandles(f))return;
  if((f.getAttribute('method')||'').toLowerCase()==='dialog')return;
  var target=f.getAttribute('target');if(target&&target!=='_self')return;
  if(!dirty())return;
  e.preventDefault();
  hold(function(){
    var sent=false;function seen(ev){if(ev.target===f)sent=!ev.defaultPrevented;}
    window.addEventListener('submit',seen);G.bypass=true;
    try{if(s)f.requestSubmit(s);else f.requestSubmit();}
    finally{G.bypass=false;window.removeEventListener('submit',seen);}
    G.leaving=sent;});},true);
document.addEventListener('htmx:confirm',function(e){
  var d=e.detail,el=d&&d.elt,t=d&&d.target;
  if(!el||autosave(el)||!t)return;
  if(!forms().some(function(f){return state(f)!=='clean'&&t.contains(f);}))return;
  e.preventDefault();
  hold(function(){d.issueRequest();});});
document.addEventListener('keydown',function(e){var b=bar();if(e.key==='Escape'&&b&&!b.hidden&&G.held)stay();});
window.addEventListener('beforeunload',function(e){
  if(G.leaving||!dirty())return;
  forms().forEach(function(f){if(state(f)==='pending')saveNow(f);});
  e.preventDefault();e.returnValue='';});
window.addEventListener('popstate',function(){
  var h=G.held;if(h){clearTimeout(h.timer);G.held=null;}hideBar();
  var b=bar(),lost=b&&b.getAttribute('data-lost'),dismiss=dismissLabel();
  forms().forEach(function(f){
    var s=state(f);if(s==='clean'||s==='failed')return;
    if(s==='pending')saveNow(f);
    var waiting=state(f)==='pending',told=false;
    f.addEventListener('htmx:afterRequest',function(e){
      if(told||reqElt(e.detail)!==f||f.isConnected)return;told=true;finish(f,e.detail);
      if(e.detail.successful!==true||waiting)addNotice(lost,dismiss);});});},true);
})();")

(defparameter +guard-script+
  (concatenate 'string +script-start+ (transition-table-js) +script-end+)
  "The script UNSAVED-CHANGES-GUARD writes; see this file's header. Its table, T, is
TRANSITION-TABLE-JS. It runs once per page however many times it is written, and keeps its state
on window.hyperionUnsaved, whose table property is the table.")

(defun guard-script ()
  "The script UNSAVED-CHANGES-GUARD writes, as a string. For an app whose Content-Security-Policy
allows scripts only from its own origin or by hash: serve this from a route, or hash it, and call
UNSAVED-CHANGES-GUARD with :SCRIPT NIL."
  +guard-script+)

(defun %check-milliseconds (name value)
  (unless (and (integerp value) (>= value 0))
    (error "hyperion/unsaved: ~A must be a non-negative integer number of milliseconds, not ~S"
           name value))
  value)

(defun autosave-attributes (&key (delay 800))
  "The attributes, as a plist for Spinneret's :attrs, of a form that autosaves through htmx:
(:form :attrs (autosave-attributes) :hx-post \"/draft\" :hx-swap \"none\" ...). The app adds the
request (hx-post or hx-put) and the swap.

The form is sent DELAY milliseconds (800 by default) after the user last changed a field, and at
once on the hyperion:save-now event, which the guard fires when it holds a navigation. It carries
data-hyperion-autosave, which is how the guard finds it, and data-hyperion-save-state, clean at
first, which the guard keeps up to date: clean, pending, saving or failed (see unsaved.lisp)."
  (%check-milliseconds "DELAY" delay)
  (list :data-hyperion-autosave "true"
        :data-hyperion-save-state "clean"
        :hx-trigger (format nil "input delay:~Dms, hyperion:save-now" delay)))

(defun unsaved-changes-guard (&key (hold-timeout 10) (script t) nonce (locale "en")
                                   (source i18n:*translation-source*))
  "Write the unsaved-changes guard into SPINNERET:*HTML*, once per page: its bar, hidden until it
is needed, and, with SCRIPT true, the default, its script (GUARD-SCRIPT). See unsaved.lisp for
what the guard holds and when.

HOLD-TIMEOUT is how many seconds a navigation is held for a save that has not been answered
before the bar asks the user, 10 by default; a positive real. The bar is div#hyperion-unsaved-bar,
role=\"alertdialog\", with the classes hyperion-notice, hyperion-notice-warning and
hyperion-unsaved-bar. It holds div.hyperion-unsaved-text for the message and two buttons, Leave
without saving (.hyperion-unsaved-leave) and Stay (.hyperion-unsaved-stay). Put it where a notice
would show.

The text is :guard/unsaved, :guard/failed, :guard/lost, :guard/leave and :guard/stay from LOCALE
and SOURCE, in English when a key is missing. NONCE, when given, is written on the script for a
Content-Security-Policy that uses nonces. SCRIPT NIL writes no script, for an app that serves
GUARD-SCRIPT itself."
  (unless (and (realp hold-timeout) (plusp hold-timeout))
    (error "hyperion/unsaved: HOLD-TIMEOUT must be a positive number of seconds, not ~S"
           hold-timeout))
  (spin:with-html
    (:div :id +bar-id+ :class "hyperion-notice hyperion-notice-warning hyperion-unsaved-bar"
          :role "alertdialog" :aria-labelledby "hyperion-unsaved-text" :hidden t
          :data-hold-timeout (princ-to-string (round (* 1000 hold-timeout)))
          :data-unsaved (%text locale :guard/unsaved source)
          :data-failed (%text locale :guard/failed source)
          :data-lost (%text locale :guard/lost source)
      ;; A div, not a p: Spinneret leaves out a p's optional end tag, the browser then parses the
      ;; buttons as part of the paragraph, and setting its text would remove them.
      (:div :id "hyperion-unsaved-text" :class "hyperion-unsaved-text")
      (:button :type "button" :class "hyperion-unsaved-leave" (%text locale :guard/leave source))
      (:button :type "button" :class "hyperion-unsaved-stay" (%text locale :guard/stay source)))
    (when script
      (:script :nonce nonce (:raw +guard-script+)))))
