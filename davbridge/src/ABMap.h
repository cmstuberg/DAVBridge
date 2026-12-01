/* ABMap: vCard <-> Address Book person, for the contacts bridge (board e55). 10.4+, ObjC 1.
 *
 * Lossless by construction. Each line of a server vCard is read as "facts" (Address Book
 * property, label, value). Writing a person back starts from the last server copy: a line
 * is kept word for word while all its facts still hold in Address Book, and only facts that
 * changed get new lines. So whatever Address Book can't hold (PO boxes, X- properties,
 * IMPP, server formatting) survives every round trip untouched unless the user edits that
 * very value.
 *
 * Managed here: names (N, FN, nickname, maiden, phonetic), ORG + department, TITLE, BDAY,
 * NOTE, PHOTO, X-ABShowAs, TEL, EMAIL, ADR (+ X-ABADR country code), URL, X-ABDATE /
 * ANNIVERSARY, X-ABRELATEDNAMES, X-AIM/JABBER/MSN/YAHOO/ICQ and IMPP, with Apple's
 * itemN.X-ABLabel custom labels. Groups are handled by the bridge, not here. */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#include "ppcdav.h"

/* Make person say what card says: sets every managed property, removing those the card
 * lacks. person may be new (not yet in an address book). */
void ABMapApplyCard(const dav_comp *card, ABPerson *person);

/* The vCard for person. base: the last copy from the server (NULL for a contact made on
 * the Mac; then uid names the new card). Returns malloc'd text (CRLF, folded) or NULL. */
char *ABMapWriteCard(ABPerson *person, const dav_comp *base, const char *uid, size_t *len);

/* A fingerprint of everything managed about person (to spot local edits cheaply). */
NSString *ABMapFingerprint(ABPerson *person);

/* Groups as CATEGORIES (Nextcloud): with ABMAP_CATEGORIES the person's Address Book groups
 * are part of the card (CATEGORIES:a,b) and of the fingerprint. ABMapApplyCard never
 * changes group membership: the caller applies ABMapCardCategories() once the person is
 * in the address book. */
enum { ABMAP_CATEGORIES = 1 };
char *ABMapWriteCardEx(ABPerson *person, const dav_comp *base, const char *uid, size_t *len, int flags);
NSString *ABMapFingerprintEx(ABPerson *person, int flags);
/* The vCard line names (TEL, NOTE, PHOTO...) the last ABMapWriteCard(Ex) call dropped from
 * or added to its base card, sorted, no repeats; empty when the card came out unchanged
 * (then there is nothing to send). For the log: names only, never values. */
NSArray *ABMapLastChanges(void);
NSArray *ABMapCardCategories(const dav_comp *card);   /* the names in the first CATEGORIES line */

/* Group cards (iCloud, iOS: X-ADDRESSBOOKSERVER-KIND:group with -MEMBER:urn:uuid:<UID> lines).
 * Written the same lossless way: name and member lines are kept while they still hold. */
int ABMapIsGroupCard(const dav_comp *card);
NSString *ABMapGroupName(const dav_comp *card);
NSArray *ABMapGroupMembers(const dav_comp *card);     /* member UIDs */
/* known: every UID this Mac has; member lines for other UIDs are kept as they are. */
char *ABMapWriteGroupCard(NSString *name, NSArray *memberUIDs, NSSet *known, const dav_comp *base, const char *uid, size_t *len);
NSString *ABMapGroupFingerprint(NSString *name, NSArray *memberUIDs);

/* The display name a vCard's FN gets for person. */
NSString *ABMapDisplayName(ABPerson *person);
