/* Bridge: accounts, Keychain, and running syncs. See Bridge.h. */
#import "Bridge.h"
#import "ABStore.h"
#import "CalStore.h"
#import <AddressBook/AddressBook.h>
#include <Security/Security.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>

int BridgeVerbose;
static const char *SERVICE = "davbridge";

NSString *BridgeDir(void) {
  NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/davbridge"];
  NSFileManager *fm = [NSFileManager defaultManager];
  if (![fm fileExistsAtPath:d]) {
    [fm createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"] attributes:nil];
    [fm createDirectoryAtPath:d attributes:[NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions]];
  }
  return d;
}

void BridgeLog(NSString *fmt, ...) {
  NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/davbridge.log"], *line, *msg;
  va_list ap; FILE *f; struct stat st;
  va_start(ap, fmt); msg = [[[NSString alloc] initWithFormat:fmt arguments:ap] autorelease]; va_end(ap);
  line = [NSString stringWithFormat:@"%@ %@\n", [[NSCalendarDate calendarDate] descriptionWithCalendarFormat:@"%Y-%m-%d %H:%M:%S"], msg];
  mkdir([[path stringByDeletingLastPathComponent] fileSystemRepresentation], 0700);   /* a new 10.4 user has no ~/Library/Logs */
  if (!stat([path fileSystemRepresentation], &st) && st.st_size > 1024 * 1024)        /* keep one old log */
    rename([path fileSystemRepresentation], [[path stringByAppendingString:@".1"] fileSystemRepresentation]);
  if ((f = fopen([path fileSystemRepresentation], "a"))) { fputs([line UTF8String], f); fclose(f); }
  if (BridgeVerbose) fputs([line UTF8String], stderr);
}

/* ---- secrets: the login Keychain; for automated tests only, mode-600 files in
 * $DAVBRIDGE_TEST_SECRETS_DIR (a rebuilt, unsigned binary needs a click to read Keychain
 * items an earlier build made, which a scripted test can't give) ---- */
static NSString *test_secret_path(NSString *account) {
  const char *d = getenv("DAVBRIDGE_TEST_SECRETS_DIR");
  return d && *d ? [[NSString stringWithUTF8String:d] stringByAppendingPathComponent:account] : nil;
}
static BOOL test_secret_set(NSString *path, NSString *secret) {
  FILE *f; mode_t old = umask(077);
  f = fopen([path fileSystemRepresentation], "w"); umask(old);
  if (!f) return NO;
  fputs([secret UTF8String], f); fclose(f);
  return YES;
}
static SecKeychainItemRef find_item(NSString *account, NSString **secret) {
  const char *acc = [account UTF8String]; UInt32 len = 0; void *data = NULL; SecKeychainItemRef item = NULL;
  OSStatus st = SecKeychainFindGenericPassword(NULL, (UInt32)strlen(SERVICE), SERVICE, (UInt32)strlen(acc), acc, &len, &data, &item);
  if (st != noErr) return NULL;
  if (secret) *secret = [[[NSString alloc] initWithBytes:data length:len encoding:NSUTF8StringEncoding] autorelease];
  if (data) { memset(data, 0, len); SecKeychainItemFreeContent(NULL, data); }
  return item;
}
BOOL BridgeKeychainSet(NSString *account, NSString *secret) {
  if (test_secret_path(account)) return test_secret_set(test_secret_path(account), secret);
  {
  const char *acc = [account UTF8String], *pw = [secret UTF8String]; SecKeychainItemRef item = find_item(account, NULL);
  OSStatus st;
  if (item) {
    st = SecKeychainItemModifyAttributesAndData(item, NULL, (UInt32)strlen(pw), pw);
    CFRelease(item);
  } else st = SecKeychainAddGenericPassword(NULL, (UInt32)strlen(SERVICE), SERVICE, (UInt32)strlen(acc), acc, (UInt32)strlen(pw), pw, NULL);
  if (st != noErr) BridgeLog(@"Keychain: couldn't save the sign-in for %@ (error %ld)", account, (long)st);
  return st == noErr;
  }
}
NSString *BridgeKeychainGet(NSString *account) {
  NSString *s = nil;
  if (test_secret_path(account)) return [NSString stringWithContentsOfFile:test_secret_path(account)]; SecKeychainItemRef item = find_item(account, &s);
  if (item) CFRelease(item);
  return s;
}
void BridgeKeychainDelete(NSString *account) {
  SecKeychainItemRef item;
  if (test_secret_path(account)) { unlink([test_secret_path(account) fileSystemRepresentation]); return; }
  item = find_item(account, NULL);
  if (item) { SecKeychainItemDelete(item); CFRelease(item); }
}

/* ---- accounts ---- */
static NSString *accounts_path(void) { return [BridgeDir() stringByAppendingPathComponent:@"accounts.plist"]; }
NSMutableArray *BridgeAccounts(void) {
  NSArray *a = [NSArray arrayWithContentsOfFile:accounts_path()]; NSMutableArray *m = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [a count]; i++) [m addObject:[[[a objectAtIndex:i] mutableCopy] autorelease]];
  return m;
}
BOOL BridgeSaveAccounts(NSArray *accounts) { return [accounts writeToFile:accounts_path() atomically:YES]; }

