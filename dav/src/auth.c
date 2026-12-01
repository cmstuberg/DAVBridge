/* libppcdav: the five-step sign-in interface, shared plumbing, and the app-password module.
 * Other modules: auth_nextcloud.c (Login Flow v2), auth_oauth.c (OAuth device code). */
#include "dav_internal.h"
#include "ppctls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void dav_secret_free(char *s) { if (s) { memset(s, 0, strlen(s)); free(s); } }

dav_auth *dav_auth_alloc(const dav_auth_ops *ops) {
  dav_auth *a = calloc(1, sizeof *a);
  if (!a) return NULL;
  a->ops = ops; a->poll_seconds = 5;
  dav_default_ua(a->ua, sizeof a->ua);
  return a;
}

int dav_auth_start(dav_auth *a, dav_prompt *out, dav_err *err) {
  if (!a || !out) return dav_seterr(err, DAV_EARG, 0, "no sign-in");
  memset(out, 0, sizeof *out);
  out->poll_seconds = a->poll_seconds;
  return a->ops->start ? a->ops->start(a, out, err) : 0;
}
int dav_auth_wait(dav_auth *a, int *done, dav_err *err) {
  if (!a || !done) return dav_seterr(err, DAV_EARG, 0, "no sign-in");
  *done = 0;
  return a->ops->wait ? a->ops->wait(a, done, err) : (*done = 1, 0);
}
int dav_auth_sign(dav_auth *a, dbuf *value, dav_err *err) {
  if (!a) return dav_seterr(err, DAV_EARG, 0, "no sign-in");
  return a->ops->sign(a, value, err);
}
int dav_auth_can_refresh(const dav_auth *a) { return a && a->ops->refresh != NULL; }
int dav_auth_refresh(dav_auth *a, dav_err *err) {
  if (!a) return dav_seterr(err, DAV_EARG, 0, "no sign-in");
  return a->ops->refresh ? a->ops->refresh(a, err) : 0;
}
int dav_auth_signout(dav_auth *a, dav_err *err) {
  int rc;
  if (!a) return dav_seterr(err, DAV_EARG, 0, "no sign-in");
  rc = a->ops->signout ? a->ops->signout(a, err) : 0;
  if (a->secret) {                                  /* forgotten locally whatever the server said */
    dav_secret_free(a->secret); a->secret = NULL; dav_auth_changed(a);
  }
  return rc;
}
int dav_auth_poll_seconds(const dav_auth *a) { return a && a->poll_seconds > 0 ? a->poll_seconds : 5; }
const char *dav_auth_method(const dav_auth *a) { return a ? a->ops->name : ""; }
const char *dav_auth_user(const dav_auth *a) { return a && a->user ? a->user : ""; }
const char *dav_auth_server(const dav_auth *a) { return a && a->server ? a->server : ""; }
const char *dav_auth_secret(const dav_auth *a) { return a ? a->secret : NULL; }
void dav_auth_set_log(dav_auth *a, void (*fn)(void *, const char *), void *ctx) { if (a) { a->log = fn; a->logctx = ctx; } }
void dav_auth_set_on_change(dav_auth *a, void (*fn)(void *, dav_auth *), void *ctx) { if (a) { a->on_change = fn; a->changectx = ctx; } }
void dav_auth_changed(dav_auth *a) { if (a->on_change) a->on_change(a->changectx, a); }
void dav_auth_set_user_agent(dav_auth *a, const char *ua) { if (a) snprintf(a->ua, sizeof a->ua, "%s", ua ? ua : ""); }
void dav_auth_free(dav_auth *a) {
  if (!a) return;
  if (a->ops->destroy) a->ops->destroy(a);
  dav_secret_free(a->secret);
  if (a->curl) curl_easy_cleanup((CURL *)a->curl);
  free(a->user); free(a->server); free(a);
}

void dav_form_add(dbuf *b, const char *name, const char *value) {
  static const char hex[] = "0123456789ABCDEF";
  const unsigned char *p;
  if (b->n) db_puts(b, "&");
  db_puts(b, name); db_puts(b, "=");
  for (p = (const unsigned char *)(value ? value : ""); *p; p++) {
    if ((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') ||
        *p == '-' || *p == '.' || *p == '_' || *p == '~') db_put(b, p, 1);
    else { char e[3]; e[0] = '%'; e[1] = hex[*p >> 4]; e[2] = hex[*p & 15]; db_put(b, e, 3); }
  }
}

int dav_auth_http(dav_auth *a, const char *method, const char *url, const char *form,
                  const char *authz, const char *const *extra, dav_resp *r, dav_err *err) {
  if (!a->curl) {
    if (ppctls_global_init() != CURLE_OK || !(a->curl = curl_easy_init())) {
      memset(r, 0, sizeof *r); return dav_seterr(err, DAV_ENET, 0, "curl init failed");
    }
  }
  return dav_http(a->curl, a->ua, 30, a->log, a->logctx, method, url, NULL,
                  form ? "application/x-www-form-urlencoded" : NULL,
                  form, form ? strlen(form) : 0, authz, extra, 0, r, err);
}

/* ---- app password: HTTP Basic over TLS ---- */
static int pw_sign(dav_auth *a, dbuf *v, dav_err *err) {
  dbuf raw = {0, 0, 0, 0};
  if (!a->secret) return dav_seterr(err, DAV_EAUTH, 0, "signed out");
  db_puts(&raw, a->user ? a->user : ""); db_puts(&raw, ":"); db_puts(&raw, a->secret);
  if (raw.oom) { db_free(&raw); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  db_puts(v, "Basic "); dav_base64((const unsigned char *)raw.p, raw.n, v);
  memset(raw.p, 0, raw.n); db_free(&raw);
  return v->oom ? dav_seterr(err, DAV_ENOMEM, 0, "out of memory") : 0;
}
int dav_auth_basic(dav_auth *a, dbuf *v, dav_err *err) { return pw_sign(a, v, err); }

static const dav_auth_ops pw_ops = { "password", NULL, NULL, pw_sign, NULL, NULL, NULL };

dav_auth *dav_auth_password_new(const char *user, const char *password) {
  dav_auth *a = dav_auth_alloc(&pw_ops);
  if (!a) return NULL;
  a->user = dav_strdup(user); a->secret = dav_strdup(password);
  if (!a->user || !a->secret) { dav_auth_free(a); return NULL; }
  return a;
}
