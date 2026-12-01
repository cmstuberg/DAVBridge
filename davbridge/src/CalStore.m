/* CalStore: server calendars in iCal through Sync Services. See CalStore.h. ObjC 1, 10.4 SDK. */
#import "CalStore.h"
#import "ICMap.h"
#import <SyncServices/SyncServices.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <sys/stat.h>

/* Sync Services' data file: any client's push changes it */
static long truth_mtime(void) {
  struct stat st; NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SyncServices/Local/data.syncdb"];
  return stat([p fileSystemRepresentation], &st) ? -1 : (long)st.st_mtime;
}
static double now_s(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static id first(id a) { return [a isKindOfClass:[NSArray class]] && [a count] ? [a objectAtIndex:0] : nil; }
static int fail(dav_err *err, int code, NSString *msg) {
  if (err) { err->code = code; err->http = 0; snprintf(err->msg, sizeof err->msg, "%s", [msg UTF8String]); }
  return code;
}
static NSString *hex(NSString *s) {
  NSMutableString *h = [NSMutableString string]; const unsigned char *u = (const unsigned char *)[s UTF8String];
  while (u && *u) [h appendFormat:@"%02x", *u++];
  return h;
}
static NSString *new_uid(void) {
  CFUUIDRef u = CFUUIDCreate(NULL); NSString *s = (NSString *)CFUUIDCreateString(NULL, u);
  CFRelease(u); return [s autorelease];
}
static BOOL is_item(NSDictionary *r) {
  NSString *e = [r objectForKey:IC_ENTITY]; return [e isEqualToString:IC_EVENT] || [e isEqualToString:IC_TASK];
}

@interface CalStore (Private)
- (void)log:(NSString *)fmt, ...;
- (BOOL)save;
- (ISyncClient *)client:(dav_err *)err;
- (int)session:(CalStoreStats *)st error:(dav_err *)err;
- (NSString *)mainOf:(NSString *)rid;
- (void)dropObject:(NSString *)mainId toICal:(BOOL)tell;
- (void)removeRecord:(NSString *)rid tell:(BOOL)tell;
- (void)noteSession;
- (void)applyServer:(dav_sync_result *)resp calendar:(NSDictionary *)cc stats:(CalStoreStats *)st;
- (int)firstPull:(dav_session *)s mirror:(dav_mirror *)m calendar:(NSMutableDictionary *)cc stats:(CalStoreStats *)st error:(dav_err *)err;
- (int)serverSync:(dav_session *)s calendar:(unsigned)i stats:(CalStoreStats *)st error:(dav_err *)err;
- (NSDictionary *)serverTokens:(dav_session *)s;
@end

@implementation CalStore

- (id)initWithDirectory:(NSString *)d client:(NSString *)cid account:(NSString *)name error:(dav_err *)err {
  NSFileManager *fm = [NSFileManager defaultManager]; NSDictionary *s;
  if (!(self = [super init])) return nil;
  dir = [d copy]; clientId = [cid copy]; account = [name copy];
  if (![fm fileExistsAtPath:dir]) [fm createDirectoryAtPath:dir attributes:nil];
  [fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"objects"] attributes:nil];
  s = [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"state.archive"]] ?
      [NSKeyedUnarchiver unarchiveObjectWithFile:[dir stringByAppendingPathComponent:@"state.archive"]] : [NSDictionary dictionary];
  if (!s) { fail(err, DAV_EIO, @"can't read the calendar sync state"); [self release]; return nil; }
  records = [[NSMutableDictionary alloc] initWithDictionary:[s objectForKey:@"records"]];
  pending = [[NSMutableDictionary alloc] initWithDictionary:[s objectForKey:@"pending"]];
  objects = [[NSMutableDictionary alloc] initWithDictionary:[s objectForKey:@"objects"]];
  dirty = [[NSMutableSet alloc] initWithArray:[s objectForKey:@"dirty"] ? [s objectForKey:@"dirty"] : [NSArray array]];
  gone = [[NSMutableDictionary alloc] initWithDictionary:[s objectForKey:@"gone"]];
  foreign = [[NSMutableDictionary alloc] initWithDictionary:[s objectForKey:@"foreign"]];
  cals = [[NSMutableArray alloc] init];
  token = [[s objectForKey:@"token"] retain];
  if (!token) token = [[[new_uid() substringToIndex:8] lowercaseString] retain];
  truthTime = [[s objectForKey:@"truthTime"] longValue];
  lastSession = [[s objectForKey:@"lastSession"] doubleValue];
  iCalChanged = truthTime == 0;
  { NSArray *c = [s objectForKey:@"cals"]; unsigned i; for (i = 0; i < [c count]; i++) [cals addObject:[[[c objectAtIndex:i] mutableCopy] autorelease]]; }
  return self;
}
- (void)dealloc {
  [dir release]; [clientId release]; [account release]; [token release]; [label release]; [records release]; [pending release]; [objects release];
  [dirty release]; [gone release]; [cals release]; [foreign release];
  [super dealloc];
}
- (void)setLog:(void (*)(void *, const char *))fn context:(void *)ctx { logfn = fn; logctx = ctx; }
- (void)log:(NSString *)fmt, ... {
  va_list ap; NSString *m;
  if (!logfn) return;
  va_start(ap, fmt); m = [[[NSString alloc] initWithFormat:fmt arguments:ap] autorelease]; va_end(ap);
  logfn(logctx, [m UTF8String]);
}
- (BOOL)save {
  NSDictionary *s = [NSDictionary dictionaryWithObjectsAndKeys:records, @"records", pending, @"pending", objects, @"objects",
                     [dirty allObjects], @"dirty", gone, @"gone", cals, @"cals", token, @"token", foreign, @"foreign",
                     [NSNumber numberWithLong:truthTime], @"truthTime", [NSNumber numberWithDouble:lastSession], @"lastSession", nil];
  return [NSKeyedArchiver archiveRootObject:s toFile:[dir stringByAppendingPathComponent:@"state.archive"]];   /* writes a temp file, then renames */
}
- (NSArray *)calendars { return cals; }
- (void)setLabel:(NSString *)l { [label release]; label = [l copy]; }
- (NSString *)titleFor:(NSString *)name { return [NSString stringWithFormat:@"%@ (%@)", name, label ? label : @"server"]; }

