/* libppcdav: a small JSON reader for sign-in replies (Login Flow, OAuth). Our own code.
 * Parses a whole document into a tree; strings are decoded to UTF-8 (\uXXXX and surrogate
 * pairs included). Depth is capped; anything malformed is rejected. */
#include "dav_internal.h"
#include <stdlib.h>
#include <string.h>

typedef struct { const char *p, *e; int depth; } jp;

static void ws(jp *j) { while (j->p < j->e && (*j->p == ' ' || *j->p == '\t' || *j->p == '\n' || *j->p == '\r')) j->p++; }
static dav_json *jnew(int type) { dav_json *v = calloc(1, sizeof *v); if (v) v->type = type; return v; }

void dav_json_free(dav_json *v) {
  while (v) {
    dav_json *n = v->next;
    dav_json_free(v->kids); free(v->key); free(v->str); free(v);
    v = n;
  }
}

static int hex4(const char *p, unsigned *out) {
  unsigned v = 0; int i;
  for (i = 0; i < 4; i++) {
    char c = p[i]; v <<= 4;
    if (c >= '0' && c <= '9') v |= (unsigned)(c - '0');
    else if (c >= 'a' && c <= 'f') v |= (unsigned)(c - 'a' + 10);
    else if (c >= 'A' && c <= 'F') v |= (unsigned)(c - 'A' + 10);
    else return -1;
  }
  *out = v; return 0;
}
static void utf8(dbuf *b, unsigned c) {
  unsigned char o[4]; size_t n;
  if (c < 0x80) { o[0] = (unsigned char)c; n = 1; }
  else if (c < 0x800) { o[0] = (unsigned char)(0xC0 | (c >> 6)); o[1] = (unsigned char)(0x80 | (c & 0x3F)); n = 2; }
  else if (c < 0x10000) { o[0] = (unsigned char)(0xE0 | (c >> 12)); o[1] = (unsigned char)(0x80 | ((c >> 6) & 0x3F)); o[2] = (unsigned char)(0x80 | (c & 0x3F)); n = 3; }
  else { o[0] = (unsigned char)(0xF0 | (c >> 18)); o[1] = (unsigned char)(0x80 | ((c >> 12) & 0x3F)); o[2] = (unsigned char)(0x80 | ((c >> 6) & 0x3F)); o[3] = (unsigned char)(0x80 | (c & 0x3F)); n = 4; }
  db_put(b, o, n);
}

/* string at j->p (on the opening quote); malloc'd UTF-8, or NULL */
static char *jstring(jp *j) {
  dbuf b = {0, 0, 0, 0};
  if (j->p >= j->e || *j->p != '"') return NULL;
  j->p++;
  while (j->p < j->e && *j->p != '"') {
    unsigned char c = (unsigned char)*j->p;
    if (c < 0x20) goto bad;
    if (c != '\\') { db_put(&b, j->p, 1); j->p++; continue; }
    if (++j->p >= j->e) goto bad;
    switch (*j->p) {
      case '"': db_puts(&b, "\""); break;
      case '\\': db_puts(&b, "\\"); break;
      case '/': db_puts(&b, "/"); break;
      case 'b': db_puts(&b, "\b"); break;
      case 'f': db_puts(&b, "\f"); break;
      case 'n': db_puts(&b, "\n"); break;
      case 'r': db_puts(&b, "\r"); break;
      case 't': db_puts(&b, "\t"); break;
      case 'u': {
        unsigned u, lo;
        if (j->e - j->p < 5 || hex4(j->p + 1, &u)) goto bad;
        j->p += 4;
        if (u >= 0xD800 && u < 0xDC00) {                       /* high surrogate: need a low one */
          if (j->e - j->p < 7 || j->p[1] != '\\' || j->p[2] != 'u' || hex4(j->p + 3, &lo) || lo < 0xDC00 || lo > 0xDFFF) goto bad;
          u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00); j->p += 6;
        } else if (u >= 0xDC00 && u < 0xE000) goto bad;
        if (!u) goto bad;                                       /* no NULs inside C strings */
        utf8(&b, u); break;
      }
      default: goto bad;
    }
    j->p++;
  }
  if (j->p >= j->e) goto bad;
  j->p++;
  return db_take(&b);
bad:
  db_free(&b); return NULL;
}

static dav_json *jvalue(jp *j);

