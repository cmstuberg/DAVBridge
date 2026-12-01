/* CalStore: an account's server calendars in iCal, through Sync Services (board e55, slice 5).
 * 10.4+ (iCal 2 and 3), ObjC 1.
 *
 * Each server calendar the account syncs is one calendar in iCal. The store is a Sync Services
 * client (one per account) that holds exactly the records of those calendars; everything else
 * Sync Services offers it (the user's own calendars) is refused, so it is never read into the
 * bridge, changed or uploaded.
 *
 * One sync:
 *   1. a Sync Services session: push what came from the server last time (or everything, when
 *      the engine asks for a slow sync), pull what iCal changed in our calendars;
 *   2. each server calendar: send the objects iCal changed (ICMap, lossless against the cached
 *      server copy), take the server's changes (dav_mirror);
 *   3. if the server had changes: a second session pushes them to iCal.
 * State in <dir>: records (every record of our calendars), pending pushes, the objects iCal
 * changed and the server hasn't had yet, per-calendar mirror states and server copies. All of it
 * is saved before the next step, so a crash or a failed connection resumes where it was.
 *
 * Safety: in a slow sync Sync Services deletes every record the client once accepted but doesn't
 * push, so nothing accepted is ever just dropped: records that leave our calendars are kept
 * (`foreign`) and pushed back as they are. And a calendar deleted in iCal is taken as "stop showing it on this Mac": its events stay
 * on the server, the calendar is marked hidden, and nothing more is synced for it. */
#import <Foundation/Foundation.h>
#include "ppcdav.h"

typedef struct {
  int toServer, fromServer, conflicts;     /* objects sent / received */
  int ssPushed, ssPulled, refused;         /* Sync Services records pushed / accepted / refused */
  int calendars;                           /* server calendars synced */
  double seconds;
} CalStoreStats;

@interface CalStore : NSObject {
  NSString *dir, *clientId, *account;
  NSString *token;                   /* random, per store: part of every record id we make, so ids never
                                        meet those of an earlier store (a removed account, a crash) */
  NSMutableDictionary *records;      /* record id -> record: every record of our calendars */
  NSMutableDictionary *pending;      /* record id -> "push" | "delete": for the next session */
  NSMutableDictionary *objects;      /* main record id -> { uid, cal } */
  NSMutableSet *dirty;               /* main record ids iCal changed, not yet on the server */
  NSMutableDictionary *gone;         /* uid -> cal index: objects iCal deleted, not yet on the server */
  NSMutableArray *cals;              /* per calendar: { href, name, id, readOnly, hidden } */
  NSMutableDictionary *foreign;      /* records Sync Services counts as ours that left our calendars (an
                                        event dragged into a local calendar). Kept current and pushed
                                        in every slow sync: one not pushed there would be DELETED. */
  void (*logfn)(void *, const char *); void *logctx;
  NSString *label;                   /* "Nextcloud", "iCloud", a host: added to every calendar's title */
  BOOL iCalChanged;                  /* Sync Services said iCal changed something (or we don't know) */
  double lastSession;
  long truthTime;                    /* data.syncdb's mtime right after our last session (0 = unknown) */
}
/* dir: this account's state directory; clientId: unique per account (e.g. "org.ppc.davbridge.dav-1") */
- (id)initWithDirectory:(NSString *)d client:(NSString *)cid account:(NSString *)name error:(dav_err *)err;
- (void)setLog:(void (*)(void *, const char *))fn context:(void *)ctx;
/* iCal shows each server calendar as "<name> (<label>)". Sync Services treats two calendars with
 * the same title as ONE (identity = title + read only): a server calendar named like a local one
 * would be merged with it, and the local events uploaded. The label keeps them apart. Set it
 * before setCalendars:. */
- (void)setLabel:(NSString *)l;
/* The server calendars to sync: { href, name, readOnly }. New ones are added (and created in
 * iCal at the next sync); ones no longer listed are removed from iCal (not from the server). */
- (void)setCalendars:(NSArray *)serverCalendars;
- (NSArray *)calendars;
- (int)sync:(dav_session *)s stats:(CalStoreStats *)st error:(dav_err *)err;
/* A sync skips the Sync Services session (the slow part on a G3) when nothing is pending and
 * Sync Services' data file hasn't changed since our last session (no client, iCal included, has
 * pushed anything); one runs at least every 10 minutes anyway. In a long-running process, also
 * listen for Sync Services' alerts (10.5 sends them; 10.4 doesn't seem to): posts
 * CalStoreICalChanged (object: self) so the agent syncs soon. */
- (void)watchICal;
/* Take every record of our calendars out of iCal and forget the client (account removed). */
- (int)removeFromICal:(dav_err *)err;
@end
#define CalStoreICalChanged @"CalStoreICalChanged"