/* ---- the calendars to sync ---- */
- (void)setCalendars:(NSArray *)server {
  unsigned i, j; int next = 1;
  for (i = 0; i < [cals count]; i++) { int n = [[[cals objectAtIndex:i] objectForKey:@"n"] intValue]; if (n >= next) next = n + 1; }
  for (i = 0; i < [server count]; i++) {                 /* new ones */
    NSDictionary *sc = [server objectAtIndex:i]; BOOL have = NO;
    for (j = 0; j < [cals count]; j++) if (dav_url_equal([[sc objectForKey:@"href"] UTF8String], [[[cals objectAtIndex:j] objectForKey:@"href"] UTF8String])) {
      NSMutableDictionary *c = [cals objectAtIndex:j]; have = YES;
      if ([[sc objectForKey:@"name"] length]) [c setObject:[sc objectForKey:@"name"] forKey:@"name"];
      { NSMutableDictionary *cr = [[[records objectForKey:[c objectForKey:@"id"]] mutableCopy] autorelease]; NSString *t = [self titleFor:[c objectForKey:@"name"]];
        if (cr && ![[cr objectForKey:@"title"] isEqual:t]) { [cr setObject:t forKey:@"title"]; [records setObject:cr forKey:[c objectForKey:@"id"]]; [pending setObject:@"push" forKey:[c objectForKey:@"id"]]; } }
    }
    if (!have) {
      NSMutableDictionary *c = [NSMutableDictionary dictionaryWithObjectsAndKeys:[sc objectForKey:@"href"], @"href",
        [[sc objectForKey:@"name"] length] ? [sc objectForKey:@"name"] : @"Calendar", @"name",
        [NSNumber numberWithBool:[[sc objectForKey:@"readOnly"] boolValue]], @"readOnly",
        [NSNumber numberWithInt:next], @"n", [NSString stringWithFormat:@"dvb.%@.cal%d", token, next], @"id", nil];
      NSDictionary *cr = [NSDictionary dictionaryWithObjectsAndKeys:IC_CALENDAR, IC_ENTITY, [self titleFor:[c objectForKey:@"name"]], @"title",
        [NSNumber numberWithBool:[[c objectForKey:@"readOnly"] boolValue]], @"read only", nil];
      next++;
      [cals addObject:c];
      [records setObject:cr forKey:[c objectForKey:@"id"]]; [pending setObject:@"push" forKey:[c objectForKey:@"id"]];
      [self log:@"calendar \"%@\" added; it appears in iCal at the next sync", [self titleFor:[c objectForKey:@"name"]]];
    }
  }
  for (j = [cals count]; j-- > 0; ) {                     /* ones no longer wanted: out of iCal, not off the server */
    NSDictionary *c = [cals objectAtIndex:j]; BOOL still = NO; NSEnumerator *en; NSString *mid;
    for (i = 0; i < [server count]; i++) if (dav_url_equal([[[server objectAtIndex:i] objectForKey:@"href"] UTF8String], [[c objectForKey:@"href"] UTF8String])) still = YES;
    if (still) continue;
    en = [[objects allKeys] objectEnumerator];
    while ((mid = [en nextObject])) if ([[[objects objectForKey:mid] objectForKey:@"cal"] isEqual:[c objectForKey:@"n"]]) [self dropObject:mid toICal:YES];
    [self removeRecord:[c objectForKey:@"id"] tell:YES];
    [[NSFileManager defaultManager] removeFileAtPath:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"mirror%@.state", [c objectForKey:@"n"]]] handler:nil];
    [self log:@"calendar \"%@\" removed from iCal (it stays on the server)", [c objectForKey:@"name"]];
    [cals removeObjectAtIndex:j];
  }
  [self save];
}

