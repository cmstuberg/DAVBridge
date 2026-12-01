/* libppcdav: finding the principal, the home collection, and the collections in it. */
#include "dav_internal.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>

static const char XML_HEAD[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n";
#define CT_XML "application/xml; charset=utf-8"

/* PROPFIND Depth 0 for current-user-principal on url; *out = absolute principal URL. */
static int find_principal(dav_session *s, const char *url, int follow, char **out, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\"><d:prop><d:current-user-principal/><d:resourcetype/></d:prop></d:propfind>";
  dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, i, rc;
  *out = NULL;
  if ((rc = dav_request(s, "PROPFIND", url, "0", CT_XML, body, sizeof body - 1, NULL, follow ? DAV_REQ_FOLLOW : 0, &r, err))) return rc;
  if (r.status != 207) { rc = dav_status_err(r.status, "PROPFIND principal", err); if (!rc) rc = dav_seterr(err, DAV_EDISCOVER, r.status, "no multistatus"); dav_resp_free(&r); return rc; }
  if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); return rc; }
  for (i = 0; i < nv && !*out; i++) {
    const dav_xnode *p = v[i].ok ? dav_x_child(v[i].ok, NS_DAV, "current-user-principal") : NULL;
    if (p) *out = dav_x_href(p, r.url);
    /* old servers without current-user-principal: the URL may itself be the principal */
    if (!*out && v[i].ok) { const dav_xnode *rt = dav_x_child(v[i].ok, NS_DAV, "resourcetype");
      if (rt && dav_x_child(rt, NS_DAV, "principal")) *out = dav_strdup(v[i].href); }
  }
  dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r);
  return *out ? 0 : dav_seterr(err, DAV_EDISCOVER, 0, "no principal at %s", dav_url_path(url));
}

