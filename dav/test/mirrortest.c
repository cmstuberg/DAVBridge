/* mirrortest: the data-safety test for dav_mirror (goal: no lost or duplicated items after
 * 1,000 random edits on both sides). Runs in a temporary collection only.
 *
 *   mirrortest -c account.conf [-n edits] [-s seed] [-p pool] caldav|carddav
 *
 * "Mac": a local store synced through dav_mirror, with some syncs made to fail part-way.
 * "Phone": a second client writing straight to the server.
 * Both add, edit and delete at random; every write carries a new version number. At the end
 * the Mac syncs until quiet, and the test checks local == server, no duplicate UIDs, and the
 * conflict rules: an item whose last change was an edit exists; one whose last change was a
 * delete is gone unless the other side made an edit the deleting side hadn't seen. */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

extern int dav__test_fail_after_pushes;

#define MAXU 4000
#define MAXOPS 64
static char url[512], user[256], pass[256];
static dav_kind K; static char coll[1024];
static unsigned long rng;
static unsigned rnd(unsigned n) { rng = rng * 1103515245UL + 12345UL; return (unsigned)((rng >> 8) % n); }

typedef struct { long seq; char side; char del; int ver; } op;
typedef struct {
  char uid[64];
  op ops[MAXOPS]; int nops;
  int versions[MAXOPS]; int nver;
  int local;                    /* in the Mac's store */
  char *ldata;                  /* the Mac's copy */
  int pend, pdel;               /* the Mac's pending change */
} uitem;
static uitem U[MAXU]; static int nU;
static long seq;                /* global time */
static long syncs[100000]; static int nsyncs;   /* seq of each successful Mac sync */
static int fails, conflicts, failed_syncs, phone_412;

static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  if (!fp) { perror(f); exit(2); }
  while (fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v);
    else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  fclose(fp);
}
static char *make(const char *uid, int ver) {
  char *b = malloc(1024);
  if (K == DAV_CALDAV)
    snprintf(b, 1024, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//ppc//mirrortest//EN\r\nBEGIN:VEVENT\r\nUID:%s\r\nDTSTAMP:20261130T200000Z\r\n"
             "DTSTART:20261215T%02d0000Z\r\nDTEND:20261215T%02d3000Z\r\nSUMMARY:v%d\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n", uid, ver % 23, ver % 23, ver);
  else
    snprintf(b, 1024, "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//ppc//mirrortest//EN\r\nUID:%s\r\nFN:v%d\r\nN:v%d;Test;;;\r\nEND:VCARD\r\n", uid, ver, ver);
  return b;
}
static int version_of(const char *data, size_t len) {
  dav_comp *c = dav_card_parse(data, len, NULL); const dav_prop *p = NULL; int v = -1;
  if (c) { dav_comp *ev = K == DAV_CALDAV ? dav_comp_kid(c, "VEVENT", 0) : c; p = ev ? dav_comp_prop(ev, K == DAV_CALDAV ? "SUMMARY" : "FN") : NULL; }
  if (p && p->value[0] == 'v') v = atoi(p->value + 1);
  dav_comp_free(c); return v;
}
static uitem *find_u(const char *uid) { int i; for (i = 0; i < nU; i++) if (!strcmp(U[i].uid, uid)) return &U[i]; return NULL; }
static void record(uitem *u, char side, int del, int ver) {
  if (u->nops < MAXOPS) { u->ops[u->nops].seq = seq; u->ops[u->nops].side = side; u->ops[u->nops].del = (char)del; u->ops[u->nops].ver = ver; u->nops++; }
  if (!del && u->nver < MAXOPS) u->versions[u->nver++] = ver;
}
static long sync_before(long t) { int i; long b = 0; for (i = 0; i < nsyncs; i++) if (syncs[i] < t) b = syncs[i]; return b; }

