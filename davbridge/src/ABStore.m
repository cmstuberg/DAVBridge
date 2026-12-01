/* ABStore: Address Book as the local side of a libppcdav mirror. See ABStore.h. */
#import "ABStore.h"
#import "ABMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <sys/time.h>

int ABStoreIsGroupCard(const dav_comp *card) { return ABMapIsGroupCard(card); }

static int fail(dav_err *e, int code, NSString *msg) {
  if (e) { e->code = code; e->http = 0; snprintf(e->msg, sizeof e->msg, "%s", [msg UTF8String]); }
  return code;
}
static double now_s(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
static NSString *uuid_string(void) {
  CFUUIDRef u = CFUUIDCreate(NULL); NSString *s = (NSString *)CFUUIDCreateString(NULL, u);
  CFRelease(u); return [s autorelease];
}
static NSString *mod_of(ABRecord *r) {
  NSDate *d = [r valueForProperty:kABModificationDateProperty];
  return d ? [NSString stringWithFormat:@"%.3f", [d timeIntervalSinceReferenceDate]] : @"";
}
/* %-encode tabs, newlines and % for the map file */
static NSString *enc(NSString *s) {
  NSMutableString *m = [NSMutableString stringWithString:s ? s : @""];
  [m replaceOccurrencesOfString:@"%" withString:@"%25" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"\t" withString:@"%09" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"\n" withString:@"%0A" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"\r" withString:@"%0D" options:0 range:NSMakeRange(0, [m length])];
  return m;
}
static NSString *dec(NSString *s) { return [s stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding]; }

@interface ABStore (Private)
- (void)log:(NSString *)fmt, ...;
- (BOOL)loadMap;
- (BOOL)saveMap;
- (NSString *)basePath:(NSString *)uid;
- (NSData *)baseFor:(NSString *)uid;
- (void)setBase:(const char *)data length:(size_t)len forUID:(NSString *)uid;
- (ABPerson *)personFor:(NSString *)abid;
- (ABGroup *)groupFor:(NSString *)abid;
- (NSArray *)memberUIDs:(ABGroup *)g;
- (NSString *)groupFP:(ABGroup *)g;
- (void)setCategories:(NSArray *)names forPerson:(ABPerson *)p;
- (int)mapFlags;
- (void)forgetUID:(NSString *)uid;
- (NSString *)backup;
- (int)firstSync:(dav_session *)s stats:(ABStoreStats *)st error:(dav_err *)err;
- (void)applyResult:(dav_sync_result *)res matching:(NSMutableDictionary *)byName stats:(ABStoreStats *)st touched:(NSMutableArray *)touched;
- (void)stampTouched:(NSArray *)touched;
@end

@implementation ABStore

- (id)initWithDirectory:(NSString *)d collection:(const char *)coll error:(dav_err *)err {
  NSFileManager *fm = [NSFileManager defaultManager];
  if (!(self = [super init])) return nil;
  ab = [[ABAddressBook sharedAddressBook] retain];
  dir = [d copy];
  byAB = [[NSMutableDictionary alloc] init];
  byUID = [[NSMutableDictionary alloc] init];
  backupDir = [[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/davbridge backups"] retain];
  if (![fm fileExistsAtPath:dir]) {
    NSArray *parts = [dir pathComponents]; NSString *acc = @""; unsigned i;
    for (i = 0; i < [parts count]; i++) {
      acc = [acc stringByAppendingPathComponent:[parts objectAtIndex:i]];
      if (![fm fileExistsAtPath:acc] && ![fm createDirectoryAtPath:acc attributes:nil]) {
        fail(err, DAV_EIO, [NSString stringWithFormat:@"can't make %@", acc]);
        [self release]; return nil;
      }
    }
  }
  [fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"cards"] attributes:nil];
  dirty = [[NSMutableSet alloc] init];
  fullScan = YES;
  groupMode = ABGroupsCategories;
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(abChanged:) name:kABDatabaseChangedExternallyNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(abChanged:) name:kABDatabaseChangedNotification object:nil];
  if (!ab || ![self loadMap]) {
    fail(err, DAV_EIO, @"can't read the bridge's map file");
    [self release]; return nil;
  }
  if (!(collection = strdup(coll ? coll : ""))) { [self release]; return nil; }
  mirror = dav_mirror_open([[dir stringByAppendingPathComponent:@"mirror.state"] fileSystemRepresentation], collection, DAV_CARDDAV, err);
  if (!mirror) { [self release]; return nil; }
  return self;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [dirty release];
  if (mirror) dav_mirror_close(mirror);
  free(collection);
  [ab release]; [dir release]; [byAB release]; [byUID release]; [backupDir release];
  [super dealloc];
}

- (void)setLog:(void (*)(void *, const char *))fn context:(void *)ctx { logfn = fn; logctx = ctx; }
- (void)setBackupDirectory:(NSString *)path { [backupDir release]; backupDir = [path copy]; }
- (void)log:(NSString *)fmt, ... {
  va_list ap; NSString *s;
  if (!logfn) return;
  va_start(ap, fmt); s = [[[NSString alloc] initWithFormat:fmt arguments:ap] autorelease]; va_end(ap);
  logfn(logctx, [s UTF8String]);
}
- (void)scanEverything { fullScan = YES; }
- (void)setGroupMode:(ABGroupMode)mode { groupMode = mode; fullScan = YES; }
- (int)mapFlags { return groupMode == ABGroupsCategories ? ABMAP_CATEGORIES : 0; }
- (void)abChanged:(NSNotification *)n {
  NSDictionary *u = [n userInfo];
  NSArray *ins = [u objectForKey:kABInsertedRecords], *upd = [u objectForKey:kABUpdatedRecords], *del = [u objectForKey:kABDeletedRecords];
  if (!ins && !upd && !del) { fullScan = YES; return; }      /* "assume everything changed" */
  if (ins) [dirty addObjectsFromArray:ins];
  if (upd) [dirty addObjectsFromArray:upd];
  if (groupMode == ABGroupsCategories) {               /* membership edits arrive as group changes */
    NSMutableArray *all = [NSMutableArray array]; unsigned i;
    if (ins) [all addObjectsFromArray:ins];
    if (upd) [all addObjectsFromArray:upd];
    if (del) [all addObjectsFromArray:del];
    for (i = 0; i < [all count]; i++) {
      ABRecord *r = [ab recordForUniqueId:[all objectAtIndex:i]];
      if (!r || [r isKindOfClass:[ABGroup class]]) fullScan = YES;
    }
  }
}
- (BOOL)hasSynced { return [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"mirror.state"]]; }

