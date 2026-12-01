/* calfuzz: the data-safety test for calendars (board e55 goal: no lost or duplicated events after
 * 1,000 random edits on both sides).
 *   calfuzz -c account.conf [-n 1000] [-s seed]
 * Mac side: a CalStore and a stand-in iCal (a second Sync Services client) editing the calendar
 * the way iCal would. Phone side: direct edits on a temporary server calendar. Every ~13 edits a
 * sync, ~15% made to fail part-way (libppcdav's test hook). After each good sync both sides are
 * compared with a model of the conflict rules:
 *   both edited -> the server's version; edited vs deleted -> the edit; both deleted -> gone.
 * Test users only (claude/test); everything it made is removed at the end. */
#import <Foundation/Foundation.h>
#import <SyncServices/SyncServices.h>
#import "CalStore.h"
#import "ICMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pwd.h>

extern int dav__test_fail_after_pushes;
static char url[512], user[256], pass[256];
static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  while (fp && fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v); else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  if (fp) fclose(fp);
}
static void quiet(void *c, const char *l) { (void)c; if (getenv("CALFUZZ_LOG")) printf("  | %s\n", l); }

/* ---- the stand-in iCal ---- */
static NSString *FAKE;                             /* per run: a crashed run's client is never reused */
#define CLIENTS_FILE @"/tmp/calfuzz-clients.txt"
static void forget_old_clients(void) {                /* unregister what earlier runs left */
  NSArray *ids = [[NSString stringWithContentsOfFile:CLIENTS_FILE] componentsSeparatedByString:@"\n"]; unsigned i;
  for (i = 0; i < [ids count]; i++) {
    ISyncClient *c = [[ids objectAtIndex:i] length] ? [[ISyncManager sharedManager] clientWithIdentifier:[ids objectAtIndex:i]] : nil;
    if (c) { [[ISyncManager sharedManager] unregisterClient:c]; printf("  unregistered a leftover client\n"); }
  }
  [[NSFileManager defaultManager] removeFileAtPath:CLIENTS_FILE handler:nil];
}
static void note_client(NSString *cid) {
  NSString *old = [NSString stringWithContentsOfFile:CLIENTS_FILE];
  [[NSString stringWithFormat:@"%@%@\n", old ? old : @"", cid] writeToFile:CLIENTS_FILE atomically:YES];
}
static NSMutableDictionary *fk;
static ISyncClient *fake_client(void) {
  ISyncManager *m = [ISyncManager sharedManager]; ISyncClient *c = [m clientWithIdentifier:FAKE];
  if (!c) {
    NSArray *schema = [[NSDictionary dictionaryWithContentsOfFile:@"/System/Library/SyncServices/Schemas/Calendars.syncschema/Contents/Resources/Schema.plist"] objectForKey:@"Entities"];
    NSMutableDictionary *ents = [NSMutableDictionary dictionary]; unsigned i, j; NSString *p = @"/tmp/calfuzz-fake.plist";
    for (i = 0; i < [schema count]; i++) {
      NSDictionary *se = [schema objectAtIndex:i]; NSMutableArray *props = [NSMutableArray arrayWithObject:IC_ENTITY];
      if (![ICMapEntities() containsObject:[se objectForKey:@"Name"]]) continue;
      for (j = 0; j < [[se objectForKey:@"Attributes"] count]; j++) [props addObject:[[[se objectForKey:@"Attributes"] objectAtIndex:j] objectForKey:@"Name"]];
      for (j = 0; j < [[se objectForKey:@"Relationships"] count]; j++) [props addObject:[[[se objectForKey:@"Relationships"] objectAtIndex:j] objectForKey:@"Name"]];
      [ents setObject:props forKey:[se objectForKey:@"Name"]];
    }
    [[NSDictionary dictionaryWithObjectsAndKeys:@"app", @"Type", @"calfuzz fake iCal", @"DisplayName", ents, @"Entities",
      [NSDictionary dictionaryWithObject:[NSArray arrayWithObjects:@"app", @"device", @"server", @"peer", nil] forKey:@"SyncAlertTypes"], @"SyncsWith", nil] writeToFile:p atomically:YES];
    c = [m registerClientWithIdentifier:FAKE descriptionFilePath:p];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeApplication];
  }
  return c;
}
static BOOL fake_sync(NSDictionary *out) {
  ISyncClient *c = fake_client(); NSArray *ents = ICMapEntities(); ISyncSession *ss; unsigned i; NSEnumerator *en; ISyncChange *ch; NSMutableArray *got = [NSMutableArray array];
  ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
  if (!ss) return NO;
  for (i = 0; i < [ents count]; i++) {
    NSString *e = [ents objectAtIndex:i]; NSEnumerator *oe; NSString *rid;
    if ([ss shouldPushAllRecordsForEntityName:e]) {
      NSMutableDictionary *all = [NSMutableDictionary dictionaryWithDictionary:fk];
      oe = [out keyEnumerator]; while ((rid = [oe nextObject])) { if ([out objectForKey:rid] == [NSNull null]) [all removeObjectForKey:rid]; else [all setObject:[out objectForKey:rid] forKey:rid]; }
      oe = [all keyEnumerator]; while ((rid = [oe nextObject])) if ([[[all objectForKey:rid] objectForKey:IC_ENTITY] isEqual:e]) [ss pushChangesFromRecord:[all objectForKey:rid] withIdentifier:rid];
    } else if ([ss shouldPushChangesForEntityName:e]) {
      oe = [out keyEnumerator];
      while ((rid = [oe nextObject])) {
        id r = [out objectForKey:rid];
        if (r == [NSNull null]) { if ([[[fk objectForKey:rid] objectForKey:IC_ENTITY] isEqual:e]) [ss deleteRecordWithIdentifier:rid]; }
        else if ([[r objectForKey:IC_ENTITY] isEqual:e]) [ss pushChangesFromRecord:r withIdentifier:rid];
      }
    }
  }
  { NSEnumerator *oe = [out keyEnumerator]; NSString *rid;
    while ((rid = [oe nextObject])) { if ([out objectForKey:rid] == [NSNull null]) [fk removeObjectForKey:rid]; else [fk setObject:[out objectForKey:rid] forKey:rid]; } }
  if (![ss prepareToPullChangesForEntityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]]) { [ss cancelSyncing]; return NO; }
  en = [ss changeEnumeratorForEntityNames:ents];
  while ((ch = [en nextObject])) [got addObject:ch];
  for (i = 0; i < [got count]; i++) {
    ch = [got objectAtIndex:i];
    if ([ch type] == ISyncChangeTypeDelete) [fk removeObjectForKey:[ch recordIdentifier]]; else [fk setObject:[ch record] forKey:[ch recordIdentifier]];
    [ss clientAcceptedChangesForRecordWithIdentifier:[ch recordIdentifier] formattedRecord:nil newRecordIdentifier:nil];
  }
  [ss clientCommittedAcceptedChanges]; [ss finishSyncing];
  return YES;
}
static NSString *fake_cal_id(void) {
  NSEnumerator *en = [fk keyEnumerator]; NSString *rid;
  while ((rid = [en nextObject])) if ([[[fk objectForKey:rid] objectForKey:IC_ENTITY] isEqual:IC_CALENDAR] && [[[fk objectForKey:rid] objectForKey:@"title"] isEqual:@"PPC calfuzz (Nextcloud)"]) return rid;
  return nil;
}
/* the fake's events in the test calendar: name -> { rid, content } (dups counted) */
static NSDictionary *fake_items(NSCountedSet *names) {
  NSMutableDictionary *o = [NSMutableDictionary dictionary]; NSString *cal = fake_cal_id(), *rid; NSEnumerator *en = [fk keyEnumerator];
  while ((rid = [en nextObject])) {
    NSDictionary *r = [fk objectForKey:rid];
    if (![[r objectForKey:IC_ENTITY] isEqual:IC_EVENT] || ![[[r objectForKey:@"calendar"] lastObject] isEqual:cal]) continue;
    [names addObject:[r objectForKey:@"summary"]];
    [o setObject:[NSDictionary dictionaryWithObjectsAndKeys:rid, @"rid", [NSString stringWithFormat:@"%@|%lld", [r objectForKey:@"location"] ? [r objectForKey:@"location"] : @"",
                  (long long)[[r objectForKey:@"start date"] timeIntervalSinceReferenceDate]], @"c", nil] forKey:[r objectForKey:@"summary"]];
  }
  return o;
}

