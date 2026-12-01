/* libppcdav sign-in tests against a local HTTPS mock (no network, no accounts).
 * The mock runs in a thread on 127.0.0.1 with a self-signed certificate made at start-up
 * (trusted through PPC_TLS_CAFILE) and plays:
 *   /nc/...   a Nextcloud: Login Flow v2, app-password revocation, a DAV endpoint
 *   /idp/...  an OAuth provider: OIDC metadata, device code, token (device + refresh grants,
 *             rotating refresh tokens), RFC 7009 revocation
 *   /dav/     a DAV endpoint that takes the provider's current access token
 * Built and run on every slice (make authtest; part of make test). */
#include "../src/dav_internal.h"
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>
#include <openssl/pem.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

static int fails, checks;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); } } while (0)
#define CHECKS(a, b) do { const char *_a = (a), *_b = (b); checks++; \
  if (!_a || strcmp(_a, _b)) { fails++; printf("FAIL %s:%d: \"%s\" != \"%s\"\n", __FILE__, __LINE__, _a ? _a : "(null)", _b); } } while (0)

/* ---------------------------------------------------------------- the mock server ---- */
static char BASE[64];                 /* https://127.0.0.1:<port> */
static SSL_CTX *sctx;
static int lfd;

static struct {
  /* Nextcloud */
  int nc_grant_after;      /* polls answered 404 before the grant */
  int nc_polls, nc_revoked, nc_http_links, nc_starts;
  /* OAuth */
  const char *script[8];   /* replies to device-code polls in order: pending slow denied expired ok badtype */
  int script_i, token_polls, refreshes, revokes, rotate, bad_issuer, expires_in, device_expires;
  int at_n, rt_n;          /* current access / refresh token numbers (0 = none valid) */
  char at[32], rt[32];
} M;

typedef struct { char method[16], path[512], hdrs[8192], body[8192]; size_t blen; } req;

static const char *hdr(const req *q, const char *name) {
  static char v[1024]; const char *p = q->hdrs; size_t nl = strlen(name);
  while (*p) {
    const char *e = strstr(p, "\r\n"); size_t ll = e ? (size_t)(e - p) : strlen(p);
    if (ll > nl && p[nl] == ':' && !strncasecmp(p, name, nl)) {
      const char *s = p + nl + 1; while (*s == ' ') s++;
      snprintf(v, sizeof v, "%.*s", (int)(p + ll - s), s); return v;
    }
    if (!e) break; p = e + 2;
  }
  return NULL;
}
/* value of form field name in the body, or NULL (values in these tests need no decoding
 * except %3A and %20, which we undo) */
static const char *field(const req *q, const char *name) {
  static char v[1024]; const char *p = q->body; size_t nl = strlen(name);
  while (p && *p) {
    if (!strncmp(p, name, nl) && p[nl] == '=') {
      const char *s = p + nl + 1; size_t i = 0;
      while (*s && *s != '&' && i + 1 < sizeof v) {
        if (s[0] == '%' && s[1] && s[2]) { char h[3] = { s[1], s[2], 0 }; v[i++] = (char)strtol(h, NULL, 16); s += 3; }
        else v[i++] = *s++;
      }
      v[i] = 0; return v;
    }
    p = strchr(p, '&'); if (p) p++;
  }
  return NULL;
}
static int basic_ok(const req *q, const char *user, const char *pw) {
  dbuf raw = {0, 0, 0, 0}, b = {0, 0, 0, 0}; const char *h = hdr(q, "Authorization"); int ok;
  db_printf(&raw, "%s:%s", user, pw); db_puts(&b, "Basic "); dav_base64((unsigned char *)raw.p, raw.n, &b);
  ok = h && !strcmp(h, b.p); db_free(&raw); db_free(&b); return ok;
}

static void reply(SSL *ssl, int status, const char *ctype, const char *body) {
  char h[512]; int n;
  n = snprintf(h, sizeof h, "HTTP/1.1 %d X\r\nContent-Type: %s\r\nContent-Length: %lu\r\nConnection: close\r\n%s\r\n",
               status, ctype, (unsigned long)strlen(body), status == 401 ? "WWW-Authenticate: Bearer error=\"invalid_token\"\r\n" : "");
  SSL_write(ssl, h, n); if (*body) SSL_write(ssl, body, (int)strlen(body));
}
static void json(SSL *ssl, int status, const char *body) { reply(ssl, status, "application/json", body); }
static void oauth_err(SSL *ssl, const char *code) { char b[128]; snprintf(b, sizeof b, "{\"error\":\"%s\"}", code); json(ssl, 400, b); }