/* a rotated token goes straight back to the Keychain */
static void secret_changed(void *ctx, dav_auth *a) {
  const char *s = dav_auth_secret(a);
  if (s) BridgeKeychainSet((NSString *)ctx, [NSString stringWithUTF8String:s]);
}

dav_session *BridgeSession(NSDictionary *acc, dav_err *err) {
  NSString *method = [acc objectForKey:@"method"], *secret = BridgeKeychainGet([acc objectForKey:@"id"]);
  NSString *server = [acc objectForKey:@"server"], *user = [acc objectForKey:@"user"];
  dav_auth *a = NULL; dav_session *s;
  if (!secret) { if (err) { err->code = DAV_EAUTH; err->http = 0; snprintf(err->msg, sizeof err->msg, "no sign-in in the Keychain; sign in again"); } return NULL; }
  if ([method isEqualToString:@"nextcloud"]) a = dav_auth_nextcloud_restore([server UTF8String], [user UTF8String], [secret UTF8String]);
  else a = dav_auth_password_new([user UTF8String], [secret UTF8String]);
  if (!a) { if (err) { err->code = DAV_EARG; err->http = 0; snprintf(err->msg, sizeof err->msg, "this account's settings are incomplete"); } return NULL; }
  dav_auth_set_on_change(a, secret_changed, [acc objectForKey:@"id"]);
  s = dav_session_new([server UTF8String], a, err);
  if (s) { char ua[160]; snprintf(ua, sizeof ua, "davbridge/0.3 libppcdav/%s (Mac OS X; PowerPC)", PPCDAV_VERSION); dav_session_set_user_agent(s, ua); }
  return s;
}

/* ---- syncing ---- */
static NSMutableDictionary *stores;                 /* account id -> ABStore (kept: it tracks edits) */
static NSMutableDictionary *mapIDs;                 /* account id -> inode of map.txt after our last sync */

NSString *BridgeAgentPidPath(void) { return [BridgeDir() stringByAppendingPathComponent:@"agent.pid"]; }
static int lock_open(void) { return open([[BridgeDir() stringByAppendingPathComponent:@"sync.lock"] fileSystemRepresentation], O_CREAT | O_RDWR, 0600); }
int BridgeLock(void) {
  int fd = lock_open();
  if (fd >= 0 && flock(fd, LOCK_EX)) { close(fd); fd = -1; }
  return fd;
}
int BridgeTryLock(void) {
  int fd = lock_open();
  if (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB)) { close(fd); fd = -1; }
  return fd;
}
void BridgeUnlock(int fd) { if (fd >= 0) { flock(fd, LOCK_UN); close(fd); } }

/* map.txt is replaced (new inode) whenever an account's state is saved */
static unsigned long long map_id(NSString *aid) {
  struct stat st;
  NSString *p = [[BridgeDir() stringByAppendingPathComponent:aid] stringByAppendingPathComponent:@"map.txt"];
  return stat([p fileSystemRepresentation], &st) ? 0 : (unsigned long long)st.st_ino;
}
static void store_log(void *ctx, const char *line) { (void)ctx; BridgeLog(@"%s", line); }

static NSString *status_path(void) { return [BridgeDir() stringByAppendingPathComponent:@"status.plist"]; }
NSDictionary *BridgeStatus(void) { NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:status_path()]; return d ? d : [NSDictionary dictionary]; }
static void set_status(NSString *acc, BOOL ok, NSString *msg) {
  NSMutableDictionary *d = [[BridgeStatus() mutableCopy] autorelease];
  [d setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSDate date], @"when", [NSNumber numberWithBool:ok], @"ok", msg ? msg : @"", @"message", nil] forKey:acc];
  [d writeToFile:status_path() atomically:YES];
}

