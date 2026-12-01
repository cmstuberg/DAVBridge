/* collide: does Sync Services merge a server calendar with a same-named local iCal calendar?
 * (claude test user only; a temporary server calendar; the local one is made by the caller) */
#import <Foundation/Foundation.h>
#import "CalStore.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static char url[512], user[256], pass[256];
static void readconf(const char *f) {
  char l[700]; FILE *fp = fopen(f, "r");
  while (fp && fgets(l, sizeof l, fp)) {
    char *v = strchr(l, '='); size_t n;
    if (!v) continue; *v++ = 0; n = strlen(v); while (n && (v[n-1] == '\n' || v[n-1] == '\r')) v[--n] = 0;
    if (!strcmp(l, "url")) snprintf(url, sizeof url, "%s", v); else if (!strcmp(l, "user")) snprintf(user, sizeof user, "%s", v);
    else if (!strcmp(l, "password")) snprintf(pass, sizeof pass, "%s", v);
  }
  if (fp) fclose(fp);
}
static void logline(void *c, const char *l) { (void)c; printf("  | %s\n", l); }
static int count(dav_session *s, const char *coll) { dav_changes ch; dav_err e; int n; memset(&e, 0, sizeof e); if (dav_changes_since(s, coll, NULL, &ch, &e)) return -1; n = ch.n; dav_changes_free(&ch); return n; }
int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; dav_err e; dav_session *s; char coll[1024]; CalStore *cs; CalStoreStats st; int i;
  const char *start = argc > 2 ? argv[2] : "20261215T160000Z";
  setvbuf(stdout, NULL, _IOLBF, 0); readconf(argv[1]); memset(&e, 0, sizeof e);
  s = dav_session_new(url, dav_auth_password_new(user, pass), &e);
  if (!s || dav_discover(s, DAV_CALDAV, &e)) { printf("FAIL %s\n", e.msg); return 1; }
  snprintf(coll, sizeof coll, "%sppc-collide-%d/", dav_home(s, DAV_CALDAV), (int)getpid());
  if (dav_make_collection(s, DAV_CALDAV, coll, "Collide", &e)) { printf("FAIL %s\n", e.msg); return 1; }
  for (i = 0; i < 2; i++) {
    char ics[1024], uid[64]; char *h;
    snprintf(uid, sizeof uid, "collide-%d", i);
    snprintf(ics, sizeof ics, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//PPC//collide//EN\r\nBEGIN:VEVENT\r\nUID:%s\r\nDTSTAMP:20261201T000000Z\r\nDTSTART:%s\r\nDURATION:PT1H\r\nSUMMARY:%s\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
             uid, i ? "20261216T160000Z" : start, i ? "Only on the server" : "Same thing");
    h = dav_member_href(coll, uid, DAV_CALDAV); dav_put(s, DAV_CALDAV, h, ics, strlen(ics), NULL, NULL, &e); free(h);
  }
  printf("server calendar: %d items\n", count(s, coll));
  cs = [[CalStore alloc] initWithDirectory:[NSString stringWithFormat:@"/tmp/collide.%d", (int)getpid()] client:[NSString stringWithFormat:@"org.ppc.collide.%d", (int)getpid()] account:@"c1" error:&e];
  [cs setLog:logline context:NULL];
  [cs setLabel:@"Nextcloud"];
  [cs setCalendars:[NSArray arrayWithObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSString stringWithUTF8String:coll], @"href", @"Collide", @"name", nil]]];
  for (i = 0; i < 3; i++) { if ([cs sync:s stats:&st error:&e]) printf("sync %d failed: %s\n", i, e.msg); sleep(3); }
  printf("server calendar after 3 syncs: %d items (2 = nothing leaked)\n", count(s, coll));
  [cs removeFromICal:&e]; [cs release];
  dav_remove_collection(s, coll, &e);
  [pool release]; return 0;
}