static void issue(SSL *ssl, const char *type) {
  char b[512];
  M.at_n++; snprintf(M.at, sizeof M.at, "AT-%d", M.at_n);
  if (!M.rt_n || M.rotate) { M.rt_n++; snprintf(M.rt, sizeof M.rt, "RT-%d", M.rt_n); }
  snprintf(b, sizeof b, "{\"access_token\":\"%s\",\"token_type\":\"%s\",\"expires_in\":%d,\"refresh_token\":\"%s\",\"scope\":\"dav\"}",
           M.at, type, M.expires_in, M.rt);
  json(ssl, 200, b);
}

static void handle(SSL *ssl, const req *q) {
  char b[2048]; const char *p = q->path;
  /* ---- Nextcloud ---- */
  if (!strcmp(p, "/nc/index.php/login/v2") && !strcmp(q->method, "POST")) {
    const char *sch = M.nc_http_links ? "http" : "https";
    M.nc_starts++;
    snprintf(b, sizeof b, "{\"poll\":{\"token\":\"POLLTOK\",\"endpoint\":\"%s%s/nc/login/v2/poll\"},\"login\":\"%s%s/nc/login/v2/flow/LOGINTOK\"}",
             sch, BASE + 5, sch, BASE + 5);
    json(ssl, 200, b); return;
  }
  if (!strcmp(p, "/nc/login/v2/poll") && !strcmp(q->method, "POST")) {
    const char *t = field(q, "token");
    M.nc_polls++;
    if (!t || strcmp(t, "POLLTOK") || M.nc_polls <= M.nc_grant_after) { json(ssl, 404, "[]"); return; }
    snprintf(b, sizeof b, "{\"server\":\"%s%s/nc\",\"loginName\":\"alice\",\"appPassword\":\"APP-PW-1\"}",
             M.nc_http_links ? "http" : "https", BASE + 5);
    json(ssl, 200, b); return;
  }
  if (!strcmp(p, "/nc/ocs/v2.php/core/apppassword") && !strcmp(q->method, "DELETE")) {
    const char *o = hdr(q, "OCS-APIRequest");
    if (!o || strcmp(o, "true")) { json(ssl, 400, "{}"); return; }
    if (M.nc_revoked || !basic_ok(q, "alice", "APP-PW-1")) { json(ssl, 401, "{}"); return; }
    M.nc_revoked = 1; json(ssl, 200, "{\"ocs\":{\"meta\":{\"status\":\"ok\"}}}"); return;
  }
  if (!strncmp(p, "/nc/remote.php/dav/", 19)) {
    if (M.nc_revoked || !basic_ok(q, "alice", "APP-PW-1")) { reply(ssl, 401, "text/plain", ""); return; }
    reply(ssl, 207, "application/xml", "<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\"/>"); return;
  }
  if (!strncmp(p, "/nc404/", 7)) { reply(ssl, 404, "text/html", "<html>no</html>"); return; }
  /* ---- OAuth provider ---- */
  if (!strcmp(p, "/idp/.well-known/openid-configuration")) {
    snprintf(b, sizeof b, "{\"issuer\":\"%s/%s\",\"device_authorization_endpoint\":\"%s/idp/device\",\"token_endpoint\":\"%s/idp/token\",\"revocation_endpoint\":\"%s/idp/revoke\",\"grant_types_supported\":[\"refresh_token\",\"urn:ietf:params:oauth:grant-type:device_code\"]}",
             BASE, M.bad_issuer ? "evil" : "idp", BASE, BASE, BASE);
    json(ssl, 200, b); return;
  }
  if (!strcmp(p, "/idp/device")) {
    const char *c = field(q, "client_id");
    if (!c || strcmp(c, "ppc-test")) { oauth_err(ssl, "invalid_client"); return; }
    snprintf(b, sizeof b, "{\"device_code\":\"DEV-1\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"%s/idp/activate\",\"verification_uri_complete\":\"%s/idp/activate?user_code=WDJB-MJHT\",\"expires_in\":%d,\"interval\":1}",
             BASE, BASE, M.device_expires);
    json(ssl, 200, b); return;
  }
  if (!strcmp(p, "/idp/token")) {
    const char *g = field(q, "grant_type"), *c;
    char gt[128]; snprintf(gt, sizeof gt, "%s", g ? g : "");
    c = field(q, "client_id");                 /* (field() reuses one buffer) */
    if (!c || strcmp(c, "ppc-test")) { oauth_err(ssl, "invalid_client"); return; }
    if (!strcmp(gt, "urn:ietf:params:oauth:grant-type:device_code")) {
      const char *dc = field(q, "device_code"), *s;
      M.token_polls++;
      if (!dc || strcmp(dc, "DEV-1")) { oauth_err(ssl, "invalid_grant"); return; }
      s = M.script[M.script_i] ? M.script[M.script_i++] : "pending";
      if (!strcmp(s, "pending")) oauth_err(ssl, "authorization_pending");
      else if (!strcmp(s, "slow")) oauth_err(ssl, "slow_down");
      else if (!strcmp(s, "denied")) oauth_err(ssl, "access_denied");
      else if (!strcmp(s, "expired")) oauth_err(ssl, "expired_token");
      else if (!strcmp(s, "badtype")) issue(ssl, "mac");
      else issue(ssl, "Bearer");
      return;
    }
    if (!strcmp(gt, "refresh_token")) {
      const char *rt = field(q, "refresh_token");
      M.refreshes++;
      if (!M.rt_n || !rt || strcmp(rt, M.rt)) { oauth_err(ssl, "invalid_grant"); return; }
      issue(ssl, "Bearer"); return;
    }
    oauth_err(ssl, "unsupported_grant_type"); return;
  }
  if (!strcmp(p, "/idp/revoke")) {
    const char *t = field(q, "token");
    M.revokes++;
    if (t && M.rt_n && !strcmp(t, M.rt)) { M.rt_n = 0; M.rt[0] = 0; M.at_n = 0; M.at[0] = 0; }
    json(ssl, 200, "{}"); return;
  }
  if (!strncmp(p, "/dav/", 5)) {
    const char *h = hdr(q, "Authorization"); char want[64];
    snprintf(want, sizeof want, "Bearer %s", M.at);
    if (!M.at_n || !h || strcmp(h, want)) { reply(ssl, 401, "text/plain", ""); return; }
    reply(ssl, 207, "application/xml", "<?xml version=\"1.0\"?><d:multistatus xmlns:d=\"DAV:\"/>"); return;
  }
  reply(ssl, 404, "text/plain", "");
}