/* ---- Sync Services ---- */
- (ISyncClient *)client:(dav_err *)err {
  ISyncManager *m = [ISyncManager sharedManager]; ISyncClient *c;
  if (![m isEnabled]) { fail(err, DAV_EIO, @"Sync Services is turned off on this Mac"); return nil; }
  if ((c = [m clientWithIdentifier:clientId])) return c;
  { NSArray *schema = [[NSDictionary dictionaryWithContentsOfFile:@"/System/Library/SyncServices/Schemas/Calendars.syncschema/Contents/Resources/Schema.plist"] objectForKey:@"Entities"];
    NSMutableDictionary *ents = [NSMutableDictionary dictionary]; NSArray *want = ICMapEntities(); unsigned i, j;
    NSString *p = [dir stringByAppendingPathComponent:@"ClientDescription.plist"]; NSDictionary *desc;
    for (i = 0; i < [schema count]; i++) {                /* every property of each entity this Mac knows */
      NSDictionary *se = [schema objectAtIndex:i]; NSMutableArray *props = [NSMutableArray arrayWithObject:IC_ENTITY];
      NSArray *as = [se objectForKey:@"Attributes"], *rs = [se objectForKey:@"Relationships"];
      if (![want containsObject:[se objectForKey:@"Name"]]) continue;
      for (j = 0; j < [as count]; j++) [props addObject:[[as objectAtIndex:j] objectForKey:@"Name"]];
      for (j = 0; j < [rs count]; j++) [props addObject:[[rs objectAtIndex:j] objectForKey:@"Name"]];
      [ents setObject:props forKey:[se objectForKey:@"Name"]];
    }
    if (![ents count]) { fail(err, DAV_EIO, @"this Mac has no calendar sync schema"); return nil; }
    desc = [NSDictionary dictionaryWithObjectsAndKeys:@"app", @"Type", [NSString stringWithFormat:@"DAV Bridge (%@)", account], @"DisplayName", ents, @"Entities",
            [NSDictionary dictionaryWithObject:[NSArray arrayWithObjects:@"app", @"device", @"server", @"peer", nil] forKey:@"SyncAlertTypes"], @"SyncsWith", nil];
    [desc writeToFile:p atomically:YES];
    NS_DURING
      c = [m registerClientWithIdentifier:clientId descriptionFilePath:p];
    NS_HANDLER
      c = nil; [self log:@"Sync Services refused the client: %@", [localException reason]];
    NS_ENDHANDLER
    if (!c) { fail(err, DAV_EIO, @"couldn't register with Sync Services"); return nil; }
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeApplication];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeDevice];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypeServer];
    [c setShouldSynchronize:YES withClientsOfType:ISyncClientTypePeer];
    [self log:@"registered with Sync Services as %@", clientId];
  }
  return c;
}

- (NSString *)mainOf:(NSString *)rid {
  int guard = 0;
  while (rid && guard++ < 8) {
    NSDictionary *r = [records objectForKey:rid]; NSString *up;
    if (!r) return nil;
    up = first([r objectForKey:@"main event"]); if (!up) up = first([r objectForKey:@"main task"]);
    if (!up && !is_item(r)) up = first([r objectForKey:@"owner"]);
    if (!up) return is_item(r) ? rid : nil;
    rid = up;
  }
  return nil;
}

/* remove a record here; tell = also out of iCal at the next session ("delete:<entity>") */
- (void)removeRecord:(NSString *)rid tell:(BOOL)tell {
  NSString *e = [[records objectForKey:rid] objectForKey:IC_ENTITY];
  [records removeObjectForKey:rid];
  if (tell && e) [pending setObject:[@"delete:" stringByAppendingString:e] forKey:rid]; else [pending removeObjectForKey:rid];
}
/* forget an object here; tell = also take its records out of iCal */
- (void)dropObject:(NSString *)mainId toICal:(BOOL)tell {
  NSDictionary *recs = ICMapObjectRecords(records, mainId); NSEnumerator *en = [recs keyEnumerator]; NSString *rid;
  while ((rid = [en nextObject])) [self removeRecord:rid tell:tell];
  [objects removeObjectForKey:mainId]; [dirty removeObject:mainId];
}

static NSString *cal_of_record(NSDictionary *r) { return first([r objectForKey:@"calendar"]); }

