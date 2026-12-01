/* libppcdav: collections, change lists (RFC 6578), multiget, conditional PUT/DELETE. */
#include "dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>

#define CT_XML "application/xml; charset=utf-8"
#define FETCH_BATCH 50

int dav_make_collection(dav_session *s, dav_kind kind, const char *href, const char *name, dav_err *err) {
  dbuf b = {0, 0, 0, 0}; dav_resp r; int rc;
  db_puts(&b, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
  if (kind == DAV_CALDAV) {
    db_puts(&b, "<c:mkcalendar xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:set><d:prop><d:displayname>");
    db_xml_escape(&b, name ? name : "");
    db_puts(&b, "</d:displayname><c:supported-calendar-component-set><c:comp name=\"VEVENT\"/></c:supported-calendar-component-set>"
                "</d:prop></d:set></c:mkcalendar>");
  } else {
    db_puts(&b, "<d:mkcol xmlns:d=\"DAV:\" xmlns:card=\"urn:ietf:params:xml:ns:carddav\"><d:set><d:prop>"
                "<d:resourcetype><d:collection/><card:addressbook/></d:resourcetype><d:displayname>");
    db_xml_escape(&b, name ? name : "");
    db_puts(&b, "</d:displayname></d:prop></d:set></d:mkcol>");
  }
  if (b.oom) { db_free(&b); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  rc = dav_request(s, kind == DAV_CALDAV ? "MKCALENDAR" : "MKCOL", href, NULL, CT_XML, b.p, b.n, NULL, 0, &r, err);
  db_free(&b);
  if (!rc) rc = r.status == 405 ? dav_seterr(err, DAV_ECONFLICT, 405, "already exists") : dav_status_err(r.status, "create collection", err);
  dav_resp_free(&r);
  return rc;
}

int dav_remove_collection(dav_session *s, const char *href, dav_err *err) { return dav_delete(s, href, NULL, err); }

/* ---- change lists ---- */
static int add_change(dav_changes *c, int *cap, const char *href, const char *etag, int deleted) {
  dav_change *ch;
  if (c->n == *cap) {
    dav_change *nv = realloc(c->v, (size_t)(*cap = *cap ? *cap * 2 : 64) * sizeof *nv);
    if (!nv) return DAV_ENOMEM;
    c->v = nv;
  }
  ch = &c->v[c->n];
  ch->href = dav_strdup(href); ch->etag = dav_strdup(etag); ch->deleted = deleted;
  if (!ch->href || !ch->etag) { free(ch->href); free(ch->etag); return DAV_ENOMEM; }
  c->n++;
  return 0;
}

/* PROPFIND Depth 1 getetag: the fallback complete listing */
static int list_all(dav_session *s, const char *coll, dav_changes *c, int *cap, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\"><d:prop><d:getetag/><d:resourcetype/><d:sync-token/></d:prop></d:propfind>";
  dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, i, rc;
  if ((rc = dav_request(s, "PROPFIND", coll, "1", CT_XML, body, sizeof body - 1, NULL, 0, &r, err))) return rc;
  if (r.status != 207) { rc = dav_status_err(r.status, "list collection", err); dav_resp_free(&r); return rc ? rc : DAV_EHTTP; }
  if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); return rc; }
  for (i = 0; i < nv && !rc; i++) {
    const dav_xnode *rt = v[i].ok ? dav_x_child(v[i].ok, NS_DAV, "resourcetype") : NULL;
    char *et;
    if (dav_url_same(v[i].href, coll)) {                 /* the collection itself: take its token */
      char *t = dav_x_text(v[i].ok ? dav_x_child(v[i].ok, NS_DAV, "sync-token") : NULL);
      if (t && *t) { free(c->token); c->token = t; } else free(t);
      continue;
    }
    if (!v[i].ok || (rt && dav_x_child(rt, NS_DAV, "collection"))) continue;
    et = dav_x_text(dav_x_child(v[i].ok, NS_DAV, "getetag"));
    if (add_change(c, cap, v[i].href, et ? et : "", 0)) rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    free(et);
  }
  c->full = 1;
  dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r);
  return rc;
}