static int read_req(SSL *ssl, req *q) {
  char buf[16384]; size_t n = 0; char *e, *cl; size_t need;
  memset(q, 0, sizeof *q);
  for (;;) {
    int r = SSL_read(ssl, buf + n, (int)(sizeof buf - 1 - n));
    if (r <= 0) return -1;
    n += (size_t)r; buf[n] = 0;
    if ((e = strstr(buf, "\r\n\r\n"))) break;
    if (n >= sizeof buf - 1) return -1;
  }
  *e = 0;
  sscanf(buf, "%15s %511s", q->method, q->path);
  snprintf(q->hdrs, sizeof q->hdrs, "%s\r\n", strstr(buf, "\r\n") ? strstr(buf, "\r\n") + 2 : "");
  cl = (char *)hdr(q, "Content-Length"); need = cl ? (size_t)atol(cl) : 0;
  if (need >= sizeof q->body) return -1;
  q->blen = n - (size_t)(e + 4 - buf);
  memcpy(q->body, e + 4, q->blen);
  while (q->blen < need) {
    int r = SSL_read(ssl, q->body + q->blen, (int)(need - q->blen));
    if (r <= 0) return -1;
    q->blen += (size_t)r;
  }
  q->body[q->blen] = 0;
  return 0;
}

static void *serve(void *arg) {
  (void)arg;
  for (;;) {
    int c = accept(lfd, NULL, NULL); SSL *ssl; req q;
    if (c < 0) continue;
    ssl = SSL_new(sctx); SSL_set_fd(ssl, c);
    if (SSL_accept(ssl) == 1 && !read_req(ssl, &q)) handle(ssl, &q);
    SSL_shutdown(ssl); SSL_free(ssl); close(c);
  }
  return NULL;
}