int dav_discover(dav_session *s, dav_kind kind, dav_err *err) {
  const char *wk = kind == DAV_CALDAV ? "/.well-known/caldav" : "/.well-known/carddav";
  const char *ns = kind == DAV_CALDAV ? NS_CALDAV : NS_CARD;
  const char *prop = kind == DAV_CALDAV ? "calendar-home-set" : "addressbook-home-set";
  char origin[512], *tries[3], *pr = NULL, *home = NULL; int i, rc = DAV_EDISCOVER, nt = 0;
  dav_err e1; dbuf b = {0, 0, 0, 0}; dav_resp r;
  if (kind != DAV_CALDAV && kind != DAV_CARDDAV) return dav_seterr(err, DAV_EARG, 0, "bad kind");
  memset(&e1, 0, sizeof e1);
  dav_url_origin(s->url, origin, sizeof origin);
  /* 1. the URL as configured, if it has a path; 2. .well-known (redirects allowed); 3. "/" */
  if (strcmp(dav_url_path(s->url), "/")) tries[nt++] = dav_strdup(s->url);
  db_puts(&b, origin); db_puts(&b, wk); tries[nt++] = db_take(&b);
  db_puts(&b, origin); db_puts(&b, "/"); tries[nt++] = db_take(&b);
  for (i = 0; i < nt && !pr; i++) {
    rc = find_principal(s, tries[i], i == nt - 2, &pr, &e1);
    if (rc == DAV_ENET) break;      /* a 401 may only mean a redirect dropped the sign-in: try the next path */
  }
  for (i = 0; i < nt; i++) free(tries[i]);
  if (!pr) { if (err) *err = e1; return rc ? rc : DAV_EDISCOVER; }

  /* home set */
  db_puts(&b, XML_HEAD);
  db_printf(&b, "<d:propfind xmlns:d=\"DAV:\" xmlns:x=\"%s\"><d:prop><x:%s/><d:displayname/></d:prop></d:propfind>", ns, prop);
  rc = dav_request(s, "PROPFIND", pr, "0", CT_XML, b.p, b.n, NULL, 0, &r, err);
  db_free(&b);
  if (!rc && r.status != 207) rc = dav_status_err(r.status, "PROPFIND home set", err);
  if (!rc) {
    dav_xnode *doc; dav_msresp *v; int nv;
    if (!(rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) {
      for (i = 0; i < nv && !home; i++) {
        const dav_xnode *h = v[i].ok ? dav_x_child(v[i].ok, ns, prop) : NULL;
        if (h) home = dav_x_href(h, r.url);
      }
      dav_msresp_free(v, nv); dav_xml_free(doc);
    }
  }
  dav_resp_free(&r);
  if (!home) { free(pr); return rc ? rc : dav_seterr(err, DAV_EDISCOVER, 0, "no %s on the principal", prop); }
  free(s->principal[kind]); s->principal[kind] = pr;
  free(s->home[kind]); s->home[kind] = home;

  /* the server's DAV capabilities on the home (iCloud sends them only on OPTIONS) */
  if (!dav_request(s, "OPTIONS", home, NULL, NULL, NULL, 0, NULL, 0, &r, NULL) && r.dav) {
    free(s->caps[kind]); s->caps[kind] = dav_strdup(r.dav);
  }
  dav_resp_free(&r);
  return 0;
}

const char *dav_principal(const dav_session *s, dav_kind k) { return (k == DAV_CALDAV || k == DAV_CARDDAV) ? s->principal[k] : NULL; }
const char *dav_home(const dav_session *s, dav_kind k) { return (k == DAV_CALDAV || k == DAV_CARDDAV) ? s->home[k] : NULL; }
const char *dav_capabilities(const dav_session *s, dav_kind k) { return (k == DAV_CALDAV || k == DAV_CARDDAV) ? s->caps[k] : NULL; }

static char *prop_text(const dav_xnode *prop, const char *ns, const char *name) {
  return dav_x_text(prop ? dav_x_child(prop, ns, name) : NULL);
}

/* read-only unless current-user-privilege-set grants write (or write-content / all) */
static int read_only(const dav_xnode *prop) {
  const dav_xnode *ps = prop ? dav_x_child(prop, NS_DAV, "current-user-privilege-set") : NULL, *p;
  if (!ps) return 0;                                   /* not reported: assume writable */
  for (p = ps->kids; p; p = p->next) {
    const dav_xnode *k = p->kids;
    if (!dav_x_is(p, NS_DAV, "privilege")) continue;
    for (; k; k = k->next) if (dav_x_is(k, NS_DAV, "write") || dav_x_is(k, NS_DAV, "write-content") || dav_x_is(k, NS_DAV, "all")) return 0;
  }
  return 1;
}

int dav_set_home(dav_session *s, dav_kind kind, const char *home) {
  char *h;
  if (!s || (kind != DAV_CALDAV && kind != DAV_CARDDAV) || !home || !*home) return DAV_EARG;
  if (!(h = dav_strdup(home))) return DAV_ENOMEM;
  free(s->home[kind]); s->home[kind] = h;
  return 0;
}

int dav_list_collections(dav_session *s, dav_kind kind, dav_collection **out, int *n, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:cs=\"http://calendarserver.org/ns/\""
    " xmlns:a=\"http://apple.com/ns/ical/\"><d:prop><d:resourcetype/><d:displayname/><cs:getctag/><d:sync-token/>"
    "<c:supported-calendar-component-set/><a:calendar-color/><d:current-user-privilege-set/></d:prop></d:propfind>";
  dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, i, rc, cnt = 0;
  dav_collection *res;
  *out = NULL; *n = 0;
  if ((kind != DAV_CALDAV && kind != DAV_CARDDAV) || !s->home[kind]) return dav_seterr(err, DAV_EARG, 0, "run dav_discover first");
  if ((rc = dav_request(s, "PROPFIND", s->home[kind], "1", CT_XML, body, sizeof body - 1, NULL, 0, &r, err))) return rc;
  if (r.status != 207) { rc = dav_status_err(r.status, "PROPFIND home", err); dav_resp_free(&r); return rc ? rc : DAV_EHTTP; }
  if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); return rc; }
  if (!(res = calloc((size_t)nv + 1, sizeof *res))) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }
  for (i = 0; i < nv; i++) {
    const dav_xnode *p = v[i].ok, *rt = p ? dav_x_child(p, NS_DAV, "resourcetype") : NULL, *sc;
    dav_collection *c;
    if (!rt) continue;
    if (kind == DAV_CALDAV ? !dav_x_child(rt, NS_CALDAV, "calendar") : !dav_x_child(rt, NS_CARD, "addressbook")) continue;
    c = &res[cnt++];
    { size_t l = strlen(v[i].href); dbuf b = {0, 0, 0, 0};
      db_puts(&b, v[i].href); if (!l || v[i].href[l - 1] != '/') db_puts(&b, "/"); c->href = db_take(&b); }
    c->name = prop_text(p, NS_DAV, "displayname");
    c->color = prop_text(p, NS_APPLE, "calendar-color");
    c->ctag = prop_text(p, NS_CS, "getctag");
    c->sync_token = prop_text(p, NS_DAV, "sync-token");
    c->kind = kind;
    c->read_only = read_only(p);
    if ((sc = dav_x_child(p, NS_CALDAV, "supported-calendar-component-set"))) {
      const dav_xnode *k; char **a;
      for (k = sc->kids; k; k = k->next) {
        if (!dav_x_is(k, NS_CALDAV, "comp") || !k->attrs) continue;
        for (a = k->attrs; a[0] && a[1]; a += 2) if (!strcmp(a[0], "name")) {
          if (!strcasecmp(a[1], "VEVENT")) c->comps |= DAV_COMP_VEVENT;
          else if (!strcasecmp(a[1], "VTODO")) c->comps |= DAV_COMP_VTODO;
          else if (!strcasecmp(a[1], "VJOURNAL")) c->comps |= DAV_COMP_VJOURNAL;
        }
      }
    }
    if (!c->href || !c->name || !c->color || !c->ctag || !c->sync_token) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); dav_collections_free(res, cnt); res = NULL; cnt = 0; goto out; }
  }
  *out = res; *n = cnt;
out:
  dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r);
  return rc;
}

void dav_collections_free(dav_collection *v, int n) {
  int i;
  for (i = 0; v && i < n; i++) { free(v[i].href); free(v[i].name); free(v[i].color); free(v[i].ctag); free(v[i].sync_token); }
  free(v);
}
