/* libppcdav: iCalendar and vCard content lines (parse, write, compare). */
#include "dav_internal.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>

#define MAX_DEPTH 16

/* ---- freeing ---- */
static void prop_clear(dav_prop *p) {
  int i;
  for (i = 0; i < p->nparams; i++) { free(p->params[i].name); free(p->params[i].value); }
  free(p->params); free(p->group); free(p->name); free(p->value);
}
void dav_comp_free(dav_comp *c) {
  int i;
  if (!c) return;
  for (i = 0; i < c->nprops; i++) prop_clear(&c->props[i]);
  for (i = 0; i < c->nkids; i++) dav_comp_free(c->kids[i]);
  free(c->props); free(c->kids); free(c->name); free(c);
}

/* ---- parsing one logical line ---- */
/* s..e is an unfolded line. Fills p (all strings malloc'd). Returns 0, or -1 on OOM. */
static int parse_line(const char *s, const char *e, dav_prop *p) {
  const char *q = s, *ns;
  memset(p, 0, sizeof *p);
  while (q < e && *q != ';' && *q != ':') q++;
  if (q == e || q == s) { p->value = dav_strndup(s, (size_t)(e - s)); return p->value ? 0 : -1; }  /* no name:value form: keep raw */
  ns = s;
  { const char *dot = memchr(s, '.', (size_t)(q - s));
    if (dot) { p->group = dav_strndup(s, (size_t)(dot - s)); ns = dot + 1; if (!p->group) return -1; } }
  if (!(p->name = dav_strndup(ns, (size_t)(q - ns)))) return -1;
  while (q < e && *q == ';') {
    const char *pn = ++q, *pv = NULL; int quoted = 0; dav_param *np;
    while (q < e && *q != '=' && *q != ';' && *q != ':') q++;
    np = realloc(p->params, (size_t)(p->nparams + 1) * sizeof *np);
    if (!np) return -1;
    p->params = np;
    p->params[p->nparams].name = dav_strndup(pn, (size_t)(q - pn));
    p->params[p->nparams].value = NULL;
    p->nparams++;
    if (!p->params[p->nparams - 1].name) return -1;
    if (q < e && *q == '=') {
      pv = ++q;
      while (q < e && (quoted || (*q != ';' && *q != ':'))) { if (*q == '"') quoted = !quoted; q++; }
      if (!(p->params[p->nparams - 1].value = dav_strndup(pv, (size_t)(q - pv)))) return -1;
    }
  }
  if (q < e && *q == ':') q++;
  p->value = dav_strndup(q, (size_t)(e - q));
  return p->value ? 0 : -1;
}

static int add_prop(dav_comp *c, dav_prop *p) {
  dav_prop *np = realloc(c->props, (size_t)(c->nprops + 1) * sizeof *np);
  if (!np) return -1;
  c->props = np; c->props[c->nprops++] = *p; return 0;
}
static int add_kid(dav_comp *c, dav_comp *k) {
  dav_comp **nk = realloc(c->kids, (size_t)(c->nkids + 1) * sizeof *nk);
  if (!nk) return -1;
  c->kids = nk; c->kids[c->nkids++] = k; return 0;
}
static int is_qp(const char *s, const char *e) {
  const char *colon = memchr(s, ':', (size_t)(e - s)), *q;
  if (!colon) return 0;
  for (q = s; q + 16 <= colon; q++) if (!strncasecmp(q, "QUOTED-PRINTABLE", 16)) return 1;
  return 0;
}