/* self-signed certificate for 127.0.0.1, written as the CA file curl will trust */
static int start_mock(char *cafile, size_t cap) {
  EVP_PKEY *k = EVP_EC_gen("P-256"); X509 *x = X509_new(); X509_NAME *nm; X509V3_CTX v3;
  X509_EXTENSION *ext; FILE *f; int fd; struct sockaddr_in sa; socklen_t sl = sizeof sa; pthread_t t;
  if (!k || !x) return -1;
  X509_set_version(x, 2); ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
  X509_gmtime_adj(X509_getm_notBefore(x), -3600); X509_gmtime_adj(X509_getm_notAfter(x), 86400);
  X509_set_pubkey(x, k);
  nm = X509_get_subject_name(x);
  X509_NAME_add_entry_by_txt(nm, "CN", MBSTRING_ASC, (const unsigned char *)"libppcdav authtest", -1, -1, 0);
  X509_set_issuer_name(x, nm);
  X509V3_set_ctx(&v3, x, x, NULL, NULL, 0);
  ext = X509V3_EXT_conf_nid(NULL, &v3, NID_subject_alt_name, "IP:127.0.0.1"); X509_add_ext(x, ext, -1); X509_EXTENSION_free(ext);
  ext = X509V3_EXT_conf_nid(NULL, &v3, NID_basic_constraints, "critical,CA:TRUE"); X509_add_ext(x, ext, -1); X509_EXTENSION_free(ext);
  if (!X509_sign(x, k, EVP_sha256())) return -1;
  snprintf(cafile, cap, "/tmp/authtest-ca.XXXXXX");
  if ((fd = mkstemp(cafile)) < 0 || !(f = fdopen(fd, "w"))) return -1;
  PEM_write_X509(f, x); fclose(f);
  sctx = SSL_CTX_new(TLS_server_method());
  if (!SSL_CTX_use_certificate(sctx, x) || !SSL_CTX_use_PrivateKey(sctx, k)) return -1;
  lfd = socket(AF_INET, SOCK_STREAM, 0);
  memset(&sa, 0, sizeof sa); sa.sin_family = AF_INET; sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK); sa.sin_port = 0;
  if (bind(lfd, (struct sockaddr *)&sa, sizeof sa) || listen(lfd, 16) || getsockname(lfd, (struct sockaddr *)&sa, &sl)) return -1;
  snprintf(BASE, sizeof BASE, "https://127.0.0.1:%d", ntohs(sa.sin_port));
  setenv("PPC_TLS_CAFILE", cafile, 1);
  return pthread_create(&t, NULL, serve, NULL);
}

/* ---------------------------------------------------------------- helpers ---- */
static dbuf logs;
static void logline(void *ctx, const char *l) { (void)ctx; db_puts(&logs, l); db_puts(&logs, "\n"); }

static int changes; static char last_secret[64];
static void on_change(void *ctx, dav_auth *a) {
  (void)ctx; changes++; snprintf(last_secret, sizeof last_secret, "%s", dav_auth_secret(a) ? dav_auth_secret(a) : "(none)");
}

static long dav_status(dav_session *s, const char *path, int *rc) {
  dav_resp r; dav_err e; char u[256]; long st;
  snprintf(u, sizeof u, "%s%s", BASE, path);
  *rc = dav_request(s, "PROPFIND", u, "0", "application/xml", NULL, 0, NULL, 0, &r, &e);
  st = r.status; dav_resp_free(&r); return st;
}
/* poll until done or error, at most max_polls server polls */
static int poll_until(dav_auth *a, int *done, dav_err *e, int max_seconds) {
  int rc = 0, t;
  for (t = 0; t < max_seconds * 4; t++) {
    if ((rc = dav_auth_wait(a, done, e)) || *done) return rc;
    usleep(250000);
  }
  return rc;
}