/* ---- map file ---- */
- (BOOL)loadMap {
  NSString *path = [dir stringByAppendingPathComponent:@"map.txt"], *text; NSArray *lines; unsigned i;
  if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return YES;
  text = [NSString stringWithContentsOfFile:path];            /* 10.4: UTF-8 file, plain ASCII + %-escapes */
  if (!text) return NO;
  lines = [text componentsSeparatedByString:@"\n"];
  for (i = 0; i < [lines count]; i++) {
    NSArray *f = [[lines objectAtIndex:i] componentsSeparatedByString:@"\t"]; NSString *abid, *uid;
    if ([f count] < 4) continue;
    abid = dec([f objectAtIndex:0]); uid = dec([f objectAtIndex:1]);
    [byAB setObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:uid, @"uid", dec([f objectAtIndex:2]), @"fp",
                     dec([f objectAtIndex:3]), @"mod", [f count] > 4 ? [f objectAtIndex:4] : @"p", @"kind", nil] forKey:abid];
    if ([f count] > 5 && [[f objectAtIndex:5] isEqualToString:@"j"]) [[byAB objectForKey:abid] setObject:@"1" forKey:@"jpeg"];
    [byUID setObject:abid forKey:uid];
  }
  return YES;
}
- (BOOL)saveMap {
  NSMutableString *s = [NSMutableString string]; NSEnumerator *en = [byAB keyEnumerator]; NSString *abid;
  NSString *path = [dir stringByAppendingPathComponent:@"map.txt"];
  while ((abid = [en nextObject])) {
    NSDictionary *e = [byAB objectForKey:abid];
    [s appendFormat:@"%@\t%@\t%@\t%@\t%@%@\n", enc(abid), enc([e objectForKey:@"uid"]), enc([e objectForKey:@"fp"]), enc([e objectForKey:@"mod"]),
                    [e objectForKey:@"kind"] ? [e objectForKey:@"kind"] : @"p", [e objectForKey:@"jpeg"] ? @"\tj" : @""];
  }
  return [[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES];   /* temp file + rename */
}

/* ---- server copies ---- */
- (NSString *)basePath:(NSString *)uid {
  const unsigned char *u = (const unsigned char *)[uid UTF8String]; NSMutableString *h = [NSMutableString string];
  for (; u && *u; u++) [h appendFormat:@"%02x", *u];
  if ([h length] > 200) h = [NSMutableString stringWithFormat:@"%@-%u", [h substringToIndex:180], (unsigned)[uid hash]];
  return [[dir stringByAppendingPathComponent:@"cards"] stringByAppendingPathComponent:[h stringByAppendingString:@".vcf"]];
}
- (NSData *)baseFor:(NSString *)uid { return [NSData dataWithContentsOfFile:[self basePath:uid]]; }
- (void)setBase:(const char *)data length:(size_t)len forUID:(NSString *)uid {
  [[NSData dataWithBytes:data length:len] writeToFile:[self basePath:uid] atomically:YES];
}
- (void)forgetUID:(NSString *)uid {
  NSString *abid = [byUID objectForKey:uid];
  if (abid) [byAB removeObjectForKey:abid];
  [byUID removeObjectForKey:uid];
  [[NSFileManager defaultManager] removeFileAtPath:[self basePath:uid] handler:nil];
}
- (ABPerson *)personFor:(NSString *)abid {
  ABRecord *r = abid ? [ab recordForUniqueId:abid] : nil;
  return [r isKindOfClass:[ABPerson class]] ? (ABPerson *)r : nil;
}

- (ABGroup *)groupFor:(NSString *)abid {
  ABRecord *r = abid ? [ab recordForUniqueId:abid] : nil;
  return [r isKindOfClass:[ABGroup class]] ? (ABGroup *)r : nil;
}
/* the UIDs of a group's members that we know */
- (NSArray *)memberUIDs:(ABGroup *)g {
  NSArray *m = [g members]; NSMutableArray *a = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [m count]; i++) {
    NSString *u = [[byAB objectForKey:[[m objectAtIndex:i] uniqueId]] objectForKey:@"uid"];
    if (u && ![a containsObject:u]) [a addObject:u];
  }
  return a;
}
- (NSString *)groupFP:(ABGroup *)g {
  NSString *n = [g valueForProperty:kABGroupNameProperty];
  return ABMapGroupFingerprint(n ? n : @"", [self memberUIDs:g]);
}
/* categories style: make p's groups exactly names */
- (void)setCategories:(NSArray *)names forPerson:(ABPerson *)p {
  NSArray *gs = [ab groups]; NSMutableArray *missing = [NSMutableArray arrayWithArray:names]; unsigned i;
  for (i = 0; i < [gs count]; i++) {
    ABGroup *g = [gs objectAtIndex:i]; NSString *n = [g valueForProperty:kABGroupNameProperty];
    BOOL want = n && [names containsObject:n], is = [[p parentGroups] containsObject:g];
    if (want && !is) [g addMember:p];
    if (!want && is) [g removeMember:p];
    if (n) [missing removeObject:n];
  }
  for (i = 0; i < [missing count]; i++) {
    ABGroup *g = [[[ABGroup alloc] init] autorelease];
    [g setValue:[missing objectAtIndex:i] forProperty:kABGroupNameProperty];
    [ab addRecord:g];
    [g addMember:p];
  }
}

