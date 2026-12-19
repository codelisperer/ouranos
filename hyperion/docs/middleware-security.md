# Middleware & security posture (design)

*Partly built. The safe-output posture (Spinneret escaping, `hyperion/markdown:render`) is in
force, the security headers are sent by default (#119, section "Security headers" below), and
CSRF refusal is `hyperion/csrf:wrap-csrf` for an app with sessions and
`hyperion/csrf:wrap-same-origin` for one without (#293; `hyperion/desktop` installs it by
default). The rest is a design capture.*

## Which server has the same-origin guard (#304)

`wrap-same-origin` refuses a request whose Host is not the server's own, on every method, and an
unsafe request that did not come from the server's own page. It protects a server that holds a
user's data on their machine, with no session to check a token against, from two attacks: a web
page the user visits posting to it, and a DNS-rebinding page reading from it.

| Entry point | Default | Change it when |
|---|---|---|
| `hyperion/desktop:run-app`, `:embedded` or `:hybrid` | on (`:request-guard :same-origin`) | never, unless the app does its own checking (`:none`) |
| `hyperion/dev:serve` on loopback (127.0.0.1, ::1, localhost) | on | never for a real app; `:request-guard :none` only for a test that needs it off |
| `hyperion/dev:serve` on any other host | off, with a warning | pass `:request-guard (:same-origin "http://HOST:PORT" ...)` with the origins you browse to |
| `hyperion/server:start`, `serve-forever` | on (`:request-guard :same-origin`) since #1037 | behind a proxy or under another name, set `HYPERION_ORIGINS` to the public origins; list the paths that take POSTs from clients that are not browsers in `:request-guard-exempt`; `:request-guard :none` turns it off. `serve-forever`'s `:readiness-path` is always exempt (below) |
| `run-app :backend (:remote URL)` | none of its own | guard the server at URL instead |

On loopback the guard accepts both `127.0.0.1:PORT` and `localhost:PORT`. A rebinding page cannot
use either, because its Host is the attacker's domain.

`server:start` and `serve-forever` were off by default until #1037, because of reverse proxies:
an app behind a proxy on the same machine binds 127.0.0.1 but receives the public Host from the
proxy, so the guard refuses every request unless it knows the public origin. It is on by default
now, because an app started with `start` was reachable from any web page its user visited, and
the proxy case has a setting:

- `HYPERION_ORIGINS` lists the origins the app is reached by, separated by commas or spaces, such
  as `https://app.example.com`. The guard accepts them, as well as the loopback origins worked
  out from the host and port. A deployment sets it without changing code.
- `:request-guard (:same-origin "https://app.example.com")` names the origins in code, and only
  those.
- A server bound to every interface (`0.0.0.0`) with neither refuses to start, and the error names
  both, and `:request-guard :none`, because the guard cannot know which names are the app's own.
- With `:port 0`, the origins use the port the server actually bound.

**Clients that are not browsers need their paths listed.** The guard refuses an unsafe request
that carries neither `Origin` nor `Sec-Fetch-Site`, because it cannot tell such a request from one
whose browser left both out. curl, API clients and webhook senders send neither, so an app that
takes POSTs from them lists those paths in `:request-guard-exempt`, which `start` and
`serve-forever` pass to `hyperion/csrf:wrap-same-origin` as `:exempt`. An entry is a path matched
exactly, or a function of the request env; a prefix is not supported, so an entry exempts only
the path it names. An exempt request skips the Origin check and still has its Host checked, so a
DNS-rebinding page cannot reach the server through it. The guard logs the list once, at warn
level, when the server starts, because an exempt path accepts a POST from any site. Such a path
must check the request itself, for example by verifying the webhook sender's signature.

**The readiness path is exempt from the request guard.** In `serve-forever`, a request for
`:readiness-path` skips both the Host check and the Origin check, because a platform's health
checker sends no Origin and may use another Host, and refusing it would take a healthy instance
out of rotation. When the server is not draining, that request reaches the app's own handler
unguarded, so an app must serve nothing there but a status: a DNS-rebinding page can read
whatever that path returns.

## The question

Prevent XSS + provide basic security middleware. Pedestal (Clojure) models this
with **interceptors**; does Clack already have an opinion?

## Clack already has one: Lack (Ring-style middleware)

Clack is built on **Lack**, a **Ring-style middleware** stack — a middleware is a
function `(lambda (app) (lambda (env) … (funcall app env) …))` composed with
`lack.builder`. Lack ships middleware for **session, static, mount, accesslog,
backtrace** (and **CSRF** via a companion system). So the idiomatic Clack path is
Lack middleware, not a bespoke interceptor engine. *(Confirm exact system names —
e.g. `lack-middleware-csrf` — when we wire it.)*

## Ring/Lack middleware vs Pedestal interceptors

- **Middleware (Ring/Lack):** function composition wrapping request→response.
  Simple, familiar, sufficient for our needs.
- **Interceptors (Pedestal):** a **data-driven queue** of maps with `:enter` /
  `:leave` (+ `:error`) — bidirectional, **reorderable and inspectable as data**,
  can short-circuit or rewrite the queue at runtime. More powerful for complex,
  dynamic pipelines; a heavier concept.
- **Call:** start with **Lack middleware** (idiomatic, enough now). Keep a
  Pedestal-style **interceptor layer as a possible future** if we want
  data-driven/reorderable pipelines — an open architectural question, not now.

## Hyperion's XSS posture — output first

XSS is defended primarily at **output**, with transport headers as defense-in-depth:

- **Escape-by-default output (primary control).** Spinneret auto-escapes text;
  `hyperion/markdown:render` is **safe by default** (escapes raw HTML in the
  source); never `(:raw …)` untrusted content. This is where XSS is actually
  stopped. (ADR-0003/0004 already lean this way.)
- **Security-headers middleware** (to write): `Content-Security-Policy`,
  `X-Content-Type-Options: nosniff`, `X-Frame-Options` / CSP `frame-ancestors`,
  `Referrer-Policy`, and `Strict-Transport-Security` in prod. Defense-in-depth for
  XSS / clickjacking / MIME-sniffing. (We mostly avoid inline JS — Parenscript is
  compiled and served/inlined deliberately — which keeps CSP strict-friendly.)
- **CSRF** for state-changing posts (Lack's CSRF middleware + a `csrf-field`
  Spinneret helper), integrated with the typed-HTMX forms.
- **Session + secure cookies:** Lack's session middleware with signed cookies
  (`Secure`, `HttpOnly`, `SameSite`). Ties into the coming auth / user-preference
  work — the i18n `resolve-locale` seam already reserves `user-pref`.

## Security headers (built, #119)

`hyperion/server:start` wraps every app in `hyperion/security-headers:wrap-security-headers`
unless it is started with `:security-headers nil`. `serve-forever` takes the same option. Every
response then carries:

| header | default | why |
|---|---|---|
| `X-Content-Type-Options` | `nosniff` | a response is never sniffed into a type it was not sent as |
| `X-Frame-Options` | `DENY` | no page can be framed by another site (clickjacking); for older browsers |
| `Referrer-Policy` | `strict-origin-when-cross-origin` | a cross-origin request carries the origin, never the path |
| `Content-Security-Policy` | `frame-ancestors 'none'; base-uri 'self'; object-src 'none'` | the directives that do not depend on the page's markup |
| `Strict-Transport-Security` | not sent | opt-in; see below |

**The CSP has no `script-src` or `style-src` by default, on purpose.** Measured on the tree's
own pages served through `start`: active-search and active-search-db each inline one
compiled-Parenscript `<script>` and load Alpine, whose standard build evaluates expressions at
run time; coalton-repl inlines three `<script>` blocks; praxeon/web inlines its chat script;
and `hyperion/dev` injects an inline poller. `script-src 'self'` would break every one of
them. An application that emits no inline script should set a full policy.

**Overriding.** Each header has a special variable and a keyword of the same name without
earmuffs: `*content-type-options*`, `*frame-options*`, `*referrer-policy*`,
`*content-security-policy*`, `*hsts*`. A string replaces the default, and `nil` turns the header
off. Pass keywords through `start`:

```lisp
(srv:start app :security-headers
           '(:content-security-policy "default-src 'self'; frame-ancestors 'none'"
             :hsts "max-age=31536000; includeSubDomains"))
```

A header the application sets on its own response is never replaced, so one route can loosen
or tighten a header (a page that must be framed by a known origin, say) without the wrapper
knowing about it.

**`form-action 'self'` also blocks a redirect after a form POST.** The default policy does not
set `form-action`. An app that adds `form-action 'self'` should know that browsers apply the
directive to the target of a redirect that follows a form submission, not only to the form's
own target. A form POST answered with a 303 to another host is then blocked by the browser,
which shows nothing and stays on the page. The case that found this is a form that starts an
OAuth sign-in and redirects to the authorization server (#1181). Answer such a POST with a
page that forwards the browser instead: `hyperion/oauth:forwarding-response` is one, a 200
with a meta refresh and a link, which `form-action` does not apply to. Starting the action from
a link (a GET) also works, and so does adding the other host's origin to `form-action`.
[`aion/docs/oauth.md`](../../aion/docs/oauth.md) has the sign-in case in full.

**HSTS** is off by default because it binds browsers to HTTPS for the whole host for
`max-age`, and hyperion cannot know whether the deployment is HTTPS-only: TLS may be
terminated by a reverse proxy or load balancer, or by `hyperion/server-uv` itself when the app
passes `:tls` (#125), and either way plain HTTP may still be served on another port.
`(hyperion/security-headers:hsts-value)` builds a value: one year and `includeSubDomains` by
default, and `preload` only with `:preload t`, because a preload-list
entry is close to irreversible.

**What does not get the headers.** A handler that signals an error, rather than returning a
500 itself, gets the backend's own error page, which the wrapper never sees: measured, that
500 carries none of these headers. An app that wants them on error pages returns its own error
response.

**Asserting them.** The failure mode for this category is a header that quietly stops being
sent. `hyperion/tests/security-headers-tests.lisp` asserts them on a real socket through
`start`; an application can do the same against its own routes.

## Proposed shape

A `hyperion` middleware module exposing a curated **`secure-app` wrapper** —
sensible security defaults (headers + CSRF + session) composed via `lack.builder`,
so an app opts into the whole stack with one call and can tune it. Generic and
app-neutral (a framework capability, not app logic).

## Open questions

- Interceptors vs middleware (above) — adopt an interceptor layer, or stay with
  Lack middleware?
- CSP policy shape. Answered for now by measurement (see "Security headers"): the tree's pages
  DO inline script, so the default leaves script-src to the app. A nonce-based `script-src`,
  with the page shell adding the nonce to hyperion's own inline scripts, is the way to a strict
  default and is not built.
- Session store: signed cookie now; server-side (DB) later.
- How CSRF tokens compose with the Coalton-typed HTMX vocabulary + forms.

## Status

**Built:** the escape-by-default output posture, the security headers (#119, above), and the
CSRF refusal (`hyperion/csrf`: the session-token check, and the Host / Sec-Fetch-Site /
Origin check for an app with no session, #293). **Not built:** a single `secure-app` wrapper composing headers,
CSRF and session in one call; a nonce-based strict CSP. Bundles with the **session
management + secure cookies + user-pref** subsystem already on the roadmap (Phase 4-adjacent). A future ADR records the
middleware/interceptor decision when we build it.
