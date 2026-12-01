/* abtest: ABStore end to end, with the real Address Book of the account it runs in and a
 * temporary address book on the server (removed at the end).
 *   abtest -c ~/.config/ppc/dav-nextcloud.conf
 * It EMPTIES that account's Address Book, so it refuses to run as anyone but the "claude"
 * test user on the quad. */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#import "ABStore.h"
#import "ABMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int dav__test_fail_after_pushes;
static int fails, checks;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); } } while (0)

static char url[512], user[256], pass[256];
static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  if (!fp) { perror(f); exit(2); }
  while (fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v);
    else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  fclose(fp);
}
static void logline(void *ctx, const char *l) { (void)ctx; printf("  | %s\n", l); }

static dav_session *S; static char *COLL; static char helper_dir[512];
static ABAddressBook *AB;

/* save, then let Address Book deliver its change notifications (they come through the run loop) */
static void save_ab(void) {
  [AB save];
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
}
static void wipe_ab(void) {
  NSArray *a = [AB people]; unsigned i;
  for (i = 0; i < [a count]; i++) [AB removeRecord:[a objectAtIndex:i]];
  a = [AB groups];
  for (i = 0; i < [a count]; i++) [AB removeRecord:[a objectAtIndex:i]];
  save_ab();
}
static ABPerson *person(NSString *first, NSString *last, NSString *email, NSString *phone) {
  ABPerson *p = [[[ABPerson alloc] init] autorelease]; ABMutableMultiValue *mv;
  [p setValue:first forProperty:kABFirstNameProperty]; [p setValue:last forProperty:kABLastNameProperty];
  if (email) { mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:email withLabel:kABWorkLabel]; [p setValue:mv forProperty:kABEmailProperty]; }
  if (phone) { mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:phone withLabel:kABPhoneMobileLabel]; [p setValue:mv forProperty:kABPhoneProperty]; }
  [AB addRecord:p];
  return p;
}
static NSArray *find(NSString *first, NSString *last) {
  NSMutableArray *r = [NSMutableArray array]; NSArray *a = [AB people]; unsigned i;
  for (i = 0; i < [a count]; i++) {
    ABPerson *p = [a objectAtIndex:i];
    if ([[p valueForProperty:kABFirstNameProperty] isEqual:first] && [[p valueForProperty:kABLastNameProperty] isEqual:last]) [r addObject:p];
  }
  return r;
}
static int put_card(const char *uid, const char *body, const char *if_match, char **etag) {
  char *href = dav_member_href(COLL, uid, DAV_CARDDAV); dav_err e; int rc;
  rc = dav_put(S, DAV_CARDDAV, href, body, strlen(body), if_match, etag, &e);
  if (rc) printf("  put %s: %s\n", uid, e.msg);
  free(href); return rc;
}
/* the server's cards: count, and the text of the one with uid (malloc'd) */
static int server_cards(const char *uid, char **text) {
  dav_changes ch; dav_err e; int i, n = 0; dav_object *ob; int nob;
  const char **hs;
  if (text) *text = NULL;
  if (dav_changes_since(S, COLL, NULL, &ch, &e)) { printf("  list: %s\n", e.msg); return -1; }
  hs = malloc(sizeof *hs * (size_t)(ch.n + 1));
  for (i = 0; i < ch.n; i++) if (!ch.v[i].deleted) hs[n++] = ch.v[i].href;
  if (text && uid && !dav_fetch(S, DAV_CARDDAV, COLL, hs, n, &ob, &nob, &e)) {
    for (i = 0; i < nob; i++) {
      dav_comp *c = dav_card_parse(ob[i].data, ob[i].len, NULL);
      if (c && dav_object_uid(c) && !strcmp(dav_object_uid(c), uid)) *text = strdup(ob[i].data);
      dav_comp_free(c);
    }
    dav_objects_free(ob, nob);
  }
  free(hs); dav_changes_free(&ch);
  return n;
}
static int server_uid_count(const char *fn_value) {     /* cards whose FN is fn_value */
  dav_changes ch; dav_err e; int i, n = 0, hits = 0; dav_object *ob; int nob; const char **hs;
  if (dav_changes_since(S, COLL, NULL, &ch, &e)) return -1;
  hs = malloc(sizeof *hs * (size_t)(ch.n + 1));
  for (i = 0; i < ch.n; i++) if (!ch.v[i].deleted) hs[n++] = ch.v[i].href;
  if (!dav_fetch(S, DAV_CARDDAV, COLL, hs, n, &ob, &nob, &e)) {
    for (i = 0; i < nob; i++) {
      dav_comp *c = dav_card_parse(ob[i].data, ob[i].len, NULL); const dav_prop *f = c ? dav_comp_prop(c, "FN") : NULL;
      if (f && f->value && !strcmp(f->value, fn_value)) hits++;
      dav_comp_free(c);
    }
    dav_objects_free(ob, nob);
  }
  free(hs); dav_changes_free(&ch);
  return hits;
}

