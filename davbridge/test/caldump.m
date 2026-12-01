/* caldump [title]: dump the calendar records in Sync Services (test users only). With a title,
 * only that calendar and what hangs off it. A session that takes everything and refuses it all.
 * caldump --delete title: delete that calendar and everything in it from Sync Services (and so
 * from iCal), for cleaning up after tests. Test users only. */
#import <Foundation/Foundation.h>
#import <SyncServices/SyncServices.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <pwd.h>
static NSString *CLIENT = @"org.ppc.caldump";   /* --delete: a fresh one per run (see there) */
static NSString *show(id v) {
  if ([v isKindOfClass:[NSCalendarDate class]])
    return [NSString stringWithFormat:@"<%@ tz=%@>", [v descriptionWithCalendarFormat:@"%Y-%m-%d %H:%M:%S %z"], [[v timeZone] name]];
  if ([v isKindOfClass:[NSDate class]]) return [NSString stringWithFormat:@"<date %@>", v];
  if ([v isKindOfClass:[NSArray class]]) { NSMutableArray *a = [NSMutableArray array]; unsigned i; for (i = 0; i < [v count]; i++) [a addObject:show([v objectAtIndex:i])]; return [NSString stringWithFormat:@"[%@]", [a componentsJoinedByString:@", "]]; }
  if ([v isKindOfClass:[NSData class]]) return [NSString stringWithFormat:@"<data %u bytes>", (unsigned)[v length]];
  return [NSString stringWithFormat:@"%@ (%@)", v, NSStringFromClass([v class])];
}
int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  ISyncManager *m = [ISyncManager sharedManager]; ISyncClient *c; ISyncRecordSnapshot *snap; NSDictionary *all; NSEnumerator *en; NSString *rid;
  NSArray *ents = [NSArray arrayWithObjects:@"com.apple.calendars.Calendar", @"com.apple.calendars.Event", @"com.apple.calendars.Task",
    @"com.apple.calendars.Recurrence", @"com.apple.calendars.AudioAlarm", @"com.apple.calendars.MailAlarm", @"com.apple.calendars.DisplayAlarm",
    @"com.apple.calendars.Organizer", @"com.apple.calendars.Attendee", nil];
  NSMutableSet *keep = nil;
  struct passwd *pw = getpwuid(getuid());
  if (!pw || (strcmp(pw->pw_name, "claude") && strcmp(pw->pw_name, "test"))) { fprintf(stderr, "caldump: test users only\n"); return 2; }
  /* --delete takes everything in a "push everything" sync that pushes nothing: Sync Services then
   * DELETES whatever that client accepted before. A fresh client per run holds nothing. */
  if (argc > 2 && !strcmp(argv[1], "--delete")) CLIENT = [NSString stringWithFormat:@"org.ppc.caldump.del.%d", (int)getpid()];
  c = [m clientWithIdentifier:CLIENT];
  if (!c) {
    NSString *p = @"/tmp/caldump-client.plist"; NSMutableDictionary *e = [NSMutableDictionary dictionary]; unsigned i;
    NSArray *schema = [[NSDictionary dictionaryWithContentsOfFile:@"/System/Library/SyncServices/Schemas/Calendars.syncschema/Contents/Resources/Schema.plist"] objectForKey:@"Entities"];
    for (i = 0; i < [schema count]; i++) {                /* every attribute and relationship of each entity */
      NSDictionary *se = [schema objectAtIndex:i]; NSMutableArray *props = [NSMutableArray arrayWithObject:@"com.apple.syncservices.RecordEntityName"];
      NSArray *as = [se objectForKey:@"Attributes"], *rs = [se objectForKey:@"Relationships"]; unsigned j;
      if (![ents containsObject:[se objectForKey:@"Name"]]) continue;
      for (j = 0; j < [as count]; j++) [props addObject:[[as objectAtIndex:j] objectForKey:@"Name"]];
      for (j = 0; j < [rs count]; j++) [props addObject:[[rs objectAtIndex:j] objectForKey:@"Name"]];
      [e setObject:props forKey:[se objectForKey:@"Name"]];
    }
    [[NSDictionary dictionaryWithObjectsAndKeys:@"app", @"Type", @"caldump", @"DisplayName", e, @"Entities", nil] writeToFile:p atomically:YES];
    c = [m registerClientWithIdentifier:CLIENT descriptionFilePath:p];
  }
  if (argc > 2 && !strcmp(argv[1], "--delete")) {      /* take everything, then delete one calendar's records */
    NSString *t = [NSString stringWithUTF8String:argv[2]]; NSMutableDictionary *got = [NSMutableDictionary dictionary]; NSMutableSet *kill = [NSMutableSet set];
    ISyncSession *ss; ISyncChange *ch; NSEnumerator *ce; BOOL grew = YES; unsigned k;
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeApplication];
    ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
    if (!ss) { fprintf(stderr, "caldump: no session\n"); return 1; }
    [ss clientWantsToPushAllRecordsForEntityNames:ents];
    if (![ss prepareToPullChangesForEntityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]]) { [ss cancelSyncing]; return 1; }
    ce = [ss changeEnumeratorForEntityNames:ents];
    while ((ch = [ce nextObject])) { if ([ch record]) [got setObject:[ch record] forKey:[ch recordIdentifier]];
      [ss clientAcceptedChangesForRecordWithIdentifier:[ch recordIdentifier] formattedRecord:nil newRecordIdentifier:nil]; }
    [ss clientCommittedAcceptedChanges]; [ss finishSyncing];
    ce = [got keyEnumerator];
    while ((rid = [ce nextObject])) if ([[[got objectForKey:rid] objectForKey:@"title"] isEqual:t] && [[[got objectForKey:rid] objectForKey:ISyncRecordEntityNameKey] hasSuffix:@".Calendar"]) [kill addObject:rid];
    while (grew) {
      grew = NO; ce = [got keyEnumerator];
      while ((rid = [ce nextObject])) {
        NSDictionary *r = [got objectForKey:rid]; NSArray *l[3]; int q; unsigned j;
        if ([kill containsObject:rid]) continue;
        l[0] = [r objectForKey:@"calendar"]; l[1] = [r objectForKey:@"owner"]; l[2] = [r objectForKey:@"main event"];
        for (q = 0; q < 3; q++) for (j = 0; j < [l[q] count]; j++) if ([kill containsObject:[l[q] objectAtIndex:j]]) { [kill addObject:rid]; grew = YES; }
      }
    }
    ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
    if (!ss) { fprintf(stderr, "caldump: no second session\n"); return 1; }
    for (k = 0; k < [ents count]; k++) {
      NSString *e = [ents objectAtIndex:k];
      if (![ss shouldPushChangesForEntityName:e]) continue;
      ce = [kill objectEnumerator];
      while ((rid = [ce nextObject])) if ([[[got objectForKey:rid] objectForKey:ISyncRecordEntityNameKey] isEqual:e]) [ss deleteRecordWithIdentifier:rid];
    }
    if ([ss prepareToPullChangesForEntityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]]) {
      ce = [ss changeEnumeratorForEntityNames:ents];
      while ((ch = [ce nextObject])) [ss clientAcceptedChangesForRecordWithIdentifier:[ch recordIdentifier] formattedRecord:nil newRecordIdentifier:nil];
      [ss clientCommittedAcceptedChanges];
    }
    [ss finishSyncing];
    printf("deleted %u records (calendars titled \"%s\" and everything in them)\n", (unsigned)[kill count], argv[2]);
    [m unregisterClient:c];
    return 0;
  }
  {                                                   /* a session that takes nothing: pull, refuse everything */
    ISyncSession *ss; NSMutableDictionary *got = [NSMutableDictionary dictionary]; ISyncChange *ch; NSEnumerator *ce;
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeApplication];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeDevice];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeServer];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypePeer];
    ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
    if (!ss) { fprintf(stderr, "caldump: no session\n"); return 1; }
    [ss clientWantsToPushAllRecordsForEntityNames:ents];  /* slow sync, pushing nothing: we hold nothing */
    if (![ss prepareToPullChangesForEntityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]]) { fprintf(stderr, "caldump: pull timed out\n"); [ss cancelSyncing]; return 1; }
    ce = [ss changeEnumeratorForEntityNames:ents];
    while ((ch = [ce nextObject])) {
      if ([ch record]) [got setObject:[ch record] forKey:[ch recordIdentifier]];
      [ss clientRefusedChangesForRecordWithIdentifier:[ch recordIdentifier]];
    }
    [ss clientCommittedAcceptedChanges];
    [ss finishSyncing];
    all = got; (void)snap;
  }
  if (argc > 1) {                                   /* one calendar and everything under it */
    NSString *t = [NSString stringWithUTF8String:argv[1]]; BOOL grew = YES;
    keep = [NSMutableSet set];
    en = [all keyEnumerator];
    while ((rid = [en nextObject])) { NSDictionary *r = [all objectForKey:rid]; if ([[r objectForKey:@"title"] isEqual:t]) [keep addObject:rid]; }
    while (grew) {
      grew = NO; en = [all keyEnumerator];
      while ((rid = [en nextObject])) {
        NSDictionary *r = [all objectForKey:rid]; NSArray *links[3]; int k; unsigned j;
        if ([keep containsObject:rid]) continue;
        links[0] = [r objectForKey:@"calendar"]; links[1] = [r objectForKey:@"owner"]; links[2] = [r objectForKey:@"main event"];
        for (k = 0; k < 3; k++) for (j = 0; j < [links[k] count]; j++) if ([keep containsObject:[links[k] objectAtIndex:j]]) { [keep addObject:rid]; grew = YES; }
      }
    }
  }
  en = [[[all allKeys] sortedArrayUsingSelector:@selector(compare:)] objectEnumerator];
  while ((rid = [en nextObject])) {
    NSDictionary *r = [all objectForKey:rid]; NSEnumerator *ke; NSString *k;
    if (keep && ![keep containsObject:rid]) continue;
    printf("== %s  %s\n", [rid UTF8String], [[r objectForKey:ISyncRecordEntityNameKey] UTF8String]);
    ke = [[[r allKeys] sortedArrayUsingSelector:@selector(compare:)] objectEnumerator];
    while ((k = [ke nextObject])) if (![k isEqual:ISyncRecordEntityNameKey]) printf("   %s = %s\n", [k UTF8String], [show([r objectForKey:k]) UTF8String]);
  }
  printf("%u records%s\n", (unsigned)[all count], keep ? " in truth (shown: one calendar)" : "");
  [pool release]; return 0;
}
