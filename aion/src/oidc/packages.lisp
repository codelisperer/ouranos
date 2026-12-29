;;;; packages.lisp --- aion/oidc: OpenID Connect sign-in, the part that needs no web server (#1505)

(cl:defpackage #:aion/oidc
  (:use #:cl)
  (:local-nicknames (#:http #:aion/http-client)
                    (#:evp #:aion/evp)
                    (#:rnd #:aion/random)
                    (#:secret #:aion/secret)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:provider #:make-provider #:provider-p #:provider-issuer #:provider-client-id
           #:provider-from-environment #:entra-issuer
           #:discover #:start-sign-in #:finish-sign-in #:pending-state #:pending-expired-p
           #:verify-id-token #:sign-out-url
           #:identity #:identity-claims #:identity-id-token #:identity-subject #:identity-claim
           #:identity-roles #:identity-groups #:identity-organizations
           #:sign-in-refused #:sign-in-refused-reason #:sign-in-refused-detail
           #:sign-in-refused-code #:sign-in-refused-provider-code)
  (:shadow #:identity)
  (:documentation
   "Signs an app's own users in through an OpenID Connect provider, such as Keycloak or Microsoft
Entra ID: discovery, the authorization code flow with PKCE, the token exchange, the checks of the ID
token, and the address that signs the user out at the provider (#1505). hyperion/oidc has the routes.

aion/oauth is the other direction: it lets a user who is already signed in connect an account on
another service.

The signature of an ID token is checked by the system's OpenSSL (aion/evp), so the check is inside a
FIPS 140-3 boundary on a host that has one. There is no other implementation to fall back to.

START-SIGN-IN returns the address to send the browser to and a PENDING, a plist of strings and
integers that the app keeps in that browser's own session. FINISH-SIGN-IN takes the PENDING and what
the browser came back with, and returns an IDENTITY. Every refusal is SIGN-IN-REFUSED, whose report
never holds a token, an authorization code or a secret."))
