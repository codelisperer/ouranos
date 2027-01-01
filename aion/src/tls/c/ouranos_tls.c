/* ouranos_tls.c -- the functions aion/tls needs from mbedTLS and cannot reach through CFFI (#125).
 *
 * build-mbedtls.lisp compiles this into the same library as mbedTLS's 110 sources, with the
 * same compiler, so nothing needs a C compiler when the Lisp system loads. It is kept to what
 * the binding needs. Each function exists for one of four reasons:
 *
 *   1. ALLOCATION. mbedTLS contexts are allocated by the caller and initialised in place, and
 *      their sizes depend on the build configuration. The library exports no size, so these
 *      functions allocate with the size the compiler knows, then call the matching init.
 *   2. INLINE FUNCTIONS. Some of ssl.h's configuration functions are `static inline', so they
 *      are not in the library's export table. These wrappers export the ones the binding uses.
 *   3. THREADING ON WINDOWS. mbedTLS has a built-in threading implementation only for pthreads.
 *      On Windows it calls the functions registered with mbedtls_threading_set_alt; ours are
 *      over SRWLOCK and CONDITION_VARIABLE.
 *   4. KEYS AND CERTIFICATES. Generating a key goes through PSA, whose key-attribute setters
 *      are all static inline; a certificate's subject alternative names and extended key
 *      usages are linked lists; and a parsed certificate's subject and serial are fields of
 *      its struct. All of these are done here, so the binding touches none of those layouts.
 *
 * Every name starts with ouranos_tls_. build-mbedtls.lisp exports that prefix alongside
 * mbedtls_ and psa_ when it writes the Windows .def, and checks for these symbols after every
 * build. */

#include <stdlib.h>
#include <string.h>

#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"
#include "mbedtls/x509_crl.h"
#include "mbedtls/pk.h"
#include "mbedtls/threading.h"
#include "mbedtls/x509.h"
#include "mbedtls/ssl_ticket.h"
#include "psa/crypto.h"

/* Raised whenever a function here is added, removed or changes meaning, and whenever mbedtls.pin
 * moves, so the binding can refuse a library built from a different version of this file or from
 * an earlier mbedTLS. 5 is mbedTLS 4.1.2. */
int ouranos_tls_shim_version(void)
{
    return 5;
}

/* Which threading implementation this library was built with: 1 for pthreads, 2 for the
 * Windows implementation below, 0 for none. The binding checks it is not 0, so a library
 * built without ouranos_tls_config.h is refused rather than used unsafely from two threads. */
int ouranos_tls_threading_kind(void)
{
#if defined(MBEDTLS_THREADING_PTHREAD)
    return 1;
#elif defined(MBEDTLS_THREADING_ALT)
    return 2;
#else
    return 0;
#endif
}

/* --- 1. allocation ---------------------------------------------------------------- */

mbedtls_ssl_context *ouranos_tls_ssl_new(void)
{
    mbedtls_ssl_context *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_ssl_init(p);
    return p;
}

void ouranos_tls_ssl_free(mbedtls_ssl_context *p)
{
    if (p != NULL) { mbedtls_ssl_free(p); free(p); }
}

mbedtls_ssl_config *ouranos_tls_config_new(void)
{
    mbedtls_ssl_config *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_ssl_config_init(p);
    return p;
}

void ouranos_tls_config_free(mbedtls_ssl_config *p)
{
    if (p != NULL) { mbedtls_ssl_config_free(p); free(p); }
}

mbedtls_x509_crt *ouranos_tls_crt_new(void)
{
    mbedtls_x509_crt *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_x509_crt_init(p);
    return p;
}

void ouranos_tls_crt_free(mbedtls_x509_crt *p)
{
    if (p != NULL) { mbedtls_x509_crt_free(p); free(p); }
}

mbedtls_x509_crl *ouranos_tls_crl_new(void)
{
    mbedtls_x509_crl *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_x509_crl_init(p);
    return p;
}

void ouranos_tls_crl_free(mbedtls_x509_crl *p)
{
    if (p != NULL) { mbedtls_x509_crl_free(p); free(p); }
}

