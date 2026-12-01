/* libppcdav: Nextcloud Login Flow v2 sign-in module.
 *   start    POST <server>/index.php/login/v2  -> a login link + a poll token and endpoint
 *   wait     POST <endpoint> token=...  -> 404 until the user grants access, then 200 with
 *            {server, loginName, appPassword}
 *   sign     HTTP Basic with the app password
 *   signout  DELETE <server>/ocs/v2.php/core/apppassword (revokes the app password)
 * The poll token and app password are never logged. */
#include "dav_internal.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

#define NC_LINK_SECONDS 1200          /* Nextcloud keeps a login flow for 20 minutes */

typedef struct {
  char *base;          /* https://host[/subdir], no trailing slash */
  char *poll_token;    /* while a flow is open */
  char *poll_url;
  time_t started, next_poll;
} nc_priv;

/* "cloud.example.org", "https://host/nc/", "https://host/nc/remote.php/dav/" -> "https://host/nc".
 * NULL for http:// or nothing. */
static char *nc_base(const char *in) {
  dbuf b = {0, 0, 0, 0}; char *p; size_t n;
  while (in && (*in == ' ' || *in == '\t')) in++;
  if (!in || !*in || !strncasecmp(in, "http://", 7)) return NULL;
  if (strncasecmp(in, "https://", 8)) db_puts(&b, "https://");
  db_puts(&b, in);
  if (!(p = db_take(&b))) return NULL;
  { char *q = strchr(p + 8, '?'); if (q) *q = 0; q = strchr(p + 8, '#'); if (q) *q = 0; }
  { const char *cut[] = { "/remote.php", "/index.php", "/ocs/", "/apps/", NULL }; int i;
    for (i = 0; cut[i]; i++) { char *q = strstr(p + 8, cut[i]); if (q) *q = 0; } }
  n = strlen(p);
  while (n > 8 && (p[n - 1] == '/' || p[n - 1] == ' ')) p[--n] = 0;
  if (n <= 8) { free(p); return NULL; }
  return p;
}

/* Nextcloud behind a proxy may hand back http:// links for its own https host: upgrade those.
 * Anything else that isn't https is refused (NULL). */
static char *nc_https(const nc_priv *p, const char *url) {
  char o1[512], o2[512];
  if (!url || !*url) return NULL;
  if (!strncasecmp(url, "https://", 8)) return dav_strdup(url);
  if (!strncasecmp(url, "http://", 7)) {
    dbuf b = {0, 0, 0, 0};
    db_puts(&b, "https://"); db_puts(&b, url + 7);
    if (b.oom) { db_free(&b); return NULL; }
    dav_url_origin(b.p, o1, sizeof o1); dav_url_origin(p->base, o2, sizeof o2);
    if (!strcasecmp(o1, o2)) return db_take(&b);
    db_free(&b);
  }
  return NULL;
}

static void nc_close_flow(nc_priv *p) {
  dav_secret_free(p->poll_token); p->poll_token = NULL;
  free(p->poll_url); p->poll_url = NULL;
}

