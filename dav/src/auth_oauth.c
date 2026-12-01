/* libppcdav: OAuth 2.0 device authorization grant (RFC 8628) sign-in module.
 *   start    [metadata from the issuer] POST device endpoint -> user code + web address
 *   wait     POST token endpoint (device_code grant) -> authorization_pending / slow_down /
 *            access_denied / expired_token, or the tokens
 *   sign     "Bearer <access token>", refreshed first when it is about to expire
 *   refresh  POST token endpoint (refresh_token grant); refresh tokens may rotate
 *   signout  RFC 7009 revocation of the refresh token, when the provider has an endpoint
 * Every endpoint must be https. Tokens and device codes are never logged. */
#include "dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

#define DEVICE_GRANT "urn:ietf:params:oauth:grant-type:device_code"

typedef struct {
  char *issuer, *device_ep, *token_ep, *revoke_ep, *client_id, *client_secret, *scope;
  char *device_code;
  time_t code_expires, next_poll;
  char *access;
  time_t access_expires;   /* 0: unknown (refresh only when a server says 401) */
  int discovered;
} oa_priv;

static int is_https(const char *u) { return u && !strncasecmp(u, "https://", 8) && u[8]; }
static char *dup_or_null(const char *s) { return s && *s ? dav_strdup(s) : NULL; }

static void oa_client(const oa_priv *p, dbuf *form) {
  dav_form_add(form, "client_id", p->client_id);
  if (p->client_secret) dav_form_add(form, "client_secret", p->client_secret);   /* client_secret_post */
}

/* Read endpoints from the issuer's metadata (OpenID Connect discovery, then RFC 8414). */
static int oa_discover(dav_auth *a, dav_err *err) {
  oa_priv *p = a->priv; int i, rc = 0;
  if (p->discovered || (p->token_ep && (p->device_ep || !p->issuer))) return 0;
  if (!p->issuer) return dav_seterr(err, DAV_EARG, 0, "no issuer or token endpoint");
  for (i = 0; i < 2; i++) {
    dbuf u = {0, 0, 0, 0}; dav_resp r; dav_json *j; const char *iss, *dev, *tok, *rev;
    size_t n = strlen(p->issuer);
    while (n && p->issuer[n - 1] == '/') n--;
    if (i == 0) { db_put(&u, p->issuer, n); db_puts(&u, "/.well-known/openid-configuration"); }
    else {   /* RFC 8414: https://host/.well-known/oauth-authorization-server/<path> */
      char o[512]; const char *path;
      dav_url_origin(p->issuer, o, sizeof o); path = p->issuer + strlen(o);
      db_puts(&u, o); db_puts(&u, "/.well-known/oauth-authorization-server");
      if (*path && strcmp(path, "/")) db_put(&u, path, (size_t)(p->issuer + n - path));
    }
    if (u.oom) { db_free(&u); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
    { int hr = dav_auth_http(a, "GET", u.p, NULL, NULL, NULL, &r, err);
      db_free(&u);
      if (hr) { dav_resp_free(&r); return hr; } }
    if (r.status != 200) {                    /* keep an earlier, more telling error */
      if (!rc) rc = dav_status_err(r.status, "sign-in provider metadata", err);
      dav_resp_free(&r); continue;
    }
    j = dav_json_parse(r.body.p, r.body.n);
    dav_resp_free(&r);
    iss = dav_json_str(j, "issuer");
    dev = dav_json_str(j, "device_authorization_endpoint");
    tok = dav_json_str(j, "token_endpoint");
    rev = dav_json_str(j, "revocation_endpoint");
    /* the metadata must be about the issuer we asked (RFC 8414 section 3.3) */
    if (!iss || strncmp(iss, p->issuer, n) || (iss[n] && strcmp(iss + n, "/"))) {
      dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "the provider's metadata names another issuer");
    }
    if (!is_https(tok) || (dev && !is_https(dev)) || (rev && !is_https(rev))) {
      dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "the provider lists an endpoint that isn't https");
    }
    if (!p->token_ep) p->token_ep = dav_strdup(tok);
    if (!p->device_ep && dev) p->device_ep = dav_strdup(dev);
    if (!p->revoke_ep && rev) p->revoke_ep = dav_strdup(rev);
    dav_json_free(j);
    if (!p->token_ep) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    p->discovered = 1;
    return 0;
  }
  return rc ? rc : dav_seterr(err, DAV_EDISCOVER, 0, "no sign-in metadata at the issuer");
}