/* one sync-collection REPORT; *more set when the server truncated (507 on the collection) */
static int sync_report(dav_session *s, const char *coll, const char *token, dav_changes *c, int *cap,
                       int *more, int *invalid, dav_err *err) {
  dbuf b = {0, 0, 0, 0}; dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, i, rc;
  *more = 0; *invalid = 0;
  db_puts(&b, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<d:sync-collection xmlns:d=\"DAV:\"><d:sync-token>");
  db_xml_escape(&b, token ? token : "");
  db_puts(&b, "</d:sync-token><d:sync-level>1</d:sync-level><d:prop><d:getetag/></d:prop></d:sync-collection>");
  rc = dav_request(s, "REPORT", coll, "0", CT_XML, b.p, b.n, NULL, 0, &r, err);
  db_free(&b);
  if (rc) return rc;
  if (r.status == 403 || r.status == 409 || r.status == 400 || r.status == 412) {
    /* 403/409 with valid-sync-token (RFC 6578); some servers answer 400/412 to stale tokens */
    *invalid = 1; dav_resp_free(&r); return 0;
  }
  if (r.status == 405 || r.status == 415 || r.status == 501) {
    /* no sync-collection here (Nextcloud's "Recently contacted" answers 415) */
    *invalid = 2; dav_resp_free(&r); return 0;
  }
  if (r.status != 207) { rc = dav_status_err(r.status, "sync-collection", err); dav_resp_free(&r); return rc ? rc : DAV_EHTTP; }
  if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); return rc; }
  for (i = 0; i < nv && !rc; i++) {
    if (dav_url_same(v[i].href, coll)) { if (v[i].status == 507) *more = 1; continue; }
    if (v[i].status == 404 || v[i].status == 410) rc = add_change(c, cap, v[i].href, "", 1);
    else if (v[i].ok) {
      char *et = dav_x_text(dav_x_child(v[i].ok, NS_DAV, "getetag"));
      rc = add_change(c, cap, v[i].href, et ? et : "", 0); free(et);
    }
    if (rc) rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  }
  if (!rc) {
    char *t = dav_x_text(dav_x_child(doc, NS_DAV, "sync-token"));
    if (t && *t) { free(c->token); c->token = t; } else free(t);
  }
  dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r);
  return rc;
}

int dav_changes_since(dav_session *s, const char *coll, const char *token, dav_changes *c, dav_err *err) {
  int cap = 0, rc, more, invalid, rounds = 0;
  memset(c, 0, sizeof *c);
  if (!coll) return dav_seterr(err, DAV_EARG, 0, "no collection");
  c->token = dav_strdup(token);
  c->full = !token || !*token;
  for (;;) {
    if ((rc = sync_report(s, coll, c->token, c, &cap, &more, &invalid, err))) break;
    if (invalid) {
      /* token forgotten (or no sync-collection): start over with a complete listing */
      int i; for (i = 0; i < c->n; i++) { free(c->v[i].href); free(c->v[i].etag); }
      c->n = 0; free(c->token); c->token = dav_strdup("");
      if (invalid == 1 && rounds++ == 0) { c->full = 1; continue; }   /* retry once with an empty token */
      rc = list_all(s, coll, c, &cap, err);
      break;
    }
    if (!more || ++rounds > 1000) break;
  }
  if (rc) { dav_changes_free(c); return rc; }
  if (!c->token) { dav_changes_free(c); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  return 0;
}

void dav_changes_free(dav_changes *c) {
  int i;
  for (i = 0; i < c->n; i++) { free(c->v[i].href); free(c->v[i].etag); }
  free(c->v); free(c->token); memset(c, 0, sizeof *c);
}

/* ---- multiget ---- */
int dav_fetch(dav_session *s, dav_kind kind, const char *coll, const char *const *hrefs, int n,
              dav_object **out, int *nout, dav_err *err) {
  int i, rc = 0, cnt = 0, cap = 0; dav_object *res = NULL;
  const char *ns = kind == DAV_CALDAV ? NS_CALDAV : NS_CARD;
  const char *dataname = kind == DAV_CALDAV ? "calendar-data" : "address-data";
  *out = NULL; *nout = 0;
  for (i = 0; i < n && !rc; i += FETCH_BATCH) {
    dbuf b = {0, 0, 0, 0}; dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, j;
    db_puts(&b, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n");
    db_printf(&b, "<x:%s xmlns:d=\"DAV:\" xmlns:x=\"%s\"><d:prop><d:getetag/><x:%s/></d:prop>",
              kind == DAV_CALDAV ? "calendar-multiget" : "addressbook-multiget", ns, dataname);
    for (j = i; j < n && j < i + FETCH_BATCH; j++) {
      db_puts(&b, "<d:href>"); db_xml_escape(&b, dav_url_path(hrefs[j])); db_puts(&b, "</d:href>");
    }
    db_printf(&b, "</x:%s>", kind == DAV_CALDAV ? "calendar-multiget" : "addressbook-multiget");
    if (b.oom) { db_free(&b); rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); break; }
    rc = dav_request(s, "REPORT", coll, "1", CT_XML, b.p, b.n, NULL, 0, &r, err);
    db_free(&b);
    if (rc) break;
    if (r.status != 207) { rc = dav_status_err(r.status, "multiget", err); if (!rc) rc = DAV_EHTTP; dav_resp_free(&r); break; }
    if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); break; }
    for (j = 0; j < nv && !rc; j++) {
      const dav_xnode *d = v[j].ok ? dav_x_child(v[j].ok, ns, dataname) : NULL;
      dav_object *o;
      if (!d) continue;                                       /* 404: gone since it was listed */
      if (cnt == cap) {
        dav_object *nvp = realloc(res, (size_t)(cap = cap ? cap * 2 : 64) * sizeof *res);
        if (!nvp) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); break; }
        res = nvp;
      }
      o = &res[cnt];
      o->href = dav_strdup(v[j].href);
      o->etag = dav_x_text(dav_x_child(v[j].ok, NS_DAV, "getetag"));
      { /* exact data, except whitespace a pretty-printing server puts before BEGIN: (note: XML
         * parsing turns CRLF into LF, so readers must accept both line endings) */
        const char *t = d->text ? d->text : ""; size_t tl = d->tlen;
        while (tl && (*t == ' ' || *t == '\t' || *t == '\r' || *t == '\n')) { t++; tl--; }
        o->data = dav_strndup(t, tl); o->len = tl; }
      if (!o->href || !o->etag || !o->data) { free(o->href); free(o->etag); free(o->data); rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); break; }
      cnt++;
    }
    dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r);
  }
  if (rc) { dav_objects_free(res, cnt); return rc; }
  *out = res; *nout = cnt;
  return 0;
}