/* phone: what's on the server now (uid from our deterministic file names) */
typedef struct { char *href, *etag; char uid[64]; } pitem;
static int phone_list(dav_session *s, pitem **out) {
  dav_changes ch; dav_err e; int i, n = 0; pitem *v;
  if (dav_changes_since(s, coll, NULL, &ch, &e)) { printf("phone list FAIL: %s\n", e.msg); exit(1); }
  v = calloc((size_t)ch.n + 1, sizeof *v);
  for (i = 0; i < ch.n; i++) {
    const char *f = strrchr(ch.v[i].href, '/'); char *dot; size_t j, k = 0;
    if (!f) continue; f++;
    for (j = 0; f[j] && k < sizeof v[n].uid - 1; j++) {
      if (f[j] == '%' && f[j+1] && f[j+2]) { char h[3] = { f[j+1], f[j+2], 0 }; v[n].uid[k++] = (char)strtol(h, NULL, 16); j += 2; }
      else v[n].uid[k++] = f[j];
    }
    v[n].uid[k] = 0; if ((dot = strrchr(v[n].uid, '.'))) *dot = 0;
    v[n].href = strdup(ch.v[i].href); v[n].etag = strdup(ch.v[i].etag); n++;
  }
  dav_changes_free(&ch); *out = v; return n;
}
static void plist_free(pitem *v, int n) { int i; for (i = 0; i < n; i++) { free(v[i].href); free(v[i].etag); } free(v); }

static int ver_counter;
static void phone_op(dav_session *s, int pool) {
  pitem *v; int n = phone_list(s, &v), r = (int)rnd(100); dav_err e; char *d;
  if (n == 0 || (r < 25 && n < pool)) {                       /* add */
    uitem *u = &U[nU++]; char *h;
    snprintf(u->uid, sizeof u->uid, "mt-%d-%d@ppc", (int)getpid(), nU);
    d = make(u->uid, ++ver_counter); h = dav_member_href(coll, u->uid, K);
    if (dav_put(s, K, h, d, strlen(d), NULL, NULL, &e) == 0) { seq++; record(u, 'P', 0, ver_counter); }
    else { printf("phone add FAIL: %s\n", e.msg); fails++; }
    free(h); free(d);
  } else {
    pitem *p = &v[rnd((unsigned)n)]; uitem *u = find_u(p->uid); int rc;
    if (!u) { printf("phone sees unknown uid %s\n", p->uid); fails++; plist_free(v, n); return; }
    if (r < 75) {                                               /* edit */
      d = make(u->uid, ++ver_counter);
      rc = dav_put(s, K, p->href, d, strlen(d), p->etag, NULL, &e); free(d);
      if (!rc) { seq++; record(u, 'P', 0, ver_counter); } else if (rc == DAV_ECONFLICT) phone_412++; else { printf("phone edit FAIL: %s\n", e.msg); fails++; }
    } else {                                                    /* delete */
      rc = dav_delete(s, p->href, p->etag, &e);
      if (!rc) { seq++; record(u, 'P', 1, 0); } else if (rc == DAV_ECONFLICT) phone_412++; else { printf("phone delete FAIL: %s\n", e.msg); fails++; }
    }
  }
  plist_free(v, n);
}

static void mac_op(int pool) {
  int nl = 0, i, r = (int)rnd(100); uitem *loc[MAXU];
  for (i = 0; i < nU; i++) if (U[i].local) loc[nl++] = &U[i];
  if (nl == 0 || (r < 25 && nl < pool)) {
    uitem *u = &U[nU++];
    snprintf(u->uid, sizeof u->uid, "mt-%d-%d@ppc", (int)getpid(), nU);
    u->local = 1; u->ldata = make(u->uid, ++ver_counter); u->pend = 1; u->pdel = 0;
    seq++; record(u, 'M', 0, ver_counter);
  } else {
    uitem *u = loc[rnd((unsigned)nl)];
    if (r < 75) { free(u->ldata); u->ldata = make(u->uid, ++ver_counter); u->pend = 1; u->pdel = 0; seq++; record(u, 'M', 0, ver_counter); }
    else { free(u->ldata); u->ldata = NULL; u->local = 0; u->pend = 1; u->pdel = 1; seq++; record(u, 'M', 1, 0); }
  }
}

