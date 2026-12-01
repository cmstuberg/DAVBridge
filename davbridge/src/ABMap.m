/* ABMap: vCard <-> Address Book person. See ABMap.h for the approach. ObjC 1, 10.4 SDK. */
#import "ABMap.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdarg.h>
#include <stdio.h>

static int g_flags;          /* ABMAP_CATEGORIES for the write in progress */
static NSMutableSet *g_changes;  /* line names the last write dropped or added */

/* ---- line kinds ------------------------------------------------------------------------ */
enum {
  K_NONE, K_N, K_FN, K_NICK, K_MAIDEN, K_PFIRST, K_PLAST, K_PMIDDLE, K_ORG, K_TITLE, K_BDAY,
  K_NOTE, K_PHOTO, K_SHOWAS, K_CATS,                               /* single */
  K_TEL, K_EMAIL, K_ADR, K_URL, K_DATE, K_REL, K_IM, K_IMPP,       /* multi */
  K_LABEL, K_ABADR,                                                /* belong to a grouped line */
  K_COUNT
};
static const struct { const char *name; int kind; } KINDS[] = {
  { "N", K_N }, { "FN", K_FN }, { "NICKNAME", K_NICK }, { "X-MAIDENNAME", K_MAIDEN },
  { "X-PHONETIC-FIRST-NAME", K_PFIRST }, { "X-PHONETIC-LAST-NAME", K_PLAST },
  { "X-PHONETIC-MIDDLE-NAME", K_PMIDDLE }, { "ORG", K_ORG }, { "TITLE", K_TITLE },
  { "BDAY", K_BDAY }, { "NOTE", K_NOTE }, { "PHOTO", K_PHOTO }, { "X-ABSHOWAS", K_SHOWAS },
  { "TEL", K_TEL }, { "EMAIL", K_EMAIL }, { "ADR", K_ADR }, { "URL", K_URL },
  { "X-ABDATE", K_DATE }, { "ANNIVERSARY", K_DATE }, { "X-ABRELATEDNAMES", K_REL },
  { "X-AIM", K_IM }, { "X-JABBER", K_IM }, { "X-MSN", K_IM }, { "X-YAHOO", K_IM }, { "X-ICQ", K_IM },
  { "IMPP", K_IMPP }, { "CATEGORIES", K_CATS }, { "X-ABLABEL", K_LABEL }, { "X-ABADR", K_ABADR }, { NULL, 0 }
};
static int line_kind(const dav_prop *p) {
  int i;
  if (!p->name) return K_NONE;
  for (i = 0; KINDS[i].name; i++) if (!strcasecmp(p->name, KINDS[i].name)) {
    if (KINDS[i].kind == K_CATS && !(g_flags & ABMAP_CATEGORIES)) return K_NONE;
    return KINDS[i].kind;
  }
  return K_NONE;
}
static int is_multi(int k) { return k >= K_TEL && k <= K_IMPP; }

/* pseudo properties */
#define P_DISPLAY @"ppc.display"
#define P_SHOWAS  @"ppc.showas"
#define P_PHOTO   @"ppc.photo"
#define P_GROUPS  @"ppc.groups"

static NSArray *single_props(void) {
  static NSArray *a;
  if (!a) a = [[NSArray alloc] initWithObjects: kABFirstNameProperty, kABLastNameProperty,
    kABMiddleNameProperty, kABTitleProperty, kABSuffixProperty, kABNicknameProperty,
    kABMaidenNameProperty, kABFirstNamePhoneticProperty, kABLastNamePhoneticProperty,
    kABMiddleNamePhoneticProperty, kABOrganizationProperty, kABDepartmentProperty,
    kABJobTitleProperty, kABBirthdayProperty, kABNoteProperty, P_PHOTO, P_SHOWAS, nil];
  return a;
}
static NSArray *multi_props(void) {
  static NSArray *a;
  if (!a) a = [[NSArray alloc] initWithObjects: kABPhoneProperty, kABEmailProperty,
    kABAddressProperty, kABURLsProperty, kABOtherDatesProperty, kABRelatedNamesProperty,
    kABAIMInstantProperty, kABJabberInstantProperty, kABMSNInstantProperty,
    kABYahooInstantProperty, kABICQInstantProperty, nil];
  return a;
}

/* ---- text helpers ---------------------------------------------------------------------- */
static NSString *str(const char *s) { return s ? [NSString stringWithUTF8String:s] : nil; }
static NSString *unescape(const char *s, size_t n) {
  char *o = malloc(n + 1); size_t i, j = 0; NSString *r;
  if (!o) return nil;
  for (i = 0; i < n; i++) {
    if (s[i] == '\\' && i + 1 < n) { i++; o[j++] = (s[i] == 'n' || s[i] == 'N') ? '\n' : s[i]; }
    else o[j++] = s[i];
  }
  o[j] = 0;
  r = [NSString stringWithUTF8String:o];
  free(o);
  return r;
}
static NSString *unescape_all(const char *s) { return s ? unescape(s, strlen(s)) : nil; }
/* split a structured value on unescaped ';' and unescape each part */
static NSArray *split_struct(const char *s) {
  NSMutableArray *a = [NSMutableArray array]; const char *st = s, *p = s;
  if (!s) return a;
  for (;; p++) {
    if (*p == '\\' && p[1]) { p++; continue; }
    if (*p == ';' || !*p) {
      NSString *v = unescape(st, (size_t)(p - st));
      [a addObject:v ? v : @""];
      if (!*p) break;
      st = p + 1;
    }
  }
  return a;
}
static NSString *part(NSArray *a, unsigned i) { return i < [a count] ? [a objectAtIndex:i] : @""; }
static int empty(id v) { return !v || ([v isKindOfClass:[NSString class]] && ![(NSString *)v length]) ||
                                ([v isKindOfClass:[NSData class]] && ![(NSData *)v length]); }

/* TEXT escaping for vCard 3.0 */
static void esc_into(NSMutableString *o, NSString *v) {
  unsigned i, n = [v length];
  for (i = 0; i < n; i++) {
    unichar c = [v characterAtIndex:i];
    switch (c) {
      case '\\': [o appendString:@"\\\\"]; break;
      case ';': [o appendString:@"\\;"]; break;
      case ',': [o appendString:@"\\,"]; break;
      case '\n': [o appendString:@"\\n"]; break;
      case '\r': break;
      default: [o appendFormat:@"%C", c];
    }
  }
}
static NSString *esc(NSString *v) { NSMutableString *o = [NSMutableString string]; if (v) esc_into(o, v); return o; }
static NSString *esc_struct(NSArray *parts) {
  NSMutableString *o = [NSMutableString string]; unsigned i;
  for (i = 0; i < [parts count]; i++) { if (i) [o appendString:@";"]; esc_into(o, [parts objectAtIndex:i]); }
  return o;
}