void dav_objects_free(dav_object *v, int n) {
  int i;
  for (i = 0; v && i < n; i++) { free(v[i].href); free(v[i].etag); free(v[i].data); }
  free(v);
}

/* ---- PUT / DELETE ---- */
static int head_etag(dav_session *s, const char *href, char **etag, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\"><d:prop><d:getetag/></d:prop></d:propfind>";
  dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, rc;
  *etag = NULL;
  if ((rc = dav_request(s, "PROPFIND", href, "0", CT_XML, body, sizeof body - 1, NULL, 0, &r, err))) return rc;
  if (r.status == 207 && !dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err)) {
    if (nv && v[0].ok) *etag = dav_x_text(dav_x_child(v[0].ok, NS_DAV, "getetag"));
    dav_msresp_free(v, nv); dav_xml_free(doc);
  }
  dav_resp_free(&r);
  return *etag ? 0 : dav_seterr(err, DAV_EPARSE, 0, "no etag after write");
}

int dav_put(dav_session *s, dav_kind kind, const char *href, const char *data, size_t len,
            const char *if_match, char **etag_out, dav_err *err) {
  dav_resp r; int rc; char cond[600]; const char *extra[2];
  if (etag_out) *etag_out = NULL;
  if (!href || !data) return dav_seterr(err, DAV_EARG, 0, "nothing to write");
  if (if_match) snprintf(cond, sizeof cond, "If-Match: %s", if_match);
  else snprintf(cond, sizeof cond, "If-None-Match: *");
  extra[0] = cond; extra[1] = NULL;
  rc = dav_request(s, "PUT", href, NULL, kind == DAV_CALDAV ? "text/calendar; charset=utf-8" : "text/vcard; charset=utf-8",
                   data, len, extra, 0, &r, err);
  if (rc) return rc;
  if ((rc = dav_status_err(r.status, "PUT", err))) {
    if (r.status == 412 && !if_match) dav_seterr(err, DAV_ECONFLICT, 412, "already exists");
    dav_resp_free(&r); return rc;
  }
  if (etag_out) {
    /* An ETag on PUT means the server stored our bytes unchanged; without one (it rewrote
     * the data, or just doesn't say), ask for the etag. */
    if (r.etag && *r.etag && strncmp(r.etag, "W/", 2)) *etag_out = dav_strdup(r.etag);
    else rc = head_etag(s, href, etag_out, err);
  }
  dav_resp_free(&r);
  return rc;
}

int dav_delete(dav_session *s, const char *href, const char *if_match, dav_err *err) {
  dav_resp r; int rc; char cond[600]; const char *extra[2] = { NULL, NULL };
  if (if_match) { snprintf(cond, sizeof cond, "If-Match: %s", if_match); extra[0] = cond; }
  if ((rc = dav_request(s, "DELETE", href, NULL, NULL, NULL, 0, extra, 0, &r, err))) return rc;
  if (r.status == 404 || r.status == 410) rc = 0;                 /* already gone */
  else rc = dav_status_err(r.status, "DELETE", err);
  dav_resp_free(&r);
  return rc;
}

char *dav_member_href(const char *coll, const char *uid, dav_kind kind) {
  dbuf b = {0, 0, 0, 0}; const unsigned char *p; size_t l = strlen(coll);
  db_puts(&b, coll); if (!l || coll[l - 1] != '/') db_puts(&b, "/");
  for (p = (const unsigned char *)uid; *p; p++) {
    if (isalnum(*p) || *p == '-' || *p == '_' || *p == '.' || *p == '~') db_put(&b, p, 1);
    else db_printf(&b, "%%%02X", *p);
  }
  db_puts(&b, kind == DAV_CALDAV ? ".ics" : ".vcf");
  return db_take(&b);
}