mbedtls_pk_context *ouranos_tls_pk_new(void)
{
    mbedtls_pk_context *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_pk_init(p);
    return p;
}

void ouranos_tls_pk_free(mbedtls_pk_context *p)
{
    if (p != NULL) { mbedtls_pk_free(p); free(p); }
}

/* --- 2. inline functions ----------------------------------------------------------- */

/* The protocol range, as mbedtls_ssl_protocol_version values (0x0303 for TLS 1.2, 0x0304
 * for TLS 1.3). Both setters are static inline in ssl.h. */
void ouranos_tls_conf_version_range(mbedtls_ssl_config *conf, int min, int max)
{
    mbedtls_ssl_conf_min_tls_version(conf, (mbedtls_ssl_protocol_version) min);
    mbedtls_ssl_conf_max_tls_version(conf, (mbedtls_ssl_protocol_version) max);
}

/* The version a finished handshake agreed, in the same encoding. Inline in ssl.h. */
int ouranos_tls_version_number(const mbedtls_ssl_context *ssl)
{
    return (int) mbedtls_ssl_get_version_number(ssl);
}

/* Whether the handshake has finished. Inline in ssl.h. */
int ouranos_tls_handshake_over(mbedtls_ssl_context *ssl)
{
    return mbedtls_ssl_is_handshake_over(ssl);
}

/* The DER bytes of the first certificate in CRT, and their length through LEN. The pointer is
 * into CRT's own storage and is valid while CRT is. For checking which certificate a peer
 * presented, byte for byte. */
const unsigned char *ouranos_tls_crt_der(const mbedtls_x509_crt *crt, size_t *len)
{
    *len = crt->raw.len;
    return crt->raw.p;
}

/* The certificate after CRT in its chain, or NULL after the last one. For walking the chain a
 * peer presented, so a caller that verifies it can pass the intermediates along (#536). */
const mbedtls_x509_crt *ouranos_tls_crt_next(const mbedtls_x509_crt *crt)
{
    return crt->next;
}

/* Make the server config CONF issue COUNT TLS 1.3 session tickets after each handshake, from a
 * new ticket context written to *OUT, which the caller frees with ouranos_tls_ticket_free once no
 * connection uses CONF. A server sends tickets as OpenSSL servers and CDNs do, so a client's
 * handling of them can be tested against our own server (#536). 0, or an mbedTLS error. */
int ouranos_tls_conf_session_tickets(mbedtls_ssl_config *conf, int count,
                                     mbedtls_ssl_ticket_context **out)
{
    mbedtls_ssl_ticket_context *t = calloc(1, sizeof(*t));
    int rc;
    if (t == NULL) {
        return MBEDTLS_ERR_SSL_ALLOC_FAILED;
    }
    mbedtls_ssl_ticket_init(t);
    rc = mbedtls_ssl_ticket_setup(t, PSA_ALG_GCM, PSA_KEY_TYPE_AES, 256, 86400);
    if (rc != 0) {
        mbedtls_ssl_ticket_free(t);
        free(t);
        return rc;
    }
    mbedtls_ssl_conf_session_tickets_cb(conf, mbedtls_ssl_ticket_write, mbedtls_ssl_ticket_parse, t);
    mbedtls_ssl_conf_new_session_tickets(conf, (uint16_t) count);
    *out = t;
    return 0;
}

void ouranos_tls_ticket_free(mbedtls_ssl_ticket_context *t)
{
    if (t != NULL) {
        mbedtls_ssl_ticket_free(t);
        free(t);
    }
}

/* --- 4. keys and certificates ------------------------------------------------------ */

/* 0 when KEY is the private key for the public key in CRT's first certificate, otherwise a
 * negative mbedTLS error code. CRT's key is a field of the certificate struct, which the
 * binding cannot address without its layout. */
int ouranos_tls_crt_check_key(const mbedtls_x509_crt *crt, const mbedtls_pk_context *key)
{
    return mbedtls_pk_check_pair(&crt->pk, key);
}

