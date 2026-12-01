/* caltest: CalStore end to end, with a stand-in for iCal (test users only).
 *   caltest -c account.conf [test/events]
 * Makes a temporary calendar on the server with the corpus events, syncs it into Sync Services
 * with a CalStore, and plays iCal with a second Sync Services client ("fake iCal") that pulls
 * what the bridge pushed and pushes edits back, the way iCal would. Checks both directions,
 * a read-back of everything, and that deleting the calendar in "iCal" leaves the server alone.
 * Then takes everything out again: the store's records, the fake client, the server calendar.
 * Runs only as the claude or test user (the real iCal of that user sees the calendar too). */
#import <Foundation/Foundation.h>
#import <SyncServices/SyncServices.h>
#import "CalStore.h"
#import "ICMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pwd.h>

static int checks, fails; static const char *cur = "";
#define CHECK(...) do { checks++; if (!(__VA_ARGS__)) { fails++; printf("FAIL %s:%d [%s]: %s\n", __FILE__, __LINE__, cur, #__VA_ARGS__); } } while (0)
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
static void logline(void *ctx, const char *l) { (void)ctx; printf("  | %s\n", l); }

/* ---- the fake iCal: a Sync Services client of its own, holding what it pulled ---- */
#define FAKE @"org.ppc.caltest.fakeical"
static NSMutableDictionary *fk;                     /* id -> record */
static ISyncClient *fake_client(void) {
  ISyncManager *m = [ISyncManager sharedManager]; ISyncClient *c = [m clientWithIdentifier:FAKE];
  if (!c) {
    NSArray *schema = [[NSDictionary dictionaryWithContentsOfFile:@"/System/Library/SyncServices/Schemas/Calendars.syncschema/Contents/Resources/Schema.plist"] objectForKey:@"Entities"];
    NSMutableDictionary *ents = [NSMutableDictionary dictionary]; unsigned i, j; NSString *p = @"/tmp/caltest-fake.plist";
    for (i = 0; i < [schema count]; i++) {
      NSDictionary *se = [schema objectAtIndex:i]; NSMutableArray *props = [NSMutableArray arrayWithObject:IC_ENTITY];
      if (![ICMapEntities() containsObject:[se objectForKey:@"Name"]]) continue;
      for (j = 0; j < [[se objectForKey:@"Attributes"] count]; j++) [props addObject:[[[se objectForKey:@"Attributes"] objectAtIndex:j] objectForKey:@"Name"]];
      for (j = 0; j < [[se objectForKey:@"Relationships"] count]; j++) [props addObject:[[[se objectForKey:@"Relationships"] objectAtIndex:j] objectForKey:@"Name"]];
      [ents setObject:props forKey:[se objectForKey:@"Name"]];
    }
    [[NSDictionary dictionaryWithObjectsAndKeys:@"app", @"Type", @"caltest fake iCal", @"DisplayName", ents, @"Entities",
      [NSDictionary dictionaryWithObject:[NSArray arrayWithObjects:@"app", @"device", @"server", @"peer", nil] forKey:@"SyncAlertTypes"], @"SyncsWith", nil] writeToFile:p atomically:YES];
    c = [m registerClientWithIdentifier:FAKE descriptionFilePath:p];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeApplication];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeServer];
  }
  return c;
}
/* one fake-iCal session: push `out` (id -> record, or NSNull to delete), pull everything into fk
 * (only records of calendar calId and what hangs off them are kept) */