/* An OAuth error reply ({"error": "..."}); returns the code, or "" when the body isn't one. */
static void oa_error(const dav_resp *r, char *code, size_t cap) {
  dav_json *j = dav_json_parse(r->body.p, r->body.n); const char *e = dav_json_str(j, "error");
  snprintf(code, cap, "%s", e ? e : "");
  dav_json_free(j);
}

/* Take the tokens from a 200 token reply. */
static int oa_tokens(dav_auth *a, dav_resp *r, dav_err *err) {
  oa_priv *p = a->priv; dav_json *j = dav_json_parse(r->body.p, r->body.n);
  const char *at = dav_json_str(j, "access_token"), *tt = dav_json_str(j, "token_type"),
             *rt = dav_json_str(j, "refresh_token");
  double ex = 0; int rc = 0;
  if (!at || !*at) rc = dav_seterr(err, DAV_EPARSE, 0, "no access token in the provider's reply");
  else if (!tt || strcasecmp(tt, "Bearer")) rc = dav_seterr(err, DAV_EUNSUPPORTED, 0, "the provider's token isn't a Bearer token");
  else {
    dav_secret_free(p->access);
    p->access = dav_strdup(at);
    p->access_expires = !dav_json_num(j, "expires_in", &ex) && ex > 0 ? time(NULL) + (time_t)ex : 0;
    if (rt && *rt) { dav_secret_free(a->secret); a->secret = dav_strdup(rt); }   /* new or rotated */
    if (!p->access || (rt && *rt && !a->secret)) rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    else if (rt && *rt) dav_auth_changed(a);
  }
  { dav_json *k; for (k = j ? j->kids : NULL; k; k = k->next) if (k->str) memset(k->str, 0, strlen(k->str)); }
  dav_json_free(j);
  if (r->body.p) memset(r->body.p, 0, r->body.n);
  return rc;
}

static void oa_end_flow(oa_priv *p) { dav_secret_free(p->device_code); p->device_code = NULL; }

static int oa_start(dav_auth *a, dav_prompt *out, dav_err *err) {
  oa_priv *p = a->priv; dbuf form = {0, 0, 0, 0}; dav_resp r; dav_json *j; int rc; double d;
  const char *dc, *uc, *vu, *vc;
  oa_end_flow(p);
  if ((rc = oa_discover(a, err))) return rc;
  if (!p->device_ep) return dav_seterr(err, DAV_EUNSUPPORTED, 0, "this provider has no device sign-in");
  oa_client(p, &form);
  if (p->scope) dav_form_add(&form, "scope", p->scope);
  if (form.oom) { db_free(&form); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", p->device_ep, form.p, NULL, NULL, &r, err);
  db_free(&form);
  if (rc) { dav_resp_free(&r); return rc; }
  if (r.status != 200) {
    char code[64]; oa_error(&r, code, sizeof code);
    rc = code[0] ? dav_seterr(err, DAV_EAUTH, r.status, "the provider refused the sign-in (%s)", code)
                 : dav_status_err(r.status, "device sign-in", err);
    dav_resp_free(&r); return rc;
  }
  j = dav_json_parse(r.body.p, r.body.n);
  dav_resp_free(&r);
  dc = dav_json_str(j, "device_code"); uc = dav_json_str(j, "user_code");
  vu = dav_json_str(j, "verification_uri");
  if (!vu) vu = dav_json_str(j, "verification_url");      /* Google's older name */
  vc = dav_json_str(j, "verification_uri_complete");
  if (!dc || !*dc || !uc || !*uc || !is_https(vu)) { dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "not a device sign-in reply"); }
  if (strlen(vu) >= sizeof out->url || strlen(uc) >= sizeof out->code) { dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "sign-in address or code too long"); }
  strcpy(out->url, vu); strcpy(out->code, uc);
  if (is_https(vc) && strlen(vc) < sizeof out->url_complete) strcpy(out->url_complete, vc);
  a->poll_seconds = !dav_json_num(j, "interval", &d) && d >= 1 && d <= 300 ? (int)d : 5;
  out->poll_seconds = a->poll_seconds;
  out->expires_in = !dav_json_num(j, "expires_in", &d) && d > 0 ? (int)d : 600;
  p->device_code = dav_strdup(dc);
  dav_json_free(j);
  if (!p->device_code) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  p->code_expires = time(NULL) + out->expires_in;
  p->next_poll = time(NULL) + a->poll_seconds;
  return 0;
}