/* CRT's subject distinguished name, written into BUF as text such as "CN=Client, O=Example",
 * NUL-terminated. Returns the length written, without the NUL, or a negative mbedTLS error code
 * when BUF is too small. */
int ouranos_tls_crt_subject(const mbedtls_x509_crt *crt, char *buf, size_t size)
{
    return mbedtls_x509_dn_gets(buf, size, &crt->subject);
}

/* The octets of CRT's serial number as the certificate encodes them, and their count through
 * LEN. The pointer is into CRT's own storage and is valid while CRT is. */
const unsigned char *ouranos_tls_crt_serial(const mbedtls_x509_crt *crt, size_t *len)
{
    *len = crt->serial.len;
    return crt->serial.p;
}

/* Give the certificate being written an extended key usage extension listing id-kp-serverAuth
 * when SERVER_AUTH is not 0 and id-kp-clientAuth when CLIENT_AUTH is not 0 (RFC 5280 section
 * 4.2.1.12). At least one must be set. The extension is encoded into CTX before this returns. */
int ouranos_tls_x509write_set_eku(mbedtls_x509write_cert *ctx, int server_auth, int client_auth)
{
    /* 1.3.6.1.5.5.7.3.1 and 1.3.6.1.5.5.7.3.2, DER-encoded without the tag and length. */
    static unsigned char server_oid[] = { 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
    static unsigned char client_oid[] = { 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02 };
    mbedtls_asn1_sequence usages[2];
    int n = 0;

    memset(usages, 0, sizeof usages);
    if (server_auth) {
        usages[n].buf.tag = MBEDTLS_ASN1_OID;
        usages[n].buf.p = server_oid;
        usages[n].buf.len = sizeof server_oid;
        n++;
    }
    if (client_auth) {
        usages[n].buf.tag = MBEDTLS_ASN1_OID;
        usages[n].buf.p = client_oid;
        usages[n].buf.len = sizeof client_oid;
        n++;
    }
    if (n == 0) return MBEDTLS_ERR_X509_BAD_INPUT_DATA;
    if (n == 2) usages[0].next = &usages[1];
    return mbedtls_x509write_crt_set_ext_key_usage(ctx, usages);
}

/* Generate an ECDSA key on P-256 into PK, which must be freshly made by ouranos_tls_pk_new.
 * The key is generated as a volatile PSA key, copied into PK, and destroyed, so nothing is
 * left in the PSA key store. Returns 0, or a negative PSA or mbedTLS error code. */
int ouranos_tls_pk_generate_ec_p256(mbedtls_pk_context *pk)
{
    psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
    mbedtls_svc_key_id_t id;
    psa_status_t status;
    int rc;

    psa_set_key_type(&attributes, PSA_KEY_TYPE_ECC_KEY_PAIR(PSA_ECC_FAMILY_SECP_R1));
    psa_set_key_bits(&attributes, 256);
    psa_set_key_usage_flags(&attributes, PSA_KEY_USAGE_SIGN_HASH | PSA_KEY_USAGE_SIGN_MESSAGE
                                         | PSA_KEY_USAGE_VERIFY_HASH | PSA_KEY_USAGE_EXPORT);
    psa_set_key_algorithm(&attributes, PSA_ALG_ECDSA(PSA_ALG_ANY_HASH));
    status = psa_generate_key(&attributes, &id);
    if (status != PSA_SUCCESS) return (int) status;
    rc = mbedtls_pk_copy_from_psa(id, pk);
    psa_destroy_key(id);
    return rc;
}

mbedtls_x509write_cert *ouranos_tls_x509write_new(void)
{
    mbedtls_x509write_cert *p = malloc(sizeof *p);
    if (p != NULL) mbedtls_x509write_crt_init(p);
    return p;
}

void ouranos_tls_x509write_free(mbedtls_x509write_cert *p)
{
    if (p != NULL) { mbedtls_x509write_crt_free(p); free(p); }
}

/* Give the certificate being written a subject alternative name: DNS_NAME if it is not NULL,
 * and the IPv4 address IPV4 (4 octets, network order) if it is not NULL. The extension is
 * encoded into CTX before this returns, so the arguments need not outlive the call. */
int ouranos_tls_x509write_set_san(mbedtls_x509write_cert *ctx, const char *dns_name,
                                  const unsigned char *ipv4)
{
    mbedtls_x509_san_list names[2];
    int n = 0;

    memset(names, 0, sizeof names);
    if (dns_name != NULL) {
        names[n].node.type = MBEDTLS_X509_SAN_DNS_NAME;
        names[n].node.san.unstructured_name.p = (unsigned char *) dns_name;
        names[n].node.san.unstructured_name.len = strlen(dns_name);
        n++;
    }
    if (ipv4 != NULL) {
        names[n].node.type = MBEDTLS_X509_SAN_IP_ADDRESS;
        names[n].node.san.unstructured_name.p = (unsigned char *) ipv4;
        names[n].node.san.unstructured_name.len = 4;
        n++;
    }
    if (n == 2) names[0].next = &names[1];
    return mbedtls_x509write_crt_set_subject_alternative_name(ctx, n > 0 ? names : NULL);
}

/* --- 3. threading on Windows ------------------------------------------------------- */

#if defined(MBEDTLS_THREADING_ALT)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

/* threading_alt.h declares these types as one pointer each, to keep <windows.h> out of every
 * mbedTLS source. A negative array size fails the compile if the shapes ever disagree. */
typedef char ouranos_tls_mutex_size_check[sizeof(SRWLOCK) == sizeof(mbedtls_platform_mutex_t) ? 1 : -1];
typedef char ouranos_tls_cond_size_check[
    sizeof(CONDITION_VARIABLE) == sizeof(mbedtls_platform_condition_variable_t) ? 1 : -1];

static int win_mutex_init(mbedtls_platform_mutex_t *m)
{
    InitializeSRWLock((PSRWLOCK) m);
    return 0;
}

/* An SRWLOCK holds no resources, so there is nothing to release. */
static void win_mutex_destroy(mbedtls_platform_mutex_t *m)
{
    (void) m;
}

static int win_mutex_lock(mbedtls_platform_mutex_t *m)
{
    AcquireSRWLockExclusive((PSRWLOCK) m);
    return 0;
}

static int win_mutex_unlock(mbedtls_platform_mutex_t *m)
{
    ReleaseSRWLockExclusive((PSRWLOCK) m);
    return 0;
}

static int win_cond_init(mbedtls_platform_condition_variable_t *c)
{
    InitializeConditionVariable((PCONDITION_VARIABLE) c);
    return 0;
}

/* A CONDITION_VARIABLE holds no resources either. */
static void win_cond_destroy(mbedtls_platform_condition_variable_t *c)
{
    (void) c;
}

static int win_cond_signal(mbedtls_platform_condition_variable_t *c)
{
    WakeConditionVariable((PCONDITION_VARIABLE) c);
    return 0;
}

static int win_cond_broadcast(mbedtls_platform_condition_variable_t *c)
{
    WakeAllConditionVariable((PCONDITION_VARIABLE) c);
    return 0;
}

static int win_cond_wait(mbedtls_platform_condition_variable_t *c, mbedtls_platform_mutex_t *m)
{
    return SleepConditionVariableSRW((PCONDITION_VARIABLE) c, (PSRWLOCK) m, INFINITE, 0)
           ? 0 : MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

#endif

/* Must be called once, before any other mbedTLS function, including psa_crypto_init. On
 * Windows it registers the functions above; mbedTLS's documentation requires that to happen
 * on the main thread before anything else. With pthreads there is nothing to register. Safe
 * to call more than once: only the first call registers. Returns 0. */
int ouranos_tls_setup(void)
{
#if defined(MBEDTLS_THREADING_ALT)
    static int registered = 0;
    if (!registered) {
        mbedtls_threading_set_alt(win_mutex_init, win_mutex_destroy,
                                  win_mutex_lock, win_mutex_unlock,
                                  win_cond_init, win_cond_destroy,
                                  win_cond_signal, win_cond_broadcast, win_cond_wait);
        registered = 1;
    }
#endif
    return 0;
}
