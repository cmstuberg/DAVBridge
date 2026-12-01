/* livetest: libppcdav step 2 against a real account, inside a temporary collection only.
 *   livetest -c account.conf caldav|carddav
 * Creates "ppcdav-test-<pid>", runs create / conflict / change-list / fetch / update / delete,
 * then removes the collection. Never touches any other calendar or address book. */
#include "ppcdav.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char url[512], user[256], pass[256];
static int fails, checks;
#define CHECK(c, what) do { checks++; if (!(c)) { fails++; printf("  FAIL %s (line %d)%s%s\n", what, __LINE__, e.msg[0] ? ": " : "", e.msg); } else printf("  ok   %s\n", what); e.msg[0] = 0; } while (0)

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

static char *item(dav_kind k, const char *uid, const char *summary) {
  char *b = malloc(1024);
  if (k == DAV_CALDAV)
    snprintf(b, 1024, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//ppc//libppcdav livetest//EN\r\nBEGIN:VEVENT\r\nUID:%s\r\n"
             "DTSTAMP:20261130T200000Z\r\nDTSTART:20261210T170000Z\r\nDTEND:20261210T180000Z\r\nSUMMARY:%s\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n", uid, summary);
  else
    snprintf(b, 1024, "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//ppc//libppcdav livetest//EN\r\nUID:%s\r\nFN:%s\r\nN:%s;Test;;;\r\nEND:VCARD\r\n", uid, summary, summary);
  return b;
}
static int find(const dav_changes *c, const char *href, int deleted) {
  int i; for (i = 0; i < c->n; i++) if (dav_url_equal(c->v[i].href, href) && c->v[i].deleted == deleted) return 1;
  return 0;
}

