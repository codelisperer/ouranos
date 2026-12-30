# aion/oauth: signing an app's users in to other services

`aion/oauth` is an OAuth 2.1 client for an app whose users sign in to another service, so that the app can act for them. It was written for MCP servers that require a sign-in (#527), and it lives in aion so that hermes, which attaches at aion, can use it for the ad networks as well. It has no web-server dependency: `hyperion/oauth` provides the routes.

It follows the authorization section of the MCP specification, revision 2026-07-28, read at modelcontextprotocol.io on 2026-10-03.

## The parts an app supplies

```lisp
(defparameter *broker*
  (oauth:make-broker
   :store (my-app:oauth-store)                    ; implements the store protocol
   :redirect-uri "https://app.example/oauth/return"
   :client-name "Example"
   :application-type "web"                        ; "native" for a desktop app
   :client-metadata-url "https://app.example/oauth/client.json"))
```

- **A store.** The broker keeps three kinds of record behind generic functions, and the app implements them over its own storage, encrypted at rest:
  - `get-token`, `put-token` and `delete-token`, keyed by principal and connection name;
  - `get-client`, `put-client` and `delete-client`, for a client registered dynamically, keyed by issuer and redirect URI. A store must implement all three: after `invalid_client`, `refresh` calls `delete-client` before it deletes the tokens. `delete-client` takes the client id as well, and deletes only when the stored id is that one, in one step (`DELETE … WHERE client_id = ?`), so a client registered meanwhile by another sign-in is never forgotten in its place;
  - `put-pending` and `take-pending`, for a sign-in in progress, keyed by its `state`. `take-pending` removes what it returns, so a `state` works once.

  `call-with-refresh-lock` serialises refreshes of one token. Its default method locks within the process; a store shared by several instances overrides it with a lock they share, such as a database row lock.

  `memory-store` is for tests and for an app that runs as one process. An app with several instances cannot use it, because a sign-in started on one instance would not be found on another.
  Every slot of a `token-set` and of a `pending` sign-in is exported, with `make-token-set` and `make-pending`, so a store can save each as strings and rebuild it. A `pending` record's verifier and a token set's tokens are `aion/secret` values: save `aion/secret:reveal`'s text, encrypted at rest, and rebuild with `aion/secret:make-secret`. `memory-store` drops expired pending sign-ins when it stores a new one. The test suite has a store of strings written with exported symbols only.
- **Two routes**, from `hyperion/oauth`:
  - `sign-in-return-handler` at the redirect URI. It needs a `:principal-of` function that reads the signed-in user from the request's session. Its `:on-failure` gets any error that ends the sign-in: an `oauth-error`, whose report is safe to show, or another one, such as the condition of a URL check, whose report the app has to read before showing.
  - `client-metadata-handler` at the client metadata URL, when the app publishes one.

  It also has `forwarding-response`, for an app that starts a sign-in from a form; see the next section.

## Starting a sign-in from a form POST

If the app's Content-Security-Policy has `form-action 'self'`, do not answer the form POST that starts a sign-in with a redirect to the authorization server. The browser applies `form-action` to the target of a redirect that follows a form submission as well as to the form's own target, so it blocks the 303 to the authorization server's host. Nothing appears on the page and the browser stays where it was, while the server's log shows the client registered and the sign-in started (#1181).

Do one of these instead:

- Answer the POST with `(hyperion/oauth:forwarding-response url)`, where `url` is what `start-sign-in` returned. It is a 200 page with a meta refresh to the URL and a link to it, which `form-action` does not apply to. It is sent with `Cache-Control: no-store`, because the page contains the sign-in's `state` and PKCE challenge, and `Referrer-Policy: no-referrer`, so the browser does not send the app page's address to the authorization server. It refuses a URL that is not http or https, and escapes the URL in the page.
- Start the sign-in from a link (a GET) whose handler redirects. `form-action` does not apply to a redirect that follows a link.
- Add the authorization server's origin to `form-action`. This needs the origin of every server a user may sign in to, which an app that connects to MCP servers its users choose does not know in advance.

hyperion's default policy does not set `form-action`, so this applies only to an app that sets the directive itself.

## The flow

1. **The app finds out a sign-in is needed.** An MCP call answered 401 signals `praxeon/mcp:authorization-required`, carrying the `WWW-Authenticate` challenge.
2. **The user starts it, signed in to the app.** A sign-in needs a principal: `start-sign-in` refuses NIL, and `finish-sign-in` refuses a return with no session principal, using up the `state` either way. So a sign-in shared by everyone is not possible through `oauth-token-source`, which looks up each call's principal.
   From the app's settings page, and never from inside a conversation, the app calls `(oauth:start-sign-in broker principal connection resource-url :challenge challenge)`. It returns the URL to send the browser to, and the scopes it requests, so the app can show them first. Before it builds the URL, it:
   - discovers and checks the metadata;
   - gets a client id;
   - stores the PKCE verifier and the expected issuer under a new `state`.
3. **The browser comes back** to the redirect URI. The route calls `finish-sign-in`, which refuses before redeeming the code in any of these cases:
   - the `state` is unknown, expired or used (`unknown-sign-in`, whose message says the sign-in may have started on another instance);
   - the session's principal is not the one that started the sign-in (`wrong-user`);
   - the `iss` parameter does not match the expected issuer (`sign-in-failed`).

   Then it exchanges the code, with the verifier and `resource`, and stores the tokens.
4. **Calls use the token.** `praxeon/mcp:oauth-token-source` returns each principal's own access token. It refreshes the token when it has expired, and once more when the server refuses it; the refreshed token is sent only after the issuer check below. A refresh the server refuses with `invalid_grant`, `invalid_client` or `unauthorized_client` deletes the tokens, and the next call asks the user to sign in. After `invalid_client`, a client registered dynamically is forgotten as well (`delete-client`), when it is the client those tokens were issued to, so that sign-in registers a new one. A pre-registered client, or one identified by a client ID metadata document, is not stored and is not affected.
5. **Disconnecting.** `(oauth:disconnect broker principal connection)` revokes the refresh token at the authorization server when it offers a revocation endpoint, and deletes the tokens either way.

## What is checked

- **Discovery.**
  - The protected-resource metadata is found where the specification says: the `resource_metadata` URL in the challenge, or failing that the path-inserted well-known URL, then the root one. Its `resource` must be the connection's canonical URI, or the same scheme, host and port, with no query, and a path that is the connection's path or a prefix of it at a `/` boundary, the origin alone included. For `https://host/mcp`, metadata naming `https://host` is accepted, and `https://host/mc`, `https://host/mcp-other`, `https://host/mcp/x` and any other origin are refused. When a shorter value is accepted, it is what the sign-in sends as the RFC 8707 `resource` parameter and what the tokens are kept under.

    **This departs from RFC 9728 section 3.3 on purpose** (#1169). The section requires the metadata's `resource` to be identical to the URL the client requested. Servers built on the MCP TypeScript SDK publish metadata naming only their origin, because that SDK's client accepts exactly the prefix rule above, so an exact check refused servers that every other MCP client connects to. The maintainer ruled on 2026-11-07 to accept the same rule. The claimed `resource` must be on the server's own origin, so a server can describe itself as an ancestor path on that origin and nothing more. This restricts what the metadata claims, not where it is served: a `resource_metadata` URL in the challenge may be on another https host, as before.
  - The authorization server's metadata is looked for at the RFC 8414 URL, then the OpenID Connect ones. For an issuer with a path, the path goes after the well-known suffix. The document's `issuer` must be identical to the issuer it was fetched for.
  - The server must offer PKCE with `S256`.
- **URLs from servers.** Every URL a server supplies must be https, or http on a loopback address. It is fetched through `aion/http-client:fetch-public`, which refuses internal addresses and here follows no redirect. A request carrying a code, a refresh token or client metadata is therefore never forwarded to another host.
- **An app's own rule about where to send.** `make-broker :url-checks` takes a list of functions, and `(oauth:add-url-check broker check)` adds one later. Each is called with the URL of every request before its host is looked up, and one that signals an error stops the request. **A check has to signal an error to refuse. Its return value is ignored,** so a predicate that returns NIL refuses nothing. The app gets the error as itself. The authorization endpoint that `start-sign-in` returns is chosen by the server and is not checked, because the user's browser goes there and the broker does not. During discovery an issuer that is refused is passed over for the next one the server names. A `disconnect` whose revocation is refused still deletes the tokens. `praxeon/mcp:oauth-token-source` uses this for `PRAXEON_OFFLINE` (#1459).
- **On Windows too.** `fetch-public` pins its connection on Windows as well (#536): aion/tls carries the TLS, and Windows decides whether to trust the server's certificate, so a sign-in works the same way on every platform. A certificate Windows refuses is signalled as a subclass of `aion/http-client:certificate-rejected`, such as `certificate-expired` or `certificate-untrusted-root`.
- **The client id.** It comes from the first of these that applies:
  1. a client pre-registered for the issuer (`:pre-registered`, an alist of issuer to client id);
  2. the app's client ID metadata document, when the server sets `client_id_metadata_document_supported`;
  3. a client registered earlier with the same issuer;
  4. a dynamic registration (RFC 7591), sending `application_type`.

  A registered client is never used with another issuer. The client id is recorded with each sign-in, and the code is redeemed with that client, so a sign-in finished on another instance of the app still works. The client store should be shared by an app's instances, so that the app registers one client per issuer, not one per instance.
- **Scopes.** The scopes come from the first source that has some: the caller's `:scopes`, the challenge's `scope`, then the protected resource's `scopes_supported`. The scopes of an earlier sign-in to the same connection are kept, so a step-up after an `insufficient_scope` 403 does not lose them. `offline_access` is added when the authorization server lists it.
- **Tokens.** A token is kept with the resource and the issuer it was issued for. `access-token` returns it only for that resource, or for a URL that resource covers under the prefix rule above, and only while the resource's protected-resource metadata still names that issuer. The metadata is cached per metadata URL and resource for the broker's `:metadata-lifetime`, one hour by default, and read again after the server refuses a token and after a sign-in, so the check does not cost a request on every call. Only a 200 with a JSON object is an answer. When a fetch fails, an expired answer is used for `:metadata-grace` seconds more (60 by default) and never renewed; after that `access-token` signals `oauth-error`, which `praxeon/mcp` reports as a call not run, until a fetch succeeds. A connection whose URL changes under the same name therefore needs a new sign-in. Tokens and the verifier are `aion/secret` values, and nothing is logged but connection names, issuers and outcomes.

## Known limitations

- **An MCP reply stream left open after the reply** is read until the read timeout, because `aion/http-client` reads a whole body. The call then fails, with outcome `:unknown` for a tool call. The specification says a server's final response SHOULD end the stream.
