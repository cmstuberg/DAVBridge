/* davbridge: CardDAV contacts in Address Book and CalDAV calendars in iCal, on Mac OS X 10.4 / 10.5
 * (board e55).
 *
 *   davbridge add-nextcloud <server> [address book | --no-contacts]  sign in with a link (any device)
 *   davbridge add-password <server|icloud> <user> [address book | --no-contacts]   app password (asked for)
 *   davbridge list                    accounts, address books, calendars, last sync
 *   davbridge sync                    sync now
 *   davbridge remove <id>             sign out (revokes a Nextcloud link sign-in); contacts stay
 *   davbridge install | uninstall     start / stop syncing in the background at login
 *   davbridge run                     the background agent (launchd runs this)
 *   -v                                also log to the terminal
 *
 * The whole Address Book mirrors one address book on the server (one account only); the first
 * sync backs Address Book up first (see ABStore.h). Every calendar of an account appears in
 * iCal as its own calendar; iCal's own calendars are never touched (see CalStore.h). */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#import "Bridge.h"
#import "ABStore.h"
#import "CalStore.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pwd.h>
#include <sys/utsname.h>
#include <signal.h>

#define LABEL @"org.ppc.davbridge"
#ifndef DAVBRIDGE_VERSION
#define DAVBRIDGE_VERSION "0.3"
#endif
#define SYNC_EVERY 120.0          /* seconds between background syncs (one cheap request when nothing changed) */
#define AFTER_EDIT 30.0           /* sync this soon after an edit in Address Book */

/* -p ("porcelain", for the preference pane): the human messages go away and only these lines
 * reach stdout: LINK <url>, EXPIRES <seconds>, USER <name>, ADDED <id>, ERROR <message> */
static FILE *porc;
static void machine(const char *key, NSString *value) {
  if (porc) { fprintf(porc, "%s %s\n", key, [value UTF8String]); fflush(porc); }
}

static int usage(void) {
  fprintf(stderr, "usage: davbridge [-v] add-nextcloud <server> [address book | --no-contacts]\n"
                  "       davbridge [-v] add-password <server|icloud> <user> [address book | --no-contacts]\n"
                  "       davbridge [-v] list | sync | remove <id> | install | uninstall | run\n"
                  "       davbridge status                       everything, as a property list\n"
                  "       davbridge set-calendars <id> [url ...]  the calendars to show in iCal (others are taken out)\n"
                  "       davbridge refresh <id>                  pick up calendars added on the server\n"
                  "       -p: machine-readable lines for the sign-in commands\n");
  return 2;
}

/* pick the address book: the one named, else one called Contacts, else the first writable */
static NSDictionary *choose_collection(dav_session *s, const char *want, dav_err *e) {
  dav_collection *v; int n, i, pick = -1; NSDictionary *r;
  if (dav_discover(s, DAV_CARDDAV, e) || dav_list_collections(s, DAV_CARDDAV, &v, &n, e)) return nil;
  printf("Address books on the server:\n");
  for (i = 0; i < n; i++) printf("  %s%s\n", v[i].name[0] ? v[i].name : "(no name)", v[i].read_only ? "  (read-only)" : "");
  for (i = 0; i < n && pick < 0; i++) if (want && !strcasecmp(v[i].name, want)) pick = i;
  for (i = 0; i < n && pick < 0 && !want; i++) if (!v[i].read_only && !strcasecmp(v[i].name, "Contacts")) pick = i;
  for (i = 0; i < n && pick < 0 && !want; i++) if (!v[i].read_only && strcasecmp(v[i].name, "Recently contacted")) pick = i;
  if (pick < 0) { snprintf(e->msg, sizeof e->msg, want ? "no address book called \"%s\"" : "no address book you can write to", want); e->code = DAV_ENOTFOUND; dav_collections_free(v, n); return nil; }
  if (v[pick].read_only) printf("Note: \"%s\" is read-only; changes on this Mac won't reach the server.\n", v[pick].name);
  r = [NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:v[pick].href], @"collection",
       [NSString stringWithUTF8String:v[pick].name], @"collectionName", nil];
  dav_collections_free(v, n);
  return r;
}