/* ---- calendars ---- */
static NSMutableDictionary *calStores, *calIDs;     /* account id -> CalStore; inode of its state file */
static BOOL watchCalendars;
void BridgeWatchCalendars(void) { watchCalendars = YES; }
static NSString *cal_dir(NSString *aid) { return [[BridgeDir() stringByAppendingPathComponent:aid] stringByAppendingPathComponent:@"calendars"]; }
static unsigned long long cal_id(NSString *aid) {
  struct stat st; NSString *p = [cal_dir(aid) stringByAppendingPathComponent:@"state.archive"];
  return stat([p fileSystemRepresentation], &st) ? 0 : (unsigned long long)st.st_ino;
}
dav_session *BridgeCalendarSession(NSDictionary *acc, dav_err *err) {
  NSMutableDictionary *a = [[acc mutableCopy] autorelease];
  if ([acc objectForKey:@"calServer"]) [a setObject:[acc objectForKey:@"calServer"] forKey:@"server"];
  return BridgeSession(a, err);
}
static CalStore *cal_store(NSDictionary *acc, dav_err *e) {
  NSString *aid = [acc objectForKey:@"id"]; CalStore *cs;
  if (!calStores) { calStores = [[NSMutableDictionary alloc] init]; calIDs = [[NSMutableDictionary alloc] init]; }
  cs = [calStores objectForKey:aid];
  if (cs && cal_id(aid) != [[calIDs objectForKey:aid] unsignedLongLongValue]) {
    BridgeLog(@"%@: calendars synced by another process since; reloading their state", aid);
    [calStores removeObjectForKey:aid]; cs = nil;
  }
  if (!cs) {
    [[NSFileManager defaultManager] createDirectoryAtPath:[BridgeDir() stringByAppendingPathComponent:aid] attributes:nil];
    cs = [[[CalStore alloc] initWithDirectory:cal_dir(aid) client:[@"org.ppc.davbridge." stringByAppendingString:aid] account:aid error:e] autorelease];
    if (!cs) return nil;
    [cs setLog:store_log context:NULL];
    { NSString *m = [acc objectForKey:@"method"], *lab; NSArray *all = BridgeAccounts(); unsigned k; int same = 0;
      if ([m isEqualToString:@"nextcloud"]) lab = @"Nextcloud";
      else if ([aid hasPrefix:@"icloud"]) lab = @"iCloud";
      else { NSURL *u = [NSURL URLWithString:[acc objectForKey:@"server"]]; lab = [u host] ? [u host] : @"server"; if ([lab hasPrefix:@"www."]) lab = [lab substringFromIndex:4]; }
      for (k = 0; k < [all count]; k++) if ([[[all objectAtIndex:k] objectForKey:@"calendars"] count] && ([[[all objectAtIndex:k] objectForKey:@"method"] isEqual:m])) same++;
      if (same > 1) lab = [NSString stringWithFormat:@"%@, %@", lab, [acc objectForKey:@"user"]];   /* two accounts of one kind */
      [cs setLabel:lab]; }
    if (watchCalendars) [cs watchICal];
    [calStores setObject:cs forKey:aid];
  }
  { NSMutableArray *on = [NSMutableArray array]; NSArray *all = [acc objectForKey:@"calendars"]; unsigned k;   /* only the ones switched on */
    for (k = 0; k < [all count]; k++) if (![[all objectAtIndex:k] objectForKey:@"enabled"] || [[[all objectAtIndex:k] objectForKey:@"enabled"] boolValue]) [on addObject:[all objectAtIndex:k]];
    [cs setCalendars:on]; }
  return cs;
}
int BridgeRemoveCalendars(NSDictionary *acc) {
  dav_err e; CalStore *cs; int rc;
  memset(&e, 0, sizeof e);
  if (![[acc objectForKey:@"calendars"] count]) return 0;
  if (!(cs = cal_store(acc, &e))) return 1;
  rc = [cs removeFromICal:&e];
  if (rc) BridgeLog(@"%@: couldn't take the calendars out of iCal: %s", [acc objectForKey:@"id"], e.msg);
  [calStores removeObjectForKey:[acc objectForKey:@"id"]];
  return rc;
}