- (int)session:(CalStoreStats *)st error:(dav_err *)err {
  ISyncClient *c = [self client:err]; ISyncSession *ss = nil; NSArray *ents = ICMapEntities(); unsigned i;
  NSMutableArray *changes = [NSMutableArray array]; ISyncChange *ch; NSEnumerator *en;
  NSMutableSet *ourCals = [NSMutableSet set], *calGone = [NSMutableSet set];
  NSMutableDictionary *calIndex = [NSMutableDictionary dictionary];      /* calendar record id -> n */
  if (!c) return err ? err->code : DAV_EIO;
  for (i = 0; i < [cals count]; i++) {
    NSDictionary *cc = [cals objectAtIndex:i];
    if (![[cc objectForKey:@"hidden"] boolValue]) { [ourCals addObject:[cc objectForKey:@"id"]]; [calIndex setObject:[cc objectForKey:@"n"] forKey:[cc objectForKey:@"id"]]; }
  }
  NS_DURING
    ss = [ISyncSession beginSessionWithClient:c entityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]];
  NS_HANDLER
    ss = nil; [self log:@"Sync Services: %@", [localException reason]];
  NS_ENDHANDLER
  if (!ss) return fail(err, DAV_EIO, @"Sync Services is busy or unavailable; will try again");
  /* push: everything (slow sync) or what's pending, owners before what they own */
  for (i = 0; i < [ents count]; i++) {
    NSString *e = [ents objectAtIndex:i]; NSEnumerator *re; NSString *rid;
    if ([ss shouldPushAllRecordsForEntityName:e]) {
      re = [records keyEnumerator];
      while ((rid = [re nextObject])) if ([[[records objectForKey:rid] objectForKey:IC_ENTITY] isEqualToString:e]) { [ss pushChangesFromRecord:[records objectForKey:rid] withIdentifier:rid]; st->ssPushed++; }
      re = [foreign keyEnumerator];                     /* never let a slow sync delete these */
      while ((rid = [re nextObject])) if ([[[foreign objectForKey:rid] objectForKey:IC_ENTITY] isEqualToString:e]) [ss pushChangesFromRecord:[foreign objectForKey:rid] withIdentifier:rid];
    } else if ([ss shouldPushChangesForEntityName:e]) {
      re = [pending keyEnumerator];
      while ((rid = [re nextObject])) {
        NSDictionary *r = [records objectForKey:rid];
        if ([[pending objectForKey:rid] hasPrefix:@"delete:"]) {
          if (!r && [[[pending objectForKey:rid] substringFromIndex:7] isEqualToString:e]) { [ss deleteRecordWithIdentifier:rid]; st->ssPushed++; }
        } else if (r && [[r objectForKey:IC_ENTITY] isEqualToString:e]) { [ss pushChangesFromRecord:r withIdentifier:rid]; st->ssPushed++; }
      }
    }
  }
  if (![ss prepareToPullChangesForEntityNames:ents beforeDate:[NSDate dateWithTimeIntervalSinceNow:120]]) {
    [ss cancelSyncing]; return fail(err, DAV_EIO, @"Sync Services didn't get ready in time; will try again");
  }
  for (i = 0; i < [ents count]; i++) if ([ss shouldReplaceAllRecordsOnClientForEntityName:[ents objectAtIndex:i]]) {
    NSString *e = [ents objectAtIndex:i]; NSEnumerator *re = [[records allKeys] objectEnumerator]; NSString *rid;
    [self log:@"Sync Services asked to start over for %@; the server copy decides", [e pathExtension]];
    if ([e isEqualToString:IC_EVENT] || [e isEqualToString:IC_TASK]) {   /* the server copy will be pushed again */
      while ((rid = [re nextObject])) if ([[[records objectForKey:rid] objectForKey:IC_ENTITY] isEqualToString:e]) [pending setObject:@"push" forKey:rid];
    }
  }
  en = [ss changeEnumeratorForEntityNames:ents];
  while ((ch = [en nextObject])) [changes addObject:ch];
  /* 1. calendars: a deleted one of ours is hidden, never emptied on the server */
  for (i = 0; i < [changes count]; i++) {
    ch = [changes objectAtIndex:i]; NSString *rid = [ch recordIdentifier];
    NSString *e = [ch type] == ISyncChangeTypeDelete ? [[records objectForKey:rid] objectForKey:IC_ENTITY] : [[ch record] objectForKey:IC_ENTITY];
    if (![e isEqualToString:IC_CALENDAR]) continue;
    if ([ourCals containsObject:rid]) {
      if ([ch type] == ISyncChangeTypeDelete) {
        unsigned j;
        for (j = 0; j < [cals count]; j++) if ([[[cals objectAtIndex:j] objectForKey:@"id"] isEqual:rid]) {
          NSMutableDictionary *cc = [cals objectAtIndex:j]; NSEnumerator *oe = [[objects allKeys] objectEnumerator]; NSString *mid;
          [cc setObject:[NSNumber numberWithBool:YES] forKey:@"hidden"];
          while ((mid = [oe nextObject])) if ([[[objects objectForKey:mid] objectForKey:@"cal"] isEqual:[cc objectForKey:@"n"]]) {
            NSDictionary *fo = ICMapObjectRecords(records, mid); NSEnumerator *fe = [fo keyEnumerator]; NSString *x;   /* iCal deletes them; until it says so they're held */
            while ((x = [fe nextObject])) [foreign setObject:[fo objectForKey:x] forKey:x];
            [self dropObject:mid toICal:NO];
          }
          [self log:@"calendar \"%@\" was deleted in iCal: no longer shown on this Mac; its events stay on the server", [cc objectForKey:@"name"]];
        }
        [records removeObjectForKey:rid]; [calGone addObject:rid]; [ourCals removeObject:rid];
      } else [records setObject:[ch record] forKey:rid];             /* renamed or recoloured in iCal: kept here only */
      [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil]; st->ssPulled++;
    } else { [ss clientRefusedChangesForRecordWithIdentifier:rid]; st->refused++; }
    [changes replaceObjectAtIndex:i withObject:[NSNull null]];
  }
  /* records we hold for Sync Services' sake only: keep them current; one coming back into our
   * calendars becomes ours again (a new object) */
  for (i = 0; i < [changes count]; i++) {
    NSString *rid; NSDictionary *r;
    ch = [changes objectAtIndex:i];
    if ((id)ch == [NSNull null] || ![foreign objectForKey:[ch recordIdentifier]]) continue;
    rid = [ch recordIdentifier]; r = [ch record];
    if ([ch type] != ISyncChangeTypeDelete && is_item(r) && [ourCals containsObject:cal_of_record(r)]) {
      NSDictionary *fo = ICMapObjectRecords(foreign, rid); NSEnumerator *fe = [fo keyEnumerator]; NSString *x;
      while ((x = [fe nextObject])) { [records setObject:[foreign objectForKey:x] forKey:x]; [foreign removeObjectForKey:x]; }
      continue;                                            /* handled below as a change to one of ours */
    }
    if ([ch type] == ISyncChangeTypeDelete) [foreign removeObjectForKey:rid]; else [foreign setObject:r forKey:rid];
    [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil];
    [changes replaceObjectAtIndex:i withObject:[NSNull null]];
  }
  /* 2. events and to-dos (main ones before detached ones), then 3. what they own */
  { int pass;
  for (pass = 0; pass < 3; pass++)
  for (i = 0; i < [changes count]; i++) {
    NSString *rid, *e, *mid; NSDictionary *r, *old;
    ch = [changes objectAtIndex:i];
    if ((id)ch == [NSNull null]) continue;
    rid = [ch recordIdentifier]; old = [records objectForKey:rid]; r = [ch record];
    e = [ch type] == ISyncChangeTypeDelete ? [old objectForKey:IC_ENTITY] : [r objectForKey:IC_ENTITY];
    if (pass < 2) {
      BOOL detached;
      if (!([e isEqualToString:IC_EVENT] || [e isEqualToString:IC_TASK])) { if ([ch type] == ISyncChangeTypeDelete && !old) { [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil]; [changes replaceObjectAtIndex:i withObject:[NSNull null]]; } continue; }
      detached = [ch type] == ISyncChangeTypeDelete ? (first([old objectForKey:@"main event"]) || first([old objectForKey:@"main task"])) != nil
                                                     : (first([r objectForKey:@"main event"]) || first([r objectForKey:@"main task"])) != nil;
      if (detached != (pass == 1)) continue;
      if ([ch type] == ISyncChangeTypeDelete) {
        if (old && [ourCals containsObject:cal_of_record(old)]) {
          mid = [self mainOf:rid];
          if ([rid isEqual:mid]) {                         /* the whole object is gone */
            NSDictionary *o = [objects objectForKey:rid];
            if (o) [gone setObject:[o objectForKey:@"cal"] forKey:[o objectForKey:@"uid"]];
            [self dropObject:rid toICal:NO];
          } else { [records removeObjectForKey:rid]; if (mid) [dirty addObject:mid]; }
          st->ssPulled++;
        } else if (old) [records removeObjectForKey:rid];  /* a hidden calendar's, already dropped */
        [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil];
      } else if ([ourCals containsObject:cal_of_record(r)]) {
        NSNumber *n = [calIndex objectForKey:cal_of_record(r)];
        if (old && getenv("CALSTORE_DEBUG")) {
          NSMutableSet *ks = [NSMutableSet setWithArray:[old allKeys]]; NSEnumerator *ke; NSString *k; [ks addObjectsFromArray:[r allKeys]];
          ke = [ks objectEnumerator];
          while ((k = [ke nextObject])) if (![[old objectForKey:k] isEqual:[r objectForKey:k]]) [self log:@"debug: %@ %@: %@ -> %@", [[r objectForKey:IC_ENTITY] pathExtension], k, [old objectForKey:k], [r objectForKey:k]];
        }
        [records setObject:r forKey:rid];
        mid = [self mainOf:rid];
        if ([rid isEqual:mid]) {
          NSMutableDictionary *o = [[[objects objectForKey:rid] mutableCopy] autorelease];
          if (!o) o = [NSMutableDictionary dictionaryWithObjectsAndKeys:new_uid(), @"uid", n, @"cal", nil];
          else if (![[o objectForKey:@"cal"] isEqual:n]) {  /* moved to another of our calendars */
            [gone setObject:[o objectForKey:@"cal"] forKey:[o objectForKey:@"uid"]];
            [o setObject:new_uid() forKey:@"uid"]; [o setObject:n forKey:@"cal"];
          }
          [objects setObject:o forKey:rid];
        }
        if (mid) [dirty addObject:mid];
        [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil]; st->ssPulled++;
      } else if (old && [ourCals containsObject:cal_of_record(old)]) {   /* moved out to one of the user's own calendars */
        mid = [self mainOf:rid];
        if ([rid isEqual:mid]) {                           /* off the server; kept for Sync Services (see foreign) */
          NSDictionary *o = [objects objectForKey:rid], *fo = ICMapObjectRecords(records, rid); NSEnumerator *fe = [fo keyEnumerator]; NSString *x;
          if (o) [gone setObject:[o objectForKey:@"cal"] forKey:[o objectForKey:@"uid"]];
          while ((x = [fe nextObject])) [foreign setObject:[fo objectForKey:x] forKey:x];
          [foreign setObject:r forKey:rid];
          [self dropObject:rid toICal:NO];
        } else { [records removeObjectForKey:rid]; [foreign setObject:r forKey:rid]; if (mid) [dirty addObject:mid]; }
        [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil]; st->ssPulled++;
      } else { [ss clientRefusedChangesForRecordWithIdentifier:rid]; st->refused++; }
      [changes replaceObjectAtIndex:i withObject:[NSNull null]];
    } else {                                               /* recurrences, alarms, people */
      NSString *owner = [ch type] == ISyncChangeTypeDelete ? first([old objectForKey:@"owner"]) : first([r objectForKey:@"owner"]);
      if ([ch type] == ISyncChangeTypeDelete) {
        if (old) { mid = [self mainOf:rid]; [records removeObjectForKey:rid]; if (mid) [dirty addObject:mid]; st->ssPulled++; }
        [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil];
      } else if (owner && [records objectForKey:owner]) {
        if (old && getenv("CALSTORE_DEBUG")) {             /* which fields Sync Services changed (names; test data) */
          NSMutableSet *ks = [NSMutableSet setWithArray:[old allKeys]]; NSEnumerator *ke; NSString *k; [ks addObjectsFromArray:[r allKeys]];
          ke = [ks objectEnumerator];
          while ((k = [ke nextObject])) if (![[old objectForKey:k] isEqual:[r objectForKey:k]]) [self log:@"debug: %@ %@: %@ -> %@", [[r objectForKey:IC_ENTITY] pathExtension], k, [old objectForKey:k], [r objectForKey:k]];
        }
        [records setObject:r forKey:rid];
        if ((mid = [self mainOf:rid])) [dirty addObject:mid];
        [ss clientAcceptedChangesForRecordWithIdentifier:rid formattedRecord:nil newRecordIdentifier:nil]; st->ssPulled++;
      } else { [ss clientRefusedChangesForRecordWithIdentifier:rid]; st->refused++; }
    }
  } }
  [ss clientCommittedAcceptedChanges];
  [ss finishSyncing];
  [pending removeAllObjects];
  { NSEnumerator *de = [calGone objectEnumerator]; NSString *cid; while ((cid = [de nextObject])) [pending removeObjectForKey:cid]; }
  if (![self save]) return fail(err, DAV_EIO, @"couldn't save the calendar sync state");
  return 0;
}