/* every calendar of the account (events or to-dos), as { href, name, readOnly } */
static NSArray *list_calendars(dav_session *s, dav_err *e) {
  dav_collection *v; int n, i; NSMutableArray *o = [NSMutableArray array];
  if (dav_discover(s, DAV_CALDAV, e) || dav_list_collections(s, DAV_CALDAV, &v, &n, e)) return nil;
  printf("Calendars on the server:\n");
  for (i = 0; i < n; i++) {
    if (v[i].comps && !(v[i].comps & (DAV_COMP_VEVENT | DAV_COMP_VTODO))) continue;
    printf("  %s%s\n", v[i].name[0] ? v[i].name : "(no name)", v[i].read_only ? "  (read-only)" : "");
    [o addObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:v[i].href], @"href",
                  [NSString stringWithUTF8String:v[i].name[0] ? v[i].name : "Calendar"], @"name", [NSNumber numberWithBool:v[i].read_only != 0], @"readOnly", nil]];
  }
  dav_collections_free(v, n);
  return o;
}

static NSString *new_id(NSString *method) {
  NSArray *accs = BridgeAccounts(); int n = 1; unsigned i; NSString *id;
  for (;; n++) {
    BOOL used = NO;
    id = [NSString stringWithFormat:@"%@-%d", method, n];
    for (i = 0; i < [accs count]; i++) if ([[[accs objectAtIndex:i] objectForKey:@"id"] isEqual:id]) used = YES;
    if (!used) return id;
  }
}
static NSDictionary *contacts_account(void) {
  NSArray *a = BridgeAccounts(); unsigned i;
  for (i = 0; i < [a count]; i++) if ([[a objectAtIndex:i] objectForKey:@"collection"]) return [a objectAtIndex:i];
  return nil;
}
/* contacts (unless want is "--no-contacts" or another account has them) and every calendar;
 * calSession: where the calendars are (iCloud: another host), or s */
static int add_account(NSMutableDictionary *acc, NSString *secret, dav_session *s, dav_session *calSession, const char *want) {
  dav_err e; NSDictionary *c = nil; NSMutableArray *accs; NSArray *calList; BOOL contacts = YES;
  memset(&e, 0, sizeof e);
  if (want && !strcmp(want, "--no-contacts")) { contacts = NO; want = NULL; }
  else if (contacts_account()) {
    printf("Contacts: account %s already mirrors Address Book; this one adds calendars only.\n", [[contacts_account() objectForKey:@"id"] UTF8String]);
    contacts = NO;
  }
  if (contacts) {
    if (!(c = choose_collection(s, want, &e))) { fprintf(stderr, "Couldn't use this account: %s\n", e.msg); machine("ERROR", [NSString stringWithUTF8String:e.msg]); return 1; }
    [acc addEntriesFromDictionary:c];
  }
  memset(&e, 0, sizeof e);
  calList = list_calendars(calSession, &e);
  if (!calList) printf("No calendars (%s).\n", e.msg);
  else if ([calList count]) [acc setObject:calList forKey:@"calendars"];
  if (!c && ![calList count]) { fprintf(stderr, "Couldn't use this account: nothing to sync.\n"); machine("ERROR", @"Nothing to sync in this account."); return 1; }
  if (!BridgeKeychainSet([acc objectForKey:@"id"], secret)) { fprintf(stderr, "Couldn't save the sign-in in the Keychain.\n"); return 1; }
  BridgeForgetStatus([acc objectForKey:@"id"]);     /* nothing from an earlier account with this id */
  accs = BridgeAccounts(); [accs addObject:acc];
  if (!BridgeSaveAccounts(accs)) { fprintf(stderr, "Couldn't save the account.\n"); return 1; }
  if (c) printf("Added %s: Address Book will mirror \"%s\".\n", [[acc objectForKey:@"id"] UTF8String], [[acc objectForKey:@"collectionName"] UTF8String]);
  else printf("Added %s.\n", [[acc objectForKey:@"id"] UTF8String]);
  if ([calList count]) printf("iCal will show %u calendar%s from it (your own iCal calendars are never touched).\n", (unsigned)[calList count], [calList count] == 1 ? "" : "s");
  printf("Next: davbridge sync%s, then davbridge install.\n", c ? " (the first sync backs up Address Book first)" : "");
  BridgeLog(@"added account %@ (%@)", [acc objectForKey:@"id"], [acc objectForKey:@"method"]);
  machine("ADDED", [acc objectForKey:@"id"]);
  return 0;
}