static int mac_sync(dav_mirror *m, dav_session *s, int inject) {
  dav_item it[MAXU]; int n = 0, i, rc; dav_sync_result res; dav_err e;
  for (i = 0; i < nU; i++) if (U[i].pend) {
    it[n].uid = U[i].uid; it[n].deleted = U[i].pdel; it[n].data = U[i].pdel ? NULL : U[i].ldata; it[n].len = U[i].pdel ? 0 : strlen(U[i].ldata); n++;
  }
  dav__test_fail_after_pushes = inject && n ? (int)rnd((unsigned)n) : -1;
  rc = dav_mirror_sync(m, s, it, n, &res, &e);
  dav__test_fail_after_pushes = -1;
  if (rc) {
    if (inject && strstr(e.msg, "simulated")) { failed_syncs++; return 1; }
    printf("mac sync FAIL: %s (%s)\n", e.msg, dav_strerror(rc)); fails++; return 1;
  }
  for (i = 0; i < nU; i++) U[i].pend = 0;                     /* consumed */
  for (i = 0; i < res.napply; i++) {
    uitem *u = find_u(res.apply[i].uid);
    if (!u) { printf("sync returned unknown uid %s\n", res.apply[i].uid); fails++; continue; }
    free(u->ldata); u->ldata = NULL;
    if (res.apply[i].deleted) u->local = 0;
    else { u->local = 1; u->ldata = strdup(res.apply[i].data); }
  }
  conflicts += res.conflicts;
  if (res.skipped) { printf("sync skipped %d objects\n", res.skipped); fails++; }
  seq++; syncs[nsyncs++] = seq;
  dav_sync_result_free(&res);
  return 0;
}