/* ---- base64 ---------------------------------------------------------------------------- */
static NSData *b64_decode(const char *s) {
  NSMutableData *d = [NSMutableData dataWithCapacity:strlen(s) * 3 / 4]; unsigned v = 0; int bits = 0;
  for (; *s; s++) {
    int c = (unsigned char)*s, x;
    if (c >= 'A' && c <= 'Z') x = c - 'A'; else if (c >= 'a' && c <= 'z') x = c - 'a' + 26;
    else if (c >= '0' && c <= '9') x = c - '0' + 52; else if (c == '+' || c == '-') x = 62;
    else if (c == '/' || c == '_') x = 63; else if (c == '=') break; else continue;
    v = (v << 6) | (unsigned)x; bits += 6;
    if (bits >= 8) { unsigned char b = (unsigned char)(v >> (bits - 8)); [d appendBytes:&b length:1]; bits -= 8; }
  }
  return d;
}
static NSString *b64_encode(NSData *d) {
  static const char t[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const unsigned char *p = [d bytes]; unsigned n = [d length], i, o = 0;
  char *buf = malloc((n + 2) / 3 * 4 + 1); NSString *r;
  if (!buf) return nil;
  for (i = 0; i + 2 < n; i += 3) {
    buf[o++] = t[p[i] >> 2]; buf[o++] = t[((p[i] & 3) << 4) | (p[i+1] >> 4)];
    buf[o++] = t[((p[i+1] & 15) << 2) | (p[i+2] >> 6)]; buf[o++] = t[p[i+2] & 63];
  }
  if (i < n) {
    buf[o++] = t[p[i] >> 2];
    if (i + 1 < n) { buf[o++] = t[((p[i] & 3) << 4) | (p[i+1] >> 4)]; buf[o++] = t[(p[i+1] & 15) << 2]; }
    else { buf[o++] = t[(p[i] & 3) << 4]; buf[o++] = '='; }
    buf[o++] = '=';
  }
  buf[o] = 0;
  r = [NSString stringWithUTF8String:buf]; free(buf);
  return r;
}

/* ---- dates: Address Book dates are kept at local noon; compared as YYYY-MM-DD local ---- */
static NSString *day_text(id d) {
  if (![d isKindOfClass:[NSDate class]]) return nil;
  return [(NSDate *)d descriptionWithCalendarFormat:@"%Y-%m-%d" timeZone:[NSTimeZone localTimeZone] locale:nil];
}
/* "1980-05-17", "19800517", "1980-05-17T00:00:00Z", "--05-17", "--0517" (no year: 1604, as iOS) */
static NSDate *parse_date(const char *s) {
  int y = 1604, m, d; char dg[9]; int n = 0;
  if (!s) return nil;
  while (*s == ' ') s++;
  if (s[0] == '-' && s[1] == '-') {
    s += 2;
    for (; *s && *s != 'T' && n < 4; s++) if (*s >= '0' && *s <= '9') dg[n++] = *s;
    if (n != 4) return nil;
    m = (dg[0] - '0') * 10 + dg[1] - '0'; d = (dg[2] - '0') * 10 + dg[3] - '0';
  } else {
    for (; *s && *s != 'T' && n < 8; s++) if (*s >= '0' && *s <= '9') dg[n++] = *s; else if (*s != '-') return nil;
    if (n != 8) return nil;
    y = atoi((dg[8] = 0, dg)) / 10000; m = (dg[4] - '0') * 10 + dg[5] - '0'; d = (dg[6] - '0') * 10 + dg[7] - '0';
  }
  if (m < 1 || m > 12 || d < 1 || d > 31 || y < 1) return nil;
  return [NSCalendarDate dateWithYear:y month:(unsigned)m day:(unsigned)d hour:12 minute:0 second:0
                             timeZone:[NSTimeZone localTimeZone]];
}

/* ---- value keys (what "same value" means) ---------------------------------------------- */
static unsigned long long fnv(const void *p, size_t n, unsigned long long h) {
  const unsigned char *b = p; size_t i;
  for (i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
  return h;
}
static NSString *vkey(id v) {
  if (!v) return @"";
  if ([v isKindOfClass:[NSString class]]) return v;
  if ([v isKindOfClass:[NSDate class]]) return day_text(v);
  if ([v isKindOfClass:[NSData class]]) {
    return [NSString stringWithFormat:@"%u:%016llx", [(NSData *)v length], fnv([v bytes], [(NSData *)v length], 14695981039346656037ULL)];
  }
  if ([v isKindOfClass:[NSDictionary class]]) {
    NSArray *ks = [[(NSDictionary *)v allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableString *o = [NSMutableString string]; unsigned i;
    for (i = 0; i < [ks count]; i++) {
      id x = [(NSDictionary *)v objectForKey:[ks objectAtIndex:i]];
      if (empty(x)) continue;
      [o appendFormat:@"%@=%@\x1e", [ks objectAtIndex:i], vkey(x)];
    }
    return o;
  }
  return [v description];
}

/* ---- categories ---- */
static NSArray *split_list(const char *s) {          /* a,b\,c -> ("a", "b,c"), trimmed, no empties */
  NSMutableArray *a = [NSMutableArray array]; const char *st = s, *p = s;
  if (!s) return a;
  for (;; p++) {
    if (*p == '\\' && p[1]) { p++; continue; }
    if (*p == ',' || !*p) {
      NSString *v = [unescape(st, (size_t)(p - st)) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
      if ([v length] && ![a containsObject:v]) [a addObject:v];
      if (!*p) break;
      st = p + 1;
    }
  }
  return a;
}
static NSString *names_key(NSArray *names) {
  return [[names sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"\x1f"];
}
static NSArray *person_groups(ABPerson *p) {
  NSArray *g = [p parentGroups]; NSMutableArray *a = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [g count]; i++) { NSString *n = [[g objectAtIndex:i] valueForProperty:kABGroupNameProperty]; if ([n length] && ![a containsObject:n]) [a addObject:n]; }
  return a;
}
NSArray *ABMapCardCategories(const dav_comp *card) {
  const dav_prop *c = dav_comp_prop(card, "CATEGORIES");
  return c ? split_list(c->value) : [NSArray array];
}

/* ---- facts ----------------------------------------------------------------------------
 * A fact: { p: property, l: label (multi only), v: value, pref: @"1" when the line says pref } */
static NSDictionary *fact(NSString *p, NSString *l, id v) {
  return [NSDictionary dictionaryWithObjectsAndKeys:p, @"p", l ? l : @"", @"l", v ? v : (id)[NSNull null], @"v", nil];
}
static id fv(NSDictionary *f) { id v = [f objectForKey:@"v"]; return v == [NSNull null] ? nil : v; }

typedef struct {
  const dav_comp *card;
  NSString *display;        /* base display name (for FN), when writing */
  int fn_fallback;          /* the card has no names: FN became the first name */
} ctx_t;

static NSSet *types_of(const dav_prop *p) {
  NSMutableSet *s = [NSMutableSet set]; int i;
  for (i = 0; i < p->nparams; i++) {
    const char *n = p->params[i].name, *v = p->params[i].value;
    if (!v) { [s addObject:[[NSString stringWithUTF8String:n] lowercaseString]]; continue; }
    if (!strcasecmp(n, "PREF")) { [s addObject:@"pref"]; continue; }
    if (!strcasecmp(n, "TYPE")) {
      NSString *sv = str(v); NSArray *a; unsigned j;
      if (!sv) continue;
      a = [[sv lowercaseString] componentsSeparatedByString:@","];
      for (j = 0; j < [a count]; j++) {
        NSMutableString *t = [NSMutableString stringWithString:[a objectAtIndex:j]];
        [t replaceOccurrencesOfString:@"\"" withString:@"" options:0 range:NSMakeRange(0, [t length])];
        if ([t length]) [s addObject:t];
      }
    }
  }
  return s;
}
static const dav_prop *group_line(const dav_comp *c, const char *group, const char *name) {
  int i;
  if (!group) return NULL;
  for (i = 0; i < c->nprops; i++) {
    const dav_prop *q = &c->props[i];
    if (q->group && q->name && !strcasecmp(q->group, group) && !strcasecmp(q->name, name)) return q;
  }
  return NULL;
}
static NSString *group_label(const dav_comp *c, const dav_prop *p) {
  const dav_prop *l = group_line(c, p->group, "X-ABLABEL");
  NSString *s = l ? unescape_all(l->value) : nil;
  return [s length] ? s : nil;
}
static NSString *std_label(NSSet *t) {
  if ([t containsObject:@"home"]) return kABHomeLabel;
  if ([t containsObject:@"work"]) return kABWorkLabel;
  return kABOtherLabel;
}
static NSString *tel_label(NSSet *t) {
  if ([t containsObject:@"fax"]) return [t containsObject:@"work"] ? kABPhoneWorkFAXLabel : kABPhoneHomeFAXLabel;
  if ([t containsObject:@"cell"] || [t containsObject:@"iphone"] || [t containsObject:@"mobile"]) return kABPhoneMobileLabel;
  if ([t containsObject:@"pager"]) return kABPhonePagerLabel;
  if ([t containsObject:@"main"]) return kABPhoneMainLabel;
  return std_label(t);
}
static NSString *im_prop(NSString *service) {
  NSString *s = [service lowercaseString];
  if ([s isEqualToString:@"aim"]) return kABAIMInstantProperty;
  if ([s isEqualToString:@"jabber"] || [s isEqualToString:@"xmpp"] || [s isEqualToString:@"gtalk"]) return kABJabberInstantProperty;
  if ([s isEqualToString:@"msn"] || [s isEqualToString:@"msnim"]) return kABMSNInstantProperty;
  if ([s isEqualToString:@"yahoo"] || [s isEqualToString:@"ymsgr"]) return kABYahooInstantProperty;
  if ([s isEqualToString:@"icq"]) return kABICQInstantProperty;
  return nil;
}

/* The facts one line states (empty: nothing Address Book can hold; such lines are kept as
 * they are). */
static NSArray *line_facts(ctx_t *x, const dav_prop *p, int k) {
  NSMutableArray *f = [NSMutableArray array]; NSSet *t; NSString *lab, *v;
  switch (k) {
    case K_N: {
      NSArray *a = split_struct(p->value);
      [f addObject:fact(kABLastNameProperty, nil, part(a, 0))];
      [f addObject:fact(kABFirstNameProperty, nil, part(a, 1))];
      [f addObject:fact(kABMiddleNameProperty, nil, part(a, 2))];
      [f addObject:fact(kABTitleProperty, nil, part(a, 3))];
      [f addObject:fact(kABSuffixProperty, nil, part(a, 4))];
      return f;
    }
    case K_FN:
      if (x->display) [f addObject:fact(P_DISPLAY, nil, x->display)];
      if (x->fn_fallback) {                               /* the FN stands in for the name */
        [f addObject:fact(kABFirstNameProperty, nil, unescape_all(p->value))];
        [f addObject:fact(kABLastNameProperty, nil, @"")];
        [f addObject:fact(kABMiddleNameProperty, nil, @"")];
        [f addObject:fact(kABTitleProperty, nil, @"")];
        [f addObject:fact(kABSuffixProperty, nil, @"")];
      }
      return f;
    case K_NICK: [f addObject:fact(kABNicknameProperty, nil, unescape_all(p->value))]; return f;
    case K_MAIDEN: [f addObject:fact(kABMaidenNameProperty, nil, unescape_all(p->value))]; return f;
    case K_PFIRST: [f addObject:fact(kABFirstNamePhoneticProperty, nil, unescape_all(p->value))]; return f;
    case K_PLAST: [f addObject:fact(kABLastNamePhoneticProperty, nil, unescape_all(p->value))]; return f;
    case K_PMIDDLE: [f addObject:fact(kABMiddleNamePhoneticProperty, nil, unescape_all(p->value))]; return f;
    case K_ORG: {
      NSArray *a = split_struct(p->value);
      [f addObject:fact(kABOrganizationProperty, nil, part(a, 0))];
      [f addObject:fact(kABDepartmentProperty, nil, part(a, 1))];
      return f;
    }
    case K_TITLE: [f addObject:fact(kABJobTitleProperty, nil, unescape_all(p->value))]; return f;
    case K_NOTE: [f addObject:fact(kABNoteProperty, nil, unescape_all(p->value))]; return f;
    case K_BDAY: { NSDate *d = parse_date(p->value); if (d) [f addObject:fact(kABBirthdayProperty, nil, d)]; return f; }
    case K_CATS: [f addObject:fact(P_GROUPS, nil, names_key(split_list(p->value)))]; return f;
    case K_SHOWAS:
      [f addObject:fact(P_SHOWAS, nil, (p->value && !strcasecmp(p->value, "COMPANY")) ? @"COMPANY" : @"")];
      return f;
    case K_PHOTO: {
      const char *enc = dav_prop_param(p, "ENCODING"), *val = p->value ? p->value : "";
      NSData *d = nil;
      if (enc && (!strcasecmp(enc, "b") || !strcasecmp(enc, "BASE64"))) d = b64_decode(val);
      else if (!strncasecmp(val, "data:", 5)) {
        const char *c = strchr(val, ',');
        if (c && strstr(val, ";base64") && strstr(val, ";base64") < c) d = b64_decode(c + 1);
      }
      if ([d length]) [f addObject:fact(P_PHOTO, nil, d)];   /* a link to a photo: kept as is */
      return f;
    }
    default: break;
  }
  if (!is_multi(k)) return f;
  t = types_of(p); lab = group_label(x->card, p);
  switch (k) {
    case K_TEL:
      if (!(v = unescape_all(p->value)) || ![v length]) return f;
      if ([v hasPrefix:@"tel:"] || [v hasPrefix:@"TEL:"]) v = [v substringFromIndex:4];   /* vCard 4 VALUE=uri */
      if (![v length]) return f;
      [f addObject:fact(kABPhoneProperty, lab ? lab : tel_label(t), v)]; break;
    case K_EMAIL:
      if (!(v = unescape_all(p->value)) || ![v length]) return f;
      [f addObject:fact(kABEmailProperty, lab ? lab : std_label(t), v)]; break;
    case K_ADR: {
      NSArray *a = split_struct(p->value); NSMutableDictionary *d = [NSMutableDictionary dictionary];
      const dav_prop *cc = group_line(x->card, p->group, "X-ABADR");
      if ([part(a, 2) length]) [d setObject:part(a, 2) forKey:kABAddressStreetKey];
      if ([part(a, 3) length]) [d setObject:part(a, 3) forKey:kABAddressCityKey];
      if ([part(a, 4) length]) [d setObject:part(a, 4) forKey:kABAddressStateKey];
      if ([part(a, 5) length]) [d setObject:part(a, 5) forKey:kABAddressZIPKey];
      if ([part(a, 6) length]) [d setObject:part(a, 6) forKey:kABAddressCountryKey];
      if (cc && cc->value && *cc->value) [d setObject:[unescape_all(cc->value) lowercaseString] forKey:kABAddressCountryCodeKey];
      if (![d count]) return f;
      [f addObject:fact(kABAddressProperty, lab ? lab : std_label(t), d)]; break;
    }
    case K_URL:
      if (!(v = unescape_all(p->value)) || ![v length]) return f;
      if (!lab) lab = [t containsObject:@"home"] ? kABHomeLabel : [t containsObject:@"work"] ? kABWorkLabel : kABHomePageLabel;
      [f addObject:fact(kABURLsProperty, lab, v)]; break;
    case K_DATE: {
      NSDate *d = parse_date(p->value);
      if (!d) return f;
      if (!lab) lab = !strcasecmp(p->name, "ANNIVERSARY") ? kABAnniversaryLabel : kABOtherLabel;
      [f addObject:fact(kABOtherDatesProperty, lab, d)]; break;
    }
    case K_REL:
      if (!(v = unescape_all(p->value)) || ![v length]) return f;
      [f addObject:fact(kABRelatedNamesProperty, lab ? lab : kABOtherLabel, v)]; break;
    case K_IM: {
      NSString *pp = im_prop([[str(p->name) substringFromIndex:2] lowercaseString]);
      if (!pp || !(v = unescape_all(p->value)) || ![v length]) return f;
      [f addObject:fact(pp, lab ? lab : std_label(t), v)]; break;
    }
    case K_IMPP: {
      const char *svc = dav_prop_param(p, "X-SERVICE-TYPE"); NSString *raw = unescape_all(p->value), *pp = nil;
      NSRange r;
      if (!raw) return f;
      r = [raw rangeOfString:@":"];
      if (svc) pp = im_prop(str(svc));
      if (!pp && r.location != NSNotFound) pp = im_prop([raw substringToIndex:r.location]);
      if (!pp) return f;                                   /* a service Address Book lacks: kept */
      v = r.location != NSNotFound ? [raw substringFromIndex:r.location + 1] : raw;
      if (![v length]) return f;
      [f addObject:fact(pp, lab ? lab : std_label(t), v)]; break;
    }
  }
  if ([f count] && [t containsObject:@"pref"]) {
    NSMutableDictionary *m = [[[f objectAtIndex:0] mutableCopy] autorelease];
    [m setObject:@"1" forKey:@"pref"]; [f replaceObjectAtIndex:0 withObject:m];
  }
  return f;
}

/* ---- the person's side ----------------------------------------------------------------- */
static id single_value(ABPerson *p, NSString *prop) {
  if ([prop isEqualToString:P_PHOTO]) return [p imageData];
  if ([prop isEqualToString:P_SHOWAS]) {
    NSNumber *fl = [p valueForProperty:kABPersonFlags];
    return ([fl intValue] & kABShowAsMask) == kABShowAsCompany ? @"COMPANY" : @"";
  }
  if ([prop isEqualToString:P_DISPLAY]) return ABMapDisplayName(p);
  if ([prop isEqualToString:P_GROUPS]) return names_key(person_groups(p));
  return [p valueForProperty:prop];
}

NSString *ABMapDisplayName(ABPerson *p) {
  NSString *org = [p valueForProperty:kABOrganizationProperty];
  NSMutableArray *a = [NSMutableArray array];
  NSArray *order = [NSArray arrayWithObjects:kABTitleProperty, kABFirstNameProperty, kABMiddleNameProperty,
                    kABLastNameProperty, kABSuffixProperty, nil];
  unsigned i;
  if ((([[p valueForProperty:kABPersonFlags] intValue]) & kABShowAsMask) == kABShowAsCompany && [org length]) return org;
  for (i = 0; i < [order count]; i++) { NSString *s = [p valueForProperty:[order objectAtIndex:i]]; if ([s length]) [a addObject:s]; }
  if ([a count]) return [a componentsJoinedByString:@" "];
  if ([org length]) return org;
  return @"";
}

/* entries of a multi property: { l, v, k (value key), primary } */
static NSMutableArray *entries(ABPerson *p, NSString *prop) {
  NSMutableArray *a = [NSMutableArray array]; ABMultiValue *mv = [p valueForProperty:prop];
  NSString *pid = [mv primaryIdentifier]; unsigned i, n = [mv count];
  int have_primary = 0;
  for (i = 0; i < n; i++) {
    id v = [mv valueAtIndex:i]; NSString *l = [mv labelAtIndex:i];
    int prim = [pid length] && [pid isEqualToString:[mv identifierAtIndex:i]];
    if (empty(v)) continue;
    if (prim) have_primary = 1;
    [a addObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:l ? l : @"", @"l", v, @"v", vkey(v), @"k",
                  prim ? @"1" : @"0", @"primary", nil]];
  }
  /* no primary set (or it names an empty value): the first one is primary, as Address Book shows it */
  if (!have_primary && [a count]) [[a objectAtIndex:0] setObject:@"1" forKey:@"primary"];
  return a;
}
static NSString *primary_key(ABPerson *p, NSString *prop) {
  NSArray *e = entries(p, prop); unsigned i;
  for (i = 0; i < [e count]; i++) if ([[[e objectAtIndex:i] objectForKey:@"primary"] isEqualToString:@"1"])
    return [NSString stringWithFormat:@"%@\x1f%@", [[e objectAtIndex:i] objectForKey:@"l"], [[e objectAtIndex:i] objectForKey:@"k"]];
  return @"";
}

/* ---- apply ------------------------------------------------------------------------------ */
static void apply(const dav_comp *card, ABPerson *person, ctx_t *x) {
  NSMutableDictionary *singles = [NSMutableDictionary dictionary], *multis = [NSMutableDictionary dictionary];
  NSArray *sp = single_props(), *mp = multi_props(); const dav_prop *fn = NULL; unsigned i; int j;
  x->card = card; x->display = nil; x->fn_fallback = 0;
  for (j = 0; j < card->nprops; j++) {
    const dav_prop *p = &card->props[j]; int k = line_kind(p); NSArray *f; unsigned m;
    if (k == K_FN) { if (!fn) fn = p; continue; }
    if (k == K_NONE || k == K_LABEL || k == K_ABADR) continue;
    f = line_facts(x, p, k);
    for (m = 0; m < [f count]; m++) {
      NSDictionary *a = [f objectAtIndex:m]; NSString *prop = [a objectForKey:@"p"];
      if (is_multi(k)) {
        NSMutableArray *l = [multis objectForKey:prop];
        if (!l) { l = [NSMutableArray array]; [multis setObject:l forKey:prop]; }
        [l addObject:a];
      } else if (![singles objectForKey:prop]) [singles setObject:(fv(a) ? fv(a) : @"") forKey:prop];
    }
  }
  if (fn && fn->value && *fn->value && empty([singles objectForKey:kABFirstNameProperty]) &&
      empty([singles objectForKey:kABLastNameProperty]) && empty([singles objectForKey:kABOrganizationProperty])) {
    NSString *v = unescape_all(fn->value);
    if ([v length]) { [singles setObject:v forKey:kABFirstNameProperty]; x->fn_fallback = 1; }
  }
  for (i = 0; i < [sp count]; i++) {
    NSString *prop = [sp objectAtIndex:i]; id v = [singles objectForKey:prop];
    if ([prop isEqualToString:P_PHOTO]) { [person setImageData:empty(v) ? nil : v]; continue; }
    if ([prop isEqualToString:P_SHOWAS]) {
      int fl = [[person valueForProperty:kABPersonFlags] intValue];
      fl = (fl & ~kABShowAsMask) | ([v isEqual:@"COMPANY"] ? kABShowAsCompany : kABShowAsPerson);
      [person setValue:[NSNumber numberWithInt:fl] forProperty:kABPersonFlags];
      continue;
    }
    if (empty(v)) [person removeValueForProperty:prop];
    else [person setValue:v forProperty:prop];
  }
  for (i = 0; i < [mp count]; i++) {
    NSString *prop = [mp objectAtIndex:i]; NSArray *l = [multis objectForKey:prop]; ABMutableMultiValue *mv; unsigned m;
    NSString *primary = nil;
    if (![l count]) { [person removeValueForProperty:prop]; continue; }
    mv = [[[ABMutableMultiValue alloc] init] autorelease];
    for (m = 0; m < [l count]; m++) {
      NSDictionary *a = [l objectAtIndex:m];
      NSString *ident = [mv addValue:fv(a) withLabel:[a objectForKey:@"l"]];
      if (!primary && [a objectForKey:@"pref"]) primary = ident;
    }
    if (primary) [mv setPrimaryIdentifier:primary];
    [person setValue:mv forProperty:prop];
  }
}

void ABMapApplyCard(const dav_comp *card, ABPerson *person) {
  ctx_t x; NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  apply(card, person, &x);
  [pool release];
}

/* ---- write ------------------------------------------------------------------------------- */
static char *cdup(NSString *s) { const char *u = [s UTF8String]; return u ? strdup(u) : strdup(""); }

static void add_prop(dav_comp *c, const char *group, const char *name, NSArray *params, NSString *value) {
  dav_prop *np = realloc(c->props, sizeof *np * (size_t)(c->nprops + 1)); dav_prop *p; unsigned i;
  if (!np) return;
  c->props = np; p = &c->props[c->nprops++];
  memset(p, 0, sizeof *p);
  p->group = group ? strdup(group) : NULL; p->name = strdup(name);
  p->nparams = (int)([params count] / 2);
  p->params = p->nparams ? calloc((size_t)p->nparams, sizeof *p->params) : NULL;
  for (i = 0; p->params && i + 1 < [params count]; i += 2) {
    p->params[i / 2].name = cdup([params objectAtIndex:i]);
    p->params[i / 2].value = cdup([params objectAtIndex:i + 1]);
  }
  p->value = cdup(value ? value : @"");
}
static void copy_prop(dav_comp *c, const dav_prop *s) {
  dav_prop *np = realloc(c->props, sizeof *np * (size_t)(c->nprops + 1)); dav_prop *p; int i;
  if (!np) return;
  c->props = np; p = &c->props[c->nprops++];
  memset(p, 0, sizeof *p);
  p->group = s->group ? strdup(s->group) : NULL; p->name = s->name ? strdup(s->name) : NULL;
  p->nparams = s->nparams;
  p->params = s->nparams ? calloc((size_t)s->nparams, sizeof *p->params) : NULL;
  for (i = 0; p->params && i < s->nparams; i++) {
    p->params[i].name = strdup(s->params[i].name);
    p->params[i].value = s->params[i].value ? strdup(s->params[i].value) : NULL;
  }
  p->value = s->value ? strdup(s->value) : NULL;
}

typedef struct { dav_comp *out; int next_item; int v4; } wr_t;
static const char *new_group(wr_t *w, char *buf, size_t cap) { snprintf(buf, cap, "item%d", w->next_item++); return buf; }
static NSArray *P(NSString *a, ...) {          /* name, value, name, value, ..., nil */
  NSMutableArray *r = [NSMutableArray array]; va_list ap; NSString *s;
  va_start(ap, a);
  for (s = a; s; s = va_arg(ap, NSString *)) [r addObject:s];
  va_end(ap);
  return r;
}
static NSString *date_text(id d) {
  NSString *s = day_text(d);
  return s ? s : @"";
}

static void gen_single(wr_t *w, int k, ABPerson *p) {
#define V(prop) ((id)[p valueForProperty:(prop)] ? (id)[p valueForProperty:(prop)] : (id)@"")
  switch (k) {
    case K_N:
      add_prop(w->out, NULL, "N", nil, esc_struct([NSArray arrayWithObjects:V(kABLastNameProperty), V(kABFirstNameProperty),
               V(kABMiddleNameProperty), V(kABTitleProperty), V(kABSuffixProperty), nil])); break;
    case K_FN: add_prop(w->out, NULL, "FN", nil, esc(ABMapDisplayName(p))); break;
    case K_NICK: add_prop(w->out, NULL, "NICKNAME", nil, esc(V(kABNicknameProperty))); break;
    case K_MAIDEN: add_prop(w->out, NULL, "X-MAIDENNAME", nil, esc(V(kABMaidenNameProperty))); break;
    case K_PFIRST: add_prop(w->out, NULL, "X-PHONETIC-FIRST-NAME", nil, esc(V(kABFirstNamePhoneticProperty))); break;
    case K_PLAST: add_prop(w->out, NULL, "X-PHONETIC-LAST-NAME", nil, esc(V(kABLastNamePhoneticProperty))); break;
    case K_PMIDDLE: add_prop(w->out, NULL, "X-PHONETIC-MIDDLE-NAME", nil, esc(V(kABMiddleNamePhoneticProperty))); break;
    case K_ORG: {
      NSString *d = V(kABDepartmentProperty);
      add_prop(w->out, NULL, "ORG", nil, [d length] ? esc_struct([NSArray arrayWithObjects:V(kABOrganizationProperty), d, nil])
                                                    : esc(V(kABOrganizationProperty)));
      break;
    }
    case K_TITLE: add_prop(w->out, NULL, "TITLE", nil, esc(V(kABJobTitleProperty))); break;
    case K_NOTE: add_prop(w->out, NULL, "NOTE", nil, esc(V(kABNoteProperty))); break;
    case K_BDAY: {
      NSString *s = date_text([p valueForProperty:kABBirthdayProperty]);
      if ([s hasPrefix:@"1604-"]) add_prop(w->out, NULL, "BDAY", P(@"X-APPLE-OMIT-YEAR", @"1604", nil), s);
      else add_prop(w->out, NULL, "BDAY", P(@"VALUE", @"date", nil), s);
      break;
    }
    case K_SHOWAS: add_prop(w->out, NULL, "X-ABShowAs", nil, @"COMPANY"); break;
    case K_CATS: {
      NSArray *g = [person_groups(p) sortedArrayUsingSelector:@selector(compare:)]; NSMutableArray *e = [NSMutableArray array]; unsigned i;
      for (i = 0; i < [g count]; i++) [e addObject:esc([g objectAtIndex:i])];
      add_prop(w->out, NULL, "CATEGORIES", nil, [e componentsJoinedByString:@","]);
      break;
    }
    case K_PHOTO: {
      NSData *d = [p imageData]; const unsigned char *b = [d bytes]; NSString *type = @"JPEG", *mime = @"image/jpeg";
      if ([d length] >= 4 && b[0] == 0x89 && b[1] == 'P') { type = @"PNG"; mime = @"image/png"; }
      else if ([d length] >= 4 && ((b[0] == 'I' && b[1] == 'I') || (b[0] == 'M' && b[1] == 'M'))) { type = @"TIFF"; mime = @"image/tiff"; }
      else if ([d length] >= 3 && b[0] == 'G' && b[1] == 'I') { type = @"GIF"; mime = @"image/gif"; }
      if (w->v4) add_prop(w->out, NULL, "PHOTO", nil, [NSString stringWithFormat:@"data:%@;base64,%@", mime, b64_encode(d)]);
      else add_prop(w->out, NULL, "PHOTO", P(@"ENCODING", @"b", @"TYPE", type, nil), b64_encode(d));
      break;
    }
  }
#undef V
}
static int single_needed(int k, ABPerson *p) {
  switch (k) {
    case K_N: return [[p valueForProperty:kABFirstNameProperty] length] || [[p valueForProperty:kABLastNameProperty] length] ||
                     [[p valueForProperty:kABMiddleNameProperty] length] || [[p valueForProperty:kABTitleProperty] length] ||
                     [[p valueForProperty:kABSuffixProperty] length];
    case K_FN: return 1;                                   /* required in vCard 3.0 */
    case K_NICK: return [[p valueForProperty:kABNicknameProperty] length] > 0;
    case K_MAIDEN: return [[p valueForProperty:kABMaidenNameProperty] length] > 0;
    case K_PFIRST: return [[p valueForProperty:kABFirstNamePhoneticProperty] length] > 0;
    case K_PLAST: return [[p valueForProperty:kABLastNamePhoneticProperty] length] > 0;
    case K_PMIDDLE: return [[p valueForProperty:kABMiddleNamePhoneticProperty] length] > 0;
    case K_ORG: return [[p valueForProperty:kABOrganizationProperty] length] || [[p valueForProperty:kABDepartmentProperty] length];
    case K_TITLE: return [[p valueForProperty:kABJobTitleProperty] length] > 0;
    case K_NOTE: return [[p valueForProperty:kABNoteProperty] length] > 0;
    case K_BDAY: return [p valueForProperty:kABBirthdayProperty] != nil;
    case K_SHOWAS: return [single_value(p, P_SHOWAS) length] > 0;
    case K_PHOTO: return [[p imageData] length] > 0;
    case K_CATS: return (g_flags & ABMAP_CATEGORIES) && [person_groups(p) count] > 0;
  }
  return 0;
}

/* types for a generated multi line, or nil: then the label goes in an X-ABLabel */
static NSArray *gen_types(NSString *prop, NSString *l) {
  if ([prop isEqualToString:kABPhoneProperty]) {
    if ([l isEqualToString:kABPhoneMobileLabel]) return [NSArray arrayWithObjects:@"CELL", @"VOICE", nil];
    if ([l isEqualToString:kABHomeLabel]) return [NSArray arrayWithObjects:@"HOME", @"VOICE", nil];
    if ([l isEqualToString:kABWorkLabel]) return [NSArray arrayWithObjects:@"WORK", @"VOICE", nil];
    if ([l isEqualToString:kABPhoneMainLabel]) return [NSArray arrayWithObjects:@"MAIN", nil];
    if ([l isEqualToString:kABPhoneHomeFAXLabel]) return [NSArray arrayWithObjects:@"HOME", @"FAX", nil];
    if ([l isEqualToString:kABPhoneWorkFAXLabel]) return [NSArray arrayWithObjects:@"WORK", @"FAX", nil];
    if ([l isEqualToString:kABPhonePagerLabel]) return [NSArray arrayWithObjects:@"PAGER", nil];
    return nil;
  }
  if ([prop isEqualToString:kABEmailProperty]) {
    if ([l isEqualToString:kABHomeLabel]) return [NSArray arrayWithObjects:@"INTERNET", @"HOME", nil];
    if ([l isEqualToString:kABWorkLabel]) return [NSArray arrayWithObjects:@"INTERNET", @"WORK", nil];
    return nil;
  }
  if ([prop isEqualToString:kABURLsProperty] || [prop isEqualToString:kABAddressProperty] ||
      [prop isEqualToString:kABAIMInstantProperty] || [prop isEqualToString:kABJabberInstantProperty] ||
      [prop isEqualToString:kABMSNInstantProperty] || [prop isEqualToString:kABYahooInstantProperty] ||
      [prop isEqualToString:kABICQInstantProperty]) {
    if ([l isEqualToString:kABHomeLabel]) return [NSArray arrayWithObjects:@"HOME", nil];
    if ([l isEqualToString:kABWorkLabel]) return [NSArray arrayWithObjects:@"WORK", nil];
    return nil;
  }
  return nil;                                     /* dates, related names: always labelled */
}
static void gen_multi(wr_t *w, NSString *prop, NSDictionary *e, int pref) {
  NSString *l = [e objectForKey:@"l"]; id v = [e objectForKey:@"v"];
  NSArray *types = gen_types(prop, l); NSMutableArray *params = [NSMutableArray array];
  const char *name; NSString *value; char gb[32]; const char *group = NULL; unsigned i;
  if ([prop isEqualToString:kABPhoneProperty]) name = "TEL";
  else if ([prop isEqualToString:kABEmailProperty]) name = "EMAIL";
  else if ([prop isEqualToString:kABAddressProperty]) name = "ADR";
  else if ([prop isEqualToString:kABURLsProperty]) name = "URL";
  else if ([prop isEqualToString:kABOtherDatesProperty]) name = "X-ABDATE";
  else if ([prop isEqualToString:kABRelatedNamesProperty]) name = "X-ABRELATEDNAMES";
  else if ([prop isEqualToString:kABAIMInstantProperty]) name = "X-AIM";
  else if ([prop isEqualToString:kABJabberInstantProperty]) name = "X-JABBER";
  else if ([prop isEqualToString:kABMSNInstantProperty]) name = "X-MSN";
  else if ([prop isEqualToString:kABYahooInstantProperty]) name = "X-YAHOO";
  else name = "X-ICQ";
  if ([prop isEqualToString:kABEmailProperty] && !types) [params addObjectsFromArray:P(@"TYPE", @"INTERNET", nil)];
  if ([prop isEqualToString:kABPhoneProperty] && !types) [params addObjectsFromArray:P(@"TYPE", @"VOICE", nil)];
  for (i = 0; i < [types count]; i++) [params addObjectsFromArray:P(@"TYPE", [types objectAtIndex:i], nil)];
  if (pref) [params addObjectsFromArray:P(@"TYPE", @"pref", nil)];
  if ([prop isEqualToString:kABAddressProperty]) {
    NSDictionary *d = v;
    value = esc_struct([NSArray arrayWithObjects:@"", @"",
      [d objectForKey:kABAddressStreetKey] ? [d objectForKey:kABAddressStreetKey] : @"",
      [d objectForKey:kABAddressCityKey] ? [d objectForKey:kABAddressCityKey] : @"",
      [d objectForKey:kABAddressStateKey] ? [d objectForKey:kABAddressStateKey] : @"",
      [d objectForKey:kABAddressZIPKey] ? [d objectForKey:kABAddressZIPKey] : @"",
      [d objectForKey:kABAddressCountryKey] ? [d objectForKey:kABAddressCountryKey] : @"", nil]);
    if (!types || [[d objectForKey:kABAddressCountryCodeKey] length]) group = new_group(w, gb, sizeof gb);
  } else if ([prop isEqualToString:kABOtherDatesProperty]) value = date_text(v);
  else value = esc(v);
  if (!types && !group) group = new_group(w, gb, sizeof gb);
  add_prop(w->out, group, name, params, value);
  if (group && !types) add_prop(w->out, group, "X-ABLabel", nil, esc(l));
  if (group && [prop isEqualToString:kABAddressProperty] && [[v objectForKey:kABAddressCountryCodeKey] length])
    add_prop(w->out, group, "X-ABADR", nil, esc([v objectForKey:kABAddressCountryCodeKey]));
}

static NSString *uuid_string(void) {
  CFUUIDRef u = CFUUIDCreate(NULL); NSString *s = (NSString *)CFUUIDCreateString(NULL, u);
  CFRelease(u); return [s autorelease];
}

char *ABMapWriteCard(ABPerson *person, const dav_comp *base, const char *uid, size_t *len) {
  return ABMapWriteCardEx(person, base, uid, len, 0);
}
char *ABMapWriteCardEx(ABPerson *person, const dav_comp *base, const char *uid, size_t *len, int flags) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSArray *sp = single_props(), *mp = multi_props();
  NSMutableDictionary *cur_single = [NSMutableDictionary dictionary], *cur_multi = [NSMutableDictionary dictionary];
  NSMutableSet *regen = [NSMutableSet set];
  ctx_t x; wr_t w; int covered[K_COUNT], j, changed = 0; char *keep = NULL, *res = NULL; unsigned i;
  dav_comp *skeleton = NULL;
  memset(covered, 0, sizeof covered); memset(&x, 0, sizeof x); memset(&w, 0, sizeof w);
  w.next_item = 1; g_flags = flags;
  if (!g_changes) g_changes = [[NSMutableSet alloc] init];
  [g_changes removeAllObjects];

  for (i = 0; i < [sp count]; i++) [cur_single setObject:vkey(single_value(person, [sp objectAtIndex:i])) forKey:[sp objectAtIndex:i]];
  [cur_single setObject:ABMapDisplayName(person) forKey:P_DISPLAY];
  if (g_flags & ABMAP_CATEGORIES) [cur_single setObject:names_key(person_groups(person)) forKey:P_GROUPS];
  for (i = 0; i < [mp count]; i++) [cur_multi setObject:entries(person, [mp objectAtIndex:i]) forKey:[mp objectAtIndex:i]];

  if (!base) {                                         /* a card made on this Mac */
    NSString *sk = [NSString stringWithFormat:@"BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//PPC//davbridge//EN\r\nUID:%@\r\nEND:VCARD\r\n",
                    uid ? esc(str(uid)) : uuid_string()];
    skeleton = dav_card_parse([sk UTF8String], strlen([sk UTF8String]), NULL);
    if (!skeleton) { [pool release]; return NULL; }
    base = skeleton;
  }
  { const dav_prop *ver = dav_comp_prop(base, "VERSION"); w.v4 = ver && ver->value && !strncmp(ver->value, "4", 1); }

  /* what the server copy said, as Address Book would hold it */
  { ABPerson *tmp = [[ABPerson alloc] init];
    apply(base, tmp, &x);
    x.display = ABMapDisplayName(tmp);
    for (i = 0; i < [mp count]; i++) {
      NSString *prop = [mp objectAtIndex:i];
      if (![primary_key(tmp, prop) isEqualToString:primary_key(person, prop)]) [regen addObject:prop];
    }
    [tmp release]; }

  /* find the highest itemN in use, so new groups don't collide */
  for (j = 0; j < base->nprops; j++) {
    const char *g = base->props[j].group;
    if (g && !strncasecmp(g, "item", 4) && atoi(g + 4) >= w.next_item) w.next_item = atoi(g + 4) + 1;
  }

  /* keep each server line whose facts all still hold */
  keep = calloc((size_t)base->nprops + 1, 1);
  { int seen[K_COUNT]; memset(seen, 0, sizeof seen);
  for (j = 0; j < base->nprops; j++) {
    const dav_prop *p = &base->props[j]; int k = line_kind(p); NSArray *f; unsigned m; int holds = 1;
    NSMutableArray *used = [NSMutableArray array];
    if (k == K_LABEL || k == K_ABADR) continue;          /* decided with their line, below */
    if (k == K_NONE) { keep[j] = 1; continue; }
    f = line_facts(&x, p, k);
    if (![f count]) { keep[j] = 1; continue; }           /* nothing Address Book holds (an empty PHOTO, a photo link) */
    if (!is_multi(k) && seen[k]++) { keep[j] = 1; continue; }   /* a 2nd NOTE etc.: Address Book holds one */
    for (m = 0; m < [f count] && holds; m++) {
      NSDictionary *a = [f objectAtIndex:m]; NSString *prop = [a objectForKey:@"p"];
      if (is_multi(k)) {
        NSArray *es = [cur_multi objectForKey:prop]; unsigned e; NSMutableDictionary *hit = nil;
        if ([regen containsObject:prop]) { holds = 0; break; }
        for (e = 0; e < [es count] && !hit; e++) {
          NSMutableDictionary *en = [es objectAtIndex:e];
          if (![en objectForKey:@"used"] && [[en objectForKey:@"l"] isEqualToString:[a objectForKey:@"l"]] &&
              [[en objectForKey:@"k"] isEqualToString:vkey(fv(a))]) hit = en;
        }
        if (hit) { [hit setObject:@"1" forKey:@"used"]; [used addObject:hit]; } else holds = 0;
      } else if (![[cur_single objectForKey:prop] isEqualToString:vkey(fv(a))]) holds = 0;
    }
    if (holds) {
      keep[j] = 1;
      if (!is_multi(k)) covered[k] = 1;
      if (k == K_FN && x.fn_fallback) covered[K_N] = 1;
    } else {
      for (m = 0; m < [used count]; m++) [[used objectAtIndex:m] removeObjectForKey:@"used"];
      changed = 1;
    }
  } }
  for (j = 0; j < base->nprops; j++) {                    /* X-ABLabel / X-ABADR follow their line */
    const dav_prop *p = &base->props[j]; int k = line_kind(p), i2, owner = 0, kept = 0;
    if (k != K_LABEL && k != K_ABADR) continue;
    for (i2 = 0; p->group && i2 < base->nprops; i2++) {
      const dav_prop *q = &base->props[i2]; int qk = line_kind(q);
      if (i2 == j || !q->group || strcasecmp(q->group, p->group) || qk == K_LABEL || qk == K_ABADR) continue;
      owner = 1; if (keep[i2]) kept = 1;
    }
    keep[j] = !owner || kept;
  }

  /* output: the kept lines, then new lines for whatever changed */
  w.out = calloc(1, sizeof *w.out);
  w.out->name = strdup("VCARD");
  for (j = 0; j < base->nprops; j++) {
    if (keep[j]) copy_prop(w.out, &base->props[j]);
    else if (base->props[j].name && line_kind(&base->props[j]) != K_LABEL) [g_changes addObject:[str(base->props[j].name) uppercaseString]];
  }
  { int nkept = w.out->nprops;
  { static const int singles[] = { K_N, K_FN, K_NICK, K_MAIDEN, K_PFIRST, K_PLAST, K_PMIDDLE, K_ORG, K_TITLE,
                                   K_BDAY, K_NOTE, K_SHOWAS, K_PHOTO, K_CATS, 0 };
    int s;
    for (s = 0; singles[s]; s++) if (!covered[singles[s]] && single_needed(singles[s], person)) { gen_single(&w, singles[s], person); changed = 1; } }
  for (i = 0; i < [mp count]; i++) {
    NSString *prop = [mp objectAtIndex:i]; NSArray *es = [cur_multi objectForKey:prop]; unsigned e;
    for (e = 0; e < [es count]; e++) {
      NSDictionary *en = [es objectAtIndex:e];
      if ([en objectForKey:@"used"]) continue;
      gen_multi(&w, prop, en, [es count] > 1 && [[en objectForKey:@"primary"] isEqualToString:@"1"]);
      changed = 1;
    }
  }
  for (j = nkept; j < w.out->nprops; j++)
    if (w.out->props[j].name && strcasecmp(w.out->props[j].name, "X-ABLabel")) [g_changes addObject:[str(w.out->props[j].name) uppercaseString]];
  }
  if (changed && !skeleton) {                              /* stamp REV when we changed the card */
    for (j = 0; j < w.out->nprops; j++) if (w.out->props[j].name && !strcasecmp(w.out->props[j].name, "REV")) {
      NSString *now = [[NSCalendarDate calendarDate] descriptionWithCalendarFormat:@"%Y-%m-%dT%H:%M:%SZ"
                        timeZone:[NSTimeZone timeZoneWithName:@"GMT"] locale:nil];
      free(w.out->props[j].value); w.out->props[j].value = cdup(now);
      for (i = 0; (int)i < w.out->props[j].nparams; i++) { free(w.out->props[j].params[i].name); free(w.out->props[j].params[i].value); }
      free(w.out->props[j].params); w.out->props[j].params = NULL; w.out->props[j].nparams = 0;
    }
  }
  res = dav_card_write(w.out, len);
  dav_comp_free(w.out); free(keep);
  if (skeleton) dav_comp_free(skeleton);
  g_flags = 0;
  [pool release];
  return res;
}

NSArray *ABMapLastChanges(void) { return g_changes ? [[g_changes allObjects] sortedArrayUsingSelector:@selector(compare:)] : [NSArray array]; }
NSString *ABMapFingerprint(ABPerson *person) { return ABMapFingerprintEx(person, 0); }
NSString *ABMapFingerprintEx(ABPerson *person, int flags) {
  NSMutableString *s = [NSMutableString string]; NSArray *sp = single_props(), *mp = multi_props(); unsigned i, e;
  const char *u; unsigned long long h;
  for (i = 0; i < [sp count]; i++) [s appendFormat:@"%@=%@\x1d", [sp objectAtIndex:i], vkey(single_value(person, [sp objectAtIndex:i]))];
  for (i = 0; i < [mp count]; i++) {
    NSArray *es = entries(person, [mp objectAtIndex:i]);
    for (e = 0; e < [es count]; e++) {
      NSDictionary *en = [es objectAtIndex:e];
      [s appendFormat:@"%@|%@|%@|%@\x1d", [mp objectAtIndex:i], [en objectForKey:@"l"], [en objectForKey:@"k"], [en objectForKey:@"primary"]];
    }
  }
  if (flags & ABMAP_CATEGORIES) [s appendFormat:@"groups=%@\x1d", names_key(person_groups(person))];
  u = [s UTF8String];
  h = fnv(u, strlen(u), 14695981039346656037ULL);
  return [NSString stringWithFormat:@"%016llx", h];
}

/* ---- group cards ---- */
int ABMapIsGroupCard(const dav_comp *card) {
  const dav_prop *k = dav_comp_prop(card, "X-ADDRESSBOOKSERVER-KIND");
  if (k && k->value && !strcasecmp(k->value, "group")) return 1;
  k = dav_comp_prop(card, "KIND");
  return k && k->value && !strcasecmp(k->value, "group");
}
NSString *ABMapGroupName(const dav_comp *card) {
  const dav_prop *f = dav_comp_prop(card, "FN"); NSString *n = f ? unescape_all(f->value) : nil;
  if (![n length]) { const dav_prop *nn = dav_comp_prop(card, "N"); n = nn ? part(split_struct(nn->value), 0) : nil; }
  return n ? n : @"";
}
static NSString *member_uid(const dav_prop *p) {
  NSString *v = p->value ? str(p->value) : nil;
  if ([v hasPrefix:@"urn:uuid:"]) v = [v substringFromIndex:9];
  return [v length] ? v : nil;
}
static int is_member_line(const dav_prop *p) {
  return p->name && (!strcasecmp(p->name, "X-ADDRESSBOOKSERVER-MEMBER") || !strcasecmp(p->name, "MEMBER"));
}
NSArray *ABMapGroupMembers(const dav_comp *card) {
  NSMutableArray *a = [NSMutableArray array]; int i;
  for (i = 0; i < card->nprops; i++) {
    NSString *u;
    if (is_member_line(&card->props[i]) && (u = member_uid(&card->props[i])) && ![a containsObject:u]) [a addObject:u];
  }
  return a;
}
NSString *ABMapGroupFingerprint(NSString *name, NSArray *members) {
  NSString *s = [NSString stringWithFormat:@"%@\x1d%@", name ? name : @"", names_key(members ? members : [NSArray array])];
  const char *u = [s UTF8String];
  return [NSString stringWithFormat:@"%016llx", fnv(u, strlen(u), 14695981039346656037ULL)];
}
char *ABMapWriteGroupCard(NSString *name, NSArray *members, NSSet *known, const dav_comp *base, const char *uid, size_t *len) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  dav_comp *skeleton = NULL, *out; const dav_comp *src; NSMutableArray *left = [NSMutableArray arrayWithArray:members ? members : [NSArray array]];
  int j, nameKept = 0, changed = 0, v4; char *res; unsigned i;
  if (!base) {
    NSString *sk = [NSString stringWithFormat:@"BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//PPC//davbridge//EN\r\nUID:%@\r\nX-ADDRESSBOOKSERVER-KIND:group\r\nEND:VCARD\r\n",
                    esc(str(uid ? uid : ""))];
    skeleton = dav_card_parse([sk UTF8String], strlen([sk UTF8String]), NULL);
    if (!skeleton) { [pool release]; return NULL; }
  }
  src = skeleton ? skeleton : base;
  { const dav_prop *ver = dav_comp_prop(src, "VERSION"); v4 = ver && ver->value && !strncmp(ver->value, "4", 1); }
  out = calloc(1, sizeof *out); out->name = strdup("VCARD");
  for (j = 0; j < src->nprops; j++) {
    const dav_prop *p = &src->props[j];
    if (p->name && !strcasecmp(p->name, "FN")) {
      if ([unescape_all(p->value) isEqualToString:name]) { copy_prop(out, p); nameKept = 1; } else changed = 1;
      continue;
    }
    if (p->name && !strcasecmp(p->name, "N")) {
      if ([part(split_struct(p->value), 0) isEqualToString:name]) copy_prop(out, p); else changed = 1;
      continue;
    }
    if (is_member_line(p)) {
      NSString *u = member_uid(p);
      if (u && [left containsObject:u]) { copy_prop(out, p); [left removeObject:u]; }
      else if (u && ![known containsObject:u]) copy_prop(out, p);   /* a member this Mac doesn't have: kept */
      else changed = 1;
      continue;
    }
    copy_prop(out, p);
  }
  if (!nameKept) {
    add_prop(out, NULL, "FN", nil, esc(name));
    if (!dav_comp_prop(out, "N")) add_prop(out, NULL, "N", nil, esc_struct([NSArray arrayWithObjects:name ? name : @"", @"", @"", @"", @"", nil]));
  }
  for (i = 0; i < [left count]; i++) {
    add_prop(out, NULL, v4 ? "MEMBER" : "X-ADDRESSBOOKSERVER-MEMBER", nil, [@"urn:uuid:" stringByAppendingString:[left objectAtIndex:i]]);
    changed = 1;
  }
  (void)changed;
  res = dav_card_write(out, len);
  dav_comp_free(out);
  if (skeleton) dav_comp_free(skeleton);
  [pool release];
  return res;
}