static BOOL fake_sync(NSDictionary *out, NSString *calId) {
  ISyncClient *c = fake_client(); NSArray *ents = ICMapEntities(); ISyncSession *ss; unsigned i; NSEnumerator *en; ISyncChange *ch;
  NSMutableArray *got = [NSMutableArray array];
  ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
  if (!ss) return NO;
  for (i = 0; i < [ents count]; i++) {
    NSString *e = [ents objectAtIndex:i]; NSEnumerator *oe = [out keyEnumerator]; NSString *rid;
    if ([ss shouldPushAllRecordsForEntityName:e]) {
      NSEnumerator *ae = [fk keyEnumerator];
      while ((rid = [ae nextObject])) if ([[[fk objectForKey:rid] objectForKey:IC_ENTITY] isEqual:e] && [out objectForKey:rid] != [NSNull null]) [ss pushChangesFromRecord:[out objectForKey:rid] ? [out objectForKey:rid] : [fk objectForKey:rid] withIdentifier:rid];
      while ((rid = [oe nextObject])) if ([out objectForKey:rid] != [NSNull null] && ![fk objectForKey:rid] && [[[out objectForKey:rid] objectForKey:IC_ENTITY] isEqual:e]) [ss pushChangesFromRecord:[out objectForKey:rid] withIdentifier:rid];
    } else if ([ss shouldPushChangesForEntityName:e]) {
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
    if ([ch type] == ISyncChangeTypeDelete) [fk removeObjectForKey:[ch recordIdentifier]];
    else [fk setObject:[ch record] forKey:[ch recordIdentifier]];
    [ss clientAcceptedChangesForRecordWithIdentifier:[ch recordIdentifier] formattedRecord:nil newRecordIdentifier:nil];
  }
  [ss clientCommittedAcceptedChanges]; [ss finishSyncing];
  (void)calId;
  return YES;
}
static NSString *fake_cal_id(void) {                     /* the test calendar in the fake's ids (they differ per client) */
  NSEnumerator *en = [fk keyEnumerator]; NSString *rid;
  while ((rid = [en nextObject])) if ([[[fk objectForKey:rid] objectForKey:IC_ENTITY] isEqual:IC_CALENDAR] && [[[fk objectForKey:rid] objectForKey:@"title"] isEqual:@"PPC caltest (Nextcloud)"]) return rid;
  return nil;
}
static NSDictionary *fake_cal(NSString *ignored) {        /* fk's records of the test calendar */
  NSMutableDictionary *o = [NSMutableDictionary dictionary]; NSEnumerator *en = [fk keyEnumerator]; NSString *rid; NSString *calId = fake_cal_id();
  (void)ignored;
  if (!calId) return o;
  while ((rid = [en nextObject])) {
    NSDictionary *r = [fk objectForKey:rid]; NSString *cl = [[r objectForKey:@"calendar"] count] ? [[r objectForKey:@"calendar"] objectAtIndex:0] : nil;
    if ([cl isEqual:calId] && ![r objectForKey:@"main event"] && ![r objectForKey:@"main task"]) [o addEntriesFromDictionary:ICMapObjectRecords(fk, rid)];
  }
  return o;
}
static NSString *by_summary(NSDictionary *recs, NSString *s) {
  NSEnumerator *en = [recs keyEnumerator]; NSString *rid;
  while ((rid = [en nextObject])) { NSDictionary *r = [recs objectForKey:rid]; if ([[r objectForKey:@"summary"] isEqual:s] && ![r objectForKey:@"main event"]) return rid; }
  return nil;
}

@interface AlertCatcher : NSObject { @public BOOL seen; } @end
@implementation AlertCatcher
- (void)alerted:(NSNotification *)n { (void)n; seen = YES; }
@end

/* the server's copy of one object */
static NSString *server_text(dav_session *s, const char *coll, const char *uid) {
  char *h = dav_member_href(coll, uid, DAV_CALDAV); const char *hs[1]; dav_object *ob; int n; dav_err e; NSString *t = nil;
  hs[0] = h; memset(&e, 0, sizeof e);
  if (!dav_fetch(s, DAV_CALDAV, coll, hs, 1, &ob, &n, &e)) { if (n) t = [NSString stringWithUTF8String:ob[0].data]; dav_objects_free(ob, n); }
  free(h);
  return t;
}
static int server_count(dav_session *s, const char *coll) {
  dav_changes ch; dav_err e; int n;
  memset(&e, 0, sizeof e);
  if (dav_changes_since(s, coll, NULL, &ch, &e)) return -1;
  n = ch.n; dav_changes_free(&ch); return n;
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL, *evdir = "test/events"; int c, rc; dav_err e; dav_session *s; char coll[1024]; CalStore *cs; CalStoreStats st;
  NSString *dir = [NSString stringWithFormat:@"/tmp/caltest.%d", (int)getpid()], *calId; NSArray *files = [NSArray arrayWithObjects:@"simple-tz.ics", @"allday-multi.ics",
    @"weekly-exceptions.ics", @"alarms.ics", @"attendees.ics", @"utc-duration.ics", @"monthly-allday-until.ics", nil];
  struct passwd *pw = getpwuid(getuid()); unsigned i;
  if (!pw || (strcmp(pw->pw_name, "claude") && strcmp(pw->pw_name, "test"))) { fprintf(stderr, "caltest: test users only\n"); return 2; }
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (optind < argc) evdir = argv[optind];
  if (!conf) { fprintf(stderr, "usage: caltest -c account.conf [events dir]\n"); return 2; }
  setvbuf(stdout, NULL, _IOLBF, 0);
  readconf(conf); memset(&e, 0, sizeof e);
  if (!url[0]) snprintf(url, sizeof url, "https://caldav.icloud.com");   /* an iCloud conf has no url */
  fk = [[NSMutableDictionary alloc] init];
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  if (!s || dav_discover(s, DAV_CALDAV, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  { dav_collection *cv; int nc, k;                         /* leftovers of a run that crashed */
    if (!dav_list_collections(s, DAV_CALDAV, &cv, &nc, &e)) {
      for (k = 0; k < nc; k++) if (strstr(cv[k].href, "/ppc-caltest-")) { dav_remove_collection(s, cv[k].href, &e); printf("  removed a leftover test calendar\n"); }
      dav_collections_free(cv, nc);
    } }
  snprintf(coll, sizeof coll, "%sppc-caltest-%d/", dav_home(s, DAV_CALDAV), (int)getpid());
  if (dav_make_collection(s, DAV_CALDAV, coll, "PPC caltest", &e)) { printf("FAIL make calendar: %s\n", e.msg); return 1; }
  for (i = 0; i < [files count]; i++) {
    NSData *d = [NSData dataWithContentsOfFile:[[NSString stringWithUTF8String:evdir] stringByAppendingPathComponent:[files objectAtIndex:i]]];
    dav_comp *cc = dav_card_parse([d bytes], [d length], NULL); char *h = dav_member_href(coll, dav_object_uid(cc), DAV_CALDAV);
    if (dav_put(s, DAV_CALDAV, h, [d bytes], [d length], NULL, NULL, &e)) printf("  put %s: %s\n", [[files objectAtIndex:i] UTF8String], e.msg);
    free(h); dav_comp_free(cc);
  }
  fake_sync([NSDictionary dictionary], nil);              /* the fake starts with what's there */

  cur = "1. server -> iCal";
  cs = [[CalStore alloc] initWithDirectory:dir client:[NSString stringWithFormat:@"org.ppc.caltest.store.%d", (int)getpid()] account:@"t1" error:&e];
  [cs setLog:logline context:NULL];
  [cs setLabel:@"Nextcloud"];
  [cs setCalendars:[NSArray arrayWithObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:coll], @"href", @"PPC caltest", @"name", nil]]];
  calId = [[[cs calendars] objectAtIndex:0] objectForKey:@"id"];
  rc = [cs sync:s stats:&st error:&e];
  CHECK(rc == 0); if (rc) printf("   %s\n", e.msg);
  CHECK(st.fromServer == (int)[files count]);
  CHECK(fake_sync([NSDictionary dictionary], calId));
  { NSDictionary *fc = fake_cal(calId); NSString *ch = by_summary(fc, @"Choir"), *dz = by_summary(fc, @"Dentist, then lunch");
    CHECK(ch && dz && by_summary(fc, @"Alarm zoo") && by_summary(fc, @"Trip to the coast"));
    CHECK(ch && [[[fc objectForKey:ch] objectForKey:@"detached events"] count] == 1 && [[[fc objectForKey:ch] objectForKey:@"exception dates"] count] == 3);
    CHECK(fake_cal_id() != nil);
    printf("  fake iCal holds %u records of the calendar\n", (unsigned)[fc count]);
    { NSCountedSet *h = [NSCountedSet set]; NSEnumerator *de = [fk keyEnumerator]; NSString *rid; NSMutableSet *calsSeen = [NSMutableSet set];
      while ((rid = [de nextObject])) { NSDictionary *r = [fk objectForKey:rid]; [h addObject:[[r objectForKey:IC_ENTITY] pathExtension]];
        if ([[r objectForKey:IC_ENTITY] isEqual:IC_CALENDAR]) [calsSeen addObject:[NSString stringWithFormat:@"%@=%@", rid, [r objectForKey:@"title"]]];
        else if ([r objectForKey:@"calendar"]) [calsSeen addObject:[NSString stringWithFormat:@"link %@", [[r objectForKey:@"calendar"] objectAtIndex:0]]]; }
      de = [h objectEnumerator]; while ((rid = [de nextObject])) printf("  fake holds %u x %s\n", [h countForObject:rid], [rid UTF8String]);
      de = [calsSeen objectEnumerator]; while ((rid = [de nextObject])) printf("  fake sees %s\n", [rid UTF8String]); }
    if (![fc count]) goto cleanup;

  cur = "2. iCal -> server";
    { NSMutableDictionary *out = [NSMutableDictionary dictionary], *d2 = [[[fc objectForKey:dz] mutableCopy] autorelease], *nev = [NSMutableDictionary dictionary];
      NSString *trip = by_summary(fc, @"Trip to the coast"); NSDictionary *tripRecs = ICMapObjectRecords(fc, trip); NSEnumerator *te = [tripRecs keyEnumerator]; NSString *rid;
      NSCalendarDate *t = [NSCalendarDate dateWithYear:2026 month:12 day:12 hour:9 minute:0 second:0 timeZone:[NSTimeZone timeZoneWithName:@"America/Denver"]];
      [d2 setObject:@"Dentist, then coffee" forKey:@"summary"]; [out setObject:d2 forKey:dz];
      [nev setObject:IC_EVENT forKey:IC_ENTITY]; [nev setObject:@"Made in fake iCal" forKey:@"summary"]; [nev setObject:t forKey:@"start date"];
      [nev setObject:[t dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"end date"]; [nev setObject:[NSArray arrayWithObject:fake_cal_id()] forKey:@"calendar"];
      [out setObject:nev forKey:@"fake-new-1"];
      while ((rid = [te nextObject])) [out setObject:[NSNull null] forKey:rid];
      CHECK(fake_sync(out, calId));
      rc = [cs sync:s stats:&st error:&e];
      CHECK(rc == 0 && st.toServer == 3);
      { NSString *t1 = server_text(s, coll, "simple-tz-1@example.org");
        CHECK(t1 && [t1 rangeOfString:@"SUMMARY:Dentist\\, then coffee"].location != NSNotFound && [t1 rangeOfString:@"X-MOZ-GENERATION:3"].location != NSNotFound); }
      CHECK(server_text(s, coll, "allday-multi-1") == nil);
      CHECK(server_count(s, coll) == (int)[files count]);   /* one gone, one new */
    }

  cur = "3. server edit -> iCal";
    { char *h = dav_member_href(coll, "utc-dur-1@google.com", DAV_CALDAV); NSString *t0 = server_text(s, coll, "utc-dur-1@google.com"); NSMutableString *t2 = [[t0 mutableCopy] autorelease];
      [t2 replaceOccurrencesOfString:@"SUMMARY:Call with the bank" withString:@"SUMMARY:Call with the bank (moved)" options:0 range:NSMakeRange(0, [t2 length])];
      { const char *hs[1]; dav_object *ob; int nob = 0; char *etag = NULL;      /* as a phone would: with the item's etag */
        hs[0] = h;
        if (!dav_fetch(s, DAV_CALDAV, coll, hs, 1, &ob, &nob, &e) && nob) { etag = strdup(ob[0].etag ? ob[0].etag : ""); dav_objects_free(ob, nob); }
        if (dav_put(s, DAV_CALDAV, h, [t2 UTF8String], strlen([t2 UTF8String]), etag ? etag : "*", NULL, &e)) printf("  put: %s\n", e.msg);
        free(etag); }
      free(h);
      rc = [cs sync:s stats:&st error:&e];
      CHECK(rc == 0 && st.fromServer == 1);
      CHECK(fake_sync([NSDictionary dictionary], calId));
      CHECK(by_summary(fake_cal(calId), @"Call with the bank (moved)") != nil);
    }

  cur = "4. nothing changed";
    rc = [cs sync:s stats:&st error:&e];
    CHECK(rc == 0 && st.toServer == 0 && st.fromServer == 0);
    printf("  no-change sync: %.2f s\n", st.seconds);

  cur = "4b. alerts (the agent's way)";
    { NSMutableDictionary *out = [NSMutableDictionary dictionary]; NSDictionary *fc2 = fake_cal(nil); NSString *ev = by_summary(fc2, @"Alarm zoo");
      NSMutableDictionary *r2 = [[[fc2 objectForKey:ev] mutableCopy] autorelease]; NSDate *until; NSString *got = nil;
      AlertCatcher *ac = [[[AlertCatcher alloc] init] autorelease];
      [cs watchICal];
      rc = [cs sync:s stats:&st error:&e];                   /* watching, nothing changed: no session needed */
      [[NSNotificationCenter defaultCenter] addObserver:ac selector:@selector(alerted:) name:CalStoreICalChanged object:nil];
      [r2 setObject:@"Alarm zoo (renamed in fake iCal)" forKey:@"summary"]; [out setObject:r2 forKey:ev];
      CHECK(fake_sync(out, nil));
      until = [NSDate dateWithTimeIntervalSinceNow:60];
      while (!ac->seen && [until timeIntervalSinceNow] > 0) [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
      printf("  alert after the fake's change: %s (%.0f s)%s\n", ac->seen ? "yes" : "no", 60 - [until timeIntervalSinceNow],
             ac->seen ? "" : " (10.4 sends none; the data file's time tells instead)");
      rc = [cs sync:s stats:&st error:&e];
      CHECK(rc == 0 && st.toServer == 1);
      got = server_text(s, coll, "alarms-1");
      CHECK(got && [got rangeOfString:@"Alarm zoo (renamed in fake iCal)"].location != NSNotFound);
      [[NSNotificationCenter defaultCenter] removeObserver:ac]; }

  cur = "4c. reinstall (state lost, iCal still shows the calendar)";
    { int before = server_count(s, coll); CalStore *cs2 = [[CalStore alloc] initWithDirectory:[dir stringByAppendingString:@".2"] client:[NSString stringWithFormat:@"org.ppc.caltest.store2.%d", (int)getpid()] account:@"t1" error:&e];
      ISyncClient *old = [[ISyncManager sharedManager] clientWithIdentifier:[NSString stringWithFormat:@"org.ppc.caltest.store.%d", (int)getpid()]];
      [cs2 setLog:logline context:NULL]; [cs2 setLabel:@"Nextcloud"];
      [cs2 setCalendars:[NSArray arrayWithObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:coll], @"href", @"PPC caltest", @"name", nil]]];
      rc = [cs2 sync:s stats:&st error:&e];
      if (rc) { int up = st.toServer; printf("  reinstall sync: %s; again in 30 s (as the agent would)\n", e.msg); sleep(30); rc = [cs2 sync:s stats:&st error:&e]; st.toServer += up; }
      CHECK(rc == 0 && st.toServer == 0);
      CHECK(server_count(s, coll) == before);
      printf("  reinstall: %d to the server, %d from it; server had %d, has %d\n", st.toServer, st.fromServer, before, server_count(s, coll));
      [cs release]; cs = cs2;                                /* carry on with the new store */
      if (old) [[ISyncManager sharedManager] unregisterClient:old];
      CHECK(fake_sync([NSDictionary dictionary], nil));
      { NSCountedSet *cnt = [NSCountedSet set]; NSDictionary *fc3 = fake_cal(nil); NSEnumerator *de = [fc3 objectEnumerator]; NSDictionary *r; unsigned dups = 0; NSEnumerator *ce; NSString *x;
        while ((r = [de nextObject])) if ([[r objectForKey:IC_ENTITY] isEqual:IC_EVENT] && ![r objectForKey:@"main event"]) [cnt addObject:[r objectForKey:@"summary"]];
        ce = [cnt objectEnumerator]; while ((x = [ce nextObject])) if ([cnt countForObject:x] > 1) dups++;
        CHECK(dups == 0); } }

  cur = "5. calendar deleted in iCal";
    { NSMutableDictionary *out = [NSMutableDictionary dictionary]; NSDictionary *all = fake_cal(calId); NSEnumerator *de = [all keyEnumerator]; NSString *rid;
      while ((rid = [de nextObject])) [out setObject:[NSNull null] forKey:rid];
      [out setObject:[NSNull null] forKey:fake_cal_id()];
      CHECK(fake_sync(out, calId));
      rc = [cs sync:s stats:&st error:&e];
      CHECK(rc == 0 && st.toServer == 0);
      CHECK(server_count(s, coll) == (int)[files count]);
      CHECK([[[[cs calendars] objectAtIndex:0] objectForKey:@"hidden"] boolValue]); }
  }

cleanup:
  cur = "cleanup";
  CHECK([cs removeFromICal:&e] == 0);
  [cs release];
  { ISyncClient *fc = [[ISyncManager sharedManager] clientWithIdentifier:FAKE]; if (fc) [[ISyncManager sharedManager] unregisterClient:fc]; }
  CHECK(dav_remove_collection(s, coll, &e) == 0);
  [[NSFileManager defaultManager] removeFileAtPath:dir handler:nil];
  [[NSFileManager defaultManager] removeFileAtPath:[dir stringByAppendingString:@".2"] handler:nil];
  dav_session_free(s);
  printf("caltest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  [pool release];
  return fails ? 1 : 0;
}
