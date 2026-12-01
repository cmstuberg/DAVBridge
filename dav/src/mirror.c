/* libppcdav: two-way sync of one collection with a local store (by UID). */
#include "dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_PASSES 4

int dav__test_fail_after_pushes = -1;
static int dbg = -1;   /* PPCDAV_DEBUG=1: log mirror decisions to stderr (UIDs, hrefs, statuses; no data) */
#define DBG(...) do { if (dbg < 0) dbg = getenv("PPCDAV_DEBUG") != NULL; if (dbg) fprintf(stderr, "mirror: " __VA_ARGS__); } while (0)   /* tests: fail the sync after this many pushes (-1 = off) */

typedef struct { char *uid, *href, *etag; } ment;
struct dav_mirror {
  char *path, *coll, *token;
  dav_kind kind;
  ment *v; int n, cap;
};
/* a local change being worked on */
typedef struct { char *uid; const char *data; size_t len; int deleted, done; } lchange;

/* ---- state file: "ppcdav-mirror 1", "token <t>", then "<uid>\t<href>\t<etag>" (fields %-encoded) ---- */
static void enc(dbuf *b, const char *s) {
  for (; *s; s++) if (*s == '%' || *s == '\t' || *s == '\n' || *s == '\r') db_printf(b, "%%%02X", (unsigned char)*s); else db_put(b, s, 1);
}
static char *dec(const char *s, size_t n) {
  dbuf b = {0, 0, 0, 0}; size_t i;
  for (i = 0; i < n; i++) {
    if (s[i] == '%' && i + 2 < n) { char h[3] = { s[i+1], s[i+2], 0 }; char c = (char)strtol(h, NULL, 16); db_put(&b, &c, 1); i += 2; }
    else db_put(&b, s + i, 1);
  }
  return db_take(&b);
}
/* one line from fp into *buf (grown as needed), without the newline; -1 at end of file.
 * (getline() is 10.7+.) */
static long read_line(FILE *fp, char **buf, size_t *cap) {
  size_t n = 0; int ch;
  if (!*buf) { *cap = 256; if (!(*buf = malloc(*cap))) return -1; }
  while ((ch = fgetc(fp)) != EOF && ch != '\n') {
    if (n + 2 > *cap) { char *nb = realloc(*buf, *cap *= 2); if (!nb) return -1; *buf = nb; }
    (*buf)[n++] = (char)ch;
  }
  if (ch == EOF && n == 0) return -1;
  if (n && (*buf)[n - 1] == '\r') n--;
  (*buf)[n] = 0;
  return (long)n;
}
static void ent_free(ment *e) { free(e->uid); free(e->href); free(e->etag); }
static int ent_add(dav_mirror *m, const char *uid, const char *href, const char *etag) {
  ment *e;
  if (m->n == m->cap) { ment *nv = realloc(m->v, (size_t)(m->cap = m->cap ? m->cap * 2 : 64) * sizeof *nv); if (!nv) return -1; m->v = nv; }
  e = &m->v[m->n];
  e->uid = dav_strdup(uid); e->href = dav_strdup(href); e->etag = dav_strdup(etag);
  if (!e->uid || !e->href || !e->etag) { ent_free(e); return -1; }
  m->n++; return 0;
}
static void ent_remove(dav_mirror *m, int i) { ent_free(&m->v[i]); m->v[i] = m->v[--m->n]; }
static int by_uid(const dav_mirror *m, const char *uid) { int i; for (i = 0; i < m->n; i++) if (!strcmp(m->v[i].uid, uid)) return i; return -1; }
static int by_href(const dav_mirror *m, const char *href) { int i; for (i = 0; i < m->n; i++) if (dav_url_equal(m->v[i].href, href)) return i; return -1; }
static int ent_set(dav_mirror *m, const char *uid, const char *href, const char *etag) {
  int i = by_uid(m, uid);
  if (i < 0) return ent_add(m, uid, href, etag);
  { char *h = dav_strdup(href), *e = dav_strdup(etag); if (!h || !e) { free(h); free(e); return -1; }
    free(m->v[i].href); free(m->v[i].etag); m->v[i].href = h; m->v[i].etag = e; }
  return 0;
}

