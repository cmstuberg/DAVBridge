/* ABMap tests: vCard <-> Address Book person, on unsaved people (nothing is added to or
 * saved in any address book). Run on the quad as the claude user.
 *   maptest test/cards/NAME.vcf ... */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#import "ABMap.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails, checks;
#define CHECK(c) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d [%s]: %s\n", __FILE__, __LINE__, cur, #c); } } while (0)
static const char *cur = "";

static char *slurp(const char *path, size_t *n) {
  FILE *f = fopen(path, "rb"); char *b; long sz;
  if (!f) return NULL;
  fseek(f, 0, SEEK_END); sz = ftell(f); fseek(f, 0, SEEK_SET);
  b = malloc((size_t)sz + 1); *n = fread(b, 1, (size_t)sz, f); b[*n] = 0; fclose(f);
  return b;
}
/* the lines of a card in canonical form (sorted, case-folded names), for "is this line still there" */
static int has_line(const char *card, size_t n, const char *name, const char *value_part) {
  dav_comp *c = dav_card_parse(card, n, NULL); int i, r = 0;
  for (i = 0; c && i < c->nprops; i++)
    if (c->props[i].name && !strcasecmp(c->props[i].name, name) && (!value_part || (c->props[i].value && strstr(c->props[i].value, value_part)))) r = 1;
  dav_comp_free(c);
  return r;
}
static void show_diff(const char *a, size_t an, const char *b, size_t bn) {   /* names only */
  dav_comp *ca = dav_card_parse(a, an, NULL), *cb = dav_card_parse(b, bn, NULL); int i, j;
  for (i = 0; ca && cb && i < ca->nprops; i++) {
    int found = 0;
    for (j = 0; j < cb->nprops && !found; j++)
      if (ca->props[i].name && cb->props[j].name && !strcasecmp(ca->props[i].name, cb->props[j].name) &&
          ca->props[i].value && cb->props[j].value && !strcmp(ca->props[i].value, cb->props[j].value)) found = 1;
    if (!found) printf("    only in the first: %s%s%s\n", ca->props[i].group ? ca->props[i].group : "", ca->props[i].group ? "." : "", ca->props[i].name ? ca->props[i].name : "?");
  }
  for (j = 0; ca && cb && j < cb->nprops; j++) {
    int found = 0;
    for (i = 0; i < ca->nprops && !found; i++)
      if (ca->props[i].name && cb->props[j].name && !strcasecmp(ca->props[i].name, cb->props[j].name) &&
          ca->props[i].value && cb->props[j].value && !strcmp(ca->props[i].value, cb->props[j].value)) found = 1;
    if (!found) printf("    only in the second: %s%s%s\n", cb->props[j].group ? cb->props[j].group : "", cb->props[j].group ? "." : "", cb->props[j].name ? cb->props[j].name : "?");
  }
  dav_comp_free(ca); dav_comp_free(cb);
}

