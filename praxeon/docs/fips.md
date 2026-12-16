# FIPS 140-3 deployments of the offline service

This document is for anyone deploying Praxeon's offline retrieval service (#1454) where FIPS 140-3
applies. It says where TLS ends, and which cryptography in the service is inside the validated
module. It also lists the cryptography that is not inside the module, with what is to be done
about each use (#1463).

In a FIPS 140-3 deployment, only cryptography done by a validated module counts. On a Red Hat
Universal Base Image (UBI) 9 host in FIPS mode, that module is the system OpenSSL with its FIPS
provider. Cryptography done in Lisp, by Ironclad or by code in this repository, is outside it.

## TLS ends in front of the service

The maintainer ruled on #1463 (2026-12-16):

- TLS terminates in front of the service, at a FIPS-mode proxy or at the cluster's ingress.
- The service listens on plain HTTP inside the cluster.
- `aion/tls`, which is built on mbedTLS, stays as it is. An OpenSSL backend behind `aion/tls`
  is not planned. It is reconsidered only if a deployment requires the service itself to
  terminate TLS.

So a FIPS deployment must:

1. Put a proxy or ingress that runs in FIPS mode in front of the service, and terminate every
   client connection there.
2. Not expose the service's port outside the cluster or pod network. The service has no TLS of
   its own in this deployment, so a client that reaches the port directly sends its requests,
   session ids included, in clear text.
3. Not configure TLS in the service. Hyperion's servers serve plain HTTP and leave TLS to what is
   in front of them (#125). The one TLS server implementation in this repository, `aion/tls`,
   is not inside the FIPS boundary.

What this means for each place the service makes or accepts a connection, on Linux, at `main`
16161bf6:

| Connection | Library | Inside the FIPS boundary |
|---|---|---|
| Clients to the service | the proxy or ingress in front of it | yes, when the proxy runs in FIPS mode on a FIPS host |
| The service to llama-server, Tika and Postgres in the cluster | plain HTTP, or Postgres's own protocol | no cryptography is used |
| The service to an https URL | `aion/http-client`, which uses cl+ssl, and so the system's libssl | yes, on a FIPS host, because cl+ssl calls the system OpenSSL |

`aion/http-client` uses `aion/tls` only on macOS and Windows (`aion/aion.asd`, the
`(:feature (:or :os-windows :os-macosx) "aion/tls")` lines). On Linux it does not load it.
The offline service should make no outbound https request at all. #1459 refuses outbound
calls at runtime.

## Cryptography inside the service

Each use below was read at `main` 16161bf6. The systems the service loads are `praxeon`,
`praxeon/retrieval` and `praxeon/tika`, plus `praxeon/web` and `hyperion` when it serves its
own web pages. "Security-relevant" means a wrong result, or a value someone else could
predict, would let a party do something it is not allowed to do.

| Where | What | Security-relevant | What is to be done |
|---|---|---|---|
| Model manifest (#1458) | SHA-256 of each model file, checked at startup | yes: it decides which file llama-server may load | through OpenSSL's EVP interface, written as part of #1458 |
| `praxeon/src/ceiling.lisp`, `aion/signature` | Ed25519 verification of a signed spend grant (Ironclad) | yes: it decides what an agent may spend | signed grants are not used in a FIPS deployment; see "Signed grants and random numbers" |
| `aion/random`: session ids and stream tickets in `praxeon/src/web-session.lisp`, the quoting nonce in `praxeon/src/source.lisp` | random octets from Ironclad's `:os` generator, which reads `/dev/urandom` | yes: a session id or ticket is a bearer secret, and the nonce must not be guessable by the text it quotes | call `aion/random/openssl:use-openssl-random` at start, with `:require-fips t` (#1484); see "Signed grants and random numbers" |
| `aion/random`: a held turn's id (`praxeon/src/hold.lisp`), trace and span ids (`praxeon/src/trace/tracer.lisp`), the image file name (`praxeon/src/image.lisp`), the start probe's nonce (`hyperion/src/server.lisp`), the page epoch (`praxeon/src/web.lisp`) | random octets, as above | no: each is an identifier that must be unique, and none grants access by itself. A held turn is continued only by its own principal (`wrong-principal`) | none |
| `praxeon/src/results.lisp` | a result handle, 8 random octets from Ironclad's default generator | no: a handle finds a result only in its own conversation (`find-result`) | none |
| `praxeon/src/retrieval/corpus.lisp` | SHA-256 of a section's text, as its fingerprint, and of a table and corpus name, as an advisory lock key (Ironclad) | no: a collision would make one section look unchanged or two corpora share a lock. Nobody outside the service chooses these inputs to gain anything | none |
| `aion/websocket` | SHA-1 in the WebSocket opening handshake, written in Lisp | no: RFC 6455 section 10.3 says the value only shows the server read the key | none |

Ironclad is used by systems that are not part of the offline service. They are listed here
so that nobody adds one to the service without reading this document first:

- `hyperion/src/auth-db.lisp`: PBKDF2 password hashing.
- `hyperion/src/auth-email.lisp`: SHA-256 of a sign-in token.
- `hermes`: HMAC and SHA-256 for S3 request signing, and for webhook signatures from payment and
  messaging providers.
- `aion/oauth`: the PKCE challenge.
- `praxeon/claude-code`: a SHA-256 cache key.

Each of these is security-relevant, so the service must not load any of them in a FIPS deployment
until it is moved to OpenSSL.

## Signed grants and random numbers

- **Signed grants are not used in a FIPS deployment.** Grants are signed with Ed25519, and
  Ed25519 is not among the algorithms validated for the RHEL 9 OpenSSL FIPS provider. The
  certificate page for #5573 lists no EdDSA. So moving the verification into OpenSSL would
  still not make it an approved operation. A FIPS deployment does not use `praxeon/ceiling`'s
  signed grants (`make-ed25519-verifier`, `decode-grant-token`). A service whose models run
  locally has no provider bill for a ceiling to bound. A signed grant usable under FIPS needs a grant format with an approved
  signature, such as ECDSA P-256 through OpenSSL. That would be a new format, and it is not
  planned.
- **Random numbers for secrets come from OpenSSL once the service asks for it.** By default
  `aion/random` reads the kernel's generator through Ironclad. The validated module's own DRBG,
  an AES-256 CTR_DRBG, is reached through `RAND_bytes`, according to the #5573 security policy,
  section 2.8. The service calls `(aion/random/openssl:use-openssl-random :require-fips t)` once
  at start (#1484), and from then on every octet `aion/random` returns, for session ids, stream
  tickets and quoting nonces among the rest, comes from `RAND_bytes`.
  - The call refuses, and leaves the source unchanged, when libcrypto cannot be loaded, when
    `RAND_bytes` fails, or when `EVP_default_properties_is_fips_enabled` says the FIPS provider is
    not in use.
  - A later failure of `RAND_bytes` signals `aion/random:random-source-failed`. It never falls
    back to the kernel's generator or returns fewer octets.
  - It is not the default on Linux: `aion/random` must load without OpenSSL for the desktop
    builds, and whether FIPS applies depends on the deployment, not on the operating system.

## Certificate status

The validated module is "Red Hat Enterprise Linux 9 - OpenSSL FIPS Provider", NIST CMVP
certificate #5573, read on 2026-12-16 at
<https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/5573>:

- standard FIPS 140-3, overall level 1, status Active;
- first validated 11/9/2026, sunset date 10/28/2029;
- the approved algorithms include SHA2-256, HMAC-SHA2-256, PBKDF and the counter, hash and HMAC
  DRBGs. EdDSA is not listed.

Red Hat's compliance page, <https://access.redhat.com/compliance/fips>, maps each RHEL 9 minor
release to a package of this module, and notes that it was formerly certificate #4857, which is
now Historical. The module version Red Hat's page gives is the one on #4857, and it differs
from the version in the #5573 security policy. Before certifying an image, compare the
`fips.so` installed in it with the version in the #5573 security policy, and with Red Hat's page
at that time.

## The UBI 9.5 TLS failures

Iron Bank's ubi9 repository has issue 124, "TLS handshake errors with openssl and curl using
FIPS provider after image version upgrade to 9.5":
<https://repo1.dso.mil/dsop/redhat/ubi/9.x/ubi9/-/issues/124>.

- It reports that, in FIPS mode on the 9.5 image, `openssl list -providers` failed at startup
  and `curl` failed its TLS handshake. Both worked without FIPS.
- The issue was closed on 2025-01-17. Its comments, which would say what fixed it and in which
  image, need a repo1 login, and were not read for this document.

The failure was in OpenSSL's provider set-up on the image. So it would affect any program on
that image that uses the system OpenSSL in FIPS mode, including a proxy that terminates TLS.
It does not affect `aion/tls`, which does not use OpenSSL and is not on the FIPS path. Before
choosing the image that runs the proxy, read the issue's resolution with a repo1 login, and run
`openssl list -providers` in FIPS mode on that image.