/* ---- the server side ---- */
static dav_session *S; static char coll[1024];
static NSDate *base_day;
static NSCalendarDate *when(int slot) { return [NSCalendarDate dateWithTimeIntervalSinceReferenceDate:[base_day timeIntervalSinceReferenceDate] + slot * 3600.0]; }
static NSMutableDictionary *where;                 /* name -> { href, uid }: the item's real place on the server */
static BOOL server_put(NSString *name, NSString *loc, int slot) {
  NSCalendarDate *d = when(slot); char *h; dav_err e; NSString *ics, *uid = name; int rc; NSDictionary *w = [where objectForKey:name];
  [d setTimeZone:[NSTimeZone timeZoneWithName:@"GMT"]];
  ics = [NSString stringWithFormat:@"BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//PPC//calfuzz//EN\r\nBEGIN:VEVENT\r\nUID:%@\r\nDTSTAMP:20261201T000000Z\r\nDTSTART:%@\r\nDURATION:PT1H\r\nSUMMARY:%@\r\nLOCATION:%@\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
         w ? [w objectForKey:@"uid"] : uid, [d descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"], name, loc];
  h = w ? strdup([[w objectForKey:@"href"] UTF8String]) : dav_member_href(coll, [name UTF8String], DAV_CALDAV); memset(&e, 0, sizeof e);
  rc = dav_put(S, DAV_CALDAV, h, [ics UTF8String], strlen([ics UTF8String]), NULL, NULL, &e);
  if (rc == DAV_ECONFLICT) rc = dav_put(S, DAV_CALDAV, h, [ics UTF8String], strlen([ics UTF8String]), "*", NULL, &e);   /* replace */
  if (rc == 0 && !w) [where setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:h], @"href", uid, @"uid", nil] forKey:name];
  free(h); return rc == 0;
}
static BOOL server_delete(NSString *name) {
  NSDictionary *w = [where objectForKey:name]; char *h = w ? strdup([[w objectForKey:@"href"] UTF8String]) : dav_member_href(coll, [name UTF8String], DAV_CALDAV); dav_err e; int rc;
  memset(&e, 0, sizeof e); rc = dav_delete(S, h, NULL, &e); free(h);
  if (rc == 0) [where removeObjectForKey:name];
  return rc == 0;
}
static NSDictionary *server_items(NSCountedSet *names) {     /* name -> content */
  dav_changes ch; dav_object *ob; int nob = 0, i; const char **hs; dav_err e; NSMutableDictionary *o = [NSMutableDictionary dictionary];
  memset(&e, 0, sizeof e);
  if (dav_changes_since(S, coll, NULL, &ch, &e)) return nil;
  hs = malloc(sizeof *hs * (size_t)(ch.n + 1)); for (i = 0; i < ch.n; i++) hs[i] = ch.v[i].href;
  if (ch.n && dav_fetch(S, DAV_CALDAV, coll, hs, ch.n, &ob, &nob, &e)) { free(hs); dav_changes_free(&ch); return nil; }
  for (i = 0; i < nob; i++) {
    dav_comp *c = dav_card_parse(ob[i].data, ob[i].len, NULL); NSDictionary *r = c ? ICMapRecords(c, @"x", @"p", nil) : nil; NSDictionary *m = [r objectForKey:ICMapMainId(r)];
    if (m) { [names addObject:[m objectForKey:@"summary"]];
      [where setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:ob[i].href], @"href", [NSString stringWithUTF8String:dav_object_uid(c)], @"uid", nil] forKey:[m objectForKey:@"summary"]];
      [o setObject:[NSString stringWithFormat:@"%@|%lld", [m objectForKey:@"location"] ? [m objectForKey:@"location"] : @"", (long long)[[m objectForKey:@"start date"] timeIntervalSinceReferenceDate]] forKey:[m objectForKey:@"summary"]]; }
    if (c) dav_comp_free(c);
  }
  if (ch.n) dav_objects_free(ob, nob);
  free(hs); dav_changes_free(&ch);
  return o;
}

