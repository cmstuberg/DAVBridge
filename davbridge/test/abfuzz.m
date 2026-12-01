/* abfuzz: the data-safety test with the real Address Book on the Mac side (board e55 goal:
 * no lost or duplicated contacts after 1,000 random edits on both sides).
 *   abfuzz -c account.conf [-n 1000] [-s seed]
 * Mac side: this account's Address Book through ABStore. Phone side: direct edits on a
 * temporary server address book. Every ~13 edits a sync, ~15% of them made to fail part-way.
 * After each successful sync both sides are compared with a model of the conflict rules:
 *   both edited -> the server's version; edited vs deleted -> the edit; both deleted -> gone.
 * EMPTIES Address Book: runs only as the claude test user. */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#import "ABStore.h"
#import "ABMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int dav__test_fail_after_pushes;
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

static dav_session *S; static char *COLL; static ABAddressBook *AB;

/* the model: per item (named Fz<n>), what each side holds and what changed since the last good sync */
#define MAXI 4000
typedef struct {
  int used;
  int mac_has, srv_has;          /* exists on that side now */
  char mac_note[32], srv_note[32];
  int mac_chg, srv_chg;          /* changed since the last successful sync */
  char srv_uid[48];              /* UID when the server side made it */
} item;
static item I[MAXI]; static int NI;

static void save_ab(void) { [AB save]; [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]]; }
static ABPerson *mac_person(int n) {
  NSArray *a = [AB people]; unsigned i; NSString *last = [NSString stringWithFormat:@"Fz%d", n]; ABPerson *hit = nil; int c = 0;
  for (i = 0; i < [a count]; i++) if ([[[a objectAtIndex:i] valueForProperty:kABLastNameProperty] isEqual:last]) { hit = [a objectAtIndex:i]; c++; }
  return c == 1 ? hit : (c > 1 ? (ABPerson *)[NSNull null] : nil);
}

/* the server's cards: last name -> { href, etag, note }, and duplicates */
static NSMutableDictionary *server_state(int *dups, int *total) {
  NSMutableDictionary *m = [NSMutableDictionary dictionary]; dav_changes ch; dav_err e; int i, n = 0; dav_object *ob; int nob;
  const char **hs; NSMutableSet *uids = [NSMutableSet set];
  *dups = 0; *total = 0;
  if (dav_changes_since(S, COLL, NULL, &ch, &e)) { printf("list: %s\n", e.msg); return nil; }
  hs = malloc(sizeof *hs * (size_t)(ch.n + 1));
  for (i = 0; i < ch.n; i++) if (!ch.v[i].deleted) hs[n++] = ch.v[i].href;
  if (n && dav_fetch(S, DAV_CARDDAV, COLL, hs, n, &ob, &nob, &e)) { printf("fetch: %s\n", e.msg); free(hs); dav_changes_free(&ch); return nil; }
  if (!n) nob = 0, ob = NULL;
  for (i = 0; i < nob; i++) {
    dav_comp *c = dav_card_parse(ob[i].data, ob[i].len, NULL); ABPerson *tmp; NSString *last, *note, *uid;
    if (!c) continue;
    (*total)++;
    uid = [NSString stringWithUTF8String:dav_object_uid(c) ? dav_object_uid(c) : ""];
    if ([uids containsObject:uid]) (*dups)++;
    [uids addObject:uid];
    tmp = [[[ABPerson alloc] init] autorelease]; ABMapApplyCard(c, tmp);
    last = [tmp valueForProperty:kABLastNameProperty]; note = [tmp valueForProperty:kABNoteProperty];
    if (last && [m objectForKey:last]) (*dups)++;
    if (last) [m setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:ob[i].href], @"href",
                            [NSString stringWithUTF8String:ob[i].etag ? ob[i].etag : ""], @"etag", note ? note : @"", @"note", uid, @"uid", nil] forKey:last];
    dav_comp_free(c);
  }
  if (ob) dav_objects_free(ob, nob);
  free(hs); dav_changes_free(&ch);
  return m;
}

