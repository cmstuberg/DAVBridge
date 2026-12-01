/* libppcdav: a small namespace-aware DOM over expat, and WebDAV multistatus parsing. */
#include "dav_internal.h"
#include <expat.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

typedef struct { dav_xnode *root, *cur; int depth, oom, toodeep; } bctx;

static void xfree(dav_xnode *x) {
  while (x) {
    dav_xnode *n = x->next; char **a;
    xfree(x->kids);
    if (x->attrs) { for (a = x->attrs; *a; a++) free(*a); free(x->attrs); }
    free(x->ns); free(x->name); free(x->text); free(x);
    x = n;
  }
}
void dav_xml_free(dav_xnode *x) { xfree(x); }

/* expat gives "ns<SP>local" with ' ' as the separator, or just "local" with no namespace */
static void split(const char *qn, char **ns, char **name) {
  const char *sp = strrchr(qn, ' ');
  if (sp) { *ns = dav_strndup(qn, (size_t)(sp - qn)); *name = dav_strdup(sp + 1); }
  else { *ns = dav_strdup(""); *name = dav_strdup(qn); }
}

static void XMLCALL on_start(void *u, const XML_Char *qn, const XML_Char **atts) {
  bctx *c = u; dav_xnode *x; int i, n = 0;
  if (c->oom || c->toodeep) return;
  if (++c->depth > 64) { c->toodeep = 1; return; }
  if (!(x = calloc(1, sizeof *x))) { c->oom = 1; return; }
  split(qn, &x->ns, &x->name);
  while (atts[n]) n++;
  if (n) {
    x->attrs = calloc((size_t)n + 1, sizeof *x->attrs);
    for (i = 0; x->attrs && i < n; i++) x->attrs[i] = dav_strdup(atts[i]);
  }
  x->parent = c->cur;
  if (!c->cur) c->root = x;
  else { dav_xnode **pp = &c->cur->kids; while (*pp) pp = &(*pp)->next; *pp = x; }
  c->cur = x;
}
static void XMLCALL on_end(void *u, const XML_Char *qn) {
  bctx *c = u; (void)qn;
  if (c->oom || c->toodeep) return;
  c->depth--;
  if (c->cur) c->cur = c->cur->parent;
}
static void XMLCALL on_text(void *u, const XML_Char *s, int len) {
  bctx *c = u; dav_xnode *x = c->cur; char *p;
  if (c->oom || c->toodeep || !x || len <= 0) return;
  if (!(p = realloc(x->text, x->tlen + (size_t)len + 1))) { c->oom = 1; return; }
  memcpy(p + x->tlen, s, (size_t)len); x->tlen += (size_t)len; p[x->tlen] = 0; x->text = p;
}

dav_xnode *dav_xml_parse(const char *s, size_t n, dav_err *err) {
  XML_Parser p = XML_ParserCreateNS(NULL, ' ');
  bctx c; int ok;
  memset(&c, 0, sizeof c);
  if (!p) { dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
  XML_SetUserData(p, &c);
  XML_SetElementHandler(p, on_start, on_end);
  XML_SetCharacterDataHandler(p, on_text);
  /* no external entities or DTD loading: expat never fetches anything unless asked */
  ok = XML_Parse(p, s, (int)n, 1) == XML_STATUS_OK;
  if (!ok || c.oom || c.toodeep || !c.root) {
    if (c.oom) dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    else if (c.toodeep) dav_seterr(err, DAV_EPARSE, 0, "XML nested too deeply");
    else dav_seterr(err, DAV_EPARSE, 0, "XML: %s at line %lu", ok ? "empty document" : XML_ErrorString(XML_GetErrorCode(p)),
                    (unsigned long)XML_GetCurrentLineNumber64(p));
    XML_ParserFree(p); xfree(c.root); return NULL;
  }
  XML_ParserFree(p);
  return c.root;
}

int dav_x_is(const dav_xnode *x, const char *ns, const char *name) {
  return x && !strcmp(x->name, name) && (!ns || !strcmp(x->ns, ns));
}
dav_xnode *dav_x_child(const dav_xnode *x, const char *ns, const char *name) {
  dav_xnode *k;
  for (k = x ? x->kids : NULL; k; k = k->next) if (dav_x_is(k, ns, name)) return k;
  return NULL;
}
char *dav_x_text(const dav_xnode *x) {
  const char *s; size_t n;
  if (!x || !x->text) return dav_strdup("");
  s = x->text; n = x->tlen;
  while (n && isspace((unsigned char)*s)) { s++; n--; }
  while (n && isspace((unsigned char)s[n - 1])) n--;
  return dav_strndup(s, n);
}
static const dav_xnode *find_href(const dav_xnode *x) {
  const dav_xnode *k, *f;
  for (k = x ? x->kids : NULL; k; k = k->next) {
    if (dav_x_is(k, NS_DAV, "href")) return k;
    if ((f = find_href(k))) return f;
  }
  return NULL;
}
char *dav_x_href(const dav_xnode *x, const char *base) {
  const dav_xnode *h = find_href(x); char *t, *u;
  if (!h) return NULL;
  t = dav_x_text(h); if (!t || !*t) { free(t); return NULL; }
  u = dav_url_resolve(base, t); free(t); return u;
}

static long parse_status(const dav_xnode *st) {
  char *t = dav_x_text(st); long code = 0; const char *p;
  if (t && (p = strchr(t, ' '))) code = strtol(p + 1, NULL, 10);   /* "HTTP/1.1 200 OK" */
  free(t); return code;
}

int dav_multistatus(const char *body, size_t n, const char *base, dav_xnode **doc,
                    dav_msresp **v, int *nv, dav_err *err) {
  dav_xnode *root = dav_xml_parse(body, n, err), *r; int cap = 0, cnt = 0; dav_msresp *out = NULL;
  *doc = NULL; *v = NULL; *nv = 0;
  if (!root) return err ? err->code : DAV_EPARSE;
  if (!dav_x_is(root, NS_DAV, "multistatus")) { dav_xml_free(root); return dav_seterr(err, DAV_EPARSE, 0, "not a multistatus reply"); }
  for (r = root->kids; r; r = r->next) {
    dav_xnode *k, *st; dav_msresp m;
    if (!dav_x_is(r, NS_DAV, "response")) continue;
    memset(&m, 0, sizeof m); m.node = r;
    for (k = r->kids; k; k = k->next) if (dav_x_is(k, NS_DAV, "href")) { char *t = dav_x_text(k); m.href = dav_url_resolve(base, t); free(t); break; }
    if (!m.href) continue;
    if ((st = dav_x_child(r, NS_DAV, "status"))) m.status = parse_status(st);
    for (k = r->kids; k; k = k->next) {
      dav_xnode *ps = dav_x_is(k, NS_DAV, "propstat") ? k : NULL;
      if (ps && (st = dav_x_child(ps, NS_DAV, "status")) && parse_status(st) / 100 == 2) { m.ok = dav_x_child(ps, NS_DAV, "prop"); break; }
    }
    if (cnt == cap) {
      dav_msresp *nvp = realloc(out, (size_t)(cap = cap ? cap * 2 : 16) * sizeof *out);
      if (!nvp) { free(m.href); dav_msresp_free(out, cnt); dav_xml_free(root); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
      out = nvp;
    }
    out[cnt++] = m;
  }
  *doc = root; *v = out; *nv = cnt;
  return 0;
}
void dav_msresp_free(dav_msresp *v, int n) { int i; for (i = 0; i < n; i++) free(v[i].href); free(v); }