static int cmd_add_nextcloud(const char *server, const char *want) {
  dav_auth *a = dav_auth_nextcloud_new(server); dav_prompt p; dav_err e; int done = 0, rc; dav_session *s;
  NSMutableDictionary *acc; NSString *secret;
  memset(&e, 0, sizeof e);
  if (!a) { fprintf(stderr, "\"%s\" isn't a server address I can use (https only).\n", server); return 1; }
  if (dav_auth_start(a, &p, &e)) {
    fprintf(stderr, "Couldn't start the sign-in at %s: %s\n", dav_auth_server(a), e.msg);
    machine("ERROR", e.code == DAV_ENET ? [NSString stringWithFormat:@"Couldn't reach %s. Check the address and that this Mac is online.", dav_auth_server(a)]
                                         : [NSString stringWithFormat:@"Couldn't start the sign-in: %s", e.msg]);
    if (e.code == DAV_ENET) fprintf(stderr, "Check the address and that this Mac is online.\n");
    dav_auth_free(a); return 1;
  }
  printf("Open this link in a browser on any device (your phone is fine), sign in, and grant access:\n\n  %s\n\n"
         "Waiting (the link works for %d minutes; Ctrl-C to give up)...\n", p.url, p.expires_in / 60);
  fflush(stdout);
  machine("LINK", [NSString stringWithUTF8String:p.url]); machine("EXPIRES", [NSString stringWithFormat:@"%d", p.expires_in]);
  do { sleep((unsigned)dav_auth_poll_seconds(a)); rc = dav_auth_wait(a, &done, &e); } while (!rc && !done);
  if (rc) { fprintf(stderr, "Sign-in didn't finish: %s\n", e.msg); machine("ERROR", [NSString stringWithFormat:@"The sign-in didn't finish: %s", e.msg]); dav_auth_free(a); return 1; }
  printf("Signed in as %s.\n", dav_auth_user(a));
  machine("USER", [NSString stringWithUTF8String:dav_auth_user(a)]);
  secret = [NSString stringWithUTF8String:dav_auth_secret(a)];
  acc = [NSMutableDictionary dictionaryWithObjectsAndKeys:new_id(@"nextcloud"), @"id", @"nextcloud", @"method",
         [NSString stringWithUTF8String:dav_auth_server(a)], @"server", [NSString stringWithUTF8String:dav_auth_user(a)], @"user",
         @"categories", @"groups", nil];
  if (!(s = dav_session_new(dav_auth_server(a), a, &e))) { fprintf(stderr, "%s\n", e.msg); return 1; }
  rc = add_account(acc, secret, s, s, want);
  if (rc) dav_auth_signout(a, NULL);              /* don't leave an unused app password behind */
  dav_session_free(s);
  return rc;
}

static int cmd_add_password(const char *server, const char *user, const char *want) {
  NSMutableDictionary *acc; dav_session *s; dav_err e; char *pw; NSString *secret; int icloud = !strcasecmp(server, "icloud"), rc;
  memset(&e, 0, sizeof e);
  if (isatty(0)) pw = getpass(icloud ? "App-specific password (from appleid.apple.com): " : "App password: ");
  else {                                              /* scripted: the password on stdin */
    static char line[512]; size_t n;
    pw = fgets(line, sizeof line, stdin);
    if (pw) { n = strlen(pw); while (n && (pw[n-1] == '\n' || pw[n-1] == '\r')) pw[--n] = 0; }
  }
  if (!pw || !*pw) return 1;
  secret = [NSString stringWithUTF8String:pw]; memset(pw, 0, strlen(pw));
  if (icloud) server = "https://contacts.icloud.com";
  acc = [NSMutableDictionary dictionaryWithObjectsAndKeys:new_id(icloud ? @"icloud" : @"dav"), @"id", @"password", @"method",
         [NSString stringWithUTF8String:server], @"server", [NSString stringWithUTF8String:user], @"user",
         icloud ? @"cards" : @"categories", @"groups", nil];
  if (icloud) [acc setObject:@"https://caldav.icloud.com" forKey:@"calServer"];
  if (!(s = dav_session_new(server, dav_auth_password_new(user, [secret UTF8String]), &e))) { fprintf(stderr, "%s\n", e.msg); return 1; }
  { dav_session *cs = icloud ? dav_session_new("https://caldav.icloud.com", dav_auth_password_new(user, [secret UTF8String]), &e) : s;
    if (!cs) { fprintf(stderr, "%s\n", e.msg); dav_session_free(s); return 1; }
    rc = add_account(acc, secret, s, cs, want);
    if (cs != s) dav_session_free(cs); }
  dav_session_free(s);
  return rc;
}