dav_mirror *dav_mirror_open(const char *path, const char *coll, dav_kind kind, dav_err *err) {
  dav_mirror *m = calloc(1, sizeof *m); FILE *fp; char *line = NULL; size_t cap = 0; long got;
  if (!m) { dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
  m->path = dav_strdup(path); m->coll = dav_strdup(coll); m->token = dav_strdup(""); m->kind = kind;
  if (!m->path || !m->coll || !m->token) { dav_mirror_close(m); dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
  if (!(fp = fopen(path, "r"))) return m;                     /* no state yet: first sync */
  got = read_line(fp, &line, &cap);
  if (got <= 0 || strncmp(line, "ppcdav-mirror 1", 15)) { fclose(fp); free(line); dav_mirror_close(m); dav_seterr(err, DAV_EIO, 0, "%s: not a mirror state file", path); return NULL; }
  while ((got = read_line(fp, &line, &cap)) >= 0) {
    char *t1, *t2;
    if (!strncmp(line, "token ", 6)) { free(m->token); m->token = dec(line + 6, strlen(line + 6)); continue; }
    if ((t1 = strchr(line, '\t')) && (t2 = strchr(t1 + 1, '\t'))) {
      char *u = dec(line, (size_t)(t1 - line)), *h = dec(t1 + 1, (size_t)(t2 - t1 - 1)), *e = dec(t2 + 1, strlen(t2 + 1));
      int bad = !u || !h || !e || ent_add(m, u, h, e);
      free(u); free(h); free(e);
      if (bad) { fclose(fp); free(line); dav_mirror_close(m); dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
    }
  }
  fclose(fp); free(line);
  return m;
}

static int save(dav_mirror *m, dav_err *err) {
  dbuf b = {0, 0, 0, 0}, tmp = {0, 0, 0, 0}; int i; FILE *fp; int ok;
  db_puts(&b, "ppcdav-mirror 1\ntoken "); enc(&b, m->token); db_puts(&b, "\n");
  for (i = 0; i < m->n; i++) { enc(&b, m->v[i].uid); db_puts(&b, "\t"); enc(&b, m->v[i].href); db_puts(&b, "\t"); enc(&b, m->v[i].etag); db_puts(&b, "\n"); }
  db_printf(&tmp, "%s.tmp", m->path);
  if (b.oom || tmp.oom) { db_free(&b); db_free(&tmp); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
  if (!(fp = fopen(tmp.p, "w"))) { db_free(&b); db_free(&tmp); return dav_seterr(err, DAV_EIO, 0, "can't write %s", m->path); }
  ok = fwrite(b.p, 1, b.n, fp) == b.n;
  ok = (fflush(fp) == 0) && ok; ok = (fsync(fileno(fp)) == 0) && ok;
  ok = (fclose(fp) == 0) && ok;
  if (ok) ok = rename(tmp.p, m->path) == 0;                   /* atomic replace */
  if (!ok) unlink(tmp.p);
  db_free(&b); db_free(&tmp);
  return ok ? 0 : dav_seterr(err, DAV_EIO, 0, "can't write %s", m->path);
}

void dav_mirror_close(dav_mirror *m) {
  int i;
  if (!m) return;
  for (i = 0; i < m->n; i++) ent_free(&m->v[i]);
  free(m->v); free(m->path); free(m->coll); free(m->token); free(m);
}
const char *dav_mirror_token(const dav_mirror *m) { return m && m->token ? m->token : ""; }
int dav_mirror_count(const dav_mirror *m) { return m ? m->n : 0; }

/* ---- results ---- */
static int apply_set(dav_sync_result *r, const char *uid, const char *data, size_t len, int deleted) {
  int i; dav_item *it = NULL;
  for (i = 0; i < r->napply; i++) if (!strcmp(r->apply[i].uid, uid)) { it = &r->apply[i]; free(it->data); it->data = NULL; break; }
  if (!it) {
    dav_item *nv = realloc(r->apply, (size_t)(r->napply + 1) * sizeof *nv);
    if (!nv) return -1;
    r->apply = nv; it = &r->apply[r->napply++]; memset(it, 0, sizeof *it);
    if (!(it->uid = dav_strdup(uid))) { r->napply--; return -1; }
  }
  it->deleted = deleted; it->len = deleted ? 0 : len;
  if (!deleted && !(it->data = dav_strndup(data, len))) return -1;
  return 0;
}
void dav_sync_result_free(dav_sync_result *r) {
  int i;
  for (i = 0; i < r->napply; i++) { free(r->apply[i].uid); free(r->apply[i].data); }
  free(r->apply); memset(r, 0, sizeof *r);
}

static lchange *find_lc(lchange *lc, int n, const char *uid) {
  int i; for (i = 0; i < n; i++) if (!lc[i].done && !strcmp(lc[i].uid, uid)) return &lc[i];
  return NULL;
}

/* ---- the server changed (or added) uid at href ---- */
static int remote_upsert(dav_mirror *m, dav_sync_result *r, lchange *lc, int nlc,
                         const char *uid, const char *href, const char *etag, const char *data, size_t len) {
  lchange *c = find_lc(lc, nlc, uid);
  int i = by_uid(m, uid);
  DBG("remote upsert %s at %s etag %s (tracked=%d, local change=%s)\n", uid, href, etag, i >= 0, c ? (c->deleted ? "delete" : "edit") : "none");
  if (i >= 0 && !dav_url_equal(m->v[i].href, href) && by_href(m, href) < 0) {
    /* a second copy of a UID we already track at another href: leave it alone */
    r->skipped++; return 0;
  }
  if (c) {
    if (!c->deleted && dav_card_same(c->data, c->len, data, len) == 1) {
      c->done = 1;                                    /* same content both sides (or our own earlier push) */
    } else {
      c->done = 1; r->conflicts++;                    /* server wins; delete-vs-edit: the edit wins */
      if (apply_set(r, uid, data, len, 0)) return -1;
    }
  } else {
    r->pulled++;
    if (apply_set(r, uid, data, len, 0)) return -1;
  }
  return ent_set(m, uid, href, etag);
}

/* ---- the server deleted the item tracked at index i ---- */
static int remote_delete(dav_mirror *m, dav_sync_result *r, lchange *lc, int nlc, int i) {
  lchange *c = find_lc(lc, nlc, m->v[i].uid);
  DBG("remote delete %s at %s (local change=%s)\n", m->v[i].uid, m->v[i].href, c ? (c->deleted ? "delete" : "edit") : "none");
  if (c && !c->deleted) {
    r->conflicts++;                                   /* edited here: the edit wins, push it back as new */
  } else if (c) {
    c->done = 1;                                      /* deleted on both sides */
  } else {
    r->pulled++;
    if (apply_set(r, m->v[i].uid, NULL, 0, 1)) return -1;
  }
  ent_remove(m, i);
  return 0;
}

static int listed(const dav_changes *ch, const char *href) {
  int j; for (j = 0; j < ch->n; j++) if (!ch->v[j].deleted && dav_url_equal(ch->v[j].href, href)) return 1;
  return 0;
}

static int pull(dav_mirror *m, dav_session *s, dav_sync_result *r, lchange *lc, int nlc, char **newtok, dav_err *err) {
  dav_changes ch; dav_object *ob = NULL; int nob = 0, i, j, rc, nfetch = 0;
  const char **hs = NULL;
  if ((rc = dav_changes_since(s, m->coll, m->token, &ch, err))) return rc;
  if (!(hs = malloc(sizeof *hs * ((size_t)ch.n + 1)))) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }
  for (i = 0; i < ch.n; i++) {
    int k = by_href(m, ch.v[i].href);
    if (ch.v[i].deleted) continue;
    if (k >= 0 && !strcmp(m->v[k].etag, ch.v[i].etag)) continue;   /* unchanged (or our own echo) */
    hs[nfetch++] = ch.v[i].href;
  }
  DBG("pull: %d changes (full=%d), fetching %d\n", ch.n, ch.full, nfetch);
  /* deletions first: explicit in a delta, or not listed in a complete listing */
  for (i = m->n - 1; i >= 0; i--) {
    int gone = ch.full ? !listed(&ch, m->v[i].href) : 0;
    for (j = 0; !gone && j < ch.n; j++) if (ch.v[j].deleted && dav_url_equal(ch.v[j].href, m->v[i].href)) gone = 1;
    if (gone && remote_delete(m, r, lc, nlc, i)) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }
  }
  if (nfetch && (rc = dav_fetch(s, m->kind, m->coll, hs, nfetch, &ob, &nob, err))) goto out;
  /* changed members that were gone by the time we fetched them */
  for (i = 0; i < nfetch; i++) {
    int f, found = 0, k;
    for (f = 0; f < nob && !found; f++) if (dav_url_equal(ob[f].href, hs[i])) found = 1;
    if (!found && (k = by_href(m, hs[i])) >= 0 && remote_delete(m, r, lc, nlc, k)) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }
  }
  for (j = 0; j < nob; j++) {
    dav_comp *c = dav_card_parse(ob[j].data, ob[j].len, NULL);
    const char *uid = c ? dav_object_uid(c) : NULL;
    int k = by_href(m, ob[j].href);
    if (!uid || !*uid) { r->skipped++; dav_comp_free(c); continue; }
    if (k >= 0 && strcmp(m->v[k].uid, uid) && remote_delete(m, r, lc, nlc, k)) {   /* this href now holds another UID */
      dav_comp_free(c); rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out;
    }
    rc = remote_upsert(m, r, lc, nlc, uid, ob[j].href, ob[j].etag, ob[j].data, ob[j].len);
    dav_comp_free(c);
    if (rc) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }
  }
  *newtok = dav_strdup(ch.token);
  if (!*newtok) rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
out:
  free(hs); dav_objects_free(ob, nob); dav_changes_free(&ch);
  return rc;
}

