/* maptool: the ABMap round trip on a real account, read-only.
 *   maptool -c account.conf
 * Fetches every contact, maps it into an unsaved Address Book person and back, and checks
 * the card comes back the same. Prints counts, timings and property NAMES only (never
 * values); nothing is written to the server or to any address book. */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#import "ABMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/time.h>

static char url[512], user[256], pass[256];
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
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }

/* names of properties whose lines differ (no values) */
static void diff_names(NSCountedSet *hist, const char *a, size_t an, const char *b, size_t bn) {
  dav_comp *ca = dav_card_parse(a, an, NULL), *cb = dav_card_parse(b, bn, NULL); int i, j, pass2;
  for (pass2 = 0; pass2 < 2; pass2++) {
    dav_comp *x = pass2 ? cb : ca, *y = pass2 ? ca : cb;
    for (i = 0; x && y && i < x->nprops; i++) {
      int found = 0;
      for (j = 0; j < y->nprops && !found; j++)
        if (x->props[i].name && y->props[j].name && !strcasecmp(x->props[i].name, y->props[j].name) &&
            x->props[i].value && y->props[j].value && !strcmp(x->props[i].value, y->props[j].value)) found = 1;
      if (!found && x->props[i].name)
        [hist addObject:[NSString stringWithFormat:@"%s %s", pass2 ? "added" : "lost", x->props[i].name]];
    }
  }
  dav_comp_free(ca); dav_comp_free(cb);
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL; int c, i, total = 0, same = 0, stable = 0, rc = 0, ncol;
  dav_err e; dav_session *s; dav_collection *cols; NSCountedSet *hist = [NSCountedSet set];
  double tmap = 0, tfp = 0;
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (!conf) { fprintf(stderr, "usage: maptool -c account.conf\n"); return 2; }
  readconf(conf);
  if (!url[0]) snprintf(url, sizeof url, "https://contacts.icloud.com");
  memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  memset(pass, 0, sizeof pass);
  if (!s || dav_discover(s, DAV_CARDDAV, &e) || dav_list_collections(s, DAV_CARDDAV, &cols, &ncol, &e)) {
    printf("FAIL %s\n", e.msg); return 1;
  }
  for (i = 0; i < ncol; i++) {
    dav_changes ch; dav_object *ob; int nob, j; const char **hs; int ctot = 0;
    if (dav_changes_since(s, cols[i].href, NULL, &ch, &e)) { printf("address book %d: list FAIL %s\n", i, e.msg); rc = 1; continue; }
    hs = malloc(sizeof *hs * (size_t)(ch.n + 1));
    for (j = 0; j < ch.n; j++) hs[j] = ch.v[j].href;
    if (dav_fetch(s, DAV_CARDDAV, cols[i].href, hs, ch.n, &ob, &nob, &e)) { printf("address book %d: fetch FAIL %s\n", i, e.msg); rc = 1; }
    else {
      for (j = 0; j < nob; j++) {
        NSAutoreleasePool *ip = [[NSAutoreleasePool alloc] init];
        dav_comp *card = dav_card_parse(ob[j].data, ob[j].len, NULL); ABPerson *p, *p2; char *out; size_t on; double t0;
        if (!card) { [hist addObject:@"unparsable"]; [ip release]; continue; }
        total++; ctot++;
        t0 = now();
        p = [[ABPerson alloc] init];
        ABMapApplyCard(card, p);
        out = ABMapWriteCard(p, card, NULL, &on);
        tmap += now() - t0;
        if (out && dav_card_same(ob[j].data, ob[j].len, out, on) == 1) same++;
        else if (out) {
          diff_names(hist, ob[j].data, ob[j].len, out, on);
          if (getenv("MAPTOOL_SHOW") && strstr(ob[j].data, getenv("MAPTOOL_SHOW")))   /* test data only */
            printf("---- server\n%s---- after the round trip\n%s----\n", ob[j].data, out);
        }
        { double t1 = now(); ABMapFingerprint(p); tfp += now() - t1; }
        if (out) {
          dav_comp *c2 = dav_card_parse(out, on, NULL);
          p2 = [[ABPerson alloc] init]; ABMapApplyCard(c2, p2);
          if ([ABMapFingerprint(p2) isEqualToString:ABMapFingerprint(p)]) stable++;
          [p2 release]; dav_comp_free(c2);
        }
        free(out); [p release]; dav_comp_free(card);
        [ip release];
      }
      dav_objects_free(ob, nob);
    }
    printf("address book %d: %d contacts\n", i, ctot);
    free(hs); dav_changes_free(&ch);
  }
  printf("%d contacts: %d same after the round trip, %d read back the same; mapping %.1f ms, fingerprint %.2f ms per contact\n",
         total, same, stable, total ? tmap * 1000 / total : 0.0, total ? tfp * 1000 / total : 0.0);
  { NSEnumerator *en = [hist objectEnumerator]; NSString *k;
    while ((k = [en nextObject])) printf("  %3u x %s\n", [hist countForObject:k], [k UTF8String]); }
  dav_collections_free(cols, ncol);
  dav_session_free(s);
  [pool release];
  return rc || same != total || stable != total;
}