/* ---- backup: a copy of Address Book's folder (an .abbu archive) ---- */
- (NSString *)backup {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *src = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/AddressBook"], *dst;
  NSString *stamp = [[NSCalendarDate calendarDate] descriptionWithCalendarFormat:@"%Y-%m-%d %H%M%S"];
  if (![fm fileExistsAtPath:src]) return @"";               /* never used: nothing to keep */
  [ab save];
  if (![fm fileExistsAtPath:backupDir]) [fm createDirectoryAtPath:backupDir attributes:nil];
  dst = [backupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"Address Book %@.abbu", stamp]];
  { int tries;                                  /* a brand-new user's Address Book is busy for a */
    for (tries = 0; tries < 4; tries++) {        /* moment (AddressBookSync starts): try again   */
      if (tries) { [fm removeFileAtPath:dst handler:nil]; sleep(3); }
      if ([fm copyPath:src toPath:dst handler:self]) return dst;
    }
    [fm removeFileAtPath:dst handler:nil];
  }
  return nil;
}
/* NSFileManager handler: name the file a backup copy tripped on (a file name, not contact data) */
- (BOOL)fileManager:(NSFileManager *)fm shouldProceedAfterError:(NSDictionary *)info {
  (void)fm;
  [self log:@"backup: couldn't copy %@ (%@)", [[info objectForKey:@"Path"] lastPathComponent], [info objectForKey:@"Error"]];
  return NO;
}
- (void)fileManager:(NSFileManager *)fm willProcessPath:(NSString *)path { (void)fm; (void)path; }
- (NSString *)lastBackup {
  NSString *p = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"backup.txt"]];
  return p;
}