/* ---- the server ---- */
- (NSString *)basePath:(NSString *)uid { return [[dir stringByAppendingPathComponent:@"objects"] stringByAppendingPathComponent:[hex(uid) stringByAppendingString:@".ics"]]; }

/* the server's changes (one mirror sync's result) -> records to push to iCal */
- (void)applyServer:(dav_sync_result *)resp calendar:(NSDictionary *)cc stats:(CalStoreStats *)st {
  NSNumber *n = [cc objectForKey:@"n"]; NSMutableDictionary *byUid = [NSMutableDictionary dictionary]; NSEnumerator *en = [objects keyEnumerator]; NSString *mid; int k;
  while ((mid = [en nextObject])) if ([[[objects objectForKey:mid] objectForKey:@"cal"] isEqual:n]) [byUid setObject:mid forKey:[[objects objectForKey:mid] objectForKey:@"uid"]];
  for (k = 0; k < resp->napply; k++) {
    dav_item *it = &resp->apply[k]; NSString *u = [NSString stringWithUTF8String:it->uid]; NSString *omain = [byUid objectForKey:u];
    if (it->deleted) {
      if (omain) [self dropObject:omain toICal:YES];
      [[NSFileManager defaultManager] removeFileAtPath:[self basePath:u] handler:nil];
    } else {
      dav_comp *c = dav_card_parse(it->data, it->len, NULL);
      NSDictionary *existing = omain ? ICMapObjectRecords(records, omain) : nil, *fresh;
      fresh = c ? ICMapRecords(c, [cc objectForKey:@"id"], [NSString stringWithFormat:@"dvb.%@.%@.%@", token, n, u], existing) : nil;
      if (fresh) {
        NSEnumerator *fe = [fresh keyEnumerator]; NSString *rid; NSString *newMain = ICMapMainId(fresh);
        while ((rid = [fe nextObject])) {
          NSDictionary *was = [records objectForKey:rid];
          if (!was || !ICMapSameRecord(was, [fresh objectForKey:rid])) { [records setObject:[fresh objectForKey:rid] forKey:rid]; [pending setObject:@"push" forKey:rid]; }
        }
        fe = [existing keyEnumerator];
        while ((rid = [fe nextObject])) if (![fresh objectForKey:rid]) [self removeRecord:rid tell:YES];
        if (omain && ![omain isEqual:newMain]) [objects removeObjectForKey:omain];
        [objects setObject:[NSDictionary dictionaryWithObjectsAndKeys:u, @"uid", n, @"cal", nil] forKey:newMain];
        [dirty removeObject:newMain];
        [[NSData dataWithBytes:it->data length:it->len] writeToFile:[self basePath:u] atomically:YES];
        st->fromServer++;
      } else [self log:@"an item on the server has no event or to-do iCal can show; left alone"];
      if (c) dav_comp_free(c);
    }
  }
}

