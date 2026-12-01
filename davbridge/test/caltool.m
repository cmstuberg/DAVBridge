/* caltool: the ICMap round trip on a real account, read-only.
 *   caltool -c account.conf
 * Fetches every event and to-do of every calendar, maps it into Sync Services records (in
 * memory) and back, and checks the object comes back the same, and that a from-scratch write
 * reads back as the same records. Prints counts, timings and property NAMES only (never
 * values); nothing is written to the server or to any calendar store. */
#import <Foundation/Foundation.h>
#import "ICMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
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

/* the record keys that differ between two record sets (no values) */
static void diff_keys(NSCountedSet *hist, NSDictionary *a, NSDictionary *b) {
  NSEnumerator *en = [a keyEnumerator]; NSString *rid;
  if ([a count] != [b count]) [hist addObject:@"records: count differs"];
  while ((rid = [en nextObject])) {
    NSDictionary *x = [a objectForKey:rid], *y = [b objectForKey:rid]; NSMutableSet *keys; NSEnumerator *ke; NSString *k;
    if (!y) { [hist addObject:[NSString stringWithFormat:@"records: %@ missing", [[x objectForKey:IC_ENTITY] pathExtension]]]; continue; }
    keys = [NSMutableSet setWithArray:[x allKeys]]; [keys addObjectsFromArray:[y allKeys]];
    ke = [keys objectEnumerator];
    while ((k = [ke nextObject])) {
      NSDictionary *x1 = [NSDictionary dictionaryWithObjectsAndKeys:[x objectForKey:IC_ENTITY], IC_ENTITY, [x objectForKey:k], k, nil];
      NSDictionary *y1 = [NSDictionary dictionaryWithObjectsAndKeys:[x objectForKey:IC_ENTITY], IC_ENTITY, [y objectForKey:k], k, nil];
      if ([x objectForKey:k] && ![y objectForKey:k]) y1 = [NSDictionary dictionaryWithObject:[x objectForKey:IC_ENTITY] forKey:IC_ENTITY];
      if (!ICMapSameRecord(x1, y1)) [hist addObject:[NSString stringWithFormat:@"records: %@.%@", [[x objectForKey:IC_ENTITY] pathExtension], k]];
    }
  }
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL; int c, i, total = 0, same = 0, stable = 0, fresh = 0, skipped = 0, rc = 0, ncol, recs = 0, rep = 0, dets = 0, todos = 0;
  dav_err e; dav_session *s; dav_collection *cols; NSCountedSet *hist = [NSCountedSet set]; double tmap = 0;
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (!conf) { fprintf(stderr, "usage: caltool -c account.conf\n"); return 2; }
  readconf(conf);
  if (!url[0]) snprintf(url, sizeof url, "https://caldav.icloud.com");
  memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  memset(pass, 0, sizeof pass);
  if (!s || dav_discover(s, DAV_CALDAV, &e) || dav_list_collections(s, DAV_CALDAV, &cols, &ncol, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  for (i = 0; i < ncol; i++) {
    dav_changes ch; dav_object *ob; int nob, j; const char **hs; int ctot = 0;
    if (dav_changes_since(s, cols[i].href, NULL, &ch, &e)) { printf("calendar %d: list FAIL %s\n", i, e.msg); rc = 1; continue; }
    hs = malloc(sizeof *hs * (size_t)(ch.n + 1));
    for (j = 0; j < ch.n; j++) hs[j] = ch.v[j].href;
    if (ch.n && dav_fetch(s, DAV_CALDAV, cols[i].href, hs, ch.n, &ob, &nob, &e)) { printf("calendar %d: fetch FAIL %s\n", i, e.msg); rc = 1; }
    else {
      if (!ch.n) { ob = NULL; nob = 0; }
      for (j = 0; j < nob; j++) {
        NSAutoreleasePool *ip = [[NSAutoreleasePool alloc] init];
        dav_comp *cal = dav_card_parse(ob[j].data, ob[j].len, NULL), *c2; NSDictionary *r, *r2; char *out; size_t on; double t0; const char *uid;
        if (!cal) { [hist addObject:@"unparsable"]; [ip release]; continue; }
        uid = dav_object_uid(cal);
        t0 = now();
        r = ICMapRecords(cal, @"cal", @"p", nil);
        if (!r) { skipped++; [hist addObject:@"no main item (skipped: only changed occurrences, or a VJOURNAL)"]; dav_comp_free(cal); [ip release]; continue; }
        total++; ctot++; recs += (int)[r count];
        { NSDictionary *m = [r objectForKey:ICMapMainId(r)];
          if ([m objectForKey:@"recurrences"]) rep++;
          if ([[m objectForKey:@"detached events"] count] || [[m objectForKey:@"detached tasks"] count]) dets++;
          if ([[m objectForKey:IC_ENTITY] isEqualToString:IC_TASK]) todos++; }
        out = ICMapWrite(r, cal, uid, &on);
        tmap += now() - t0;
        if (out && dav_card_same(ob[j].data, ob[j].len, out, on) == 1 && ![ICMapLastChanges() count]) same++;
        else { NSArray *ch2 = ICMapLastChanges(); unsigned q; for (q = 0; q < [ch2 count]; q++) [hist addObject:[NSString stringWithFormat:@"unchanged write changed %@", [ch2 objectAtIndex:q]]];
               if (![ch2 count]) [hist addObject:@"unchanged write differs (no change listed)"]; }
        c2 = out ? dav_card_parse(out, on, NULL) : NULL;
        r2 = c2 ? ICMapRecords(c2, @"cal", @"p", r) : nil;
        if (r2) { NSCountedSet *h = [NSCountedSet set]; diff_keys(h, r, r2); if (![h count]) stable++; }
        free(out); if (c2) dav_comp_free(c2);
        out = ICMapWrite(r, NULL, uid, &on);                 /* as if new from iCal */
        c2 = out ? dav_card_parse(out, on, NULL) : NULL;
        r2 = c2 ? ICMapRecords(c2, @"cal", @"p", r) : nil;
        if (r2) { NSCountedSet *h = [NSCountedSet set]; diff_keys(h, r, r2); if (![h count]) fresh++; else { NSEnumerator *en = [h objectEnumerator]; NSString *k; while ((k = [en nextObject])) [hist addObject:[@"from scratch, " stringByAppendingString:k]]; } }
        else [hist addObject:@"from scratch: doesn't read back"];
        free(out); if (c2) dav_comp_free(c2);
        dav_comp_free(cal);
        [ip release];
      }
      if (ch.n) dav_objects_free(ob, nob);
    }
    printf("calendar %d: %d items%s\n", i, ctot, cols[i].read_only ? " (read-only)" : "");
    free(hs); dav_changes_free(&ch);
  }
  printf("%d items (%d repeating, %d with changed occurrences, %d to-dos; %d records): %d same after the round trip, "
         "%d read back the same, %d same from scratch; %d skipped; %.1f ms per item\n",
         total, rep, dets, todos, recs, same, stable, fresh, skipped, total ? tmap * 1000 / total : 0.0);
  { NSEnumerator *en = [hist objectEnumerator]; NSString *k;
    while ((k = [en nextObject])) printf("  %3u x %s\n", [hist countForObject:k], [k UTF8String]); }
  dav_collections_free(cols, ncol);
  dav_session_free(s);
  [pool release];
  return rc || same != total || stable != total;
}