static int cmd_list(void) {
  NSArray *accs = BridgeAccounts(); NSDictionary *st = BridgeStatus(); unsigned i;
  if (![accs count]) { printf("No accounts. Add one with davbridge add-nextcloud or add-password.\n"); return 0; }
  for (i = 0; i < [accs count]; i++) {
    NSDictionary *a = [accs objectAtIndex:i], *s = [st objectForKey:[a objectForKey:@"id"]];
    printf("%s  %s as %s", [[a objectForKey:@"id"] UTF8String], [[a objectForKey:@"server"] UTF8String], [[a objectForKey:@"user"] UTF8String]);
    if ([a objectForKey:@"collection"]) printf(", address book \"%s\", groups as %s", [[a objectForKey:@"collectionName"] UTF8String], [[a objectForKey:@"groups"] UTF8String]);
    printf("\n");
    { NSArray *cl = [a objectForKey:@"calendars"]; unsigned k;
      if ([cl count]) { printf("    calendars:"); for (k = 0; k < [cl count]; k++) { NSDictionary *c = [cl objectAtIndex:k];
          printf("%s \"%s\"%s", k ? "," : "", [[c objectForKey:@"name"] UTF8String], [c objectForKey:@"enabled"] && ![[c objectForKey:@"enabled"] boolValue] ? " (off)" : ""); } printf("\n"); } }
    if (s) printf("    last sync %s: %s\n", [[[s objectForKey:@"when"] descriptionWithCalendarFormat:@"%Y-%m-%d %H:%M:%S" timeZone:nil locale:nil] UTF8String],
                  [[s objectForKey:@"message"] UTF8String]);
  }
  return 0;
}

/* "davbridge sync" while the agent runs: the agent syncs (it knows which contacts changed, so
 * it needn't check them all, and two processes never sync at once). */
@interface Waiter : NSObject { @public BOOL acked, done; int failed; NSString *summary; }
@end
@implementation Waiter
- (void)ack:(NSNotification *)n { acked = YES; }
- (void)synced:(NSNotification *)n {
  NSDictionary *u = [n userInfo];
  if (!acked) return;                           /* an earlier sync finishing: not ours */
  summary = [[u objectForKey:@"summary"] copy]; failed = [[u objectForKey:@"failed"] intValue]; done = YES;
}
@end

