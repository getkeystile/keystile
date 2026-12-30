/* scrypt (RFC 7914) from OpenSSL. See ADR 051. */

#include <stdint.h>
#include <string.h>

#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#if OPENSSL_VERSION_NUMBER < 0x30000000L
#error "keystile needs OpenSSL 3.0 or later"
#endif
#include <openssl/provider.h>

#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>

/* A library context of keystile's own, never freed: the default one follows
   openssl.cnf and OPENSSL_CONF, which can leave scrypt out. */
static OSSL_LIB_CTX *ctx = NULL;
static CRYPTO_ONCE once = CRYPTO_ONCE_STATIC_INIT;

/* The server computes once on its main thread, at start, before it listens.
   So this does not run in a thread while the process exits, when OpenSSL
   cleans up. Look at this again before changing that order. */
static void make_ctx(void)
{
  OSSL_LIB_CTX *c = OSSL_LIB_CTX_new();
  if (c != NULL && OSSL_PROVIDER_load(c, "default") != NULL)
    ctx = c;
  else
    OSSL_LIB_CTX_free(c);
}

/* Some 32-byte key, or None if OpenSSL fails. */
CAMLprim value keystile_scrypt(value password, value salt, value v_n,
                               value v_r, value v_p)
{
  CAMLparam2(password, salt);
  CAMLlocal2(key, res);
  size_t password_len = caml_string_length(password);
  size_t salt_len = caml_string_length(salt);
  uint64_t n = Long_val(v_n), r = Long_val(v_r), p = Long_val(v_p);
  /* What OpenSSL allocates: p blocks, and n + 2 for the work. */
  uint64_t max_memory = 128 * r * (n + 2 + p);
  unsigned char out[32];
  int ok = 0;

  ERR_set_mark();
  /* Copies: the GC may move the strings once the lock is released. */
  char *password_copy = OPENSSL_malloc(password_len + 1);
  unsigned char *salt_copy = OPENSSL_malloc(salt_len + 1);
  if (password_copy != NULL && salt_copy != NULL) {
    memcpy(password_copy, String_val(password), password_len);
    memcpy(salt_copy, String_val(salt), salt_len);
    caml_release_runtime_system();
    ok = CRYPTO_THREAD_run_once(&once, make_ctx) && ctx != NULL &&
         EVP_PBE_scrypt_ex(password_copy, password_len, salt_copy, salt_len, n,
                           r, p, max_memory, out, sizeof out, ctx, NULL) == 1;
    caml_acquire_runtime_system();
  }
  OPENSSL_clear_free(password_copy, password_len + 1);
  OPENSSL_clear_free(salt_copy, salt_len + 1);
  /* The caller learns only that it failed; the thread's queue of errors stays
     as it was. */
  ERR_pop_to_mark();

  if (ok) {
    key = caml_alloc_initialized_string(sizeof out, (const char *)out);
    res = caml_alloc_some(key);
  } else
    res = Val_none;
  OPENSSL_cleanse(out, sizeof out);
  CAMLreturn(res);
}