static int srv_put(int n, const char *note, NSDictionary *cur) {
  char buf[600], *href; const char *uid = I[n].srv_uid; dav_err e; int rc;
  if (cur) uid = [[cur objectForKey:@"uid"] UTF8String];
  snprintf(buf, sizeof buf, "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//PPC//abfuzz phone//EN\r\nUID:%s\r\nFN:Fuzz Fz%d\r\nN:Fz%d;Fuzz;;;\r\nNOTE:%s\r\nX-PHONE-ONLY:keep\r\nEND:VCARD\r\n",
           uid, n, n, note);
  href = cur ? strdup([[cur objectForKey:@"href"] UTF8String]) : dav_member_href(COLL, uid, DAV_CARDDAV);
  rc = dav_put(S, DAV_CARDDAV, href, buf, strlen(buf), cur ? [[cur objectForKey:@"etag"] UTF8String] : NULL, NULL, &e);
  free(href);
  return rc;
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  const char *conf = NULL; int c, edits = 1000, seed = (int)getpid(), done = 0, syncs = 0, failsInjected = 0, conflicts = 0;
  int lost = 0, notdel = 0, dups = 0, mism = 0, total, k; dav_err e; char name[64], dirbuf[128]; ABStore *st; NSMutableDictionary *srv;
  setvbuf(stdout, NULL, _IONBF, 0);
  while ((c = getopt(argc, argv, "c:n:s:")) != -1) {
    if (c == 'c') conf = optarg; else if (c == 'n') edits = atoi(optarg); else if (c == 's') seed = atoi(optarg);
  }
  if (!conf) { fprintf(stderr, "usage: abfuzz -c account.conf [-n edits] [-s seed]\n"); return 2; }
  if (![NSUserName() isEqualToString:@"claude"]) { fprintf(stderr, "abfuzz empties Address Book: only as the claude test user\n"); return 2; }
  srandom((unsigned)seed);
  readconf(conf);
  memset(&e, 0, sizeof e);
  S = dav_session_new(url, dav_auth_password_new(user, pass), &e); memset(pass, 0, sizeof pass);
  if (!S || dav_discover(S, DAV_CARDDAV, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  snprintf(name, sizeof name, "ppc-abfuzz-%ld/", (long)getpid());
  COLL = malloc(strlen(dav_home(S, DAV_CARDDAV)) + strlen(name) + 1); strcpy(COLL, dav_home(S, DAV_CARDDAV)); strcat(COLL, name);
  if (dav_make_collection(S, DAV_CARDDAV, COLL, "PPC abfuzz (temporary)", &e)) { printf("FAIL make: %s\n", e.msg); return 1; }
  AB = [ABAddressBook sharedAddressBook];
  { NSArray *a = [AB people]; unsigned i; for (i = 0; i < [a count]; i++) [AB removeRecord:[a objectAtIndex:i]];
    a = [AB groups]; for (i = 0; i < [a count]; i++) [AB removeRecord:[a objectAtIndex:i]]; save_ab(); }
  snprintf(dirbuf, sizeof dirbuf, "/tmp/abfuzz.%ld", (long)getpid());
  st = [[ABStore alloc] initWithDirectory:[NSString stringWithUTF8String:dirbuf] collection:COLL error:&e];
  [st setBackupDirectory:[[NSString stringWithUTF8String:dirbuf] stringByAppendingPathComponent:@"backups"]];
  printf("abfuzz: %d edits, seed %d\n", edits, seed);

  while (done < edits) {
    NSAutoreleasePool *ip = [[NSAutoreleasePool alloc] init];
    int batch = 8 + (int)(random() % 11), b;
    srv = server_state(&k, &total);
    for (b = 0; b < batch && done < edits; b++) {
      int side = (int)(random() % 2), op = (int)(random() % 10), n; char note[32];
      if (side == 0) {                                     /* Mac: Address Book */
        if (op < 3 || NI == 0) {
          n = NI++; I[n].used = 1;
          { ABPerson *p = [[[ABPerson alloc] init] autorelease];
            [p setValue:@"Fuzz" forProperty:kABFirstNameProperty]; [p setValue:[NSString stringWithFormat:@"Fz%d", n] forProperty:kABLastNameProperty];
            snprintf(note, sizeof note, "m%d", done); [p setValue:[NSString stringWithUTF8String:note] forProperty:kABNoteProperty];
            [AB addRecord:p]; }
          I[n].mac_has = 1; strcpy(I[n].mac_note, note); I[n].mac_chg = 1;
        } else {
          ABPerson *p; n = (int)(random() % NI);
          p = mac_person(n);
          if (!p || (id)p == [NSNull null]) continue;          /* not on the Mac right now */
          if (op < 8) {
            snprintf(note, sizeof note, "m%d", done);
            [p setValue:[NSString stringWithUTF8String:note] forProperty:kABNoteProperty];
            strcpy(I[n].mac_note, note);
          } else { [AB removeRecord:p]; I[n].mac_has = 0; }
          I[n].mac_chg = 1;
        }
        save_ab();
      } else {                                             /* phone: the server */
        if (op < 3 || NI == 0) {
          n = NI++; I[n].used = 1; snprintf(I[n].srv_uid, sizeof I[n].srv_uid, "phone-%d-%d", seed, n);
          snprintf(note, sizeof note, "s%d", done);
          if (srv_put(n, note, nil)) continue;
          I[n].srv_has = 1; strcpy(I[n].srv_note, note); I[n].srv_chg = 1;
        } else {
          NSDictionary *cur; n = (int)(random() % NI);
          cur = [srv objectForKey:[NSString stringWithFormat:@"Fz%d", n]];
          if (!cur) continue;
          if (op < 8) {
            snprintf(note, sizeof note, "s%d", done);
            if (srv_put(n, note, cur)) continue;                /* someone else got there first: skip */
            strcpy(I[n].srv_note, note);
          } else {
            char *href = strdup([[cur objectForKey:@"href"] UTF8String]);
            int rc = dav_delete(S, href, [[cur objectForKey:@"etag"] UTF8String], &e); free(href);
            if (rc) continue;
            I[n].srv_has = 0;
          }
          [srv removeObjectForKey:[NSString stringWithFormat:@"Fz%d", n]];   /* its etag is stale now */
          I[n].srv_chg = 1;
        }
      }
      done++;
    }
    /* sync: sometimes made to fail part-way */
    { ABStoreStats x; int fail = random() % 100 < 15, rc;
      dav__test_fail_after_pushes = fail ? (int)(random() % 3) : -1;
      rc = [st sync:S stats:&x error:&e];
      dav__test_fail_after_pushes = -1;
      syncs++;
      if (rc) { failsInjected += fail; if (!fail) printf("  sync %d failed by itself: %s\n", syncs, e.msg); [ip release]; continue; }
      conflicts += x.conflicts; }
    /* the model: what both sides must say now */
    { int n; int round_lost = 0, round_notdel = 0, round_mism = 0, round_dup = 0;
      srv = server_state(&round_dup, &total);
      for (n = 0; n < NI; n++) {
        item *it = &I[n]; int exists; const char *note;
        if (it->mac_chg && it->srv_chg) {
          if (!it->mac_has && !it->srv_has) { exists = 0; note = ""; }
          else if (!it->srv_has) { exists = 1; note = it->mac_note; }      /* edited here, deleted there: the edit */
          else { exists = 1; note = it->srv_note; }                        /* server's version (or Mac deleted, server edited) */
        } else if (it->mac_chg) { exists = it->mac_has; note = it->mac_note; }
        else if (it->srv_chg) { exists = it->srv_has; note = it->srv_note; }
        else { exists = it->mac_has; note = it->mac_note; }
        { ABPerson *p = mac_person(n); NSDictionary *sv = [srv objectForKey:[NSString stringWithFormat:@"Fz%d", n]];
          if ((id)p == [NSNull null]) { round_dup++; p = nil; }
          if (exists) {
            if (!p || !sv) { round_lost++; printf("  lost Fz%d (mac %d, server %d)\n", n, p != nil, sv != nil); }
            else if (![[p valueForProperty:kABNoteProperty] isEqual:[NSString stringWithUTF8String:note]] ||
                     ![[sv objectForKey:@"note"] isEqual:[NSString stringWithUTF8String:note]]) {
              round_mism++; printf("  mismatch Fz%d: want %s, mac %s, server %s\n", n, note,
                                   [[p valueForProperty:kABNoteProperty] UTF8String], [[sv objectForKey:@"note"] UTF8String]);
            }
          } else if (p || sv) { round_notdel++; printf("  not deleted Fz%d (mac %d, server %d)\n", n, p != nil, sv != nil); }
          /* the agreed state is now both sides' state */
          it->mac_has = it->srv_has = exists; strcpy(it->mac_note, note); strcpy(it->srv_note, note);
          it->mac_chg = it->srv_chg = 0;
          if (exists && sv && !it->srv_uid[0]) snprintf(it->srv_uid, sizeof it->srv_uid, "%s", [[sv objectForKey:@"uid"] UTF8String]);
        }
      }
      if ((int)[[AB people] count] != total) { round_dup++; printf("  Address Book has %u, server %d\n", [[AB people] count], total); }
      lost += round_lost; notdel += round_notdel; mism += round_mism; dups += round_dup;
      if (syncs % 10 == 0 || round_lost || round_notdel || round_mism || round_dup)
        printf("  after %d edits, sync %d: %d items, %d on the server; %d lost, %d not deleted, %d mismatched, %d duplicated\n",
               done, syncs, NI, total, round_lost, round_notdel, round_mism, round_dup);
    }
    [ip release];
  }
  /* last sync with nothing new, to settle anything a failed sync left */
  { ABStoreStats x; [st sync:S stats:&x error:&e]; }
  printf("result: %d edits, %d syncs (%d made to fail), %d conflicts, %d items\n", done, syncs, failsInjected, conflicts, NI);
  printf("        lost %d, not deleted %d, duplicated %d, mismatched %d\n", lost, notdel, dups, mism);
  [st release];
  dav_remove_collection(S, COLL, &e);
  { NSArray *a = [AB people]; unsigned i; for (i = 0; i < [a count]; i++) [AB removeRecord:[a objectAtIndex:i]]; [AB save]; }
  system([[NSString stringWithFormat:@"rm -rf '%s'", dirbuf] UTF8String]);
  printf("abfuzz: %s\n", lost || notdel || dups || mism ? "FAIL" : "PASS");
  [pool release];
  return lost || notdel || dups || mism;
}
