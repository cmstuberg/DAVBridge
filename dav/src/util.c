/* libppcdav: buffers, strings, URLs, base64, errors. */
#include "dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>

void db_put(dbuf *b, const void *d, size_t n) {
  if (b->oom) return;
  if (b->n + n + 1 > b->cap) {
    size_t cap = b->cap ? b->cap : 256; char *p;
    while (cap < b->n + n + 1) cap *= 2;
    if (!(p = realloc(b->p, cap))) { b->oom = 1; return; }
    b->p = p; b->cap = cap;
  }
  if (n) memcpy(b->p + b->n, d, n);
  b->n += n; b->p[b->n] = 0;
}
void db_puts(dbuf *b, const char *s) { db_put(b, s, strlen(s)); }
void db_printf(dbuf *b, const char *fmt, ...) {
  char tmp[512]; va_list ap; int n;
  va_start(ap, fmt); n = vsnprintf(tmp, sizeof tmp, fmt, ap); va_end(ap);
  if (n < 0) return;
  if ((size_t)n < sizeof tmp) { db_put(b, tmp, (size_t)n); return; }
  { char *big = malloc((size_t)n + 1); if (!big) { b->oom = 1; return; }
    va_start(ap, fmt); vsnprintf(big, (size_t)n + 1, fmt, ap); va_end(ap);
    db_put(b, big, (size_t)n); free(big); }
}
void db_xml_escape(dbuf *b, const char *s) {
  for (; *s; s++) switch (*s) {
    case '&': db_puts(b, "&amp;"); break;
    case '<': db_puts(b, "&lt;"); break;
    case '>': db_puts(b, "&gt;"); break;
    case '"': db_puts(b, "&quot;"); break;
    default: db_put(b, s, 1);
  }
}
char *db_take(dbuf *b) {
  char *p;
  if (b->oom) { db_free(b); return NULL; }
  if (!b->p) db_put(b, "", 0);
  p = b->p; b->p = NULL; b->n = b->cap = 0; return p;
}
void db_free(dbuf *b) { free(b->p); b->p = NULL; b->n = b->cap = 0; b->oom = 0; }

char *dav_strdup(const char *s) { return dav_strndup(s ? s : "", s ? strlen(s) : 0); }
char *dav_strndup(const char *s, size_t n) {
  char *p = malloc(n + 1); if (!p) return NULL;
  if (n) memcpy(p, s, n);
  p[n] = 0; return p;
}

int dav_seterr(dav_err *e, int code, long http, const char *fmt, ...) {
  if (e) {
    va_list ap; e->code = code; e->http = http;
    va_start(ap, fmt); vsnprintf(e->msg, sizeof e->msg, fmt, ap); va_end(ap);
  }
  return code;
}

const char *dav_strerror(int code) {
  switch (code) {
    case DAV_OK: return "ok";
    case DAV_ENOMEM: return "out of memory";
    case DAV_EARG: return "bad argument";
    case DAV_ENET: return "could not reach the server";
    case DAV_EAUTH: return "sign-in rejected";
    case DAV_ENOTFOUND: return "not found";
    case DAV_ECONFLICT: return "changed elsewhere first";
    case DAV_EHTTP: return "unexpected server response";
    case DAV_EPARSE: return "could not read the server's reply";
    case DAV_EDISCOVER: return "could not find the account's calendars or address books";
    case DAV_EUNSUPPORTED: return "the server doesn't support this";
    case DAV_EIO: return "local file error";
  }
  return "unknown error";
}

/* ---- URLs ---- */
static const char *after_scheme(const char *u) { const char *p = strstr(u, "://"); return p ? p + 3 : u; }

