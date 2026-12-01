/* icaltest: ICMap tests (no calendar store is touched).
 *   icaltest test/events/<files>.ics
 * Every file: records come out, an unchanged write is content-identical with no changes listed,
 * re-reading gives the same records, and a from-scratch write reads back the same. Then edits
 * on particular files, checking that only the edited lines change. */
#import <Foundation/Foundation.h>
#import "ICMap.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static int checks, fails; static const char *cur = "";
#define CHECK(...) do { checks++; if (!(__VA_ARGS__)) { fails++; printf("FAIL %s:%d [%s]: %s\n", __FILE__, __LINE__, cur, #__VA_ARGS__); } } while (0)

static NSArray *unfolded(const char *data, size_t n) {           /* 10.4: no stringByReplacing... */
  NSMutableString *s = [[[NSMutableString alloc] initWithBytes:data length:n encoding:NSUTF8StringEncoding] autorelease];
  [s replaceOccurrencesOfString:@"\r\n " withString:@"" options:0 range:NSMakeRange(0, [s length])];
  [s replaceOccurrencesOfString:@"\r\n\t" withString:@"" options:0 range:NSMakeRange(0, [s length])];
  return [s componentsSeparatedByString:@"\r\n"];
}
static BOOL has(const char *data, size_t n, const char *line) { return [unfolded(data, n) containsObject:[NSString stringWithUTF8String:line]]; }
static int count_lines(const char *data, size_t n, const char *prefix) {
  NSArray *l = unfolded(data, n); unsigned i; int c = 0;
  for (i = 0; i < [l count]; i++) if ([[l objectAtIndex:i] hasPrefix:[NSString stringWithUTF8String:prefix]]) c++;
  return c;
}
static NSString *changes(void) { return [ICMapLastChanges() componentsJoinedByString:@","]; }
static BOOL same_sets(NSDictionary *a, NSDictionary *b, BOOL verbose) {
  NSEnumerator *en = [a keyEnumerator]; NSString *k; BOOL ok = [a count] == [b count];
  if (!ok && verbose) printf("   record count %u vs %u\n", (unsigned)[a count], (unsigned)[b count]);
  while ((k = [en nextObject])) {
    if (![b objectForKey:k]) { if (verbose) printf("   missing %s\n", [k UTF8String]); ok = NO; continue; }
    if (!ICMapSameRecord([a objectForKey:k], [b objectForKey:k])) {
      ok = NO;
      if (verbose) printf("   differs %s:\n     %s\n     %s\n", [k UTF8String], [[[a objectForKey:k] description] UTF8String], [[[b objectForKey:k] description] UTF8String]);
    }
  }
  return ok;
}
static NSMutableDictionary *mutable_records(NSDictionary *r) {
  NSMutableDictionary *m = [NSMutableDictionary dictionary]; NSEnumerator *en = [r keyEnumerator]; NSString *k;
  while ((k = [en nextObject])) [m setObject:[[[r objectForKey:k] mutableCopy] autorelease] forKey:k];
  return m;
}

static void file_tests(const char *path) {
  NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
  dav_comp *c = d ? dav_card_parse([d bytes], [d length], NULL) : NULL, *c2;
  NSDictionary *recs, *recs2; char *out; size_t n; const char *uid;
  cur = strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
  CHECK(c != NULL); if (!c) return;
  uid = dav_object_uid(c);
  recs = ICMapRecords(c, @"cal1", @"p", nil);
  CHECK(recs != nil && ICMapMainId(recs) != nil); if (!recs) { dav_comp_free(c); return; }
  out = ICMapWrite(recs, c, uid, &n);
  CHECK(out && dav_card_same([d bytes], [d length], out, n) == 1);
  CHECK([ICMapLastChanges() count] == 0);
  if ([ICMapLastChanges() count]) printf("   unchanged write changed: %s\n", [changes() UTF8String]);
  c2 = out ? dav_card_parse(out, n, NULL) : NULL;
  recs2 = c2 ? ICMapRecords(c2, @"cal1", @"p", recs) : nil;
  CHECK(recs2 && same_sets(recs, recs2, YES));
  free(out); if (c2) dav_comp_free(c2);
  /* from scratch (what a new event from iCal becomes), read back */
  out = ICMapWrite(recs, NULL, uid, &n);
  c2 = out ? dav_card_parse(out, n, NULL) : NULL;
  recs2 = c2 ? ICMapRecords(c2, @"cal1", @"p", recs) : nil;
  CHECK(recs2 && same_sets(recs, recs2, YES));
  free(out); if (c2) dav_comp_free(c2);
  dav_comp_free(c);
}

