/* ABStore: Address Book as the local side of a libppcdav mirror (board e55). 10.4+, ObjC 1.
 *
 * The whole Address Book mirrors one server address book. Kept in the store's directory:
 *   mirror.state   libppcdav's sync state (token; UID -> href, etag)
 *   map.txt        Address Book id -> vCard UID, fingerprint, modification date
 *   cards/         the last server copy of each card (the base for lossless writes)
 * Local changes: Address Book's change notifications name the contacts edited since the last
 * sync (only those are fingerprinted); added and removed contacts show up by id. A full
 * fingerprint scan runs on the first sync after opening, every 6 hours, and whenever a
 * notification doesn't say what changed. (Modification dates can't be used: on 10.5 a
 * contact's date only moves on its first save in a process.) Notifications from other
 * processes (the Address Book app) arrive through the run loop. A new contact's UID is saved before it is pushed, so a sync that
 * fails part-way can be repeated without making duplicates.
 *
 * First sync (no state yet): Address Book is backed up (a copy of its folder, which
 * Address Book's File > Revert to Archive can restore), the server's contacts come down,
 * contacts that match one already on the Mac (same name and a shared email or phone) are
 * linked instead of added (the server's version wins), and contacts only on the Mac go up.
 *
 * Groups, by the account's group style:
 *   ABGroupsCards       Address Book groups <-> group cards (iCloud; iOS clients anywhere)
 *   ABGroupsCategories  a contact's groups <-> its CATEGORIES line (Nextcloud's web groups)
 *   ABGroupsNone        groups stay on the Mac
 * Group cards are never made into people; in the other styles they are left on the server
 * as they are. */
typedef enum { ABGroupsNone = 0, ABGroupsCategories = 1, ABGroupsCards = 2 } ABGroupMode;
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#include "ppcdav.h"

typedef struct {
  int pushed, pulled, conflicts;      /* from the mirror */
  int added, updated, removed;        /* applied to Address Book */
  int linked, uploaded;               /* first sync: matched existing contacts / Mac-only ones sent */
  int first;                          /* this was the first sync */
  double seconds;
} ABStoreStats;

@interface ABStore : NSObject {
  ABAddressBook *ab;
  NSString *dir;
  dav_mirror *mirror;
  NSMutableDictionary *byAB;          /* AB unique id -> NSMutableDictionary { uid, fp, mod } */
  NSMutableDictionary *byUID;         /* vCard UID -> AB unique id */
  NSString *backupDir;
  char *collection;
  ABGroupMode groupMode;
  NSMutableSet *dirty;                /* AB ids changed since the last sync */
  BOOL fullScan;
  double lastFullScan;
  void (*logfn)(void *, const char *);
  void *logctx;
}
/* dir: created if missing. collection: the address book's absolute URL. */
- (id)initWithDirectory:(NSString *)dir collection:(const char *)collection error:(dav_err *)err;
- (void)setLog:(void (*)(void *ctx, const char *line))fn context:(void *)ctx;
/* Where first-sync backups go (default ~/Documents/davbridge backups). */
- (void)setBackupDirectory:(NSString *)path;
/* Set before the first sync, and keep it (default ABGroupsCategories). */
- (void)setGroupMode:(ABGroupMode)mode;
/* One sync. 0 or a DAV_E* code. On failure nothing is lost: run it again later. */
- (int)sync:(dav_session *)s stats:(ABStoreStats *)st error:(dav_err *)err;
- (BOOL)hasSynced;
/* Fingerprint every contact on the next sync. */
- (void)scanEverything;
- (NSString *)lastBackup;             /* path of the backup made by the first sync, if any */
@end

/* Is this vCard a group card rather than a person? */
int ABStoreIsGroupCard(const dav_comp *card);