dav_comp *dav_card_parse(const char *data, size_t len, dav_err *err) {
  const char *p = data, *end = data + len;
  dav_comp *stack[MAX_DEPTH], *root = NULL; int depth = 0; dbuf line = {0, 0, 0, 0};
  if (!data) { dav_seterr(err, DAV_EARG, 0, "no data"); return NULL; }
  if (len >= 3 && (unsigned char)p[0] == 0xEF && (unsigned char)p[1] == 0xBB && (unsigned char)p[2] == 0xBF) p += 3;
  while (p < end) {
    const char *ls, *le; dav_prop pr;
    /* one logical line: a physical line plus continuation lines (leading space/tab) */
    line.n = 0;
    ls = p; le = memchr(p, '\n', (size_t)(end - p)); if (!le) le = end;
    p = le < end ? le + 1 : end;
    if (le > ls && le[-1] == '\r') le--;
    db_put(&line, ls, (size_t)(le - ls));
    for (;;) {
      if (p < end && (*p == ' ' || *p == '\t')) {
        const char *cs = p + 1, *ce = memchr(cs, '\n', (size_t)(end - cs)); if (!ce) ce = end;
        p = ce < end ? ce + 1 : end;
        if (ce > cs && ce[-1] == '\r') ce--;
        db_put(&line, cs, (size_t)(ce - cs));
      } else if (line.n && line.p[line.n - 1] == '=' && is_qp(line.p, line.p + line.n) && p < end) {
        /* vCard 2.1 quoted-printable soft line break: "=" at the end joins the next line */
        const char *cs = p, *ce = memchr(cs, '\n', (size_t)(end - cs)); if (!ce) ce = end;
        p = ce < end ? ce + 1 : end;
        if (ce > cs && ce[-1] == '\r') ce--;
        line.n--; db_put(&line, cs, (size_t)(ce - cs));
      } else break;
    }
    if (line.oom) goto oom;
    if (!line.n) continue;                                          /* blank line */
    if (parse_line(line.p, line.p + line.n, &pr)) { prop_clear(&pr); goto oom; }
    if (pr.name && !pr.group && !strcasecmp(pr.name, "BEGIN") && !pr.nparams) {
      dav_comp *c = calloc(1, sizeof *c);
      if (!c) { prop_clear(&pr); goto oom; }
      c->name = pr.value; pr.value = NULL; prop_clear(&pr);
      if (depth == MAX_DEPTH) { dav_comp_free(c); dav_seterr(err, DAV_EPARSE, 0, "components nested too deeply"); goto fail; }
      if (!depth) { if (root) { dav_comp_free(c); break; } root = c; }   /* a second object: ignore */
      else if (add_kid(stack[depth - 1], c)) { dav_comp_free(c); goto oom; }
      stack[depth++] = c;
      continue;
    }
    if (pr.name && !pr.group && !strcasecmp(pr.name, "END") && !pr.nparams) {
      if (!depth || strcasecmp(stack[depth - 1]->name, pr.value)) {
        dav_seterr(err, DAV_EPARSE, 0, "END:%s without a matching BEGIN", pr.value); prop_clear(&pr); goto fail;
      }
      prop_clear(&pr);
      if (--depth == 0) break;                                       /* the object is complete */
      continue;
    }
    if (!depth) { prop_clear(&pr); continue; }                       /* stray line outside the object */
    if (add_prop(stack[depth - 1], &pr)) { prop_clear(&pr); goto oom; }
  }
  db_free(&line);
  if (!root) { dav_seterr(err, DAV_EPARSE, 0, "no BEGIN line"); return NULL; }
  if (depth) { dav_seterr(err, DAV_EPARSE, 0, "missing END:%s", stack[depth - 1]->name); dav_comp_free(root); return NULL; }
  return root;
oom:
  dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
fail:
  db_free(&line); dav_comp_free(root);
  return NULL;
}

/* ---- writing ---- */
/* append one content line, folded at 75 octets without splitting a UTF-8 sequence */
static void put_folded(dbuf *b, const char *s, size_t n) {
  size_t lim = 75;
  while (n > lim) {
    size_t cut = lim;
    while (cut > 1 && ((unsigned char)s[cut] & 0xC0) == 0x80) cut--;   /* don't start the next line mid-character */
    db_put(b, s, cut); db_puts(b, "\r\n ");
    s += cut; n -= cut; lim = 74;                                      /* continuation lines start with a space */
  }
  db_put(b, s, n); db_puts(b, "\r\n");
}
static void write_comp(dbuf *b, const dav_comp *c) {
  int i, j; dbuf l = {0, 0, 0, 0};
  db_puts(&l, "BEGIN:"); db_puts(&l, c->name); put_folded(b, l.p, l.n); l.n = 0;
  for (i = 0; i < c->nprops; i++) {
    const dav_prop *p = &c->props[i];
    l.n = 0;
    if (!p->name) { db_puts(&l, p->value ? p->value : ""); put_folded(b, l.p, l.n); continue; }
    if (p->group) { db_puts(&l, p->group); db_puts(&l, "."); }
    db_puts(&l, p->name);
    for (j = 0; j < p->nparams; j++) {
      db_puts(&l, ";"); db_puts(&l, p->params[j].name);
      if (p->params[j].value) { db_puts(&l, "="); db_puts(&l, p->params[j].value); }
    }
    db_puts(&l, ":"); db_puts(&l, p->value ? p->value : "");
    put_folded(b, l.p, l.n);
  }
  for (i = 0; i < c->nkids; i++) write_comp(b, c->kids[i]);
  l.n = 0; db_puts(&l, "END:"); db_puts(&l, c->name); put_folded(b, l.p, l.n);
  db_free(&l);
}
char *dav_card_write(const dav_comp *c, size_t *len) {
  dbuf b = {0, 0, 0, 0}; char *r;
  if (!c) return NULL;
  write_comp(&b, c);
  if (len) *len = b.n;
  r = db_take(&b);
  return r;
}