static ABStoreStats sync1(ABStore *st) {
  ABStoreStats x; dav_err e; int rc;
  memset(&e, 0, sizeof e);
  rc = [st sync:S stats:&x error:&e];
  if (rc) printf("  sync failed: %s (%s)\n", e.msg, dav_strerror(rc));
  x.seconds = rc ? -1 : x.seconds;
  return x;
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL; int c; dav_err e; char name[64], dirbuf[128]; NSString *dir; ABStore *st; ABStoreStats x;
  char *etagBob = NULL, *text; char *home;
  setvbuf(stdout, NULL, _IONBF, 0);
  while ((c = getopt(argc, argv, "c:")) != -1) if (c == 'c') conf = optarg;
  if (!conf) { fprintf(stderr, "usage: abtest -c account.conf\n"); return 2; }
  if (![NSUserName() isEqualToString:@"claude"]) { fprintf(stderr, "abtest empties Address Book: run it only as the claude test user\n"); return 2; }
  readconf(conf);
  { const char *sl = strrchr(argv[0], '/'); snprintf(helper_dir, sizeof helper_dir, "%.*s", sl ? (int)(sl - argv[0]) : 1, sl ? argv[0] : "."); }
  memset(&e, 0, sizeof e);
  S = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  memset(pass, 0, sizeof pass);
  if (!S || dav_discover(S, DAV_CARDDAV, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  snprintf(name, sizeof name, "ppc-abtest-%ld/", (long)getpid());
  home = malloc(strlen(dav_home(S, DAV_CARDDAV)) + strlen(name) + 1);
  strcpy(home, dav_home(S, DAV_CARDDAV)); strcat(home, name); COLL = home;
  if (dav_make_collection(S, DAV_CARDDAV, COLL, "PPC abtest (temporary)", &e)) { printf("FAIL make: %s\n", e.msg); return 1; }
  snprintf(dirbuf, sizeof dirbuf, "/tmp/abtest.%ld", (long)getpid());
  dir = [NSString stringWithUTF8String:dirbuf];
  AB = [ABAddressBook sharedAddressBook];
  wipe_ab();

  /* server: Alice (also on the Mac), Bob (server only, with a line Address Book can't hold), a group card */
  CHECK(!put_card("s-alice", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-alice\r\nFN:Alice Server\r\nN:Server;Alice;;;\r\nEMAIL;TYPE=WORK:alice@example.com\r\nEND:VCARD\r\n", NULL, NULL));
  CHECK(!put_card("s-bob", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-bob\r\nFN:Bob Server\r\nN:Server;Bob;;;\r\nEMAIL:bob@example.com\r\nX-CUSTOM-KEEP:keep me\r\nEND:VCARD\r\n", NULL, &etagBob));
  CHECK(!put_card("s-group", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-group\r\nFN:Friends\r\nN:Friends;;;;\r\nX-ADDRESSBOOKSERVER-KIND:group\r\nX-ADDRESSBOOKSERVER-MEMBER:urn:uuid:s-alice\r\nEND:VCARD\r\n", NULL, NULL));
  /* Mac: Alice (same email: linked), another Bob Server (different email: kept apart), Carol */
  person(@"Alice", @"Server", @"alice@example.com", @"555-0101");
  person(@"Bob", @"Server", @"bob.other@example.com", nil);
  person(@"Carol", @"Local", @"carol@example.com", @"555-0303");
  save_ab();

  printf("first sync\n");
  st = [[ABStore alloc] initWithDirectory:dir collection:COLL error:&e];
  [st setBackupDirectory:[dir stringByAppendingPathComponent:@"backups"]];
  [st setLog:logline context:NULL];
  CHECK(st && ![st hasSynced]);
  x = sync1(st);
  CHECK(x.seconds >= 0 && x.first && x.linked == 1 && x.added == 1 && x.uploaded == 2);
  CHECK([[AB people] count] == 4);
  CHECK([find(@"Alice", @"Server") count] == 1 && [find(@"Bob", @"Server") count] == 2 && [find(@"Carol", @"Local") count] == 1);
  CHECK(![[find(@"Alice", @"Server") lastObject] valueForProperty:kABPhoneProperty]);   /* linked: the server's version won */
  CHECK(server_cards(NULL, NULL) == 5);
  CHECK([[NSFileManager defaultManager] fileExistsAtPath:[st lastBackup]]);
  CHECK([find(@"Friends", @"") count] == 0 && [[AB people] count] == 4);                 /* the group card is no person */

  printf("nothing changed\n");
  x = sync1(st);
  CHECK(x.seconds >= 0 && x.pushed == 0 && x.pulled == 0 && !x.first);

  printf("edit on the Mac (the server-only line survives)\n");
  { NSArray *bobs = find(@"Bob", @"Server"); unsigned i; ABPerson *sb = nil;
    for (i = 0; i < [bobs count]; i++)
      if ([[[[bobs objectAtIndex:i] valueForProperty:kABEmailProperty] valueAtIndex:0] isEqual:@"bob@example.com"]) sb = [bobs objectAtIndex:i];
    CHECK(sb != nil);
    [sb setValue:@"Met at the orchard" forProperty:kABNoteProperty];
    save_ab();
    x = sync1(st);
    CHECK(x.pushed == 1 && x.pulled == 0);
    server_cards("s-bob", &text);
    CHECK(text && strstr(text, "Met at the orchard") && strstr(text, "X-CUSTOM-KEEP:keep me"));
    free(text); }

  printf("edit on the server\n");
  server_cards("s-alice", &text);
  CHECK(text != NULL);
  CHECK(!put_card("s-alice", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-alice\r\nFN:Alice Server\r\nN:Server;Alice;;;\r\nEMAIL;TYPE=WORK:alice@example.com\r\nTITLE:Head Gardener\r\nEND:VCARD\r\n", "*", NULL));
  free(text);
  x = sync1(st);
  CHECK(x.pulled == 1 && x.updated == 1);
  CHECK([[[find(@"Alice", @"Server") lastObject] valueForProperty:kABJobTitleProperty] isEqual:@"Head Gardener"]);

  printf("delete on the Mac, delete on the server\n");
  [AB removeRecord:[find(@"Carol", @"Local") lastObject]]; save_ab();
  x = sync1(st);
  CHECK(x.pushed == 1 && server_cards(NULL, NULL) == 4 && server_uid_count("Carol Local") == 0);
  { char *href = dav_member_href(COLL, "s-alice", DAV_CARDDAV); CHECK(!dav_delete(S, href, NULL, &e)); free(href); }
  x = sync1(st);
  CHECK(x.removed == 1 && [find(@"Alice", @"Server") count] == 0);

  printf("edited on both sides: the server wins\n");
  { NSArray *bobs = find(@"Bob", @"Server"); unsigned i; ABPerson *sb = nil;
    for (i = 0; i < [bobs count]; i++)
      if ([[[[bobs objectAtIndex:i] valueForProperty:kABEmailProperty] valueAtIndex:0] isEqual:@"bob@example.com"]) sb = [bobs objectAtIndex:i];
    CHECK(sb != nil);
    if (!sb) for (i = 0; i < [bobs count]; i++) printf("  bob %u: %u emails\n", i, [[[bobs objectAtIndex:i] valueForProperty:kABEmailProperty] count]);
    [sb setValue:@"Mac edit" forProperty:kABNoteProperty]; save_ab();
    CHECK(!put_card("s-bob", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-bob\r\nFN:Bob Server\r\nN:Server;Bob;;;\r\nEMAIL:bob@example.com\r\nNOTE:Server edit\r\nX-CUSTOM-KEEP:keep me\r\nEND:VCARD\r\n", "*", NULL));
    x = sync1(st);
    CHECK(x.conflicts == 1 && [[sb valueForProperty:kABNoteProperty] isEqual:@"Server edit"]); }

  printf("edited by another process (as in the Address Book app), twice\n");
  { char cmd[512]; int k;
    for (k = 0; k < 2; k++) {
      snprintf(cmd, sizeof cmd, "%s/abedit Dora Other 'note %d from another process'", helper_dir, k);
      if (k == 0) { person(@"Dora", @"Other", @"dora@example.com", nil); save_ab(); x = sync1(st); CHECK(x.pushed == 1); }
      CHECK(system(cmd) == 0);
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3]];   /* the change notification */
      x = sync1(st);
      CHECK(x.pushed == 1);
      { char want[64]; snprintf(want, sizeof want, "note %d from another process", k);
        CHECK(server_uid_count("Dora Other") == 1);
        { NSArray *d = find(@"Dora", @"Other"); CHECK([d count] == 1); } }
    } }
  [AB removeRecord:[find(@"Dora", @"Other") lastObject]]; save_ab();
  x = sync1(st); CHECK(x.pushed == 1 && server_uid_count("Dora Other") == 0);

  printf("a sync that fails part-way, then again: no duplicates\n");
  person(@"Dave", @"New", @"dave@example.com", nil); person(@"Erin", @"New", @"erin@example.com", nil); save_ab();
  dav__test_fail_after_pushes = 1;
  { dav_err fe; ABStoreStats fx; CHECK([st sync:S stats:&fx error:&fe] != 0); }
  dav__test_fail_after_pushes = -1;
  x = sync1(st);
  CHECK(x.seconds >= 0);
  CHECK(server_uid_count("Dave New") == 1 && server_uid_count("Erin New") == 1 && server_cards(NULL, NULL) == 5);
  CHECK([[AB people] count] == 4);

  printf("groups as categories (the default style)\n");
  CHECK(!put_card("s-gina", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:s-gina\r\nFN:Gina Groups\r\nN:Groups;Gina;;;\r\nCATEGORIES:Family,Work\r\nX-KEEP:yes\r\nEND:VCARD\r\n", NULL, NULL));
  x = sync1(st);
  CHECK(x.added == 1);
  { ABPerson *g = [find(@"Gina", @"Groups") lastObject]; NSArray *pg = [g parentGroups]; unsigned k; ABGroup *work = nil, *club;
    NSMutableArray *names = [NSMutableArray array];
    for (k = 0; k < [pg count]; k++) { [names addObject:[[pg objectAtIndex:k] valueForProperty:kABGroupNameProperty]];
      if ([[[pg objectAtIndex:k] valueForProperty:kABGroupNameProperty] isEqual:@"Work"]) work = [pg objectAtIndex:k]; }
    CHECK([names count] == 2 && [names containsObject:@"Family"] && [names containsObject:@"Work"]);
    [work removeMember:g];
    club = [[[ABGroup alloc] init] autorelease]; [club setValue:@"Club" forProperty:kABGroupNameProperty]; [AB addRecord:club]; [club addMember:g];
    save_ab();
    x = sync1(st);
    CHECK(x.pushed == 1);
    server_cards("s-gina", &text);
    CHECK(text && strstr(text, "CATEGORIES:Club,Family") && strstr(text, "X-KEEP:yes"));
    free(text); }

  printf("a fresh process (full scan) after pulls: nothing to push\n");
  [st release];
  st = [[ABStore alloc] initWithDirectory:dir collection:COLL error:&e];
  [st setLog:logline context:NULL];
  x = sync1(st);
  CHECK(x.seconds >= 0 && x.pushed == 0);

  printf("restart: the state is on disk\n");
  [st release];
  st = [[ABStore alloc] initWithDirectory:dir collection:COLL error:&e];
  [st setLog:logline context:NULL];
  x = sync1(st);
  CHECK(st && [st hasSynced] && x.pushed == 0 && x.pulled == 0 && !x.first);
  [st release];

  CHECK(!dav_remove_collection(S, COLL, &e));
  wipe_ab();

  /* ---- group cards (the iCloud style), in a second temporary address book ---- */
  printf("groups as group cards\n");
  snprintf(name, sizeof name, "ppc-abtest-g%ld/", (long)getpid());
  free(COLL); COLL = malloc(strlen(dav_home(S, DAV_CARDDAV)) + strlen(name) + 1);
  strcpy(COLL, dav_home(S, DAV_CARDDAV)); strcat(COLL, name);
  CHECK(!dav_make_collection(S, DAV_CARDDAV, COLL, "PPC abtest groups (temporary)", &e));
  CHECK(!put_card("g-alice", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:g-alice\r\nFN:Alice Card\r\nN:Card;Alice;;;\r\nEND:VCARD\r\n", NULL, NULL));
  CHECK(!put_card("g-bob", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:g-bob\r\nFN:Bob Card\r\nN:Card;Bob;;;\r\nEND:VCARD\r\n", NULL, NULL));
  CHECK(!put_card("g-friends", "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:g-friends\r\nFN:Friends\r\nN:Friends;;;;\r\nX-ADDRESSBOOKSERVER-KIND:group\r\nX-ADDRESSBOOKSERVER-MEMBER:urn:uuid:g-alice\r\nX-ADDRESSBOOKSERVER-MEMBER:urn:uuid:not-here\r\nEND:VCARD\r\n", NULL, NULL));
  { NSString *gdir = [dir stringByAppendingString:@"-g"]; ABGroup *fr = nil, *team; NSArray *gs; unsigned k;
    st = [[ABStore alloc] initWithDirectory:gdir collection:COLL error:&e];
    [st setBackupDirectory:[gdir stringByAppendingPathComponent:@"backups"]];
    [st setGroupMode:ABGroupsCards];
    [st setLog:logline context:NULL];
    x = sync1(st);
    CHECK(x.first && [[AB people] count] == 2);
    gs = [AB groups];
    for (k = 0; k < [gs count]; k++) if ([[[gs objectAtIndex:k] valueForProperty:kABGroupNameProperty] isEqual:@"Friends"]) fr = [gs objectAtIndex:k];
    CHECK([gs count] == 1 && fr && [[fr members] count] == 1 && [[fr members] containsObject:[find(@"Alice", @"Card") lastObject]]);
    /* add Bob to Friends; a new group Team with a new contact */
    [fr addMember:[find(@"Bob", @"Card") lastObject]];
    team = [[[ABGroup alloc] init] autorelease]; [team setValue:@"Team" forProperty:kABGroupNameProperty]; [AB addRecord:team];
    [team addMember:person(@"Tess", @"Team", @"tess@example.com", nil)];
    save_ab();
    x = sync1(st);
    CHECK(x.pushed == 3);                                   /* Friends, Team, Tess */
    server_cards("g-friends", &text);
    CHECK(text && strstr(text, "urn:uuid:g-alice") && strstr(text, "urn:uuid:not-here") && strstr(text, "urn:uuid:g-bob"));
    free(text);
    CHECK(server_uid_count("Team") == 1 && server_cards(NULL, NULL) == 5);   /* Alice, Bob, Friends, Team, Tess */
    /* the group is removed on the server: gone from Address Book, its people stay */
    { char *href = dav_member_href(COLL, "g-friends", DAV_CARDDAV); CHECK(!dav_delete(S, href, NULL, &e)); free(href); }
    x = sync1(st);
    CHECK(x.removed == 1 && [[AB groups] count] == 1 && [[AB people] count] == 3);
    /* the group is removed on the Mac: gone from the server */
    [AB removeRecord:team]; save_ab();
    x = sync1(st);
    CHECK(x.pushed == 1 && server_uid_count("Team") == 0 && server_cards(NULL, NULL) == 3);
    [st release];
    system([[NSString stringWithFormat:@"rm -rf '%@'", gdir] UTF8String]); }

  /* clean up: the temporary address book, the test Address Book, the state */
  CHECK(!dav_remove_collection(S, COLL, &e));
  wipe_ab();
  system([[NSString stringWithFormat:@"rm -rf '%s'", dirbuf] UTF8String]);
  free(etagBob); dav_session_free(S); free(COLL);
  printf("abtest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  [pool release];
  return fails != 0;
}