void dav_url_origin(const char *url, char *o, size_t cap) {
  const char *h = after_scheme(url), *e = h; size_t n;
  while (*e && *e != '/' && *e != '?' && *e != '#') e++;
  n = (size_t)(e - url); if (n >= cap) n = cap - 1;
  memcpy(o, url, n); o[n] = 0;
  /* drop a default :443 so the same host always compares equal */
  if (n > 4 && !strcmp(o + n - 4, ":443") && !strncasecmp(o, "https://", 8)) o[n - 4] = 0;
}
const char *dav_url_path(const char *url) {
  const char *h = after_scheme(url), *p = strchr(h, '/');
  return p ? p : "/";
}
char *dav_url_resolve(const char *base, const char *href) {
  dbuf b = {0, 0, 0, 0}; char o[512];
  while (*href == ' ' || *href == '\t' || *href == '\n' || *href == '\r') href++;
  if (!strncasecmp(href, "http://", 7) || !strncasecmp(href, "https://", 8)) {
    dav_url_origin(href, o, sizeof o); db_puts(&b, o); db_puts(&b, dav_url_path(href));
  } else if (href[0] == '/') {
    dav_url_origin(base, o, sizeof o); db_puts(&b, o); db_puts(&b, href);
  } else {
    const char *p = dav_url_path(base), *slash = strrchr(p, '/');
    dav_url_origin(base, o, sizeof o); db_puts(&b, o);
    db_put(&b, p, slash ? (size_t)(slash - p) + 1 : 1); db_puts(&b, href);
  }
  { /* trim trailing whitespace the server may leave inside <href> */
    while (b.n && isspace((unsigned char)b.p[b.n - 1])) b.p[--b.n] = 0; }
  return db_take(&b);
}
static int hexv(int c) { return isdigit(c) ? c - '0' : (tolower(c) - 'a' + 10); }
/* compare paths decoding %XX (servers mix "%40" and "@") */
static int path_eq(const char *a, const char *b) {
  size_t la = strlen(a), lb = strlen(b);
  if (la && a[la - 1] == '/') la--;
  if (lb && b[lb - 1] == '/') lb--;
  while (la && lb) {
    int ca, cb;
    if (*a == '%' && la >= 3 && isxdigit((unsigned char)a[1]) && isxdigit((unsigned char)a[2])) { ca = hexv(a[1]) * 16 + hexv(a[2]); a += 3; la -= 3; }
    else { ca = (unsigned char)*a++; la--; }
    if (*b == '%' && lb >= 3 && isxdigit((unsigned char)b[1]) && isxdigit((unsigned char)b[2])) { cb = hexv(b[1]) * 16 + hexv(b[2]); b += 3; lb -= 3; }
    else { cb = (unsigned char)*b++; lb--; }
    if (ca != cb) return 0;
  }
  return la == 0 && lb == 0;
}
int dav_url_same(const char *a, const char *b) {
  char oa[512], ob[512];
  dav_url_origin(a, oa, sizeof oa); dav_url_origin(b, ob, sizeof ob);
  return !strcasecmp(oa, ob) && path_eq(dav_url_path(a), dav_url_path(b));
}

int dav_url_equal(const char *a, const char *b) { return a && b && dav_url_same(a, b); }

void dav_base64(const unsigned char *in, size_t n, dbuf *out) {
  static const char t[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t i; char q[4];
  for (i = 0; i + 2 < n; i += 3) {
    q[0] = t[in[i] >> 2]; q[1] = t[((in[i] & 3) << 4) | (in[i+1] >> 4)];
    q[2] = t[((in[i+1] & 15) << 2) | (in[i+2] >> 6)]; q[3] = t[in[i+2] & 63];
    db_put(out, q, 4);
  }
  if (n - i == 1) { q[0] = t[in[i] >> 2]; q[1] = t[(in[i] & 3) << 4]; q[2] = q[3] = '='; db_put(out, q, 4); }
  else if (n - i == 2) { q[0] = t[in[i] >> 2]; q[1] = t[((in[i] & 3) << 4) | (in[i+1] >> 4)]; q[2] = t[(in[i+1] & 15) << 2]; q[3] = '='; db_put(out, q, 4); }
}