/* ---- access ---- */
const dav_prop *dav_comp_prop(const dav_comp *c, const char *name) {
  int i;
  for (i = 0; c && i < c->nprops; i++) if (c->props[i].name && !strcasecmp(c->props[i].name, name)) return &c->props[i];
  return NULL;
}
const char *dav_prop_param(const dav_prop *p, const char *name) {
  int i;
  for (i = 0; p && i < p->nparams; i++) if (!strcasecmp(p->params[i].name, name)) return p->params[i].value ? p->params[i].value : "";
  return NULL;
}
dav_comp *dav_comp_kid(const dav_comp *c, const char *name, int nth) {
  int i;
  for (i = 0; c && i < c->nkids; i++) if (!strcasecmp(c->kids[i]->name, name) && nth-- == 0) return c->kids[i];
  return NULL;
}
const char *dav_object_uid(const dav_comp *root) {
  static const char *kinds[] = { "VEVENT", "VTODO", "VJOURNAL", NULL };
  const dav_prop *p; int i;
  if (!root) return NULL;
  if (!strcasecmp(root->name, "VCARD")) { p = dav_comp_prop(root, "UID"); return p ? p->value : NULL; }
  for (i = 0; kinds[i]; i++) { dav_comp *k = dav_comp_kid(root, kinds[i], 0); if (k && (p = dav_comp_prop(k, "UID"))) return p->value; }
  return NULL;
}

char *dav_text_unescape(const char *v) {
  dbuf b = {0, 0, 0, 0};
  for (; v && *v; v++) {
    if (*v == '\\' && v[1]) {
      v++;
      if (*v == 'n' || *v == 'N') db_put(&b, "\n", 1);
      else db_put(&b, v, 1);                                  /* \, \; \\ and anything else: the character */
    } else db_put(&b, v, 1);
  }
  return db_take(&b);
}
char *dav_text_escape(const char *v) {
  dbuf b = {0, 0, 0, 0};
  for (; v && *v; v++) switch (*v) {
    case '\\': db_puts(&b, "\\\\"); break;
    case ';': db_puts(&b, "\\;"); break;
    case ',': db_puts(&b, "\\,"); break;
    case '\n': db_puts(&b, "\\n"); break;
    case '\r': break;
    default: db_put(&b, v, 1);
  }
  return db_take(&b);
}

/* ---- semantic comparison ---- */
static int volatile_prop(const dav_prop *p) {
  return p->name && (!strcasecmp(p->name, "DTSTAMP") || !strcasecmp(p->name, "PRODID") || !strcasecmp(p->name, "REV"));
}
static int cmpstr(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static void upcase(dbuf *b, const char *s) { for (; s && *s; s++) { char c = (char)toupper((unsigned char)*s); db_put(b, &c, 1); } }
/* a canonical text for c: names upper-case, props and children sorted, volatile stamps dropped */
static char *canon(const dav_comp *c) {
  char **lines; int n = 0, i, j; dbuf b = {0, 0, 0, 0}; char *r;
  lines = calloc((size_t)(c->nprops + c->nkids) + 1, sizeof *lines);
  if (!lines) return NULL;
  for (i = 0; i < c->nprops; i++) {
    const dav_prop *p = &c->props[i]; dbuf l = {0, 0, 0, 0}; char **ps; int np = 0;
    if (volatile_prop(p)) continue;
    if (!p->name) { db_puts(&l, "~"); db_puts(&l, p->value); lines[n++] = db_take(&l); continue; }
    if (p->group) { upcase(&l, p->group); db_puts(&l, "."); }
    upcase(&l, p->name);
    ps = calloc((size_t)p->nparams + 1, sizeof *ps);
    for (j = 0; ps && j < p->nparams; j++) {
      dbuf pp = {0, 0, 0, 0}; const char *v = p->params[j].value;
      upcase(&pp, p->params[j].name);
      if (v) { size_t vl = strlen(v); db_puts(&pp, "=");
        if (vl >= 2 && v[0] == '"' && v[vl - 1] == '"') db_put(&pp, v + 1, vl - 2); else db_puts(&pp, v); }
      ps[np++] = db_take(&pp);
    }
    if (ps) { qsort(ps, (size_t)np, sizeof *ps, cmpstr); for (j = 0; j < np; j++) { db_puts(&l, ";"); db_puts(&l, ps[j]); free(ps[j]); } free(ps); }
    db_puts(&l, ":"); db_puts(&l, p->value ? p->value : "");
    lines[n++] = db_take(&l);
  }
  for (i = 0; i < c->nkids; i++) lines[n++] = canon(c->kids[i]);
  for (i = 0; i < n; i++) if (!lines[i]) { for (j = 0; j < n; j++) free(lines[j]); free(lines); return NULL; }
  qsort(lines, (size_t)n, sizeof *lines, cmpstr);
  db_puts(&b, "BEGIN:"); upcase(&b, c->name); db_puts(&b, "\n");
  for (i = 0; i < n; i++) { db_puts(&b, lines[i]); db_puts(&b, "\n"); free(lines[i]); }
  free(lines);
  db_puts(&b, "END:"); upcase(&b, c->name);
  r = db_take(&b);
  return r;
}
int dav_card_same(const char *a, size_t alen, const char *b, size_t blen) {
  dav_comp *ca = dav_card_parse(a, alen, NULL), *cb = dav_card_parse(b, blen, NULL);
  char *sa = NULL, *sb = NULL; int r = -1;
  if (ca && cb && (sa = canon(ca)) && (sb = canon(cb))) r = !strcmp(sa, sb);
  free(sa); free(sb); dav_comp_free(ca); dav_comp_free(cb);
  return r;
}