/* one account's contacts; *msg set; returns 0 or an error code */
static int sync_contacts(NSDictionary *acc, dav_session *shared, NSString **msg) {
  NSString *aid = [acc objectForKey:@"id"]; ABStore *st = [stores objectForKey:aid]; dav_err e; dav_session *s; ABStoreStats x; int rc;
  memset(&e, 0, sizeof e);
  if (st && map_id(aid) != [[mapIDs objectForKey:aid] unsignedLongLongValue]) {
    BridgeLog(@"%@: synced by another process since; reloading its state", aid);
    [stores removeObjectForKey:aid]; st = nil;
  }
  if (!st) {
    double t0 = [NSDate timeIntervalSinceReferenceDate];
    st = [[[ABStore alloc] initWithDirectory:[BridgeDir() stringByAppendingPathComponent:aid]
                                  collection:[[acc objectForKey:@"collection"] UTF8String] error:&e] autorelease];
    if (st) {
      NSString *g = [acc objectForKey:@"groups"];
      [st setGroupMode:[g isEqualToString:@"cards"] ? ABGroupsCards : [g isEqualToString:@"none"] ? ABGroupsNone : ABGroupsCategories];
      [st setLog:store_log context:NULL];
      [stores setObject:st forKey:aid];
      BridgeLog(@"%@: opened Address Book (%u contacts) in %.2f s", aid, (unsigned)[[[ABAddressBook sharedAddressBook] people] count],
                [NSDate timeIntervalSinceReferenceDate] - t0);
    }
  }
  s = st ? (shared ? shared : BridgeSession(acc, &e)) : NULL;
  rc = s ? [st sync:s stats:&x error:&e] : (e.code ? e.code : DAV_EIO);
  if (s && s != shared) dav_session_free(s);
  if (rc) *msg = [NSString stringWithFormat:@"contacts sync failed: %s (%s)", e.msg, dav_strerror(rc)];
  else *msg = [NSString stringWithFormat:@"%d up, %d down, %d conflicts%@ (%.1f s)", x.pushed, x.pulled, x.conflicts,
               x.first ? [NSString stringWithFormat:@"; first sync: %d linked, %d uploaded; backup in %@", x.linked, x.uploaded, [st lastBackup]] : @"",
               x.seconds];
  [mapIDs setObject:[NSNumber numberWithUnsignedLongLong:map_id(aid)] forKey:aid];
  return rc;
}

static int sync_calendars(NSDictionary *acc, dav_session *shared, NSString **msg) {
  NSString *aid = [acc objectForKey:@"id"]; dav_err e; dav_session *s = NULL; CalStore *cs; CalStoreStats x; int rc;
  memset(&e, 0, sizeof e);
  cs = cal_store(acc, &e);
  s = cs ? (shared ? shared : BridgeCalendarSession(acc, &e)) : NULL;
  rc = s ? [cs sync:s stats:&x error:&e] : (e.code ? e.code : DAV_EIO);
  if (s && s != shared) dav_session_free(s);
  if (rc) *msg = [NSString stringWithFormat:@"calendars sync failed: %s (%s)", e.msg, dav_strerror(rc)];
  else *msg = [NSString stringWithFormat:@"calendars: %d up, %d down, %d conflicts (%.1f s)", x.toServer, x.fromServer, x.conflicts, x.seconds];
  [calIDs setObject:[NSNumber numberWithUnsignedLongLong:cal_id(aid)] forKey:aid];
  return rc;
}

void BridgeForgetStatus(NSString *aid) {
  NSMutableDictionary *d = [[BridgeStatus() mutableCopy] autorelease];
  [d removeObjectForKey:aid]; [d writeToFile:status_path() atomically:YES];
}

int BridgeSyncAll(NSString **summary) {
  NSArray *accs; unsigned i; int failed = 0; NSMutableArray *lines = [NSMutableArray array];
  int lock = BridgeLock();
  accs = BridgeAccounts();                           /* read under the lock: remove may have run */
  if (!stores) { stores = [[NSMutableDictionary alloc] init]; mapIDs = [[NSMutableDictionary alloc] init]; }
  for (i = 0; i < [accs count]; i++) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSDictionary *acc = [accs objectAtIndex:i]; NSString *aid = [acc objectForKey:@"id"], *cm = nil, *km = nil, *msg; int rc = 0, rk = 0;
    dav_session *shared = NULL; dav_err se;
    if ([acc objectForKey:@"collection"] && [[acc objectForKey:@"calendars"] count] && ![acc objectForKey:@"calServer"]) {
      memset(&se, 0, sizeof se); shared = BridgeSession(acc, &se);     /* one connection for both */
    }
    if ([acc objectForKey:@"collection"]) rc = sync_contacts(acc, shared, &cm);
    if ([[acc objectForKey:@"calendars"] count]) rk = sync_calendars(acc, shared, &km);
    if (shared) dav_session_free(shared);
    msg = [NSString stringWithFormat:@"%@: %@", aid, cm && km ? [NSString stringWithFormat:@"%@; %@", cm, km] : cm ? cm : km ? km : @"nothing to sync"];
    if (rc || rk) failed++;
    BridgeLog(@"%@", msg);
    set_status(aid, rc == 0 && rk == 0, msg);
    [lines addObject:msg];
    [pool release];
  }
  BridgeUnlock(lock);
  if (summary) *summary = [lines componentsJoinedByString:@"\n"];
  return failed;
}