static dav_comp *load(const char *dir, const char *name, NSData **data) {
  NSString *p = [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:[NSString stringWithUTF8String:name]];
  NSData *d = [NSData dataWithContentsOfFile:p];
  if (data) *data = d;
  return d ? dav_card_parse([d bytes], [d length], NULL) : NULL;
}

static void edit_tests(const char *dir) {
  dav_comp *c; NSMutableDictionary *m; NSString *mid; char *out; size_t n; NSData *d;

  cur = "edit simple-tz";
  if ((c = load(dir, "simple-tz.ics", &d))) {
    m = mutable_records(ICMapRecords(c, @"cal1", @"p", nil)); mid = ICMapMainId(m);
    [[m objectForKey:mid] setObject:@"Dentist, then coffee" forKey:@"summary"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"SUMMARY"]);
    CHECK(has(out, n, "SUMMARY:Dentist\\, then coffee"));
    CHECK(has(out, n, "CATEGORIES:Health,Errands") && has(out, n, "X-MOZ-GENERATION:3") && has(out, n, "SEQUENCE:2"));
    CHECK(has(out, n, "DTSTART;TZID=America/New_York:20261203T093000"));
    CHECK(!has(out, n, "DTSTAMP:20261120T100000Z"));          /* restamped */
    free(out);
    /* an hour later, as iCal would hand it back (its own zone object, same name) */
    [[m objectForKey:mid] setObject:[[[m objectForKey:mid] objectForKey:@"start date"] dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"start date"];
    [[m objectForKey:mid] setObject:[[[m objectForKey:mid] objectForKey:@"end date"] dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"end date"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK(has(out, n, "DTSTART;TZID=America/New_York:20261203T103000") && has(out, n, "DTEND;TZID=America/New_York:20261203T113000"));
    CHECK(count_lines(out, n, "BEGIN:VTIMEZONE") == 1);       /* the server's VTIMEZONE serves */
    CHECK(has(out, n, "SEQUENCE:3"));
    free(out); dav_comp_free(c);
  }

  cur = "edit weekly-exceptions";
  if ((c = load(dir, "weekly-exceptions.ics", &d))) {
    NSDictionary *r0 = ICMapRecords(c, @"cal1", @"p", nil); NSString *det = nil; NSArray *dl; NSMutableArray *ex;
    m = mutable_records(r0); mid = ICMapMainId(m);
    dl = [[m objectForKey:mid] objectForKey:@"detached events"];
    CHECK([dl count] == 1); if ([dl count]) det = [dl objectAtIndex:0];
    CHECK([[[m objectForKey:mid] objectForKey:@"exception dates"] count] == 3);
    CHECK([[[m objectForKey:det] objectForKey:@"summary"] isEqualToString:@"Choir (in the church hall)"]);
    { NSDictionary *rec = [m objectForKey:[[[m objectForKey:mid] objectForKey:@"recurrences"] objectAtIndex:0]];
      CHECK([[rec objectForKey:@"frequency"] isEqualToString:@"weekly"]);
      CHECK([[rec objectForKey:@"bydaydays"] isEqual:[NSArray arrayWithObjects:@"monday", @"wednesday", nil]]); }
    /* skip one more occurrence */
    ex = [[[[m objectForKey:mid] objectForKey:@"exception dates"] mutableCopy] autorelease];
    [ex addObject:[[[m objectForKey:mid] objectForKey:@"start date"] dateByAddingYears:0 months:0 days:7 hours:0 minutes:0 seconds:0]];
    [[m objectForKey:mid] setObject:ex forKey:@"exception dates"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"EXDATE"]);
    CHECK(has(out, n, "EXDATE;TZID=Europe/Berlin:20261109T190000"));
    CHECK(has(out, n, "RECURRENCE-ID;TZID=Europe/Berlin:20261118T190000") && has(out, n, "LOCATION:Church hall"));
    CHECK(has(out, n, "X-WR-ALARMUID:7E1C0F45-AAAA-4C5A-9B2E-1D3C2B1A0F11"));    /* the alarm, kept as is */
    free(out);
    /* iCal hands exception dates back in the Mac's zone: written in the event's zone anyway */
    { NSMutableArray *ex2 = [[[[m objectForKey:mid] objectForKey:@"exception dates"] mutableCopy] autorelease]; NSCalendarDate *x = [[[ex2 lastObject] copy] autorelease];
      [x setTimeZone:[NSTimeZone timeZoneWithName:@"America/Denver"]]; [ex2 replaceObjectAtIndex:[ex2 count] - 1 withObject:x];
      [ex2 addObject:[[[m objectForKey:mid] objectForKey:@"start date"] dateByAddingYears:0 months:0 days:14 hours:0 minutes:0 seconds:0]];
      [[m objectForKey:mid] setObject:ex2 forKey:@"exception dates"];
      out = ICMapWrite(m, c, dav_object_uid(c), &n);
      CHECK(has(out, n, "EXDATE;TZID=Europe/Berlin:20261109T190000") && count_lines(out, n, "BEGIN:VTIMEZONE") == 1 && count_lines(out, n, "EXDATE;TZID=America/Denver") == 0);
      free(out); }
    /* drop the changed occurrence */
    m = mutable_records(r0);
    [[m objectForKey:mid] setObject:[NSArray array] forKey:@"detached events"]; [m removeObjectForKey:det];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"RECURRENCE-ID"]);
    CHECK(count_lines(out, n, "BEGIN:VEVENT") == 1);
    free(out);
    /* a new changed occurrence from iCal */
    m = mutable_records(r0);
    { NSMutableDictionary *nd = [[[m objectForKey:det] mutableCopy] autorelease]; NSCalendarDate *od = [[[m objectForKey:mid] objectForKey:@"start date"] dateByAddingYears:0 months:0 days:2 hours:0 minutes:0 seconds:0];
      [nd setObject:od forKey:@"original date"]; [nd setObject:od forKey:@"start date"];
      [nd setObject:[od dateByAddingYears:0 months:0 days:0 hours:3 minutes:0 seconds:0] forKey:@"end date"];
      [nd setObject:@"Choir (long)" forKey:@"summary"]; [nd removeObjectForKey:@"location"];
      [m setObject:nd forKey:@"ical-new-det"];
      [[m objectForKey:mid] setObject:[NSArray arrayWithObjects:det, @"ical-new-det", nil] forKey:@"detached events"]; }
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"RECURRENCE-ID"]);
    CHECK(count_lines(out, n, "BEGIN:VEVENT") == 3 && has(out, n, "RECURRENCE-ID;TZID=Europe/Berlin:20261104T190000") && has(out, n, "SUMMARY:Choir (long)"));
    { dav_comp *c2 = dav_card_parse(out, n, NULL); NSDictionary *back = ICMapRecords(c2, @"cal1", @"p", m);
      CHECK(back && [back objectForKey:@"ical-new-det"] && same_sets(m, back, YES)); dav_comp_free(c2); }
    free(out); dav_comp_free(c);
  }

  cur = "edit alarms";
  if ((c = load(dir, "alarms.ics", &d))) {
    NSString *a1;
    m = mutable_records(ICMapRecords(c, @"cal1", @"p", nil)); mid = ICMapMainId(m);
    CHECK([[[m objectForKey:mid] objectForKey:@"display alarms"] count] == 3);
    CHECK([[[m objectForKey:mid] objectForKey:@"audio alarms"] count] == 1 && [[[m objectForKey:mid] objectForKey:@"mail alarms"] count] == 1);
    a1 = [[[m objectForKey:mid] objectForKey:@"display alarms"] objectAtIndex:0];
    CHECK([[[m objectForKey:a1] objectForKey:@"triggerduration"] intValue] == -900);
    { NSString *a3 = [[[m objectForKey:mid] objectForKey:@"display alarms"] objectAtIndex:2];
      CHECK([[[m objectForKey:a3] objectForKey:@"triggerduration"] intValue] == 3900);       /* RELATED=END: 1 h + 5 min */
      CHECK([[[m objectForKey:a3] objectForKey:@"repeat count"] intValue] == 2); }
    [[m objectForKey:a1] setObject:[NSNumber numberWithInt:-1200] forKey:@"triggerduration"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"VALARM"]);
    CHECK(count_lines(out, n, "BEGIN:VALARM") == 6 && has(out, n, "TRIGGER:-PT20M") && !has(out, n, "TRIGGER:-PT15M"));
    CHECK(has(out, n, "ACTION:PROCEDURE") && has(out, n, "TRIGGER;RELATED=END:PT5M") && has(out, n, "ATTACH;VALUE=URI:Basso"));
    free(out); dav_comp_free(c);
  }

  cur = "edit attendees";
  if ((c = load(dir, "attendees.ics", &d))) {
    NSArray *as; unsigned i; NSString *ann = nil;
    m = mutable_records(ICMapRecords(c, @"cal1", @"p", nil)); mid = ICMapMainId(m);
    as = [[m objectForKey:mid] objectForKey:@"attendees"];
    CHECK([as count] == 3);
    for (i = 0; i < [as count]; i++) if ([[[m objectForKey:[as objectAtIndex:i]] objectForKey:@"email"] isEqual:@"ann@example.org"]) ann = [as objectAtIndex:i];
    CHECK(ann && [[[m objectForKey:ann] objectForKey:@"status"] isEqual:@"accepted"] && [[[m objectForKey:ann] objectForKey:@"role"] isEqual:@"requiredparticipant"]);
    CHECK([[[m objectForKey:[[[m objectForKey:mid] objectForKey:@"organizer"] objectAtIndex:0]] objectForKey:@"common name"] isEqual:@"Boss, The"]);
    [[m objectForKey:ann] setObject:@"declined" forKey:@"status"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"ATTENDEE"]);
    CHECK(has(out, n, "ATTENDEE;CN=Ann Example;ROLE=REQ-PARTICIPANT;PARTSTAT=DECLINED;RSVP=TRUE:mailto:ann@example.org"));
    CHECK(has(out, n, "ATTENDEE;ROLE=OPT-PARTICIPANT;PARTSTAT=TENTATIVE;X-NUM-GUESTS=0:mailto:bob@example.org"));
    CHECK(has(out, n, "ORGANIZER;CN=\"Boss, The\":mailto:boss@example.org"));
    free(out); dav_comp_free(c);
  }

  cur = "edit odd";
  if ((c = load(dir, "odd.ics", &d))) {
    m = mutable_records(ICMapRecords(c, @"cal1", @"p", nil)); mid = ICMapMainId(m);
    CHECK(![[m objectForKey:mid] objectForKey:@"recurrences"]);                  /* HOURLY: iCal can't show it */
    CHECK([[[[m objectForKey:mid] objectForKey:@"start date"] timeZone] isEqual:[NSTimeZone timeZoneWithName:@"America/Los_Angeles"]]);
    [[m objectForKey:mid] setObject:@"Standup (moved room)" forKey:@"summary"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"SUMMARY"]);
    CHECK(has(out, n, "RRULE:FREQ=HOURLY;INTERVAL=4;COUNT=3") && has(out, n, "X-MICROSOFT-CDO-BUSYSTATUS:BUSY"));
    CHECK(has(out, n, "ATTACH;FMTTYPE=application/pdf:https://example.org/agenda.pdf") && has(out, n, "METHOD:PUBLISH"));
    CHECK(has(out, n, "DTSTART;TZID=Pacific Standard Time:20261209T090000"));
    free(out); dav_comp_free(c);
  }

  cur = "edit monthly-allday-until";
  if ((c = load(dir, "monthly-allday-until.ics", &d))) {
    NSDictionary *rec;
    m = mutable_records(ICMapRecords(c, @"cal1", @"p", nil)); mid = ICMapMainId(m);
    CHECK([[[m objectForKey:mid] objectForKey:@"all day"] boolValue]);
    rec = [m objectForKey:[[[m objectForKey:mid] objectForKey:@"recurrences"] objectAtIndex:0]];
    CHECK([[rec objectForKey:@"bymonthday"] isEqual:[NSArray arrayWithObject:[NSNumber numberWithInt:1]]]);
    [[m objectForKey:[[[m objectForKey:mid] objectForKey:@"recurrences"] objectAtIndex:0]] setObject:[NSNumber numberWithInt:2] forKey:@"interval"];
    out = ICMapWrite(m, c, dav_object_uid(c), &n);
    CHECK([changes() isEqualToString:@"RRULE"]);
    CHECK(has(out, n, "RRULE:FREQ=MONTHLY;INTERVAL=2;UNTIL=20271201;BYMONTHDAY=1"));
    CHECK(has(out, n, "DTSTART;VALUE=DATE:20261201"));
    free(out); dav_comp_free(c);
  }

  cur = "new event";
  { NSMutableDictionary *ev = [NSMutableDictionary dictionary], *rec = [NSMutableDictionary dictionary], *al = [NSMutableDictionary dictionary], *all = [NSMutableDictionary dictionary];
    NSTimeZone *den = [NSTimeZone timeZoneWithName:@"America/Denver"]; dav_comp *c2;
    NSCalendarDate *s = [NSCalendarDate dateWithYear:2026 month:12 day:2 hour:14 minute:0 second:0 timeZone:den];
    [ev setObject:IC_EVENT forKey:IC_ENTITY]; [ev setObject:@"From iCal" forKey:@"summary"]; [ev setObject:s forKey:@"start date"];
    [ev setObject:[s dateByAddingYears:0 months:0 days:0 hours:1 minutes:0 seconds:0] forKey:@"end date"];
    [ev setObject:[NSArray arrayWithObject:@"cal1"] forKey:@"calendar"]; [ev setObject:[NSArray arrayWithObject:@"r1"] forKey:@"recurrences"];
    [ev setObject:[NSArray arrayWithObject:@"a1"] forKey:@"display alarms"];
    [rec setObject:IC_RECUR forKey:IC_ENTITY]; [rec setObject:@"weekly" forKey:@"frequency"]; [rec setObject:[NSNumber numberWithInt:1] forKey:@"interval"];
    [rec setObject:[NSNumber numberWithInt:6] forKey:@"count"]; [rec setObject:[NSArray arrayWithObject:@"e1"] forKey:@"owner"];
    [al setObject:IC_DALARM forKey:IC_ENTITY]; [al setObject:[NSNumber numberWithInt:-900] forKey:@"triggerduration"]; [al setObject:[NSArray arrayWithObject:@"e1"] forKey:@"owner"];
    [all setObject:ev forKey:@"e1"]; [all setObject:rec forKey:@"r1"]; [all setObject:al forKey:@"a1"];
    out = ICMapWrite(all, NULL, "new-uid-1", &n);
    CHECK(out && has(out, n, "UID:new-uid-1") && has(out, n, "DTSTART;TZID=America/Denver:20261202T140000"));
    CHECK(has(out, n, "RRULE:FREQ=WEEKLY;COUNT=6") && has(out, n, "TRIGGER:-PT15M"));
    CHECK(has(out, n, "TZID:America/Denver") && has(out, n, "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU") && has(out, n, "RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU"));
    CHECK(has(out, n, "DTSTART:19700308T020000") && has(out, n, "TZOFFSETTO:-0600"));
    c2 = out ? dav_card_parse(out, n, NULL) : NULL;
    { NSDictionary *back = c2 ? ICMapRecords(c2, @"cal1", @"p", all) : nil; CHECK(back && same_sets(all, back, YES)); }
    if (getenv("ICALTEST_SHOW")) fwrite(out, 1, n, stdout);
    free(out); if (c2) dav_comp_free(c2);
  }

  cur = "dates";
  { BOOL ad; NSCalendarDate *f = ICMapParseDate("20261206T080000", NULL, NO, NULL, &ad), *a = ICMapParseDate("20261224", NULL, YES, NULL, &ad);
    CHECK(f && [[f timeZone] isEqual:[NSTimeZone localTimeZone]] && [f hourOfDay] == 8);
    CHECK(a && ad && [a hourOfDay] == 12 && [[[a timeZone] name] isEqualToString:@"GMT"]);
    CHECK(ICMapParseDate("20261209T090000", "Pacific Standard Time", NO, NULL, NULL) != nil);
    CHECK([[ICMapParseDate("20261209T090000", "/mozilla.org/20050126_1/Europe/Berlin", NO, NULL, NULL) timeZone] isEqual:[NSTimeZone timeZoneWithName:@"Europe/Berlin"]]); }
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; int i; char dir[1024] = ".";
  for (i = 1; i < argc; i++) {
    NSAutoreleasePool *p2 = [[NSAutoreleasePool alloc] init];
    file_tests(argv[i]);
    if (strrchr(argv[i], '/')) { size_t l = (size_t)(strrchr(argv[i], '/') - argv[i]); if (l < sizeof dir) { memcpy(dir, argv[i], l); dir[l] = 0; } }
    [p2 release];
  }
  edit_tests(dir);
  printf("icaltest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  [pool release];
  return fails ? 1 : 0;
}
