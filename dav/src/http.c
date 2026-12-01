/* libppcdav: sessions and HTTP requests over the bundled curl + OpenSSL 3 (ppctls). */
#include "dav_internal.h"
#include "ppctls.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/time.h>
#include <sys/utsname.h>

static double now_ms(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec * 1000.0 + t.tv_usec / 1000.0; }

void dav_default_ua(char *ua, size_t cap) {
  struct utsname n; int min = 4;
  if (!uname(&n)) { int d = atoi(n.release); min = d >= 9 ? 5 : 4; }   /* Darwin 8 = 10.4, 9 = 10.5 */
  snprintf(ua, cap, "libppcdav/%s (Mac OS X 10.%d; PowerPC)", PPCDAV_VERSION, min);
}

dav_session *dav_session_new(const char *url, dav_auth *auth, dav_err *err) {
  dav_session *s; dbuf u = {0, 0, 0, 0}; CURLcode cc;
  if (!url || !*url || !auth) { dav_seterr(err, DAV_EARG, 0, "need a server URL and a sign-in"); return NULL; }
  if (!strncasecmp(url, "http://", 7)) { dav_seterr(err, DAV_EARG, 0, "https only"); return NULL; }
  if (!(s = calloc(1, sizeof *s))) { dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
  if (strncasecmp(url, "https://", 8)) db_puts(&u, "https://");
  db_puts(&u, url);
  if (!strchr(u.p + 8, '/')) db_puts(&u, "/");
  s->url = db_take(&u);
  s->timeout = 60;
  dav_default_ua(s->ua, sizeof s->ua);
  if ((cc = ppctls_global_init()) != CURLE_OK || !(s->curl = curl_easy_init())) {
    dav_seterr(err, DAV_ENET, 0, "curl init failed"); free(s->url); free(s); return NULL;
  }
  s->auth = auth;
  return s;
}

void dav_session_free(dav_session *s) {
  int i;
  if (!s) return;
  if (s->curl) curl_easy_cleanup((CURL *)s->curl);
  for (i = 0; i < 3; i++) { free(s->principal[i]); free(s->home[i]); free(s->caps[i]); }
  dav_auth_free(s->auth); free(s->url); free(s);
}
void dav_session_set_log(dav_session *s, void (*fn)(void *, const char *), void *ctx) { s->log = fn; s->logctx = ctx; }
void dav_session_set_timeout(dav_session *s, int seconds) { s->timeout = seconds > 0 ? seconds : 60; }
void dav_session_set_user_agent(dav_session *s, const char *ua) { snprintf(s->ua, sizeof s->ua, "%s", ua ? ua : ""); }

void dav_resp_free(dav_resp *r) {
  db_free(&r->body); db_free(&r->headers);
  free(r->etag); free(r->location); free(r->dav); free(r->url);
  memset(r, 0, sizeof *r);
}

static size_t on_body(char *d, size_t sz, size_t nm, void *u) {
  dbuf *b = u; size_t n = sz * nm;
  if (b->n + n > (size_t)64 << 20) return 0;           /* 64 MB cap on any one reply */
  db_put(b, d, n); return b->oom ? 0 : n;
}
static size_t on_header(char *d, size_t sz, size_t nm, void *u) {
  dbuf *b = u; size_t n = sz * nm;
  if (n >= 5 && !strncmp(d, "HTTP/", 5)) b->n = 0;       /* a new response (after 100 or a redirect) */
  if (b->n + n > 256 * 1024) return 0;
  db_put(b, d, n); return n;
}
/* value of header `name` in raw headers, malloc'd, or NULL */
static char *hdr_value(const dbuf *h, const char *name) {
  const char *p = h->p; size_t nl = strlen(name);
  while (p && *p) {
    const char *e = strstr(p, "\r\n"); size_t ll = e ? (size_t)(e - p) : strlen(p);
    if (ll > nl && p[nl] == ':' && !strncasecmp(p, name, nl)) {
      const char *v = p + nl + 1; size_t vl;
      while (*v == ' ' || *v == '\t') v++;
      vl = (size_t)(p + ll - v); while (vl && (v[vl-1] == ' ' || v[vl-1] == '\t')) vl--;
      return dav_strndup(v, vl);
    }
    p = e ? e + 2 : NULL;
  }
  return NULL;
}

int dav_status_err(long st, const char *what, dav_err *err) {
  if (st >= 200 && st < 300) return 0;
  if (st == 401 || st == 403) return dav_seterr(err, DAV_EAUTH, st, "%s: sign-in rejected (%ld)", what, st);
  if (st == 404 || st == 410) return dav_seterr(err, DAV_ENOTFOUND, st, "%s: not found (%ld)", what, st);
  if (st == 412) return dav_seterr(err, DAV_ECONFLICT, st, "%s: changed elsewhere first (412)", what);
  return dav_seterr(err, DAV_EHTTP, st, "%s: HTTP %ld", what, st);
}

int dav_http(void *curl, const char *ua, int timeout, void (*log)(void *, const char *), void *logctx,
             const char *method, const char *url, const char *depth, const char *ctype,
             const char *body, size_t blen, const char *authz, const char *const *extra,
             int flags, dav_resp *r, dav_err *err) {
  CURL *h = (CURL *)curl; struct curl_slist *sl = NULL; dbuf line = {0, 0, 0, 0};
  CURLcode cc; double t0 = now_ms(); char *eff = NULL;
  memset(r, 0, sizeof *r);
  if (!url || strncasecmp(url, "https://", 8)) return dav_seterr(err, DAV_EARG, 0, "not an https URL");

  if (authz) {
    db_puts(&line, "Authorization: "); db_puts(&line, authz);
    if (line.oom) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    sl = curl_slist_append(sl, line.p);
    memset(line.p, 0, line.n); db_free(&line);
  }
  if (depth) { char d[32]; snprintf(d, sizeof d, "Depth: %s", depth); sl = curl_slist_append(sl, d); }
  if (ctype) { db_puts(&line, "Content-Type: "); db_puts(&line, ctype); sl = curl_slist_append(sl, line.p); db_free(&line); }
  sl = curl_slist_append(sl, "Expect:");
  for (; extra && *extra; extra++) sl = curl_slist_append(sl, *extra);

  curl_easy_reset(h);
  ppctls_curl_setup(h);
  curl_easy_setopt(h, CURLOPT_URL, url);
  curl_easy_setopt(h, CURLOPT_USERAGENT, ua);
  curl_easy_setopt(h, CURLOPT_HTTPHEADER, sl);
  curl_easy_setopt(h, CURLOPT_TIMEOUT, (long)timeout);
  curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, 20L);
  curl_easy_setopt(h, CURLOPT_ACCEPT_ENCODING, "");
  curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
  /* Redirects only when asked (discovery), https only. curl drops a custom Authorization
   * header when a redirect goes to another host. */
  curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, (flags & DAV_REQ_FOLLOW) ? 1L : 0L);
  curl_easy_setopt(h, CURLOPT_MAXREDIRS, 5L);
  curl_easy_setopt(h, CURLOPT_REDIR_PROTOCOLS_STR, "https");
  curl_easy_setopt(h, CURLOPT_POSTREDIR, (long)CURL_REDIR_POST_ALL);
  if (!strcmp(method, "HEAD")) curl_easy_setopt(h, CURLOPT_NOBODY, 1L);
  else if (strcmp(method, "GET")) curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
  if (body) {
    curl_easy_setopt(h, CURLOPT_POSTFIELDS, body);
    curl_easy_setopt(h, CURLOPT_POSTFIELDSIZE, (long)blen);
    curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
  }
  curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, on_body); curl_easy_setopt(h, CURLOPT_WRITEDATA, &r->body);
  curl_easy_setopt(h, CURLOPT_HEADERFUNCTION, on_header); curl_easy_setopt(h, CURLOPT_HEADERDATA, &r->headers);
  cc = curl_easy_perform(h);
  curl_slist_free_all(sl);                     /* (the Authorization line was copied by curl) */
  curl_easy_setopt(h, CURLOPT_POSTFIELDS, NULL);
  curl_easy_getinfo(h, CURLINFO_EFFECTIVE_URL, &eff);
  r->url = dav_strdup(eff ? eff : url);
  if (cc != CURLE_OK) {
    if (log) { char l[600]; snprintf(l, sizeof l, "%-9s %s -> %s", method, url, curl_easy_strerror(cc)); log(logctx, l); }
    return dav_seterr(err, DAV_ENET, 0, "%s", curl_easy_strerror(cc));
  }
  curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &r->status);
  r->etag = hdr_value(&r->headers, "ETag");
  r->location = hdr_value(&r->headers, "Location");
  r->dav = hdr_value(&r->headers, "DAV");
  if (log) {
    char l[700];
    snprintf(l, sizeof l, "%-9s %s -> %ld  %lu B  %.0f ms", method, r->url, r->status, (unsigned long)r->body.n, now_ms() - t0);
    log(logctx, l);
  }
  if (r->body.oom || r->headers.oom) return dav_seterr(err, DAV_ENOMEM, 0, "reply too large");
  return 0;
}

/* A session request, signed. If the server says 401 and the sign-in can renew its
 * credentials (OAuth), renew once and send it again. */
int dav_request(dav_session *s, const char *method, const char *url, const char *depth,
                const char *ctype, const char *body, size_t blen, const char *const *extra,
                int flags, dav_resp *r, dav_err *err) {
  int rc, attempt;
  for (attempt = 0; ; attempt++) {
    dbuf av = {0, 0, 0, 0};
    if ((rc = dav_auth_sign(s->auth, &av, err))) { if (av.p) memset(av.p, 0, av.n); db_free(&av); memset(r, 0, sizeof *r); return rc; }
    rc = dav_http(s->curl, s->ua, s->timeout, s->log, s->logctx, method, url, depth, ctype, body, blen,
                  av.p, extra, flags, r, err);
    if (av.p) memset(av.p, 0, av.n);
    db_free(&av);
    if (rc || r->status != 401 || attempt || !dav_auth_can_refresh(s->auth)) return rc;
    if (dav_auth_refresh(s->auth, NULL)) return rc;      /* keep the 401; the caller reports it */
    dav_resp_free(r);
  }
}