static dav_json *jcontainer(jp *j, int obj) {
  dav_json *v = jnew(obj ? DAV_JSON_OBJECT : DAV_JSON_ARRAY), **tail;
  if (!v) return NULL;
  if (++j->depth > 32) goto bad;
  tail = &v->kids; j->p++; ws(j);
  if (j->p < j->e && *j->p == (obj ? '}' : ']')) { j->p++; j->depth--; return v; }
  for (;;) {
    char *key = NULL; dav_json *k;
    ws(j);
    if (obj) {
      if (!(key = jstring(j))) goto bad;
      ws(j);
      if (j->p >= j->e || *j->p != ':') { free(key); goto bad; }
      j->p++;
    }
    if (!(k = jvalue(j))) { free(key); goto bad; }
    k->key = key; *tail = k; tail = &k->next;
    ws(j);
    if (j->p >= j->e) goto bad;
    if (*j->p == ',') { j->p++; continue; }
    if (*j->p == (obj ? '}' : ']')) { j->p++; break; }
    goto bad;
  }
  j->depth--;
  return v;
bad:
  dav_json_free(v); return NULL;
}

static dav_json *jvalue(jp *j) {
  dav_json *v; const char *s;
  ws(j);
  if (j->p >= j->e) return NULL;
  switch (*j->p) {
    case '{': return jcontainer(j, 1);
    case '[': return jcontainer(j, 0);
    case '"':
      if (!(v = jnew(DAV_JSON_STRING))) return NULL;
      if (!(v->str = jstring(j))) { free(v); return NULL; }
      return v;
    case 't': if (j->e - j->p >= 4 && !memcmp(j->p, "true", 4)) { j->p += 4; if ((v = jnew(DAV_JSON_BOOL))) v->num = 1; return v; } return NULL;
    case 'f': if (j->e - j->p >= 5 && !memcmp(j->p, "false", 5)) { j->p += 5; return jnew(DAV_JSON_BOOL); } return NULL;
    case 'n': if (j->e - j->p >= 4 && !memcmp(j->p, "null", 4)) { j->p += 4; return jnew(DAV_JSON_NULL); } return NULL;
  }
  /* number: -?digits[.digits][e[+-]digits] */
  s = j->p;
  if (j->p < j->e && *j->p == '-') j->p++;
  if (j->p >= j->e || *j->p < '0' || *j->p > '9') return NULL;
  while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  if (j->p < j->e && *j->p == '.') {
    j->p++;
    if (j->p >= j->e || *j->p < '0' || *j->p > '9') return NULL;
    while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  }
  if (j->p < j->e && (*j->p == 'e' || *j->p == 'E')) {
    j->p++;
    if (j->p < j->e && (*j->p == '+' || *j->p == '-')) j->p++;
    if (j->p >= j->e || *j->p < '0' || *j->p > '9') return NULL;
    while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  }
  if (!(v = jnew(DAV_JSON_NUMBER))) return NULL;
  if (!(v->str = dav_strndup(s, (size_t)(j->p - s)))) { free(v); return NULL; }
  v->num = strtod(v->str, NULL);
  return v;
}

dav_json *dav_json_parse(const char *s, size_t n) {
  jp j; dav_json *v;
  if (!s) return NULL;
  j.p = s; j.e = s + n; j.depth = 0;
  if (j.e - j.p >= 3 && !memcmp(j.p, "\xEF\xBB\xBF", 3)) j.p += 3;   /* BOM */
  if (!(v = jvalue(&j))) return NULL;
  ws(&j);
  if (j.p != j.e) { dav_json_free(v); return NULL; }
  return v;
}

const dav_json *dav_json_get(const dav_json *o, const char *key) {
  const dav_json *k;
  if (!o || o->type != DAV_JSON_OBJECT) return NULL;
  for (k = o->kids; k; k = k->next) if (k->key && !strcmp(k->key, key)) return k;
  return NULL;
}
const char *dav_json_str(const dav_json *o, const char *key) {
  const dav_json *v = dav_json_get(o, key);
  return v && v->type == DAV_JSON_STRING ? v->str : NULL;
}
/* numbers, or numeric strings (some providers send "expires_in":"3600") */
int dav_json_num(const dav_json *o, const char *key, double *out) {
  const dav_json *v = dav_json_get(o, key); char *end;
  if (!v) return -1;
  if (v->type == DAV_JSON_NUMBER) { *out = v->num; return 0; }
  if (v->type == DAV_JSON_STRING && v->str[0]) { double d = strtod(v->str, &end); if (!*end) { *out = d; return 0; } }
  return -1;
}