static int nc_start(dav_auth *a, dav_prompt *out, dav_err *err) {
  nc_priv *p = a->priv; dbuf u = {0, 0, 0, 0}; dav_resp r; dav_json *j; int rc;
  const dav_json *poll; const char *login, *tok, *ep; char *login_https = NULL;
  nc_close_flow(p);
  db_puts(&u, p->base); db_puts(&u, "/index.php/login/v2");
  if (u.oom) { db_free(&u); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", u.p, "", NULL, NULL, &r, err);
  db_free(&u);
  if (rc) { dav_resp_free(&r); return rc; }
  if (r.status == 404) { dav_resp_free(&r); return dav_seterr(err, DAV_EUNSUPPORTED, 404, "no Nextcloud login flow at this address (404)"); }
  if ((rc = dav_status_err(r.status, "login flow", err))) { dav_resp_free(&r); return rc; }
  j = dav_json_parse(r.body.p, r.body.n);
  dav_resp_free(&r);
  poll = dav_json_get(j, "poll");
  login = dav_json_str(j, "login"); tok = dav_json_str(poll, "token"); ep = dav_json_str(poll, "endpoint");
  if (!login || !tok || !*tok || !ep) { dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "not a Nextcloud login flow reply"); }
  p->poll_url = nc_https(p, ep);
  login_https = nc_https(p, login);
  if (!p->poll_url || !login_https || strlen(login_https) >= sizeof out->url) {
    free(login_https); nc_close_flow(p); dav_json_free(j);
    return dav_seterr(err, DAV_EPARSE, 0, "the server sent a login link that isn't https");
  }
  p->poll_token = dav_strdup(tok);
  dav_json_free(j);
  if (!p->poll_token) { free(login_https); nc_close_flow(p); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  strcpy(out->url, login_https); free(login_https);
  out->poll_seconds = a->poll_seconds = 5;
  out->expires_in = NC_LINK_SECONDS;
  p->started = time(NULL); p->next_poll = p->started + a->poll_seconds;
  return 0;
}

static int nc_wait(dav_auth *a, int *done, dav_err *err) {
  nc_priv *p = a->priv; dbuf form = {0, 0, 0, 0}; dav_resp r; dav_json *j; int rc; time_t now = time(NULL);
  const char *server, *user, *pw; char *srv;
  if (a->secret) { *done = 1; return 0; }
  if (!p->poll_token) return dav_seterr(err, DAV_EARG, 0, "sign-in not started");
  if (now - p->started > NC_LINK_SECONDS) {
    nc_close_flow(p); return dav_seterr(err, DAV_EAUTH, 0, "the sign-in link expired; start again");
  }
  if (now < p->next_poll) return 0;                 /* too soon: no request */
  p->next_poll = now + a->poll_seconds;
  dav_form_add(&form, "token", p->poll_token);
  if (form.oom) { db_free(&form); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_auth_http(a, "POST", p->poll_url, form.p, NULL, NULL, &r, err);
  memset(form.p, 0, form.n); db_free(&form);
  if (rc) { dav_resp_free(&r); return rc; }
  if (r.status == 404) { dav_resp_free(&r); return 0; }      /* not granted yet */
  if ((rc = dav_status_err(r.status, "login flow poll", err))) { dav_resp_free(&r); return rc; }
  j = dav_json_parse(r.body.p, r.body.n);
  if (r.body.p) memset(r.body.p, 0, r.body.n);
  dav_resp_free(&r);
  server = dav_json_str(j, "server"); user = dav_json_str(j, "loginName"); pw = dav_json_str(j, "appPassword");
  if (!user || !*user || !pw || !*pw) { dav_json_free(j); return dav_seterr(err, DAV_EPARSE, 0, "not a Nextcloud sign-in reply"); }
  srv = server && *server ? nc_https(p, server) : NULL;
  if (!srv) srv = dav_strdup(p->base);   /* missing, or http:// on another host: stay where we signed in */
  free(a->user); free(a->server);
  a->user = dav_strdup(user); a->secret = dav_strdup(pw); a->server = srv;
  { dav_json *k; for (k = j ? j->kids : NULL; k; k = k->next) if (k->str) memset(k->str, 0, strlen(k->str)); }
  dav_json_free(j);
  nc_close_flow(p);
  if (!a->user || !a->secret || !a->server) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  *done = 1;
  dav_auth_changed(a);
  return 0;
}

static int nc_sign(dav_auth *a, dbuf *v, dav_err *err) {
  if (!a->secret) return dav_seterr(err, DAV_EAUTH, 0, "not signed in");
  return dav_auth_basic(a, v, err);
}

static int nc_signout(dav_auth *a, dav_err *err) {
  nc_priv *p = a->priv; dbuf u = {0, 0, 0, 0}, av = {0, 0, 0, 0}; dav_resp r; int rc;
  static const char *const hdrs[] = { "OCS-APIRequest: true", "Accept: application/json", NULL };
  nc_close_flow(p);
  if (!a->secret) return 0;
  db_puts(&u, a->server ? a->server : p->base);
  while (u.n && u.p[u.n - 1] == '/') u.p[--u.n] = 0;
  db_puts(&u, "/ocs/v2.php/core/apppassword");
  if ((rc = dav_auth_basic(a, &av, err)) || u.oom) {
    db_free(&u); if (av.p) memset(av.p, 0, av.n); db_free(&av);
    return rc ? rc : dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  }
  rc = dav_auth_http(a, "DELETE", u.p, NULL, av.p, hdrs, &r, err);
  memset(av.p, 0, av.n); db_free(&av); db_free(&u);
  if (!rc && r.status != 401 && r.status != 403)          /* 401: already revoked */
    rc = dav_status_err(r.status, "revoke app password", err);
  dav_resp_free(&r);
  return rc;
}

static void nc_destroy(dav_auth *a) {
  nc_priv *p = a->priv;
  if (!p) return;
  nc_close_flow(p); free(p->base); free(p); a->priv = NULL;
}

static const dav_auth_ops nc_ops = { "nextcloud", nc_start, nc_wait, nc_sign, NULL, nc_signout, nc_destroy };

dav_auth *dav_auth_nextcloud_new(const char *server) {
  dav_auth *a; nc_priv *p;
  if (!(a = dav_auth_alloc(&nc_ops))) return NULL;
  if (!(p = calloc(1, sizeof *p))) { dav_auth_free(a); return NULL; }
  a->priv = p;
  if (!(p->base = nc_base(server))) { dav_auth_free(a); return NULL; }
  if (!(a->server = dav_strdup(p->base))) { dav_auth_free(a); return NULL; }
  return a;
}

dav_auth *dav_auth_nextcloud_restore(const char *server, const char *user, const char *app_password) {
  dav_auth *a;
  if (!user || !*user || !app_password || !*app_password) return NULL;
  if (!(a = dav_auth_nextcloud_new(server))) return NULL;
  a->user = dav_strdup(user); a->secret = dav_strdup(app_password);
  if (!a->user || !a->secret) { dav_auth_free(a); return NULL; }
  return a;
}