int main(int argc, char **argv) {
  const char *conf = NULL; int c, edits = 1000, pool = 30, i, done, quiet; long seed = (long)time(NULL);
  dav_err e; dav_session *mac, *phone; dav_mirror *m; char state[256];
  while ((c = getopt(argc, argv, "c:n:s:p:")) != -1) switch (c) {
    case 'c': conf = optarg; break; case 'n': edits = atoi(optarg); break;
    case 's': seed = atol(optarg); break; case 'p': pool = atoi(optarg); break;
  }
  if (!conf || optind >= argc) { fprintf(stderr, "usage: mirrortest -c account.conf [-n edits] [-s seed] [-p pool] caldav|carddav\n"); return 2; }
  K = !strcmp(argv[optind], "carddav") ? DAV_CARDDAV : DAV_CALDAV;
  rng = (unsigned long)seed;
  readconf(conf); if (!url[0]) snprintf(url, sizeof url, "https://caldav.icloud.com");
  mac = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  phone = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  memset(pass, 0, sizeof pass);
  if (!mac || !phone || dav_discover(mac, K, &e) || dav_discover(phone, K, &e)) { printf("FAIL setup: %s\n", e.msg); return 1; }
  snprintf(coll, sizeof coll, "%sppcdav-mirrortest-%d/", dav_home(mac, K), (int)getpid());
  if (dav_make_collection(mac, K, coll, "ppcdav mirror test", &e)) { printf("FAIL make collection: %s\n", e.msg); return 1; }
  snprintf(state, sizeof state, "/tmp/ppcdav-mirrortest-%d.state", (int)getpid());
  printf("mirrortest %s [%s]: %d edits, pool %d, seed %ld\n", K == DAV_CALDAV ? "caldav" : "carddav", PPC_SLICE, edits, pool, seed);
  if (!(m = dav_mirror_open(state, coll, K, &e))) { printf("FAIL open: %s\n", e.msg); return 1; }

  for (done = 0; done < edits && fails == 0; done++) {
    if (rnd(2)) mac_op(pool); else phone_op(phone, pool);
    if (rnd(10) == 0) mac_sync(m, mac, rnd(5) == 0);       /* ~1 in 10 ops syncs; 1 in 5 syncs fails part-way */
    if (done % 100 == 99) { printf("  %d edits, %d syncs (%d made to fail), %d conflicts\n", done + 1, nsyncs, failed_syncs, conflicts); fflush(stdout); }
  }
  /* settle: sync until a sync brings nothing and sends nothing */
  for (quiet = 0, i = 0; i < 10 && quiet < 2; i++) {
    int pend = 0, j; for (j = 0; j < nU; j++) pend += U[j].pend;
    if (mac_sync(m, mac, 0)) break;
    quiet = pend == 0 ? quiet + 1 : 0;
  }

  /* checks */
  { dav_changes ch; dav_object *ob = NULL; int nob = 0, j; const char **hs; int lost = 0, zombie = 0, dup = 0, mismatch = 0, badver = 0, extra = 0;
    if (dav_changes_since(phone, coll, NULL, &ch, &e)) { printf("FAIL final list: %s\n", e.msg); return 1; }
    hs = malloc(sizeof *hs * ((size_t)ch.n + 1));
    for (j = 0; j < ch.n; j++) hs[j] = ch.v[j].href;
    if (ch.n && dav_fetch(phone, K, coll, hs, ch.n, &ob, &nob, &e)) { printf("FAIL final fetch: %s\n", e.msg); return 1; }
    for (i = 0; i < nU; i++) {
      uitem *u = &U[i]; int on = 0, k, ver = -1; op *last = u->nops ? &u->ops[u->nops - 1] : NULL; int expect;
      for (k = 0; k < nob; k++) {
        dav_comp *cc = dav_card_parse(ob[k].data, ob[k].len, NULL);
        if (cc && dav_object_uid(cc) && !strcmp(dav_object_uid(cc), u->uid)) { on++; ver = version_of(ob[k].data, ob[k].len); if (u->local && dav_card_same(ob[k].data, ob[k].len, u->ldata, strlen(u->ldata)) != 1) mismatch++; }
        dav_comp_free(cc);
      }
      if (on > 1) dup++;
      if ((on > 0) != (u->local != 0)) { mismatch++; printf("  %s: server %d, mac %d\n", u->uid, on, u->local); }
      if (!last) continue;
      if (!last->del) expect = 1;
      else {
        /* deleted last: gone, unless the other side's own latest action on it is an edit made
         * after the deleting side's last successful sync before the delete (it hadn't seen it) */
        long sb = sync_before(last->seq); op *olast = NULL; expect = 0;
        for (k = 0; k < u->nops; k++) if (u->ops[k].side != last->side) olast = &u->ops[k];
        if (olast && !olast->del && olast->seq > sb) expect = 1;
      }
      if (expect && !on) { lost++; printf("  LOST %s (last op %c%s at %ld)\n", u->uid, last->side, last->del ? " delete" : " edit", last->seq); }
      if (!expect && on) { zombie++; printf("  NOT DELETED %s (deleted by %c at %ld)\n", u->uid, last->side, last->seq); }
      if (on) { int okv = 0; for (k = 0; k < u->nver; k++) if (u->versions[k] == ver) okv = 1; if (!okv) { badver++; printf("  %s has v%d, never written\n", u->uid, ver); } }
    }
    for (j = 0; j < nob; j++) { dav_comp *cc = dav_card_parse(ob[j].data, ob[j].len, NULL); if (!cc || !dav_object_uid(cc) || !find_u(dav_object_uid(cc))) extra++; dav_comp_free(cc); }
    printf("result: %d items, %d on server, %d syncs (%d made to fail), %d conflicts, %d phone 412s\n", nU, nob, nsyncs, failed_syncs, conflicts, phone_412);
    printf("        lost %d, not deleted %d, duplicate UIDs %d, Mac/server mismatch %d, unknown versions %d, strays %d\n", lost, zombie, dup, mismatch, badver, extra);
    fails += lost + zombie + dup + mismatch + badver + extra;
    dav_objects_free(ob, nob); free(hs); dav_changes_free(&ch);
  }
  if (dav_remove_collection(mac, coll, &e)) { printf("remove collection FAIL: %s\n", e.msg); fails++; }
  unlink(state);
  dav_mirror_close(m); dav_session_free(mac); dav_session_free(phone);
  printf("mirrortest: %s\n", fails ? "FAIL" : "PASS");
  return fails != 0;
}