/* A calendar's first sync: events iCal already shows in it (a calendar left in iCal by an earlier
 * install, or one Sync Services merged by title) are matched with the server's (same title and
 * start), and the server's copy wins; only the ones with no match are uploaded. Without this a
 * re-added account would upload every event again as a duplicate. */
static NSString *ident(NSDictionary *r) {
  NSDate *d = [r objectForKey:@"start date"]; if (!d) d = [r objectForKey:@"due date"];
  return [NSString stringWithFormat:@"%@|%lld", [r objectForKey:@"summary"] ? [r objectForKey:@"summary"] : @"", d ? (long long)[d timeIntervalSinceReferenceDate] : 0LL];
}
- (int)firstPull:(dav_session *)s mirror:(dav_mirror *)m calendar:(NSMutableDictionary *)cc stats:(CalStoreStats *)st error:(dav_err *)err {
  dav_sync_result res; int rc, k, linked = 0; NSNumber *n = [cc objectForKey:@"n"];
  NSMutableDictionary *local = [NSMutableDictionary dictionary]; NSEnumerator *en = [objects keyEnumerator]; NSString *mid;
  memset(&res, 0, sizeof res);
  if ((rc = dav_mirror_sync(m, s, NULL, 0, &res, err))) return rc;
  while ((mid = [en nextObject])) {                          /* what iCal shows that isn't on the server yet */
    NSDictionary *o = [objects objectForKey:mid];
    if ([[o objectForKey:@"cal"] isEqual:n] && [dirty containsObject:mid] && [records objectForKey:mid]) [local setObject:mid forKey:ident([records objectForKey:mid])];
  }
  for (k = 0; k < res.napply && [local count]; k++) {
    dav_item *it = &res.apply[k]; dav_comp *c; NSDictionary *r; NSString *key, *lm;
    if (it->deleted || !(c = dav_card_parse(it->data, it->len, NULL))) continue;
    r = ICMapRecords(c, [cc objectForKey:@"id"], @"x", nil);
    key = r ? ident([r objectForKey:ICMapMainId(r)]) : nil;
    if (key && (lm = [local objectForKey:key])) {             /* the same event: link it, the server's copy wins */
      [objects setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:it->uid], @"uid", n, @"cal", nil] forKey:lm];
      [dirty removeObject:lm]; [local removeObjectForKey:key]; linked++;
    }
    dav_comp_free(c);
  }
  [self applyServer:&res calendar:cc stats:st];
  dav_sync_result_free(&res);
  [cc setObject:[NSNumber numberWithBool:YES] forKey:@"synced"];
  if (linked || [local count]) [self log:@"first sync of \"%@\": %d events already in iCal matched the server's, %u to upload", [cc objectForKey:@"name"], linked, (unsigned)[local count]];
  return 0;
}

