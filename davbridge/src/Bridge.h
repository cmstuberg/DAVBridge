/* Bridge: accounts, Keychain, and running syncs (board e55). 10.4+, ObjC 1.
 *
 * Accounts live in ~/Library/Application Support/davbridge/accounts.plist (no secrets);
 * each account's password or token is in the login Keychain (service "davbridge", account
 * = the account id). Sync state per account: .../davbridge/<id>/ (see ABStore.h). Status for
 * `davbridge list` and a future settings window: .../davbridge/status.plist.
 * Log: ~/Library/Logs/davbridge.log (counts and errors; never contact data or secrets). */
#import <Foundation/Foundation.h>
#include "ppcdav.h"

NSString *BridgeDir(void);                       /* ~/Library/Application Support/davbridge */
void BridgeLog(NSString *fmt, ...);              /* to the log file (and stderr when verbose) */
extern int BridgeVerbose;

/* Keychain (generic passwords, service "davbridge") */
BOOL BridgeKeychainSet(NSString *account, NSString *secret);
NSString *BridgeKeychainGet(NSString *account);  /* nil if none */
void BridgeKeychainDelete(NSString *account);

/* Accounts: NSMutableDictionary with keys id, method (password|nextcloud), server, user,
 * collection (absolute URL), collectionName, groups (categories|cards|none) for contacts (only one
 * account has those), calendars + calServer for calendars (any number of accounts) */
NSMutableArray *BridgeAccounts(void);
BOOL BridgeSaveAccounts(NSArray *accounts);
/* A signed-in session for an account (secret from the Keychain); NULL + err if not possible. */
dav_session *BridgeSession(NSDictionary *account, dav_err *err);

/* Calendars: an account's "calendars" = [{ href, name, readOnly }]; "calServer" when they live on
 * another host than the contacts (iCloud). */
dav_session *BridgeCalendarSession(NSDictionary *account, dav_err *err);
int BridgeRemoveCalendars(NSDictionary *account);   /* out of iCal (they stay on the server) */
void BridgeWatchCalendars(void);                    /* the agent: let calendar stores listen to Sync Services */

/* One sync of every account. Returns the number of accounts that failed. Only one process
 * syncs at a time (BridgeLock); a process that kept an account's state in memory reloads it
 * when another process has synced that account since. */
int BridgeSyncAll(NSString **summary);
/* The cross-process sync lock (flock on .../davbridge/sync.lock). BridgeLock waits for it;
 * BridgeTryLock returns -1 at once when another process holds it. */
int BridgeLock(void);
int BridgeTryLock(void);
void BridgeUnlock(int fd);

/* The background agent and "davbridge sync": the agent posts SYNCED after each sync and syncs
 * at once on SYNC_NOW (distributed notifications in the user's session). */
#define BRIDGE_SYNC_NOW @"org.ppc.davbridge.syncnow"
#define BRIDGE_ACK      @"org.ppc.davbridge.syncing"
#define BRIDGE_SYNCED   @"org.ppc.davbridge.synced"   /* userInfo: summary, failed */
NSString *BridgeAgentPidPath(void);
/* Status of the last sync per account id: { when, ok, message } */
NSDictionary *BridgeStatus(void);
void BridgeForgetStatus(NSString *accountId);