static int oa_wait(dav_auth *a, int *done, dav_err *err) {
  oa_priv *p = a->priv; dbuf form = {0, 0, 0, 0}; dav_resp r; int rc; time_t now = time(NULL);
  char code[64];
  if (!p->device_code) {
    if (p->access) { *done = 1; return 0; }
    return dav_seterr(err, DAV_EARG, 0, "sign-in not started");
  }
  if (now >= p->code_expires) { oa_end_flow(p); return dav_seterr(err, DAV_EAUTH, 0, "the sign-in code expired; start again"); }
  if (now < p->next_poll) return 0;
  p->next_poll = now + a->poll_seconds;
  dav_form_add(&form, "grant_type", DEVICE_GRANT);
  dav_form_add(&form, "device_code", p->device_code);
  oa_client(p, &form);
  if (form.oom) { db_free(&form); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", p->token_ep, form.p, NULL, NULL, &r, err);
  memset(form.p, 0, form.n); db_free(&form);
  if (rc) { dav_resp_free(&r); return rc; }
  if (r.status == 200) {
    rc = oa_tokens(a, &r, err); dav_resp_free(&r);
    if (!rc) { oa_end_flow(p); *done = 1; }
    return rc;
  }
  oa_error(&r, code, sizeof code);
  if (!code[0]) { rc = dav_status_err(r.status, "device sign-in poll", err); dav_resp_free(&r); return rc; }
  dav_resp_free(&r);
  if (!strcmp(code, "authorization_pending")) return 0;
  if (!strcmp(code, "slow_down")) {                     /* RFC 8628 3.5: +5 s from now on */
    a->poll_seconds += 5; p->next_poll = now + a->poll_seconds; return 0;
  }
  oa_end_flow(p);
  if (!strcmp(code, "access_denied")) return dav_seterr(err, DAV_EAUTH, 0, "the sign-in was declined");
  if (!strcmp(code, "expired_token")) return dav_seterr(err, DAV_EAUTH, 0, "the sign-in code expired; start again");
  return dav_seterr(err, DAV_EAUTH, 0, "the provider refused the sign-in (%s)", code);
}

static int oa_refresh(dav_auth *a, dav_err *err) {
  oa_priv *p = a->priv; dbuf form = {0, 0, 0, 0}; dav_resp r; int rc; char code[64];
  if (!a->secret) return dav_seterr(err, DAV_EAUTH, 0, "sign in again");
  if ((rc = oa_discover(a, err))) return rc;
  dav_form_add(&form, "grant_type", "refresh_token");
  dav_form_add(&form, "refresh_token", a->secret);
  oa_client(p, &form);
  if (form.oom) { db_free(&form); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", p->token_ep, form.p, NULL, NULL, &r, err);
  memset(form.p, 0, form.n); db_free(&form);
  if (rc) { dav_resp_free(&r); return rc; }                 /* offline: keep everything */
  if (r.status == 200) { rc = oa_tokens(a, &r, err); dav_resp_free(&r); return rc; }
  oa_error(&r, code, sizeof code);
  if (!strcmp(code, "invalid_grant")) {                     /* expired or revoked: sign in again */
    dav_resp_free(&r);
    dav_secret_free(p->access); p->access = NULL;
    dav_secret_free(a->secret); a->secret = NULL;
    dav_auth_changed(a);
    return dav_seterr(err, DAV_EAUTH, 400, "the sign-in has expired or was revoked; sign in again");
  }
  rc = code[0] ? dav_seterr(err, DAV_EAUTH, r.status, "the provider refused the refresh (%s)", code)
               : dav_status_err(r.status, "token refresh", err);
  dav_resp_free(&r);
  return rc;
}

static int oa_sign(dav_auth *a, dbuf *v, dav_err *err) {
  oa_priv *p = a->priv; int rc;
  if (!p->access || (p->access_expires && time(NULL) >= p->access_expires - 60)) {
    if (!a->secret) return dav_seterr(err, DAV_EAUTH, 0, p->access ? "the sign-in has expired; sign in again" : "not signed in");
    if ((rc = oa_refresh(a, err))) return rc;
  }
  db_puts(v, "Bearer "); db_puts(v, p->access);
  return v->oom ? dav_seterr(err, DAV_ENOMEM, 0, "out of memory") : 0;
}

static int oa_signout(dav_auth *a, dav_err *err) {
  oa_priv *p = a->priv; dbuf form = {0, 0, 0, 0}; dav_resp r; int rc = 0;
  oa_end_flow(p);
  dav_secret_free(p->access); p->access = NULL;
  if (!a->secret) return 0;
  if (!p->revoke_ep && p->issuer) oa_discover(a, NULL);
  if (!p->revoke_ep) return 0;                      /* nothing to revoke with: forget only */
  dav_form_add(&form, "token", a->secret);
  dav_form_add(&form, "token_type_hint", "refresh_token");
  oa_client(p, &form);
  if (form.oom) { db_free(&form); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", p->revoke_ep, form.p, NULL, NULL, &r, err);
  memset(form.p, 0, form.n); db_free(&form);
  if (!rc) rc = dav_status_err(r.status, "revoke sign-in", err);   /* RFC 7009: 200 even for unknown tokens */
  dav_resp_free(&r);
  return rc;
}

static void oa_destroy(dav_auth *a) {
  oa_priv *p = a->priv;
  if (!p) return;
  oa_end_flow(p); dav_secret_free(p->access); dav_secret_free(p->client_secret);
  free(p->issuer); free(p->device_ep); free(p->token_ep); free(p->revoke_ep); free(p->client_id); free(p->scope);
  free(p); a->priv = NULL;
}

static const dav_auth_ops oa_ops = { "oauth", oa_start, oa_wait, oa_sign, oa_refresh, oa_signout, oa_destroy };

dav_auth *dav_auth_oauth_new(const dav_oauth_config *c, const char *refresh_token) {
  dav_auth *a; oa_priv *p;
  if (!c || !c->client_id || !*c->client_id) return NULL;
  if (c->issuer ? !is_https(c->issuer) : !is_https(c->token_endpoint)) return NULL;
  if ((c->device_endpoint && !is_https(c->device_endpoint)) || (c->token_endpoint && !is_https(c->token_endpoint)) ||
      (c->revoke_endpoint && !is_https(c->revoke_endpoint))) return NULL;
  if (!(a = dav_auth_alloc(&oa_ops))) return NULL;
  if (!(p = calloc(1, sizeof *p))) { dav_auth_free(a); return NULL; }
  a->priv = p;
  p->issuer = dup_or_null(c->issuer); p->device_ep = dup_or_null(c->device_endpoint);
  p->token_ep = dup_or_null(c->token_endpoint); p->revoke_ep = dup_or_null(c->revoke_endpoint);
  p->client_id = dav_strdup(c->client_id); p->client_secret = dup_or_null(c->client_secret);
  p->scope = dup_or_null(c->scope);
  if (refresh_token && *refresh_token) a->secret = dav_strdup(refresh_token);
  if (!p->client_id || (c->issuer && !p->issuer) || (c->token_endpoint && !p->token_ep) ||
      (refresh_token && *refresh_token && !a->secret)) { dav_auth_free(a); return NULL; }
  return a;
}