/* ---- the model ---- */
typedef struct { BOOL s, m; NSString *sc, *mc; BOOL ds, dm; BOOL used; } item;   /* exists / content per side; changed since last good sync */
#define MAXI 4000
static item it[MAXI]; static int nitems;
static NSString *name_of(int i) { return [NSString stringWithFormat:@"Fz%d", i]; }

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL; int c, edits = 1000, i, syncs = 0, failsInjected = 0, good = 0;
  unsigned seed = (unsigned)getpid(); dav_err e; CalStore *cs; CalStoreStats st; struct passwd *pw = getpwuid(getuid());
  int lost = 0, notDeleted = 0, dup = 0, mism = 0, conflicts = 0;
  NSString *dir = [NSString stringWithFormat:@"/tmp/calfuzz.%d", (int)getpid()]; NSMutableDictionary *out = [NSMutableDictionary dictionary];
  if (!pw || (strcmp(pw->pw_name, "claude") && strcmp(pw->pw_name, "test"))) { fprintf(stderr, "calfuzz: test users only\n"); return 2; }
  while ((c = getopt(argc, argv, "c:n:s:")) != -1) { if (c == 'c') conf = optarg; else if (c == 'n') edits = atoi(optarg); else if (c == 's') seed = (unsigned)atoi(optarg); }
  if (!conf) { fprintf(stderr, "usage: calfuzz -c account.conf [-n edits] [-s seed]\n"); return 2; }
  setvbuf(stdout, NULL, _IOLBF, 0); srandom(seed); readconf(conf); memset(&e, 0, sizeof e);
  printf("calfuzz: %d edits, seed %u\n", edits, seed);
  fk = [[NSMutableDictionary alloc] init]; where = [[NSMutableDictionary alloc] init];
  forget_old_clients();
  system("build/g5/caldump --delete 'PPC calfuzz (Nextcloud)' >/dev/null 2>&1");   /* a crashed run's calendar would merge with ours */
  FAKE = [[NSString stringWithFormat:@"org.ppc.calfuzz.fake.%d", (int)getpid()] retain]; note_client(FAKE);
  note_client([NSString stringWithFormat:@"org.ppc.calfuzz.store.%d", (int)getpid()]);
  base_day = [[NSCalendarDate dateWithYear:2027 month:3 day:1 hour:8 minute:0 second:0 timeZone:[NSTimeZone timeZoneWithName:@"GMT"]] retain];
  S = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  if (!S || dav_discover(S, DAV_CALDAV, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  snprintf(coll, sizeof coll, "%sppc-calfuzz-%d/", dav_home(S, DAV_CALDAV), (int)getpid());
  if (dav_make_collection(S, DAV_CALDAV, coll, "PPC calfuzz", &e)) { printf("FAIL %s\n", e.msg); return 1; }
  fake_sync([NSDictionary dictionary]);
  cs = [[CalStore alloc] initWithDirectory:dir client:[NSString stringWithFormat:@"org.ppc.calfuzz.store.%d", (int)getpid()] account:@"fz" error:&e];
  [cs setLog:quiet context:NULL]; [cs setLabel:@"Nextcloud"];
  [cs setCalendars:[NSArray arrayWithObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:coll], @"href", @"PPC calfuzz", @"name", nil]]];
  if ([cs sync:S stats:&st error:&e] || !fake_sync([NSDictionary dictionary])) { printf("FAIL first sync: %s\n", e.msg); return 1; }
  for (i = 0; i < 5 && !fake_cal_id(); i++) { sleep(2); fake_sync([NSDictionary dictionary]); }
  if (!fake_cal_id()) {
    NSEnumerator *en = [fk keyEnumerator]; NSString *rid;
    printf("FAIL the fake iCal doesn't see the test calendar; it sees:\n");
    while ((rid = [en nextObject])) if ([[[fk objectForKey:rid] objectForKey:IC_ENTITY] isEqual:IC_CALENDAR]) printf("   %s\n", [[[fk objectForKey:rid] objectForKey:@"title"] UTF8String]);
    goto done;
  }

  for (i = 0; i <= edits; i++) {
    NSAutoreleasePool *ip = [[NSAutoreleasePool alloc] init];
    BOOL doSync = (i == edits) || random() % 13 == 0;
    if (i < edits) {                                        /* one edit */
      int kind = (int)(random() % 6), k = nitems ? (int)(random() % nitems) : 0;
      NSString *loc = [NSString stringWithFormat:@"L%ld", random() % 1000]; int slot = (int)(random() % 500);
      if (kind == 0 || !nitems || (kind == 3 && nitems < MAXI - 1)) {          /* add on one side */
        k = nitems++; it[k].used = YES;
        if (random() % 2) { if (server_put(name_of(k), loc, slot)) { it[k].s = YES; it[k].sc = [[NSString stringWithFormat:@"%@|%lld", loc, (long long)[when(slot) timeIntervalSinceReferenceDate]] retain]; it[k].ds = YES; } }
        else {
          NSMutableDictionary *r = [NSMutableDictionary dictionary]; NSString *rid = [NSString stringWithFormat:@"fzrec-%d", k];
          [r setObject:IC_EVENT forKey:IC_ENTITY]; [r setObject:name_of(k) forKey:@"summary"]; [r setObject:loc forKey:@"location"];
          [r setObject:when(slot) forKey:@"start date"]; [r setObject:[when(slot) dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"end date"];
          [r setObject:[NSArray arrayWithObject:fake_cal_id()] forKey:@"calendar"];
          [out setObject:r forKey:rid];
          it[k].m = YES; it[k].mc = [[NSString stringWithFormat:@"%@|%lld", loc, (long long)[when(slot) timeIntervalSinceReferenceDate]] retain]; it[k].dm = YES;
        }
      } else if (kind == 1 || kind == 4) {                  /* edit on the server */
        if (it[k].s && server_put(name_of(k), loc, slot)) { [it[k].sc release]; it[k].sc = [[NSString stringWithFormat:@"%@|%lld", loc, (long long)[when(slot) timeIntervalSinceReferenceDate]] retain]; it[k].ds = YES; }
      } else if (kind == 2) {                               /* edit in "iCal" */
        if (it[k].m) {
          NSCountedSet *ns = [NSCountedSet set]; NSDictionary *fi = fake_items(ns); NSString *rid = [[fi objectForKey:name_of(k)] objectForKey:@"rid"];
          NSDictionary *pendingR = nil; NSEnumerator *oe = [out keyEnumerator]; NSString *x;
          while ((x = [oe nextObject])) if ([out objectForKey:x] != [NSNull null] && [[[out objectForKey:x] objectForKey:@"summary"] isEqual:name_of(k)]) { rid = x; pendingR = [out objectForKey:x]; }
          if (rid) {
            NSMutableDictionary *r = [[(pendingR ? pendingR : [fk objectForKey:rid]) mutableCopy] autorelease];
            [r setObject:loc forKey:@"location"]; [r setObject:when(slot) forKey:@"start date"]; [r setObject:[when(slot) dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"end date"];
            [out setObject:r forKey:rid];
            [it[k].mc release]; it[k].mc = [[NSString stringWithFormat:@"%@|%lld", loc, (long long)[when(slot) timeIntervalSinceReferenceDate]] retain]; it[k].dm = YES;
          }
        }
      } else {                                              /* delete on one side */
        if (random() % 2) { if (it[k].s && server_delete(name_of(k))) { it[k].s = NO; it[k].ds = YES; } }
        else if (it[k].m) {
          NSCountedSet *ns = [NSCountedSet set]; NSDictionary *fi = fake_items(ns); NSString *rid = [[fi objectForKey:name_of(k)] objectForKey:@"rid"]; NSEnumerator *oe = [out keyEnumerator]; NSString *x;
          while ((x = [oe nextObject])) if ([out objectForKey:x] != [NSNull null] && [[[out objectForKey:x] objectForKey:@"summary"] isEqual:name_of(k)]) rid = x;
          if (rid) { if ([fk objectForKey:rid]) [out setObject:[NSNull null] forKey:rid]; else [out removeObjectForKey:rid]; it[k].m = NO; it[k].dm = YES; }
        }
      }
    }
    if (doSync) {
      BOOL fail = (i < edits) && random() % 100 < 15; int rc;
      if (!fake_sync(out)) { printf("FAIL fake iCal session\n"); return 1; }
      [out removeAllObjects];
      dav__test_fail_after_pushes = fail ? (int)(random() % 3) : -1;
      rc = [cs sync:S stats:&st error:&e];
      dav__test_fail_after_pushes = -1;
      syncs++; if (fail) failsInjected++;
      conflicts += st.conflicts;
      if (rc) { if (!fail) printf("  sync %d failed unexpectedly: %s\n", syncs, e.msg); }
      else if (!fail || 1) {
        int k; NSCountedSet *sn = [NSCountedSet set], *mn = [NSCountedSet set]; NSDictionary *sv, *mv;
        if (rc == 0) {
          [cs sync:S stats:&st error:&e];                     /* settle what iCal sent back */
          fake_sync([NSDictionary dictionary]);
          sv = server_items(sn); mv = fake_items(mn);
          for (k = 0; k < nitems; k++) {                      /* the expected state after the rules */
            BOOL exists; NSString *content;
            if (!it[k].used) continue;
            if (it[k].ds && it[k].dm) {
              if (!it[k].s && !it[k].m) { exists = NO; content = nil; }
              else if (!it[k].s) { exists = YES; content = it[k].mc; }       /* deleted on the server, edited here: the edit */
              else if (!it[k].m) { exists = YES; content = it[k].sc; }
              else { exists = YES; content = it[k].sc; }                     /* both edited: the server's */
            } else if (it[k].ds) { exists = it[k].s; content = it[k].sc; }
            else if (it[k].dm) { exists = it[k].m; content = it[k].mc; }
            else { exists = it[k].s; content = it[k].sc; }
            { NSString *n = name_of(k); BOOL inS = [sv objectForKey:n] != nil, inM = [mv objectForKey:n] != nil;
              if ([sn countForObject:n] > 1 || [mn countForObject:n] > 1) { dup++; printf("  duplicated %s (server %u, iCal %u)\n", [n UTF8String], [sn countForObject:n], [mn countForObject:n]); }
              if (exists && !inS && !inM) { lost++; printf("  lost %s\n", [n UTF8String]); }
              else if (exists && (!inS || !inM)) { mism++; printf("  %s only on %s\n", [n UTF8String], inS ? "the server" : "the Mac"); }
              else if (!exists && (inS || inM)) { notDeleted++; printf("  %s should be gone (server %d, iCal %d)\n", [n UTF8String], inS, inM); }
              else if (exists && (![[sv objectForKey:n] isEqual:[[mv objectForKey:n] objectForKey:@"c"]] || ![[sv objectForKey:n] isEqual:content])) {
                mism++; printf("  %s differs: server %s, iCal %s, expected %s\n", [n UTF8String], [[sv objectForKey:n] UTF8String], [[[mv objectForKey:n] objectForKey:@"c"] UTF8String], [content UTF8String]); }
              /* reset the model to what both now hold */
              it[k].s = it[k].m = inS && inM; [it[k].sc release]; [it[k].mc release];
              it[k].sc = [[sv objectForKey:n] retain]; it[k].mc = [[[mv objectForKey:n] objectForKey:@"c"] retain];
              it[k].ds = it[k].dm = NO; if (!inS && !inM) it[k].used = NO; }
          }
          good++;
          if (good % 10 == 0 || i == edits) printf("  after %d edits, sync %d: %u on the server; lost %d, not deleted %d, duplicated %d, mismatched %d\n",
                                                   i, syncs, (unsigned)[sv count], lost, notDeleted, dup, mism);
        }
      }
    }
    [ip release];
  }
done:
  printf("result: %d edits, %d syncs (%d made to fail), %d conflicts\n        lost %d, not deleted %d, duplicated %d, mismatched %d\n",
         edits, syncs, failsInjected, conflicts, lost, notDeleted, dup, mism);
  [cs removeFromICal:&e]; [cs release];
  { ISyncClient *f = [[ISyncManager sharedManager] clientWithIdentifier:FAKE]; if (f) [[ISyncManager sharedManager] unregisterClient:f]; }
  dav_remove_collection(S, coll, &e);
  [[NSFileManager defaultManager] removeFileAtPath:dir handler:nil];
  printf("calfuzz: %s\n", lost || notDeleted || dup || mism ? "FAIL" : "PASS");
  [pool release];
  return lost || notDeleted || dup || mism;
}