static void test_card(const char *path) {
  size_t n = 0, on = 0, on2 = 0; char *data = slurp(path, &n), *out, *out2; dav_comp *card, *c2;
  ABPerson *p, *p2; NSString *fp;
  cur = strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
  if (!data) { CHECK(!"readable"); return; }
  card = dav_card_parse(data, n, NULL);
  CHECK(card != NULL);
  if (!card) { free(data); return; }

  /* 1. unchanged round trip gives the same card */
  p = [[ABPerson alloc] init];
  ABMapApplyCard(card, p);
  out = ABMapWriteCard(p, card, NULL, &on);
  CHECK(out && dav_card_same(data, n, out, on) == 1);
  CHECK([ABMapLastChanges() count] == 0);                  /* unchanged: nothing to send */
  if (out && dav_card_same(data, n, out, on) != 1) show_diff(data, n, out, on);

  /* 2. reading our own output gives the same person */
  fp = ABMapFingerprint(p);
  c2 = dav_card_parse(out, on, NULL);
  p2 = [[ABPerson alloc] init]; ABMapApplyCard(c2, p2);
  CHECK([ABMapFingerprint(p2) isEqualToString:fp]);
  [p2 release]; dav_comp_free(c2); free(out);

  /* 3. edits: new last name, a changed phone, an added email; everything else stays */
  { ABMutableMultiValue *ph = [[[p valueForProperty:kABPhoneProperty] mutableCopy] autorelease];
    ABMutableMultiValue *em = [[[p valueForProperty:kABEmailProperty] mutableCopy] autorelease];
    int i;
    if (!ph) ph = [[[ABMutableMultiValue alloc] init] autorelease];
    if (!em) em = [[[ABMutableMultiValue alloc] init] autorelease];
    [p setValue:@"Renamed" forProperty:kABLastNameProperty];
    if ([ph count]) [ph replaceValueAtIndex:0 withValue:@"+1 555 999 0000"]; else [ph addValue:@"+1 555 999 0000" withLabel:kABPhoneMobileLabel];
    [p setValue:ph forProperty:kABPhoneProperty];
    [em addValue:@"added@example.com" withLabel:@"Custom, label; here"];
    [p setValue:em forProperty:kABEmailProperty];
    out2 = ABMapWriteCard(p, card, NULL, &on2);
    CHECK(out2 != NULL);
    CHECK(has_line(out2, on2, "N", "Renamed"));
    CHECK(has_line(out2, on2, "FN", "Renamed") || ([[p valueForProperty:kABPersonFlags] intValue] & kABShowAsMask) == kABShowAsCompany);
    CHECK(has_line(out2, on2, "TEL", "+1 555 999 0000"));
    CHECK(has_line(out2, on2, "EMAIL", "added@example.com"));
    CHECK(has_line(out2, on2, "X-ABLabel", "Custom\\, label\\; here"));
    CHECK(dav_card_same(data, n, out2, on2) == 0);
    CHECK([ABMapLastChanges() containsObject:@"TEL"] && [ABMapLastChanges() containsObject:@"EMAIL"]);
    /* every line Address Book doesn't hold is still there, word for word */
    for (i = 0; i < card->nprops; i++) {
      const dav_prop *q = &card->props[i]; const char *nm = q->name ? q->name : "";
      if (!strcasecmp(nm, "UID") || !strcasecmp(nm, "VERSION") || !strcasecmp(nm, "CATEGORIES") || !strncasecmp(nm, "X-NEXTCLOUD", 11) ||
          !strcasecmp(nm, "X-SOCIALPROFILE") || !strcasecmp(nm, "GENDER") || !strcasecmp(nm, "RELATED") || !strcasecmp(nm, "KIND") ||
          (!strcasecmp(nm, "IMPP") && q->value && (!strncmp(q->value, "skype:", 6) || !strncmp(q->value, "sip:", 4))) ||
          (!strcasecmp(nm, "PHOTO") && q->value && !strncmp(q->value, "https:", 6)) || !strcasecmp(nm, "X-CUSTOM"))
        CHECK(has_line(out2, on2, nm, q->value));
      if (!strcasecmp(nm, "ADR") && q->value && !strncmp(q->value, "PO Box 9", 8)) CHECK(has_line(out2, on2, "ADR", "PO Box 9"));   /* untouched address keeps its PO box */
    }
    /* and it reads back as the edited person */
    c2 = dav_card_parse(out2, on2, NULL);
    p2 = [[ABPerson alloc] init]; ABMapApplyCard(c2, p2);
    CHECK([ABMapFingerprint(p2) isEqualToString:ABMapFingerprint(p)]);
    /* a second write from the new server copy changes nothing */
    { size_t on3; char *out3 = ABMapWriteCard(p2, c2, NULL, &on3);
      CHECK(out3 && dav_card_same(out2, on2, out3, on3) == 1);
      free(out3); }
    [p2 release]; dav_comp_free(c2); free(out2);
  }
  [p release];
  dav_comp_free(card); free(data);
}