/* ---- matching (first sync) ----
 * A server card is linked to an unlinked Address Book contact with the same name (or company)
 * when exactly one such contact shares an email or phone with it, or, when the card has no email
 * or phone at all, when exactly one such contact has none either. Anything else is not linked. */
static NSString *name_key(ABPerson *p) {
  NSString *org = [p valueForProperty:kABOrganizationProperty], *f = [p valueForProperty:kABFirstNameProperty],
           *l = [p valueForProperty:kABLastNameProperty], *k;
  if ((([[p valueForProperty:kABPersonFlags] intValue]) & kABShowAsMask) == kABShowAsCompany && [org length])
    return [@"org:" stringByAppendingString:[org lowercaseString]];
  k = [[NSString stringWithFormat:@"%@ %@", f ? f : @"", l ? l : @""] lowercaseString];
  k = [k stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
  if (![k length] && [org length]) return [@"org:" stringByAppendingString:[org lowercaseString]];
  return [k length] ? k : nil;
}
static NSSet *contact_keys(ABPerson *p) {
  NSMutableSet *s = [NSMutableSet set]; ABMultiValue *mv; unsigned i;
  mv = [p valueForProperty:kABEmailProperty];
  for (i = 0; i < [mv count]; i++) { NSString *v = [mv valueAtIndex:i]; if ([v length]) [s addObject:[@"e:" stringByAppendingString:[v lowercaseString]]]; }
  mv = [p valueForProperty:kABPhoneProperty];
  for (i = 0; i < [mv count]; i++) {
    NSString *v = [mv valueAtIndex:i]; NSMutableString *d = [NSMutableString string]; unsigned j;
    for (j = 0; j < [v length]; j++) { unichar c = [v characterAtIndex:j]; if (c >= '0' && c <= '9') [d appendFormat:@"%C", c]; }
    if ([d length] >= 7) [s addObject:[@"t:" stringByAppendingString:[d length] > 9 ? [d substringFromIndex:[d length] - 9] : d]];
  }
  return s;
}

/* ---- the sync ---- */
static void items_free(dav_item *v, int n) { int i; for (i = 0; i < n; i++) { free(v[i].uid); free(v[i].data); } free(v); }

/* Apply the server's changes to Address Book. byName: unlinked people to link to (first sync). */
- (void)applyResult:(dav_sync_result *)res matching:(NSMutableDictionary *)byName stats:(ABStoreStats *)st touched:(NSMutableArray *)touched {
  int i, pass;
  for (pass = 0; pass < 2; pass++)                      /* people first, then group cards (their members exist by then) */
  for (i = 0; i < res->napply; i++) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    dav_item *it = &res->apply[i]; NSString *uid = [NSString stringWithUTF8String:it->uid];
    NSString *abid = uid ? [byUID objectForKey:uid] : nil; ABPerson *p = [self personFor:abid];
    dav_comp *card; int isGroup;
    if (!uid) { [pool release]; continue; }
    if (it->deleted) {
      if (pass == 0) {
        ABRecord *r = abid ? [ab recordForUniqueId:abid] : nil;
        if (r) { [ab removeRecord:r]; st->removed++; }
        [self forgetUID:uid];
      }
      [pool release]; continue;
    }
    if (!(card = dav_card_parse(it->data, it->len, NULL))) { [pool release]; continue; }
    isGroup = ABMapIsGroupCard(card) ? 1 : 0;
    if (isGroup != pass) { dav_comp_free(card); [pool release]; continue; }
    if (isGroup) {
      if (groupMode == ABGroupsCards) {
        ABGroup *g = [self groupFor:abid]; NSArray *want = ABMapGroupMembers(card), *have; NSString *name = ABMapGroupName(card);
        unsigned m;
        if (!g && byName) {                                 /* first sync: a group with that name already? */
          NSArray *gs = [ab groups]; unsigned k; ABGroup *hit = nil; int nhit = 0;
          for (k = 0; k < [gs count]; k++)
            if ([[[gs objectAtIndex:k] valueForProperty:kABGroupNameProperty] isEqual:name] && ![byAB objectForKey:[[gs objectAtIndex:k] uniqueId]]) { hit = [gs objectAtIndex:k]; nhit++; }
          if (nhit == 1) { g = hit; st->linked++; }
        }
        if (!g) { g = [[[ABGroup alloc] init] autorelease]; [ab addRecord:g]; st->added++; } else st->updated++;
        [g setValue:name forProperty:kABGroupNameProperty];
        have = [g members];
        for (m = 0; m < [have count]; m++) {
          NSString *u = [[byAB objectForKey:[[have objectAtIndex:m] uniqueId]] objectForKey:@"uid"];
          if (!u || ![want containsObject:u]) [g removeMember:[have objectAtIndex:m]];
        }
        for (m = 0; m < [want count]; m++) {
          ABPerson *q = [self personFor:[byUID objectForKey:[want objectAtIndex:m]]];
          if (q && ![[g members] containsObject:q]) [g addMember:q];
        }
        abid = [g uniqueId];
        if (abid) {
          NSString *old = [byUID objectForKey:uid];
          if (old && ![old isEqualToString:abid]) [byAB removeObjectForKey:old];
          [byAB setObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:uid, @"uid", [self groupFP:g], @"fp", @"", @"mod", @"g", @"kind", nil] forKey:abid];
          [byUID setObject:abid forKey:uid];
          [touched addObject:abid];
        }
      }
      [self setBase:it->data length:it->len forUID:uid];   /* other styles: kept as is, never a person */
      dav_comp_free(card); [pool release]; continue;
    }
    if (!p && byName) {                                    /* first sync: an existing contact? */
      ABPerson *tmp = [[[ABPerson alloc] init] autorelease]; NSString *nk; NSMutableArray *cands;
      ABMapApplyCard(card, tmp);
      nk = name_key(tmp); cands = nk ? [byName objectForKey:nk] : nil;
      if ([cands count]) {
        NSSet *keys = contact_keys(tmp); ABPerson *hit = nil; unsigned c; int nhit = 0;
        for (c = 0; c < [cands count]; c++) {
          ABPerson *q = [cands objectAtIndex:c];
          if ([contact_keys(q) intersectsSet:keys]) { hit = q; nhit++; }
        }
        if (!nhit && ![keys count]) {                        /* no email or phone on the server's copy: the */
          for (c = 0; c < [cands count]; c++) {              /* same name with none on the Mac's either     */
            ABPerson *q = [cands objectAtIndex:c];
            if (![contact_keys(q) count]) { hit = q; nhit++; }
          }
        }
        if (nhit == 1) { p = hit; [cands removeObject:hit]; st->linked++; }
      }
    }
    if (!p) {
      p = [[[ABPerson alloc] init] autorelease];
      ABMapApplyCard(card, p);
      [ab addRecord:p];
      st->added++;
    } else {
      ABMapApplyCard(card, p);
      st->updated++;
    }
    if (groupMode == ABGroupsCategories) [self setCategories:ABMapCardCategories(card) forPerson:p];
    abid = [p uniqueId];
    if (abid) {
      NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:uid, @"uid", ABMapFingerprintEx(p, [self mapFlags]), @"fp", @"", @"mod", @"p", @"kind", nil];
      NSString *old = [byUID objectForKey:uid];
      if (old && ![old isEqualToString:abid]) [byAB removeObjectForKey:old];
      [byAB setObject:e forKey:abid]; [byUID setObject:abid forKey:uid];
      [touched addObject:abid];
    }
    [self setBase:it->data length:it->len forUID:uid];
    dav_comp_free(card);
    [pool release];
  }
}