static BOOL agent_running(void) {
  NSString *p = [NSString stringWithContentsOfFile:BridgeAgentPidPath()]; int pid = [p intValue];
  return pid > 0 && kill(pid, 0) == 0;
}
/* 1 = the agent synced (*failed set), 0 = no agent answered */
static int sync_via_agent(int *failed) {
  NSDistributedNotificationCenter *dc = [NSDistributedNotificationCenter defaultCenter];
  Waiter *w = [[[Waiter alloc] init] autorelease]; NSDate *giveUp; int busy;
  if (!agent_running()) return 0;
  [dc addObserver:w selector:@selector(ack:) name:BRIDGE_ACK object:nil];
  [dc addObserver:w selector:@selector(synced:) name:BRIDGE_SYNCED object:nil];
  [dc postNotificationName:BRIDGE_SYNC_NOW object:nil userInfo:nil deliverImmediately:YES];
  giveUp = [NSDate dateWithTimeIntervalSinceNow:10];
  while (!w->acked && [giveUp timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
  if (!w->acked) {                               /* in the middle of a sync, or not listening */
    int fd = BridgeTryLock(); busy = fd < 0; BridgeUnlock(fd);
    if (!busy) { [dc removeObserver:w]; return 0; }
    printf("The background sync is busy; waiting for it...\n");
  }
  giveUp = [NSDate dateWithTimeIntervalSinceNow:1800];
  while (!w->done && [giveUp timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
  [dc removeObserver:w];
  if (!w->done) { printf("The background sync didn't finish in 30 minutes; see ~/Library/Logs/davbridge.log.\n"); *failed = 1; return 1; }
  printf("%s\n", [w->summary length] ? [w->summary UTF8String] : "No accounts.");
  *failed = w->failed; [w->summary release];
  return 1;
}

static BOOL agent_running(void);
static NSString *agent_plist(void);
static int cmd_status(void) {                       /* everything the preference pane shows, as a plist */
  NSMutableArray *accs = BridgeAccounts(); NSDictionary *st = BridgeStatus(); unsigned i; NSData *d; NSString *err = nil;
  NSMutableDictionary *o = [NSMutableDictionary dictionary];
  for (i = 0; i < [accs count]; i++) {
    NSMutableDictionary *a = [accs objectAtIndex:i]; NSDictionary *s1 = [st objectForKey:[a objectForKey:@"id"]];
    if (s1) [a setObject:s1 forKey:@"status"];
  }
  [o setObject:accs forKey:@"accounts"];
  [o setObject:[NSNumber numberWithBool:[[NSFileManager defaultManager] fileExistsAtPath:agent_plist()]] forKey:@"installed"];
  [o setObject:[NSNumber numberWithBool:agent_running()] forKey:@"running"];
  [o setObject:@DAVBRIDGE_VERSION forKey:@"version"];
  d = [NSPropertyListSerialization dataFromPropertyList:o format:NSPropertyListXMLFormat_v1_0 errorDescription:&err];
  if (!d) { fprintf(stderr, "%s\n", [err UTF8String]); return 1; }
  fwrite([d bytes], 1, [d length], stdout);
  return 0;
}
static int find_account(NSMutableArray *accs, const char *aid) {
  unsigned i; for (i = 0; i < [accs count]; i++) if (!strcmp([[[accs objectAtIndex:i] objectForKey:@"id"] UTF8String], aid)) return (int)i;
  fprintf(stderr, "No account %s (see davbridge list).\n", aid); return -1;
}
static int cmd_set_calendars(const char *aid, char **hrefs, int n) {
  int lock = BridgeLock(), k, i; NSMutableArray *accs = BridgeAccounts(), *cl; unsigned j;
  if ((k = find_account(accs, aid)) < 0) { BridgeUnlock(lock); return 1; }
  cl = [NSMutableArray array];
  for (j = 0; j < [[[accs objectAtIndex:k] objectForKey:@"calendars"] count]; j++) {
    NSMutableDictionary *c = [[[[[accs objectAtIndex:k] objectForKey:@"calendars"] objectAtIndex:j] mutableCopy] autorelease]; BOOL on = NO;
    for (i = 0; i < n; i++) if (dav_url_equal(hrefs[i], [[c objectForKey:@"href"] UTF8String])) on = YES;
    [c setObject:[NSNumber numberWithBool:on] forKey:@"enabled"];
    [cl addObject:c];
  }
  [[accs objectAtIndex:k] setObject:cl forKey:@"calendars"];
  BridgeSaveAccounts(accs);
  BridgeUnlock(lock);
  BridgeLog(@"%s: %d of %u calendars shown in iCal", aid, n, (unsigned)[cl count]);
  return 0;
}
static int cmd_refresh(const char *aid) {           /* calendars made on the server since sign-in */
  int lock = BridgeLock(), k; NSMutableArray *accs = BridgeAccounts(), *cl; NSArray *now; dav_err e; dav_session *s; unsigned i, j; int added = 0, gone = 0;
  memset(&e, 0, sizeof e);
  if ((k = find_account(accs, aid)) < 0) { BridgeUnlock(lock); return 1; }
  if (!(s = BridgeCalendarSession([accs objectAtIndex:k], &e))) { fprintf(stderr, "%s\n", e.msg); BridgeUnlock(lock); return 1; }
  now = list_calendars(s, &e); dav_session_free(s);
  if (!now) { fprintf(stderr, "Couldn't list the calendars: %s\n", e.msg); BridgeUnlock(lock); return 1; }
  cl = [NSMutableArray array];
  for (i = 0; i < [now count]; i++) {
    NSMutableDictionary *c = [[[now objectAtIndex:i] mutableCopy] autorelease]; NSArray *old = [[accs objectAtIndex:k] objectForKey:@"calendars"]; BOOL had = NO;
    for (j = 0; j < [old count]; j++) if (dav_url_equal([[c objectForKey:@"href"] UTF8String], [[[old objectAtIndex:j] objectForKey:@"href"] UTF8String])) {
      had = YES; if ([[old objectAtIndex:j] objectForKey:@"enabled"]) [c setObject:[[old objectAtIndex:j] objectForKey:@"enabled"] forKey:@"enabled"];
    }
    if (!had) added++;
    [cl addObject:c];
  }
  gone = (int)[[[accs objectAtIndex:k] objectForKey:@"calendars"] count] + added - (int)[cl count];
  [[accs objectAtIndex:k] setObject:cl forKey:@"calendars"];
  BridgeSaveAccounts(accs);
  BridgeUnlock(lock);
  printf("%d new calendar%s, %d no longer on the server.\n", added, added == 1 ? "" : "s", gone);
  return 0;
}

static int cmd_sync(void) {
  NSString *summary = nil; int failed;
  if (sync_via_agent(&failed)) return failed ? 1 : 0;
  failed = BridgeSyncAll(&summary);
  printf("%s\n", [summary length] ? [summary UTF8String] : "No accounts.");
  return failed ? 1 : 0;
}

static int cmd_remove(const char *aid) {
  int lock = BridgeLock();                      /* not while a sync is using this account */
  NSMutableArray *accs = BridgeAccounts(); unsigned i; NSString *ids = [NSString stringWithUTF8String:aid];
  for (i = 0; i < [accs count]; i++) {
    NSDictionary *a = [accs objectAtIndex:i]; dav_err e; dav_session *s;
    if (![[a objectForKey:@"id"] isEqual:ids]) continue;
    memset(&e, 0, sizeof e);
    if ([[a objectForKey:@"method"] isEqualToString:@"nextcloud"] && (s = BridgeSession(a, &e))) {
      dav_auth *au = dav_auth_nextcloud_restore([[a objectForKey:@"server"] UTF8String], [[a objectForKey:@"user"] UTF8String],
                                                [BridgeKeychainGet(ids) UTF8String]);
      if (au && dav_auth_signout(au, &e) == 0) printf("Signed out: the app password was revoked on the server.\n");
      else printf("Couldn't revoke the app password (%s); remove it in Nextcloud: Settings > Security.\n", e.msg);
      dav_auth_free(au); dav_session_free(s);
    } else printf("Forgotten on this Mac. Revoke the app password on the service's website if you no longer use it.\n");
    if ([[a objectForKey:@"calendars"] count]) {
      if (BridgeRemoveCalendars(a) == 0) printf("Its calendars were taken out of iCal (they stay on the server).\n");
      else printf("Couldn't take its calendars out of iCal (see the log); delete them there if you like.\n");
    }
    BridgeKeychainDelete(ids);
    BridgeForgetStatus(ids);
    [[NSFileManager defaultManager] removeFileAtPath:[BridgeDir() stringByAppendingPathComponent:ids] handler:nil];
    [accs removeObjectAtIndex:i];
    BridgeSaveAccounts(accs);
    BridgeLog(@"removed account %@", ids);
    printf("Removed %s. Your contacts stay in Address Book.\n", aid);
    BridgeUnlock(lock);
    return 0;
  }
  BridgeUnlock(lock);
  fprintf(stderr, "No account %s (see davbridge list).\n", aid);
  return 1;
}

/* ---- install: the binary and CA bundle into Application Support, a LaunchAgent ---- */
/* 10.5 has launchd session types (the agent belongs in Aqua, the login session); 10.4 doesn't */
static const char *session_flag(void) {
  struct utsname n;
  return !uname(&n) && atoi(n.release) >= 9 ? "-S Aqua " : "";
}
static int launchctl(const char *verb, NSString *plist) {
  return system([[NSString stringWithFormat:@"launchctl %s %s'%@' 2>/dev/null", verb, session_flag(), plist] UTF8String]);
}
static NSString *agent_plist(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/org.ppc.davbridge.plist"]; }
static int cmd_install(const char *argv0) {
  NSFileManager *fm = [NSFileManager defaultManager]; char exe[1024]; NSString *src, *dst = [BridgeDir() stringByAppendingPathComponent:@"davbridge"];
  NSString *ca = [BridgeDir() stringByAppendingPathComponent:@"cacert.pem"], *srcdir; NSDictionary *plist;
  if (!realpath(argv0, exe)) { fprintf(stderr, "Can't find myself.\n"); return 1; }
  src = [NSString stringWithUTF8String:exe]; srcdir = [src stringByDeletingLastPathComponent];
  if (![src isEqualToString:dst]) {
    [fm removeFileAtPath:dst handler:nil]; [fm removeFileAtPath:ca handler:nil];
    if (![fm copyPath:src toPath:dst handler:nil] || ![fm copyPath:[srcdir stringByAppendingPathComponent:@"cacert.pem"] toPath:ca handler:nil]) {
      fprintf(stderr, "Couldn't copy davbridge and cacert.pem into %s\n", [BridgeDir() UTF8String]); return 1;
    }
  }
  plist = [NSDictionary dictionaryWithObjectsAndKeys:LABEL, @"Label",
           [NSArray arrayWithObjects:dst, @"run", nil], @"ProgramArguments",
           [NSNumber numberWithBool:YES], @"RunAtLoad",
           [NSNumber numberWithBool:NO], @"OnDemand",                 /* 10.4: keep it running */
           [NSNumber numberWithBool:YES], @"KeepAlive",               /* 10.5 */
           @"Aqua", @"LimitLoadToSessionType",                        /* 10.5: the login session */
           [NSNumber numberWithInt:10], @"Nice",
           [NSNumber numberWithBool:YES], @"LowPriorityIO", nil];
  [fm createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"] attributes:nil];
  launchctl("unload", agent_plist());
  if (![plist writeToFile:agent_plist() atomically:YES]) { fprintf(stderr, "Couldn't write %s\n", [agent_plist() UTF8String]); return 1; }
  if (launchctl("load", agent_plist()) != 0) {
    fprintf(stderr, "launchctl couldn't start it; it will start at your next login.\n");
  }
  printf("Installed: davbridge now syncs in the background (every %d minutes, and soon after you edit Address Book).\n"
         "Log: ~/Library/Logs/davbridge.log\n", (int)(SYNC_EVERY / 60));
  return 0;
}
static int cmd_uninstall(void) {
  launchctl("unload", agent_plist());
  [[NSFileManager defaultManager] removeFileAtPath:agent_plist() handler:nil];
  /* the engine stays: the preference pane runs this copy for everything */
  [[NSFileManager defaultManager] removeFileAtPath:BridgeAgentPidPath() handler:nil];
  printf("Background syncing stopped. Accounts and sync state are kept; davbridge install starts it again.\n");
  return 0;
}

/* ---- the agent ---- */
@interface Agent : NSObject { NSTimer *soon; int failures; NSDate *nextRegular; }
- (void)tick:(NSTimer *)t;
@end
@implementation Agent
- (id)init {
  if ((self = [super init])) {
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(edited:) name:kABDatabaseChangedExternallyNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(edited:) name:CalStoreICalChanged object:nil];   /* iCal, via Sync Services */
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(syncNow:) name:BRIDGE_SYNC_NOW object:nil];
    [NSTimer scheduledTimerWithTimeInterval:15.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    nextRegular = [[NSDate dateWithTimeIntervalSinceNow:5] retain];      /* first sync shortly after login */
  }
  return self;
}
- (void)edited:(NSNotification *)n {                 /* Address Book changed in another app: sync soon */
  NSDate *t = [NSDate dateWithTimeIntervalSinceNow:AFTER_EDIT];
  if ([t compare:nextRegular] == NSOrderedAscending) { [nextRegular release]; nextRegular = [t retain]; }
}
- (void)syncNow:(NSNotification *)n {          /* "davbridge sync" asked */
  [[NSDistributedNotificationCenter defaultCenter] postNotificationName:BRIDGE_ACK object:nil userInfo:nil deliverImmediately:YES];
  BridgeLog(@"sync requested");
  [nextRegular release]; nextRegular = [[NSDate distantPast] retain];
  [self performSelector:@selector(tick:) withObject:nil afterDelay:0];
}
- (void)tick:(NSTimer *)t {
  NSAutoreleasePool *pool;
  if ([nextRegular timeIntervalSinceNow] > 0) return;
  pool = [[NSAutoreleasePool alloc] init];
  { NSString *summary = nil; int failed = BridgeSyncAll(&summary);
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:BRIDGE_SYNCED object:nil
      userInfo:[NSDictionary dictionaryWithObjectsAndKeys:summary ? summary : @"", @"summary", [NSNumber numberWithInt:failed], @"failed", nil]
      deliverImmediately:YES];
    /* failures back off: 2, 4, 8, 16 min, then hourly */
    failures = failed ? failures + 1 : 0;
    [nextRegular release];
    nextRegular = [[NSDate dateWithTimeIntervalSinceNow:failures ? (failures > 4 ? 3600 : SYNC_EVERY * (1 << (failures - 1))) : SYNC_EVERY] retain]; }
  [pool release];
}
@end

static int cmd_run(void) {
  Agent *a;
  BridgeLog(@"davbridge agent started (pid %d)", (int)getpid());
  [[NSString stringWithFormat:@"%d\n", (int)getpid()] writeToFile:BridgeAgentPidPath() atomically:YES];
  [ABAddressBook sharedAddressBook];
  BridgeWatchCalendars();
  a = [[Agent alloc] init];
  [[NSRunLoop currentRunLoop] run];
  [a release];
  return 0;
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; int rc, c; const char *cmd;
  setvbuf(stdout, NULL, _IOLBF, 0);             /* keep messages in order when piped to a file */
  while ((c = getopt(argc, argv, "vp")) != -1) {
    if (c == 'v') BridgeVerbose = 1;
    else if (c == 'p') {                          /* machine lines on the real stdout, the rest nowhere */
      int fd = dup(1);
      porc = fdopen(fd, "w"); freopen("/dev/null", "w", stdout);
    } else return usage();
  }
  if (optind >= argc) return usage();
  cmd = argv[optind];
  if (!strcmp(cmd, "add-nextcloud") && optind + 1 < argc) rc = cmd_add_nextcloud(argv[optind + 1], optind + 2 < argc ? argv[optind + 2] : NULL);
  else if (!strcmp(cmd, "add-password") && optind + 2 < argc) rc = cmd_add_password(argv[optind + 1], argv[optind + 2], optind + 3 < argc ? argv[optind + 3] : NULL);
  else if (!strcmp(cmd, "list")) rc = cmd_list();
  else if (!strcmp(cmd, "sync")) rc = cmd_sync();
  else if (!strcmp(cmd, "remove") && optind + 1 < argc) rc = cmd_remove(argv[optind + 1]);
  else if (!strcmp(cmd, "install")) rc = cmd_install(argv[0]);
  else if (!strcmp(cmd, "uninstall")) rc = cmd_uninstall();
  else if (!strcmp(cmd, "run")) rc = cmd_run();
  else if (!strcmp(cmd, "status")) rc = cmd_status();
  else if (!strcmp(cmd, "set-calendars") && optind + 1 < argc) rc = cmd_set_calendars(argv[optind + 1], argv + optind + 2, argc - optind - 2);
  else if (!strcmp(cmd, "refresh") && optind + 1 < argc) rc = cmd_refresh(argv[optind + 1]);
  else rc = usage();
  [pool release];
  return rc;
}