static int push(dav_mirror *m, dav_session *s, dav_sync_result *r, lchange *lc, int nlc, dav_err *err) {
  int i, rc;
  for (i = 0; i < nlc; i++) {
    lchange *c = &lc[i]; int k;
    if (c->done) continue;
    if (dav__test_fail_after_pushes >= 0 && r->pushed >= dav__test_fail_after_pushes)
      return dav_seterr(err, DAV_ENET, 0, "test: simulated failure after %d pushes", r->pushed);
    k = by_uid(m, c->uid);
    if (c->deleted) {
      if (k < 0) { c->done = 1; continue; }
      rc = dav_delete(s, m->v[k].href, m->v[k].etag, err);
      if (rc) DBG("push delete %s at %s etag %s -> %d (http %ld)\n", c->uid, m->v[k].href, m->v[k].etag, rc, err ? err->http : 0);
      if (!rc) { ent_remove(m, k); c->done = 1; r->pushed++; }
      else if (rc != DAV_ECONFLICT) return rc;           /* 412: it changed there; the next pull decides */
    } else {
      char *etag = NULL;
      if (k >= 0) {
        rc = dav_put(s, m->kind, m->v[k].href, c->data, c->len, m->v[k].etag, &etag, err);
        if (!rc) { if (ent_set(m, c->uid, m->v[k].href, etag)) { free(etag); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); } }
      } else {
        char *href = dav_member_href(m->coll, c->uid, m->kind);
        if (!href) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
        rc = dav_put(s, m->kind, href, c->data, c->len, NULL, &etag, err);
        if (!rc && ent_set(m, c->uid, href, etag)) { free(href); free(etag); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); }
        if (rc == DAV_ECONFLICT) {
          /* It's already there but we don't track it (e.g. pushed by a sync that then failed, and
           * the server's change list didn't show it again). The server is the truth: fetch it
           * and settle it like any other server change. */
          const char *one[1]; dav_object *ob = NULL; int nob = 0, frc;
          one[0] = href;
          frc = dav_fetch(s, m->kind, m->coll, one, 1, &ob, &nob, err);
          DBG("create %s found it already there: fetch -> %d, %d object(s)\n", c->uid, frc, nob);
          if (!frc && nob == 1) {
            dav_comp *cc = dav_card_parse(ob[0].data, ob[0].len, NULL);
            const char *ou = cc ? dav_object_uid(cc) : NULL;
            if (ou && !strcmp(ou, c->uid) && remote_upsert(m, r, lc, nlc, ou, ob[0].href, ob[0].etag, ob[0].data, ob[0].len)) {
              dav_comp_free(cc); dav_objects_free(ob, nob); free(href); free(etag); return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
            }
            dav_comp_free(cc);
          }
          dav_objects_free(ob, nob);
          if (frc) { free(href); free(etag); return frc; }
          rc = c->done ? 0 : DAV_ECONFLICT;           /* settled (same content or server won), or retry next pass */
          if (c->done) r->pushed--;                    /* not a push: undone by the r->pushed++ below */
        }
        free(href);
      }
      free(etag);
      if (rc) DBG("push %s %s (known=%d) -> %d (http %ld)\n", k >= 0 ? "update" : "create", c->uid, k >= 0, rc, err ? err->http : 0);
      if (!rc) { c->done = 1; r->pushed++; }
      else if (rc != DAV_ECONFLICT && rc != DAV_ENOTFOUND && !(rc == DAV_EHTTP && (err && (err->http == 409 || err->http == 403))))
        return rc;                                       /* conflicts wait for the next pull */
    }
  }
  return 0;
}