int main(int argc, char **argv) {
  const char *conf = NULL; int c, i; dav_kind k; dav_err e; dav_session *s;
  char coll[1024], uid[3][64], *href[3], *etag[3], *et2 = NULL, *stale;
  dav_changes ch; dav_object *ob; int nob;
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (!conf || optind >= argc) { fprintf(stderr, "usage: livetest -c account.conf caldav|carddav\n"); return 2; }
  k = !strcmp(argv[optind], "carddav") ? DAV_CARDDAV : DAV_CALDAV;
  readconf(conf); if (!url[0]) snprintf(url, sizeof url, "https://caldav.icloud.com");
  memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
  if (!s) { printf("FAIL session: %s\n", e.msg); return 1; }
  printf("livetest %s [%s]\n", k == DAV_CALDAV ? "caldav" : "carddav", PPC_SLICE);
  CHECK(dav_discover(s, k, &e) == 0, "discover");
  if (fails) return 1;
  snprintf(coll, sizeof coll, "%sppcdav-test-%d/", dav_home(s, k), (int)getpid());
  CHECK(dav_make_collection(s, k, coll, "ppcdav test", &e) == 0, "make temporary collection");
  if (fails) return 1;

  CHECK(dav_changes_since(s, coll, NULL, &ch, &e) == 0 && ch.full && ch.n == 0, "first change list: complete and empty");
  { char *t0 = strdup(ch.token ? ch.token : ""); dav_changes_free(&ch);
    for (i = 0; i < 3; i++) {
      char *d; snprintf(uid[i], sizeof uid[i], "ppcdav-%d-%d@test", (int)getpid(), i);
      href[i] = dav_member_href(coll, uid[i], k); d = item(k, uid[i], "Item");
      CHECK(dav_put(s, k, href[i], d, strlen(d), NULL, &etag[i], &e) == 0 && etag[i] && *etag[i], "create item");
      free(d);
    }
    { char *d = item(k, uid[0], "Again"); char *x = NULL;
      CHECK(dav_put(s, k, href[0], d, strlen(d), NULL, &x, &e) == DAV_ECONFLICT, "create over an existing item -> conflict");
      free(d); free(x); }
    CHECK(dav_changes_since(s, coll, t0, &ch, &e) == 0 && (*t0 ? !ch.full : 1) && ch.n == 3 &&
          find(&ch, href[0], 0) && find(&ch, href[1], 0) && find(&ch, href[2], 0), "change list since the first: 3 new");
    printf("       (token %s, %d changes, full=%d)\n", ch.token[0] ? "kept" : "none", ch.n, ch.full);
    free(t0);
  }
  { const char *const hs[3] = { href[0], href[1], href[2] };
    CHECK(dav_fetch(s, k, coll, hs, 3, &ob, &nob, &e) == 0 && nob == 3, "fetch 3 in one multiget");
    for (i = 0; i < nob; i++) {
      int j, ok = 0;
      for (j = 0; j < 3; j++) if (dav_url_equal(ob[i].href, href[j]) && strstr(ob[i].data, uid[j]) && !strcmp(ob[i].etag, etag[j])) ok = 1;
      if (!ok) printf("       got %s etag %s\n", ob[i].href, ob[i].etag);
      CHECK(ok, "fetched data and etag match what was written");
    }
    dav_objects_free(ob, nob); }

  { char *t1; char *d = item(k, uid[0], "Changed");
    CHECK(dav_changes_since(s, coll, NULL, &ch, &e) == 0, "fresh token"); t1 = strdup(ch.token); dav_changes_free(&ch);
    CHECK(dav_put(s, k, href[0], d, strlen(d), etag[0], &et2, &e) == 0 && et2 && strcmp(et2, etag[0]), "update with the right etag");
    CHECK(dav_put(s, k, href[0], d, strlen(d), etag[0], NULL, &e) == DAV_ECONFLICT, "update with a stale etag -> conflict");
    free(d);
    stale = etag[1];
    { char *d2 = item(k, uid[1], "Moved on"); char *e1 = NULL;
      CHECK(dav_put(s, k, href[1], d2, strlen(d2), etag[1], &e1, &e) == 0, "second client edits item 2"); free(d2);
      CHECK(dav_delete(s, href[1], stale, &e) == DAV_ECONFLICT, "delete with a stale etag -> conflict");
      CHECK(dav_delete(s, href[1], e1, &e) == 0, "delete with the right etag"); free(e1); }
    CHECK(dav_delete(s, href[1], NULL, &e) == 0, "delete again: already gone is fine");
    CHECK(dav_changes_since(s, coll, t1, &ch, &e) == 0, "change list after edits");
    for (i = 0; i < ch.n; i++) printf("       change: %s%s\n", strrchr(ch.v[i].href, '/'), ch.v[i].deleted ? " (deleted)" : "");
    if (*t1) CHECK(!ch.full && find(&ch, href[0], 0) && find(&ch, href[1], 1) && !find(&ch, href[2], 0), "delta: item 1 changed, item 2 deleted, item 3 untouched");
    else CHECK(ch.full && ch.n == 2, "no tokens: complete listing of 2");
    dav_changes_free(&ch); free(t1);
  }
  if (dav_changes_since(s, coll, "http://example.invalid/forgotten-token", &ch, &e) == 0) printf("       (forgotten token: %d changes, full=%d)\n", ch.n, ch.full), dav_changes_free(&ch);
  CHECK(dav_changes_since(s, coll, "http://example.invalid/forgotten-token", &ch, &e) == 0 && ch.full && ch.n == 2 &&
        find(&ch, href[0], 0) && find(&ch, href[2], 0), "forgotten token -> complete listing of the 2 left");
  dav_changes_free(&ch);

  CHECK(dav_remove_collection(s, coll, &e) == 0, "remove temporary collection");
  { dav_collection *v; int n, gone = 1;
    CHECK(dav_list_collections(s, k, &v, &n, &e) == 0, "list collections");
    for (i = 0; i < n; i++) if (dav_url_equal(v[i].href, coll)) gone = 0;
    dav_collections_free(v, n);
    CHECK(gone, "temporary collection no longer listed"); }
  for (i = 0; i < 3; i++) { free(href[i]); free(etag[i]); } free(et2);
  dav_session_free(s);
  printf("livetest: %d checks, %d failed\n", checks, fails);
  return fails != 0;
}