/* after [ab save]: the modification dates of what we just wrote */
/* Address Book (10.5, in a login session) stores a GIF/PNG/TIFF photo as JPEG when it saves; the
 * process that set it still sees the original, any later one the JPEG. So a contact we just
 * wrote with such a photo is flagged, and the first scan that sees only that change takes it
 * as Address Book's doing, not an edit to send. */
static BOOL is_jpeg(NSData *d) { const unsigned char *b = [d bytes]; return [d length] > 2 && b[0] == 0xff && b[1] == 0xd8; }
static BOOL jpeg_soon(NSData *d) { return [d length] && !is_jpeg(d); }
- (void)stampTouched:(NSArray *)touched {
  /* fingerprints after the save: Address Book normalizes some values when it saves, and a
   * fingerprint taken before would make every contact we wrote look edited at the next scan */
  unsigned i;
  for (i = 0; i < [touched count]; i++) {
    NSString *abid = [touched objectAtIndex:i]; ABRecord *r = [ab recordForUniqueId:abid];
    NSMutableDictionary *e = [byAB objectForKey:abid];
    if (!r || !e) continue;
    [e setObject:mod_of(r) forKey:@"mod"];
    if ([r isKindOfClass:[ABPerson class]]) [e setObject:ABMapFingerprintEx((ABPerson *)r, [self mapFlags]) forKey:@"fp"];
    if ([r isKindOfClass:[ABPerson class]]) {   /* see jpeg_soon() */
      if (jpeg_soon([(ABPerson *)r imageData])) [e setObject:@"1" forKey:@"jpeg"]; else [e removeObjectForKey:@"jpeg"];
    }
    else if ([r isKindOfClass:[ABGroup class]]) [e setObject:[self groupFP:(ABGroup *)r] forKey:@"fp"];
  }
}