- (int)serverSync:(dav_session *)s calendar:(unsigned)ci stats:(CalStoreStats *)st error:(dav_err *)err {
  NSMutableDictionary *cc = [cals objectAtIndex:ci]; NSNumber *n = [cc objectForKey:@"n"]; BOOL ro = [[cc objectForKey:@"readOnly"] boolValue];
  dav_mirror *m; dav_item *items; int nitems = 0, rc, k; dav_sync_result res; NSMutableArray *sent = [NSMutableArray array];
  NSEnumerator *en; NSString *mid, *uid; NSMutableDictionary *byUid = [NSMutableDictionary dictionary];
  m = dav_mirror_open([[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"mirror%@.state", n]] fileSystemRepresentation],
                      [[cc objectForKey:@"href"] UTF8String], DAV_CALDAV, err);
  if (!m) return err ? err->code : DAV_EIO;
  if (![[cc objectForKey:@"synced"] boolValue]) {
    if (*dav_mirror_token(m) || dav_mirror_count(m)) [cc setObject:[NSNumber numberWithBool:YES] forKey:@"synced"];   /* synced before this was kept */
    else if ((rc = [self firstPull:s mirror:m calendar:cc stats:st error:err])) { dav_mirror_close(m); return rc; }
  }
  en = [objects keyEnumerator];
  while ((mid = [en nextObject])) if ([[[objects objectForKey:mid] objectForKey:@"cal"] isEqual:n]) [byUid setObject:mid forKey:[[objects objectForKey:mid] objectForKey:@"uid"]];
  items = calloc([dirty count] + [gone count] + 1, sizeof *items);
  en = [[dirty allObjects] objectEnumerator];
  while ((mid = [en nextObject])) {                        /* what iCal changed */
    NSDictionary *o = [objects objectForKey:mid]; NSData *base; dav_comp *bc = NULL; char *data; size_t len;
    if (!o || ![[o objectForKey:@"cal"] isEqual:n]) continue;
    uid = [o objectForKey:@"uid"];
    base = [NSData dataWithContentsOfFile:[self basePath:uid]];
    if (base) bc = dav_card_parse([base bytes], [base length], NULL);
    if (ro) {                                              /* a read-only calendar: the server's copy goes back */
      if (bc) {
        NSDictionary *back = ICMapRecords(bc, [cc objectForKey:@"id"], [NSString stringWithFormat:@"dvb.%@.%@.%@", token, n, uid], ICMapObjectRecords(records, mid));
        NSEnumerator *be = [back keyEnumerator]; NSString *rid;
        while ((rid = [be nextObject])) { [records setObject:[back objectForKey:rid] forKey:rid]; [pending setObject:@"push" forKey:rid]; }
      } else [self dropObject:mid toICal:YES];
      [self log:@"\"%@\" is read-only: an edit made in iCal was undone", [cc objectForKey:@"name"]];
      [dirty removeObject:mid]; if (bc) dav_comp_free(bc); continue;
    }
    data = ICMapWrite(ICMapObjectRecords(records, mid), bc, [uid UTF8String], &len);
    if (bc) dav_comp_free(bc);
    if (!data) { [dirty removeObject:mid]; continue; }
    if (base && ![ICMapLastChanges() count]) { free(data); [dirty removeObject:mid]; continue; }   /* nothing the server holds changed */
    if (base) [self log:@"sending an edited event (changed: %@)", [ICMapLastChanges() componentsJoinedByString:@", "]];
    items[nitems].uid = strdup([uid UTF8String]); items[nitems].data = data; items[nitems].len = len; nitems++;
    [sent addObject:mid];
  }
  en = [[gone allKeys] objectEnumerator];
  while ((uid = [en nextObject])) if ([[gone objectForKey:uid] isEqual:n]) {
    if (!ro) { items[nitems].uid = strdup([uid UTF8String]); items[nitems].deleted = 1; nitems++; }
    else [gone removeObjectForKey:uid];
  }
  memset(&res, 0, sizeof res);
  rc = dav_mirror_sync(m, s, items, nitems, &res, err);
  if (!rc) {
    for (k = 0; k < nitems; k++) {                         /* what we sent is the server's copy now */
      NSString *u = [NSString stringWithUTF8String:items[k].uid];
      if (items[k].deleted) { [gone removeObjectForKey:u]; [[NSFileManager defaultManager] removeFileAtPath:[self basePath:u] handler:nil]; }
      else [[NSData dataWithBytes:items[k].data length:items[k].len] writeToFile:[self basePath:u] atomically:YES];
    }
    [dirty minusSet:[NSSet setWithArray:sent]];
    st->toServer += nitems; st->conflicts += res.conflicts;
    [self applyServer:&res calendar:cc stats:st];
  }
  for (k = 0; k < nitems; k++) { free(items[k].uid); free(items[k].data); }
  free(items);
  dav_sync_result_free(&res);
  dav_mirror_close(m);
  if (![self save] && !rc) rc = fail(err, DAV_EIO, @"couldn't save the calendar sync state");
  return rc;
}

/* every calendar's current sync token, in one request on the calendar home (the parent of our
 * calendars' URLs: so no discovery); href -> token; nil if the server won't say */