/* ---------------------------------------------------------------- Nextcloud ---- */
static void test_nextcloud(void) {
  dav_auth *a; dav_prompt p; dav_err e; int done = 0, rc; dav_session *s; char u[256];
  long st;

  /* address forms */
  a = dav_auth_nextcloud_new("cloud.example.org/remote.php/dav/"); CHECKS(dav_auth_server(a), "https://cloud.example.org"); dav_auth_free(a);
  a = dav_auth_nextcloud_new("https://h.example/nc/index.php/apps/calendar/"); CHECKS(dav_auth_server(a), "https://h.example/nc"); dav_auth_free(a);
  a = dav_auth_nextcloud_new(" https://h.example/ "); CHECKS(dav_auth_server(a), "https://h.example"); dav_auth_free(a);
  CHECK(dav_auth_nextcloud_new("http://h.example") == NULL);
  CHECK(dav_auth_nextcloud_new("") == NULL);
  CHECK(dav_auth_nextcloud_restore("h.example", "", "x") == NULL);

  /* not a Nextcloud */
  snprintf(u, sizeof u, "%s/nc404", BASE);
  a = dav_auth_nextcloud_new(u);
  CHECK(dav_auth_start(a, &p, &e) == DAV_EUNSUPPORTED);
  dav_auth_free(a);

  /* the flow: two "not yet" polls, then the grant */
  M.nc_grant_after = 2; M.nc_polls = 0;
  snprintf(u, sizeof u, "%s/nc/", BASE);
  a = dav_auth_nextcloud_new(u);
  dav_auth_set_log(a, logline, NULL);
  dav_auth_set_on_change(a, on_change, NULL); changes = 0;
  CHECKS(dav_auth_method(a), "nextcloud");
  CHECK(dav_auth_secret(a) == NULL);
  CHECK(dav_auth_wait(a, &done, &e) == DAV_EARG);             /* not started */
  rc = dav_auth_start(a, &p, &e);
  CHECK(rc == 0);
  snprintf(u, sizeof u, "%s/nc/login/v2/flow/LOGINTOK", BASE); CHECKS(p.url, u);
  CHECK(p.code[0] == 0 && p.poll_seconds == 5 && p.expires_in == 1200);
  CHECK(dav_auth_wait(a, &done, &e) == 0 && !done && M.nc_polls == 0);   /* too soon: no request */
  rc = poll_until(a, &done, &e, 20);
  CHECK(rc == 0 && done && M.nc_polls == 3);
  CHECKS(dav_auth_user(a), "alice"); CHECKS(dav_auth_secret(a), "APP-PW-1");
  snprintf(u, sizeof u, "%s/nc", BASE); CHECKS(dav_auth_server(a), u);
  CHECK(dav_auth_wait(a, &done, &e) == 0 && done);            /* stays done */

  /* sync with it, then sign out: the app password is revoked on the server */
  s = dav_session_new(dav_auth_server(a), a, &e);
  CHECK(s != NULL);
  st = dav_status(s, "/nc/remote.php/dav/", &rc); CHECK(rc == 0 && st == 207);
  CHECK(changes == 1); CHECKS(last_secret, "APP-PW-1");
  CHECK(dav_auth_signout(s->auth, &e) == 0 && M.nc_revoked == 1 && dav_auth_secret(s->auth) == NULL);
  CHECK(changes == 2); CHECKS(last_secret, "(none)");
  st = dav_status(s, "/nc/remote.php/dav/", &rc); CHECK(rc == DAV_EAUTH);   /* signed out locally: no request */
  dav_session_free(s);

  /* restored from the Keychain: signout still revokes; an already revoked password is fine */
  snprintf(u, sizeof u, "%s/nc", BASE);
  a = dav_auth_nextcloud_restore(u, "alice", "APP-PW-1");
  CHECK(dav_auth_signout(a, &e) == 0 && dav_auth_secret(a) == NULL);
  dav_auth_free(a);
  M.nc_revoked = 0;
  a = dav_auth_nextcloud_restore(u, "alice", "APP-PW-1");
  CHECK(dav_auth_signout(a, &e) == 0 && M.nc_revoked == 1);
  dav_auth_free(a);
  M.nc_revoked = 0;

  /* a server behind a proxy that hands out http:// links for its own host: upgraded */
  M.nc_http_links = 1; M.nc_grant_after = 0; M.nc_polls = 0;
  snprintf(u, sizeof u, "%s/nc", BASE);
  a = dav_auth_nextcloud_new(u);
  CHECK(dav_auth_start(a, &p, &e) == 0 && !strncmp(p.url, "https://", 8));
  rc = poll_until(a, &done, &e, 10);
  CHECK(rc == 0 && done); CHECKS(dav_auth_server(a), u);
  dav_auth_free(a);
  M.nc_http_links = 0;
}