- (int)firstSync:(dav_session *)s stats:(ABStoreStats *)st error:(dav_err *)err {
  NSString *bk = [self backup], *tmpState = [dir stringByAppendingPathComponent:@"mirror.state.first"];
  dav_mirror *fm; dav_sync_result res; int rc; NSMutableDictionary *byName = [NSMutableDictionary dictionary];
  NSArray *people; unsigned i; NSMutableArray *touched = [NSMutableArray array];
  if (!bk) return fail(err, DAV_EIO, @"couldn't back up Address Book; nothing was changed");
  if ([bk length]) {
    [bk writeToFile:[dir stringByAppendingPathComponent:@"backup.txt"] atomically:YES];
    [self log:@"first sync: Address Book backed up to %@", bk];
  }
  /* pull everything into a separate state, so a crash before Address Book is saved starts over */
  [[NSFileManager defaultManager] removeFileAtPath:tmpState handler:nil];
  memset(&res, 0, sizeof res);
  fm = dav_mirror_open([tmpState fileSystemRepresentation], collection, DAV_CARDDAV, err);
  if (!fm) return err ? err->code : DAV_EIO;
  if ((rc = dav_mirror_sync(fm, s, NULL, 0, &res, err))) { dav_mirror_close(fm); return rc; }
  people = [ab people];
  for (i = 0; i < [people count]; i++) {
    ABPerson *p = [people objectAtIndex:i]; NSString *nk;
    if ([byAB objectForKey:[p uniqueId]]) continue;        /* already linked (an earlier attempt) */
    if (!(nk = name_key(p))) continue;
    if (![byName objectForKey:nk]) [byName setObject:[NSMutableArray array] forKey:nk];
    [[byName objectForKey:nk] addObject:p];
  }
  st->pulled = res.pulled;
  [self applyResult:&res matching:byName stats:st touched:touched];
  dav_sync_result_free(&res);
  dav_mirror_close(fm);
  if (![ab save]) return fail(err, DAV_EIO, @"Address Book didn't save");
  [self stampTouched:touched];
  if (![self saveMap]) return fail(err, DAV_EIO, @"couldn't save the bridge's map file");
  /* now the real state */
  dav_mirror_close(mirror); mirror = NULL;
  if (rename([tmpState fileSystemRepresentation], [[dir stringByAppendingPathComponent:@"mirror.state"] fileSystemRepresentation]))
    return fail(err, DAV_EIO, @"couldn't save the sync state");
  mirror = dav_mirror_open([[dir stringByAppendingPathComponent:@"mirror.state"] fileSystemRepresentation], collection, DAV_CARDDAV, err);
  return mirror ? 0 : (err ? err->code : DAV_EIO);
}