/* a contact made on the Mac, every field */
static void test_new(void) {
  ABPerson *p = [[ABPerson alloc] init], *p2; ABMutableMultiValue *mv; size_t on; char *out; dav_comp *c;
  NSMutableDictionary *adr = [NSMutableDictionary dictionary];
  const unsigned char png[] = { 0x89, 'P', 'N', 'G', 13, 10, 26, 10, 0, 0, 0, 0 };
  cur = "new";
  [p setValue:@"Ada" forProperty:kABFirstNameProperty]; [p setValue:@"Lovelace" forProperty:kABLastNameProperty];
  [p setValue:@"Countess" forProperty:kABTitleProperty]; [p setValue:@"Analytical; Engines, Ltd" forProperty:kABOrganizationProperty];
  [p setValue:@"Notes\nline two" forProperty:kABNoteProperty];
  [p setValue:[NSCalendarDate dateWithYear:1815 month:12 day:10 hour:12 minute:0 second:0 timeZone:[NSTimeZone localTimeZone]] forProperty:kABBirthdayProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease];
  [mv addValue:@"555-0001" withLabel:kABPhoneMobileLabel]; [mv addValue:@"555-0002" withLabel:kABPhoneWorkFAXLabel];
  [mv setPrimaryIdentifier:[mv identifierAtIndex:1]];
  [p setValue:mv forProperty:kABPhoneProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:@"ada@example.org" withLabel:kABOtherLabel]; [p setValue:mv forProperty:kABEmailProperty];
  [adr setObject:@"12 St James's Sq" forKey:kABAddressStreetKey]; [adr setObject:@"London" forKey:kABAddressCityKey];
  [adr setObject:@"gb" forKey:kABAddressCountryCodeKey];
  mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:adr withLabel:kABHomeLabel]; [p setValue:mv forProperty:kABAddressProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease];
  [mv addValue:[NSCalendarDate dateWithYear:1835 month:7 day:8 hour:12 minute:0 second:0 timeZone:[NSTimeZone localTimeZone]] withLabel:kABAnniversaryLabel];
  [p setValue:mv forProperty:kABOtherDatesProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:@"Lord Byron" withLabel:kABFatherLabel]; [p setValue:mv forProperty:kABRelatedNamesProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:@"ada@jabber.example" withLabel:kABWorkLabel]; [p setValue:mv forProperty:kABJabberInstantProperty];
  mv = [[[ABMutableMultiValue alloc] init] autorelease]; [mv addValue:@"https://ada.example" withLabel:kABHomePageLabel]; [p setValue:mv forProperty:kABURLsProperty];
  [p setImageData:[NSData dataWithBytes:png length:sizeof png]];
  out = ABMapWriteCard(p, NULL, "new-uid-1", &on);
  CHECK(out != NULL);
  CHECK(has_line(out, on, "UID", "new-uid-1") && has_line(out, on, "VERSION", "3.0") && has_line(out, on, "FN", "Countess Ada Lovelace"));
  CHECK(has_line(out, on, "ORG", "Analytical\\; Engines\\, Ltd"));
  c = dav_card_parse(out, on, NULL);
  p2 = [[ABPerson alloc] init]; ABMapApplyCard(c, p2);
  CHECK([ABMapFingerprint(p2) isEqualToString:ABMapFingerprint(p)]);
  CHECK([[p2 imageData] length] == sizeof png);
  CHECK([[[p2 valueForProperty:kABPhoneProperty] primaryIdentifier] isEqualToString:
         [[p2 valueForProperty:kABPhoneProperty] identifierAtIndex:1]]);
  if (![ABMapFingerprint(p2) isEqualToString:ABMapFingerprint(p)]) printf("%s", out);
  [p2 release]; dav_comp_free(c); free(out); [p release];
}

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; int i;
  for (i = 1; i < argc; i++) { NSAutoreleasePool *ip = [[NSAutoreleasePool alloc] init]; test_card(argv[i]); [ip release]; }
  test_new();
  printf("maptest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  [pool release];
  return fails != 0;
}