- (NSDictionary *)serverTokens:(dav_session *)s {
  NSMutableDictionary *t = [NSMutableDictionary dictionary]; dav_collection *v; int n, i; dav_err e; NSString *home;
  if (![cals count]) return nil;
  { char buf[1024]; size_t l; char *slash;                /* "https://h/a/b/cal/" -> "https://h/a/b/" */
    snprintf(buf, sizeof buf, "%s", [[[cals objectAtIndex:0] objectForKey:@"href"] UTF8String]);
    l = strlen(buf); while (l && buf[l - 1] == '/') buf[--l] = 0;
    if (!(slash = strrchr(buf, '/')) || slash < strstr(buf, "://") + 3) return nil;
    slash[1] = 0;
    home = [NSString stringWithUTF8String:buf]; }
  memset(&e, 0, sizeof e);
  if (dav_set_home(s, DAV_CALDAV, [home UTF8String]) || dav_list_collections(s, DAV_CALDAV, &v, &n, &e)) return nil;
  for (i = 0; i < n; i++) if (v[i].sync_token && *v[i].sync_token) [t setObject:[NSString stringWithUTF8String:v[i].sync_token] forKey:[NSString stringWithUTF8String:v[i].href]];
  dav_collections_free(v, n);
  return t;
}

- (int)sync:(dav_session *)s stats:(CalStoreStats *)st error:(dav_err *)err {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; double t0 = now_s(); int rc = 0; unsigned i;
  memset(st, 0, sizeof *st);
  if (iCalChanged || [pending count] || t0 - lastSession > 600 || truth_mtime() != truthTime) {   /* 1. iCal's changes in, pending out */
    iCalChanged = NO;
    if ((rc = [self session:st error:err])) { iCalChanged = YES; goto out; }
    [self noteSession];
  }
  { NSDictionary *tokens = [cals count] > 1 ? [self serverTokens:s] : nil;  /* 2. each server calendar that changed */
  for (i = 0; i < [cals count]; i++) {
    NSDictionary *cc = [cals objectAtIndex:i]; BOOL local = NO; NSEnumerator *le; NSString *x;
    if ([[cc objectForKey:@"hidden"] boolValue]) continue;
    le = [dirty objectEnumerator]; while ((x = [le nextObject])) if ([[[objects objectForKey:x] objectForKey:@"cal"] isEqual:[cc objectForKey:@"n"]]) local = YES;
    le = [gone objectEnumerator]; while ((x = [le nextObject])) if ([x isEqual:[cc objectForKey:@"n"]]) local = YES;
    if (tokens && !local) {                                                  /* the same token as our last sync: nothing new */
      NSString *tok = nil; NSEnumerator *te = [tokens keyEnumerator]; NSString *h;
      while ((h = [te nextObject])) if (dav_url_equal([h UTF8String], [[cc objectForKey:@"href"] UTF8String])) tok = [tokens objectForKey:h];
      if (tok) {
        dav_mirror *m = dav_mirror_open([[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"mirror%@.state", [cc objectForKey:@"n"]]] fileSystemRepresentation],
                                        [[cc objectForKey:@"href"] UTF8String], DAV_CALDAV, NULL);
        BOOL same = m && *dav_mirror_token(m) && !strcmp(dav_mirror_token(m), [tok UTF8String]);
        if (m) dav_mirror_close(m);
        if (same) { st->calendars++; continue; }
      }
    }
    if ((rc = [self serverSync:s calendar:i stats:st error:err])) goto out;
    st->calendars++;
  } }
  if ([pending count]) {                                                  /* 3. the server's changes to iCal */
    if ((rc = [self session:st error:err])) goto out;
    [self noteSession];
  }
  st->seconds = now_s() - t0;
  [self log:@"calendars: %d to the server, %d from it, %d conflicts; Sync Services %d pushed, %d taken, %d refused (not ours) in %.2f s",
        st->toServer, st->fromServer, st->conflicts, st->ssPushed, st->ssPulled, st->refused, st->seconds];
out:
  [pool release];
  return rc;
}

/* after a session: remember the data file's time, unless a change could hide in the same second */
- (void)noteSession {
  long m = truth_mtime(); double t = now_s();
  lastSession = t;
  truthTime = (m >= 0 && m < (long)t - 1) ? m : 0;
  iCalChanged = truthTime == 0;
  [self save];
}
- (void)watchICal {
  dav_err e; ISyncClient *c = [self client:&e];
  if (c) [c setSyncAlertHandler:self selector:@selector(client:mightWantToSyncEntityNames:)];
}
- (void)client:(ISyncClient *)c mightWantToSyncEntityNames:(NSArray *)names {
  (void)c; (void)names;
  iCalChanged = YES;
  [[NSNotificationCenter defaultCenter] postNotificationName:CalStoreICalChanged object:self];
}

- (int)removeFromICal:(dav_err *)err {
  NSEnumerator *en = [[records allKeys] objectEnumerator]; NSString *rid; CalStoreStats st; int rc; ISyncClient *c;
  memset(&st, 0, sizeof st);
  while ((rid = [en nextObject])) [self removeRecord:rid tell:YES];
  [objects removeAllObjects]; [dirty removeAllObjects];
  if ((rc = [self session:&st error:err])) return rc;
  if ((c = [[ISyncManager sharedManager] clientWithIdentifier:clientId])) [[ISyncManager sharedManager] unregisterClient:c];
  [self log:@"calendars taken out of iCal (%d records); they stay on the server", st.ssPushed];
  return 0;
}

@end