- (int)sync:(dav_session *)s stats:(ABStoreStats *)st error:(dav_err *)err {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSArray *people; NSMutableSet *seen = [NSMutableSet set]; NSMutableArray *changes = [NSMutableArray array];
  NSMutableArray *touched = [NSMutableArray array]; NSEnumerator *en; NSString *abid;
  dav_item *items = NULL; int n = 0, rc = 0; unsigned i; dav_sync_result res; double t0 = now_s(); int newOnes = 0;
  BOOL scanAll; NSSet *scanSet; int checked = 0; double tFirst = 0, tScan = 0, tServer = 0, tSave = 0;
  memset(st, 0, sizeof *st); memset(&res, 0, sizeof res);

  if (![self hasSynced]) {
    st->first = 1;
    if ((rc = [self firstSync:s stats:st error:err])) goto out;
  }
  tFirst = now_s();

  /* local changes since the last sync */
  if (now_s() - lastFullScan > 6 * 3600) fullScan = YES;
  scanAll = fullScan;
  scanSet = [[dirty copy] autorelease];
  people = [ab people]; checked = 0;
  for (i = 0; i < [people count]; i++) {
    ABPerson *p = [people objectAtIndex:i]; NSMutableDictionary *e; NSString *mod, *fp, *uid; NSData *base;
    dav_comp *bc = NULL; char *data; size_t len;
    abid = [p uniqueId];
    if (!abid) continue;
    [seen addObject:abid];
    e = [byAB objectForKey:abid]; mod = mod_of(p);
    if (e && !scanAll && ![scanSet containsObject:abid] && [[e objectForKey:@"fp"] length]) continue;
                                                  /* not reported changed (and not a push never confirmed) */
    fp = ABMapFingerprintEx(p, [self mapFlags]); checked++;
    if (e && [[e objectForKey:@"fp"] isEqualToString:fp]) continue;
    if (!e) {                                     /* new on this Mac: its UID is saved before the push */
      e = [NSMutableDictionary dictionaryWithObjectsAndKeys:uuid_string(), @"uid", @"", @"fp", @"", @"mod", @"p", @"kind", nil];
      [byAB setObject:e forKey:abid];
      [byUID setObject:abid forKey:[e objectForKey:@"uid"]];
      newOnes++;
    }
    uid = [e objectForKey:@"uid"];
    base = [self baseFor:uid];
    if (base) bc = dav_card_parse([base bytes], [base length], NULL);
    data = ABMapWriteCardEx(p, bc, [uid UTF8String], &len, [self mapFlags]);
    if (bc) dav_comp_free(bc);
    if (!data) continue;
    if (base) {
      NSArray *what = ABMapLastChanges();
      if (![what count]) {                        /* Address Book changed nothing the card holds */
        free(data); [e setObject:fp forKey:@"fp"]; [e setObject:mod forKey:@"mod"];
        [self log:@"a contact looked edited but its card is unchanged; nothing sent"];
        continue;
      }
      if ([e objectForKey:@"jpeg"] && [what count] == 1 && [[what objectAtIndex:0] isEqualToString:@"PHOTO"] && is_jpeg([p imageData])) {
        free(data); [e setObject:fp forKey:@"fp"]; [e setObject:mod forKey:@"mod"]; [e removeObjectForKey:@"jpeg"];
        [self log:@"Address Book stored a downloaded photo as JPEG; nothing sent"];
        continue;
      }
      [self log:@"sending an edited contact (changed: %@)", [what componentsJoinedByString:@", "]];
    }
    [e removeObjectForKey:@"jpeg"];               /* a real edit: what we send is what Address Book holds */
    [changes addObject:[NSDictionary dictionaryWithObjectsAndKeys:uid, @"uid", [NSData dataWithBytesNoCopy:data length:len freeWhenDone:YES], @"data",
                        fp, @"fp", mod, @"mod", abid, @"abid", nil]];
  }
  if (groupMode == ABGroupsCards) {                      /* groups: few, so always compared */
    NSArray *gs = [ab groups];
    for (i = 0; i < [gs count]; i++) {
      ABGroup *g = [gs objectAtIndex:i]; NSMutableDictionary *e; NSString *fp, *uid, *name; NSData *base;
      dav_comp *bc = NULL; char *data; size_t len;
      abid = [g uniqueId];
      if (!abid) continue;
      [seen addObject:abid];
      e = [byAB objectForKey:abid]; fp = [self groupFP:g];
      if (e && [[e objectForKey:@"fp"] isEqualToString:fp]) continue;
      if (!e) {
        e = [NSMutableDictionary dictionaryWithObjectsAndKeys:uuid_string(), @"uid", @"", @"fp", @"", @"mod", @"g", @"kind", nil];
        [byAB setObject:e forKey:abid]; [byUID setObject:abid forKey:[e objectForKey:@"uid"]];
        newOnes++;
      }
      uid = [e objectForKey:@"uid"]; name = [g valueForProperty:kABGroupNameProperty];
      base = [self baseFor:uid];
      if (base) bc = dav_card_parse([base bytes], [base length], NULL);
      data = ABMapWriteGroupCard(name ? name : @"", [self memberUIDs:g], [NSSet setWithArray:[byUID allKeys]], bc, [uid UTF8String], &len);
      if (bc) dav_comp_free(bc);
      if (!data) continue;
      [changes addObject:[NSDictionary dictionaryWithObjectsAndKeys:uid, @"uid", [NSData dataWithBytesNoCopy:data length:len freeWhenDone:YES], @"data",
                          fp, @"fp", @"", @"mod", abid, @"abid", nil]];
    }
  }
  en = [[byAB allKeys] objectEnumerator];
  while ((abid = [en nextObject]))
    if (![seen containsObject:abid] && (groupMode == ABGroupsCards || ![[[byAB objectForKey:abid] objectForKey:@"kind"] isEqual:@"g"]))
      [changes addObject:[NSDictionary dictionaryWithObjectsAndKeys:[[byAB objectForKey:abid] objectForKey:@"uid"], @"uid", abid, @"abid", nil]];
  if (newOnes && ![self saveMap]) { rc = fail(err, DAV_EIO, @"couldn't save the bridge's map file"); goto out; }

  tScan = now_s();
  n = (int)[changes count];
  items = calloc((size_t)n + 1, sizeof *items);
  for (i = 0; i < (unsigned)n; i++) {
    NSDictionary *c = [changes objectAtIndex:i]; NSData *d = [c objectForKey:@"data"];
    items[i].uid = strdup([[c objectForKey:@"uid"] UTF8String]);
    if (d) { items[i].data = malloc([d length] + 1); memcpy(items[i].data, [d bytes], [d length]); items[i].data[[d length]] = 0; items[i].len = [d length]; }
    else items[i].deleted = 1;
  }
  if ((rc = dav_mirror_sync(mirror, s, items, n, &res, err))) goto out;   /* nothing consumed */
  tServer = now_s();
  st->pushed = res.pushed; st->pulled += res.pulled; st->conflicts = res.conflicts;
  if (st->first) st->uploaded = newOnes;

  /* what we sent is now the server's copy */
  for (i = 0; i < (unsigned)n; i++) {
    NSDictionary *c = [changes objectAtIndex:i]; NSString *uid = [c objectForKey:@"uid"]; NSData *d = [c objectForKey:@"data"];
    if (!d) { [self forgetUID:uid]; continue; }
    { NSMutableDictionary *e = [byAB objectForKey:[c objectForKey:@"abid"]];
      [e setObject:[c objectForKey:@"fp"] forKey:@"fp"]; [e setObject:[c objectForKey:@"mod"] forKey:@"mod"]; }
    [self setBase:[d bytes] length:[d length] forUID:uid];
  }
  /* and the server's changes (conflicts included) come down */
  [self applyResult:&res matching:nil stats:st touched:touched];
  if ((res.napply || n) && ![ab save]) { rc = fail(err, DAV_EIO, @"Address Book didn't save"); goto out; }
  [self stampTouched:touched];
  if (![self saveMap]) { rc = fail(err, DAV_EIO, @"couldn't save the bridge's map file"); goto out; }
  /* the changes we looked at are handled; our own writes above re-marked some: drop those too */
  [dirty minusSet:scanSet];
  [dirty minusSet:[NSSet setWithArray:touched]];
  if (scanAll) { fullScan = NO; lastFullScan = t0; }
  tSave = now_s();
  st->seconds = now_s() - t0;
  [self log:@"timing: first sync %.2f s, scan %.2f s (%d of %u contacts checked%@), server %.2f s, apply+save %.2f s",
        tFirst - t0, tScan - tFirst, checked, (unsigned)[people count], scanAll ? @", full scan" : @"", tServer - tScan, tSave - tServer];
  [self log:@"sync: %d up, %d down (%d added, %d updated, %d removed), %d conflicts%@ in %.2f s",
        st->pushed, st->pulled, st->added, st->updated, st->removed, st->conflicts,
        st->first ? [NSString stringWithFormat:@"; first sync: %d linked, %d uploaded", st->linked, st->uploaded] : @"", st->seconds];
out:
  if (items) items_free(items, n);
  dav_sync_result_free(&res);
  [pool release];
  return rc;
}

@end