/* ---------------------------------------------------------------- OAuth ---- */
static dav_oauth_config cfg(void) {
  static char iss[128]; dav_oauth_config c;
  memset(&c, 0, sizeof c);
  snprintf(iss, sizeof iss, "%s/idp", BASE);
  c.issuer = iss; c.client_id = "ppc-test"; c.scope = "openid offline_access dav";
  return c;
}
static void reset_idp(void) {
  memset(M.script, 0, sizeof M.script);
  M.script_i = M.token_polls = M.refreshes = M.revokes = M.bad_issuer = 0;
  M.rotate = 1; M.expires_in = 3600; M.device_expires = 600;
  M.at_n = M.rt_n = 0; M.at[0] = M.rt[0] = 0;
}

static void test_oauth(void) {
  dav_oauth_config c = cfg(); dav_auth *a; dav_prompt p; dav_err e; int done = 0, rc; dav_session *s;
  long st; char u[256], rt_saved[32];

  /* bad configurations */
  { dav_oauth_config b = c; b.client_id = NULL; CHECK(dav_auth_oauth_new(&b, NULL) == NULL); }
  { dav_oauth_config b = c; b.issuer = "http://idp.example"; CHECK(dav_auth_oauth_new(&b, NULL) == NULL); }
  { dav_oauth_config b; memset(&b, 0, sizeof b); b.client_id = "x"; b.token_endpoint = "https://t.example/token";
    b.device_endpoint = "http://t.example/device"; CHECK(dav_auth_oauth_new(&b, NULL) == NULL); }

  /* the happy path: pending, slow_down (interval 1 -> 6 s), then the tokens */
  reset_idp();
  M.script[0] = "pending"; M.script[1] = "slow"; M.script[2] = "ok";
  M.expires_in = 30;                       /* inside the 60 s margin: the first use refreshes */
  a = dav_auth_oauth_new(&c, NULL);
  dav_auth_set_log(a, logline, NULL);
  dav_auth_set_on_change(a, on_change, NULL); changes = 0;
  CHECKS(dav_auth_method(a), "oauth");
  rc = dav_auth_start(a, &p, &e);
  CHECK(rc == 0);
  snprintf(u, sizeof u, "%s/idp/activate", BASE); CHECKS(p.url, u);
  CHECKS(p.code, "WDJB-MJHT");
  snprintf(u, sizeof u, "%s/idp/activate?user_code=WDJB-MJHT", BASE); CHECKS(p.url_complete, u);
  CHECK(p.poll_seconds == 1 && p.expires_in == 600);
  CHECK(dav_auth_wait(a, &done, &e) == 0 && !done && M.token_polls == 0);
  rc = poll_until(a, &done, &e, 4);                 /* pending, slow_down */
  CHECK(rc == 0 && !done && M.token_polls == 2 && dav_auth_poll_seconds(a) == 6);
  rc = poll_until(a, &done, &e, 3);                 /* still inside the 6 s: no new poll */
  CHECK(rc == 0 && !done && M.token_polls == 2);
  rc = poll_until(a, &done, &e, 6);
  CHECK(rc == 0 && done && M.token_polls == 3);
  CHECKS(dav_auth_secret(a), "RT-1");

  M.expires_in = 3600;
  snprintf(u, sizeof u, "%s/dav/", BASE);
  s = dav_session_new(u, a, &e);
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == 0 && st == 207 && M.refreshes == 1);          /* refreshed before use (expiring) */
  CHECKS(dav_auth_secret(s->auth), "RT-2");                  /* rotated */
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == 0 && st == 207 && M.refreshes == 1);          /* fresh token: no refresh */

  /* the server drops the access token early: one 401, one refresh, the retry succeeds */
  M.at_n = 0;
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == 0 && st == 207 && M.refreshes == 2);
  CHECKS(dav_auth_secret(s->auth), "RT-3");
  CHECK(changes == 3); CHECKS(last_secret, "RT-3");         /* signed in, rotated twice */

  /* resume from the Keychain: issuer metadata, refresh, request */
  snprintf(rt_saved, sizeof rt_saved, "%s", dav_auth_secret(s->auth));
  dav_session_free(s);
  a = dav_auth_oauth_new(&c, rt_saved);
  CHECKS(dav_auth_secret(a), "RT-3");
  snprintf(u, sizeof u, "%s/dav/", BASE);
  dav_auth_set_on_change(a, on_change, NULL); changes = 0;
  s = dav_session_new(u, a, &e);
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == 0 && st == 207 && M.refreshes == 3);
  CHECKS(dav_auth_secret(s->auth), "RT-4");

  /* the refresh token is revoked elsewhere: 401, refresh says invalid_grant -> sign in again */
  M.rt_n = 0; M.rt[0] = 0; M.at_n = 0;
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == 0 && st == 401 && dav_auth_secret(s->auth) == NULL);
  CHECK(changes == 2); CHECKS(last_secret, "(none)");       /* rotated, then cleared */
  st = dav_status(s, "/dav/", &rc);
  CHECK(rc == DAV_EAUTH);                                   /* nothing left to sign with */
  dav_session_free(s);

  /* sign out revokes the refresh token on the provider */
  reset_idp(); M.script[0] = "ok";
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == 0);
  rc = poll_until(a, &done, &e, 4);
  CHECK(rc == 0 && done && M.rt_n == 1);
  CHECK(dav_auth_signout(a, &e) == 0 && M.revokes == 1 && M.rt_n == 0 && dav_auth_secret(a) == NULL);
  { dbuf v = {0, 0, 0, 0}; CHECK(dav_auth_sign(a, &v, &e) == DAV_EAUTH); db_free(&v); }
  dav_auth_free(a);

  /* refusals */
  reset_idp(); M.script[0] = "denied";
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == 0);
  rc = poll_until(a, &done, &e, 4);
  CHECK(rc == DAV_EAUTH && !done && strstr(e.msg, "declined"));
  CHECK(dav_auth_wait(a, &done, &e) == DAV_EARG);           /* the flow is over */
  dav_auth_free(a);

  reset_idp(); M.script[0] = "expired";
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == 0);
  rc = poll_until(a, &done, &e, 4);
  CHECK(rc == DAV_EAUTH && strstr(e.msg, "expired"));
  dav_auth_free(a);

  reset_idp(); M.device_expires = 1;                         /* the code runs out locally */
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == 0);
  sleep(2);
  CHECK(dav_auth_wait(a, &done, &e) == DAV_EAUTH && M.token_polls == 0);
  dav_auth_free(a);

  reset_idp(); M.script[0] = "badtype";
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == 0);
  rc = poll_until(a, &done, &e, 4);
  CHECK(rc == DAV_EUNSUPPORTED && !done);
  dav_auth_free(a);

  reset_idp(); M.bad_issuer = 1;                             /* metadata for someone else */
  a = dav_auth_oauth_new(&c, NULL);
  CHECK(dav_auth_start(a, &p, &e) == DAV_EPARSE);
  dav_auth_free(a);

  { dav_oauth_config b = c; b.client_id = "someone-else"; reset_idp();
    a = dav_auth_oauth_new(&b, NULL);
    CHECK(dav_auth_start(a, &p, &e) == DAV_EAUTH && strstr(e.msg, "invalid_client"));
    dav_auth_free(a); }

  /* endpoints given directly, no issuer, no revocation endpoint: signout forgets locally */
  { dav_oauth_config b; char dev[128], tok[128];
    memset(&b, 0, sizeof b);
    snprintf(dev, sizeof dev, "%s/idp/device", BASE); snprintf(tok, sizeof tok, "%s/idp/token", BASE);
    b.device_endpoint = dev; b.token_endpoint = tok; b.client_id = "ppc-test";
    reset_idp(); M.script[0] = "ok";
    a = dav_auth_oauth_new(&b, NULL);
    CHECK(dav_auth_start(a, &p, &e) == 0);
    rc = poll_until(a, &done, &e, 4);
    CHECK(rc == 0 && done);
    CHECK(dav_auth_signout(a, &e) == 0 && M.revokes == 0 && dav_auth_secret(a) == NULL);
    dav_auth_free(a); }
}

/* sign-in requests are logged, but never a secret */
static void test_logs(void) {
  const char *secrets[] = { "APP-PW-1", "POLLTOK", "DEV-1", "RT-", "AT-", "client_secret", NULL }; int i;
  CHECK(logs.n > 0 && strstr(logs.p, "/idp/token -> 200") && strstr(logs.p, "/nc/login/v2/poll -> 404"));
  for (i = 0; secrets[i]; i++) CHECK(!strstr(logs.p, secrets[i]));
}

int main(void) {
  char ca[64];
  SSL_library_init();
  if (start_mock(ca, sizeof ca)) { printf("FAIL could not start the mock server\n"); return 1; }
  test_nextcloud();
  test_oauth();
  test_logs();
  unlink(ca);
  printf("authtest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  return fails ? 1 : 0;
}