int dav_mirror_sync(dav_mirror *m, dav_session *s, const dav_item *local, int nlocal, dav_sync_result *r, dav_err *err) {
  lchange *lc; int i, j, nlc = 0, pass, rc = 0, pending;
  char *tok = NULL;
  memset(r, 0, sizeof *r);
  if (!m || !s || (nlocal && !local)) return dav_seterr(err, DAV_EARG, 0, "bad arguments");
  if (!(lc = calloc((size_t)nlocal + 1, sizeof *lc))) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  /* one change per UID: the last one given wins */
  for (i = 0; i < nlocal; i++) {
    if (!local[i].uid || !*local[i].uid || (!local[i].deleted && !local[i].data)) { free(lc); return dav_seterr(err, DAV_EARG, 0, "local change %d has no UID or data", i); }
    for (j = 0; j < nlc; j++) if (!strcmp(lc[j].uid, local[i].uid)) break;
    lc[j].uid = local[i].uid; lc[j].data = local[i].data; lc[j].len = local[i].data ? (local[i].len ? local[i].len : strlen(local[i].data)) : 0;
    lc[j].deleted = local[i].deleted; lc[j].done = 0;
    if (j == nlc) nlc++;
  }
  /* Pull then push, until every local change is written or resolved. A push refused because
   * the server changed meanwhile is settled by the next pass's pull. */
  for (pass = 0; pass < MAX_PASSES; pass++) {
    if ((rc = pull(m, s, r, lc, nlc, &tok, err))) break;
    free(m->token); m->token = tok; tok = NULL;
    if ((rc = push(m, s, r, lc, nlc, err))) break;
    for (pending = 0, i = 0; i < nlc; i++) if (!lc[i].done) pending++;
    if (!pending) break;
    DBG("pass %d: %d local changes still pending, token %s\n", pass + 1, pending, m->token);
  }
  if (!rc && pass == MAX_PASSES) rc = dav_seterr(err, DAV_ECONFLICT, 0, "changes kept conflicting; try again");
  free(lc);
  if (!rc) rc = save(m, err);
  if (rc) {
    /* Nothing is consumed: reload the last saved state so this mirror stays consistent. */
    dav_mirror *fresh = dav_mirror_open(m->path, m->coll, m->kind, NULL);
    dav_sync_result_free(r);
    if (fresh) {
      int k; for (k = 0; k < m->n; k++) ent_free(&m->v[k]);
      free(m->v); free(m->token);
      m->v = fresh->v; m->n = fresh->n; m->cap = fresh->cap; m->token = fresh->token;
      fresh->v = NULL; fresh->n = 0; fresh->token = NULL; dav_mirror_close(fresh);
    }
    return rc;
  }
  return 0;
}
