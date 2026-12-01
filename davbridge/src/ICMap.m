/* ICMap: CalDAV object <-> iCal's Sync Services records. See ICMap.h. ObjC 1, 10.4 SDK. */
#import "ICMap.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <ctype.h>

static NSMutableSet *g_changes;          /* names the last ICMapWrite changed */

NSArray *ICMapEntities(void) {
  return [NSArray arrayWithObjects:IC_CALENDAR, IC_EVENT, IC_TASK, IC_RECUR, IC_DALARM, IC_AALARM, IC_MALARM,
          IC_ORGANIZER, IC_ATTENDEE, nil];
}

/* ---- small helpers ---------------------------------------------------------------------- */
static NSString *str(const char *s) { return s ? [NSString stringWithUTF8String:s] : nil; }
static NSString *text(const char *v) {                 /* an escaped TEXT value -> string */
  char *u; NSString *s;
  if (!v) return nil;
  u = dav_text_unescape(v); s = str(u ? u : v); free(u);
  return s;
}
static char *cdup(NSString *s) { const char *u = [s UTF8String]; return strdup(u ? u : ""); }
static BOOL is(const char *a, const char *b) { return a && b && !strcasecmp(a, b); }
static id first(id a) { return [a isKindOfClass:[NSArray class]] && [a count] ? [a objectAtIndex:0] : nil; }
static BOOL empty(id v) {
  return !v || v == [NSNull null] || ([v isKindOfClass:[NSString class]] && ![(NSString *)v length]) ||
         ([v isKindOfClass:[NSArray class]] && ![(NSArray *)v count]);
}
static NSString *lower(const char *s) { return s ? [str(s) lowercaseString] : nil; }
static NSString *email_of(const char *v) {               /* mailto:a@b -> a@b */
  NSString *s = str(v);
  if ([s length] > 7 && [[s substringToIndex:7] caseInsensitiveCompare:@"mailto:"] == NSOrderedSame) s = [s substringFromIndex:7];
  return s;
}

/* ---- time zones and dates ------------------------------------------------------------------ */
static NSTimeZone *gmt(void) { return [NSTimeZone timeZoneWithName:@"GMT"]; }

static NSString *const WINDOWS_TZ[][2] = {          /* the few Outlook names seen in the wild */
  { @"Pacific Standard Time", @"America/Los_Angeles" }, { @"Mountain Standard Time", @"America/Denver" },
  { @"Central Standard Time", @"America/Chicago" },     { @"Eastern Standard Time", @"America/New_York" },
  { @"US Mountain Standard Time", @"America/Phoenix" }, { @"Alaskan Standard Time", @"America/Anchorage" },
  { @"Hawaiian Standard Time", @"Pacific/Honolulu" },  { @"GMT Standard Time", @"Europe/London" },
  { @"W. Europe Standard Time", @"Europe/Berlin" },    { @"Romance Standard Time", @"Europe/Paris" },
  { @"Central Europe Standard Time", @"Europe/Budapest" }, { @"AUS Eastern Standard Time", @"Australia/Sydney" },
  { @"Tokyo Standard Time", @"Asia/Tokyo" },            { @"UTC", @"GMT" }, { nil, nil } };

static int parse_offset(const char *s) {               /* +HHMM[SS] / -HHMM -> seconds */
  int sign = 1, h = 0, m = 0, sec = 0;
  if (!s) return 0;
  if (*s == '-') sign = -1;
  if (*s == '+' || *s == '-') s++;
  if (strlen(s) >= 4) { h = (s[0] - '0') * 10 + (s[1] - '0'); m = (s[2] - '0') * 10 + (s[3] - '0'); }
  if (strlen(s) >= 6) sec = (s[4] - '0') * 10 + (s[5] - '0');
  return sign * (h * 3600 + m * 60 + sec);
}

static NSTimeZone *tz_for(const char *tzid, const dav_comp *root) {
  NSTimeZone *z; NSString *name; int i;
  if (!tzid || !*tzid) return nil;
  name = str(tzid);
  if ([name hasPrefix:@"\""] && [name hasSuffix:@"\""] && [name length] > 1) name = [name substringWithRange:NSMakeRange(1, [name length] - 2)];
  if ((z = [NSTimeZone timeZoneWithName:name])) return z;
  { NSArray *parts = [name componentsSeparatedByString:@"/"];        /* /mozilla.org/2005.../Europe/Berlin */
    if ([parts count] >= 2) {
      NSString *two = [NSString stringWithFormat:@"%@/%@", [parts objectAtIndex:[parts count] - 2], [parts lastObject]];
      if ((z = [NSTimeZone timeZoneWithName:two])) return z;
    } }
  for (i = 0; WINDOWS_TZ[i][0]; i++) if ([name isEqualToString:WINDOWS_TZ[i][0]]) return [NSTimeZone timeZoneWithName:WINDOWS_TZ[i][1]];
  if (root) {                                            /* last resort: the VTIMEZONE's standard offset */
    int k;
    for (k = 0; k < root->nkids; k++) {
      const dav_comp *v = root->kids[k]; const dav_prop *id;
      if (!is(v->name, "VTIMEZONE")) continue;
      id = dav_comp_prop(v, "TZID");
      if (id && id->value && !strcmp(id->value, tzid)) {
        dav_comp *std = dav_comp_kid(v, "STANDARD", 0);
        const dav_prop *to = std ? dav_comp_prop(std, "TZOFFSETTO") : NULL;
        if (!to && v->nkids) to = dav_comp_prop(v->kids[0], "TZOFFSETTO");
        if (to) return [NSTimeZone timeZoneForSecondsFromGMT:parse_offset(to->value)];
      }
    }
  }
  return nil;
}

NSCalendarDate *ICMapParseDate(const char *v, const char *tzid, BOOL isDate, const dav_comp *root, BOOL *allDay) {
  int y, mo, d, h = 0, mi = 0, s = 0; size_t n; NSTimeZone *z;
  if (allDay) *allDay = NO;
  if (!v) return nil;
  while (*v == ' ') v++;
  n = strlen(v);
  if (n < 8 || sscanf(v, "%4d%2d%2d", &y, &mo, &d) != 3) return nil;
  if (isDate || n == 8 || v[8] != 'T') {                 /* a DATE: all day, at noon GMT like iCal */
    if (allDay) *allDay = YES;
    return [NSCalendarDate dateWithYear:y month:mo day:d hour:12 minute:0 second:0 timeZone:gmt()];
  }
  if (sscanf(v + 9, "%2d%2d%2d", &h, &mi, &s) < 2) return nil;
  if (v[n - 1] == 'Z' || v[n - 1] == 'z') z = gmt();
  else if (!(z = tz_for(tzid, root))) z = [NSTimeZone localTimeZone];   /* floating, or an unknown zone */
  return [NSCalendarDate dateWithYear:y month:mo day:d hour:h minute:mi second:s timeZone:z];
}

static NSCalendarDate *prop_date(const dav_prop *p, const dav_comp *root, BOOL *allDay) {
  if (!p) return nil;
  return ICMapParseDate(p->value, dav_prop_param(p, "TZID"), is(dav_prop_param(p, "VALUE"), "DATE"), root, allDay);
}

/* "-P1DT2H30M" -> seconds; *ok = NO when it isn't a duration */
static long parse_duration(const char *s, BOOL *ok) {
  long sign = 1, total = 0, n = 0; BOOL t = NO;
  if (ok) *ok = NO;
  if (!s) return 0;
  while (*s == ' ') s++;
  if (*s == '-') { sign = -1; s++; } else if (*s == '+') s++;
  if (*s != 'P' && *s != 'p') return 0;
  for (s++; *s; s++) {
    if (isdigit((unsigned char)*s)) { n = n * 10 + (*s - '0'); continue; }
    switch (toupper((unsigned char)*s)) {
      case 'T': t = YES; break;
      case 'W': total += n * 7 * 86400; break;
      case 'D': total += n * 86400; break;
      case 'H': total += n * 3600; break;
      case 'M': total += t ? n * 60 : n * 30 * 86400; break;
      case 'S': total += n; break;
      default: return 0;
    }
    n = 0;
  }
  if (ok) *ok = YES;
  return sign * total;
}
static NSString *duration_text(long secs) {
  NSMutableString *o = [NSMutableString string]; long a = secs < 0 ? -secs : secs;
  if (secs < 0) [o appendString:@"-"];
  [o appendString:@"P"];
  if (a && a % 604800 == 0) { [o appendFormat:@"%ldW", a / 604800]; return o; }
  if (a >= 86400) { [o appendFormat:@"%ldD", a / 86400]; a %= 86400; }
  if (a || [o hasSuffix:@"P"]) {
    [o appendString:@"T"];
    if (a >= 3600) { [o appendFormat:@"%ldH", a / 3600]; a %= 3600; }
    if (a >= 60) { [o appendFormat:@"%ldM", a / 60]; a %= 60; }
    if (a || [o hasSuffix:@"T"]) [o appendFormat:@"%ldS", a];
  }
  return o;
}

/* date -> value text (+ the TZID to write, if any) */
static NSString *date_value(NSCalendarDate *d, BOOL allDay, NSString **tzidOut) {
  NSCalendarDate *c;
  if (tzidOut) *tzidOut = nil;
  if (allDay) {
    c = [[d copy] autorelease]; [c setTimeZone:gmt()];
    return [c descriptionWithCalendarFormat:@"%Y%m%d"];
  }
  c = [[d copy] autorelease];
  if (![c timeZone] || ([[c timeZone] secondsFromGMT] == 0 && ([[[c timeZone] name] isEqualToString:@"GMT"] || [[[c timeZone] name] isEqualToString:@"UTC"]))) {
    [c setTimeZone:gmt()];
    return [c descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"];
  }
  if (tzidOut) *tzidOut = [[c timeZone] name];
  return [c descriptionWithCalendarFormat:@"%Y%m%dT%H%M%S"];
}
static BOOL same_instant(id a, id b) {
  if (empty(a) || empty(b)) return empty(a) == empty(b);
  if (![a isKindOfClass:[NSDate class]] || ![b isKindOfClass:[NSDate class]]) return [a isEqual:b];
  return (long long)[a timeIntervalSinceReferenceDate] == (long long)[b timeIntervalSinceReferenceDate];
}
static NSString *instant_key(NSDate *d) { return [NSString stringWithFormat:@"%lld", (long long)[d timeIntervalSinceReferenceDate]]; }

/* ---- VTIMEZONE from the Mac's rules (for a TZID we introduce) ----------------------------- */
static int days_in(int y, int m) {
  static const int dm[] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
  return m == 2 && ((y % 4 == 0 && y % 100) || y % 400 == 0) ? 29 : dm[m - 1];
}
static NSString *const WD[] = { @"SU", @"MO", @"TU", @"WE", @"TH", @"FR", @"SA" };
static dav_comp *new_comp(const char *name) { dav_comp *c = calloc(1, sizeof *c); c->name = strdup(name); return c; }
static void add_kid(dav_comp *c, dav_comp *k) {
  c->kids = realloc(c->kids, sizeof *c->kids * (size_t)(c->nkids + 1)); c->kids[c->nkids++] = k;
}
static void add_line(dav_comp *c, const char *name, NSArray *params, NSString *value) {   /* params: name, value, ... */
  dav_prop *p; unsigned i;
  c->props = realloc(c->props, sizeof *c->props * (size_t)(c->nprops + 1));
  p = &c->props[c->nprops++]; memset(p, 0, sizeof *p);
  p->name = strdup(name); p->value = cdup(value ? value : @"");
  if ([params count]) {
    p->nparams = (int)[params count] / 2; p->params = calloc((size_t)p->nparams, sizeof *p->params);
    for (i = 0; i + 1 < [params count]; i += 2) { p->params[i / 2].name = cdup([params objectAtIndex:i]); p->params[i / 2].value = cdup([params objectAtIndex:i + 1]); }
  }
}
static void copy_line(dav_comp *c, const dav_prop *s) {
  dav_prop *p; int i;
  c->props = realloc(c->props, sizeof *c->props * (size_t)(c->nprops + 1));
  p = &c->props[c->nprops++]; memset(p, 0, sizeof *p);
  if (s->group) p->group = strdup(s->group);
  if (s->name) p->name = strdup(s->name);
  p->value = strdup(s->value ? s->value : "");
  if (s->nparams) {
    p->nparams = s->nparams; p->params = calloc((size_t)s->nparams, sizeof *p->params);
    for (i = 0; i < s->nparams; i++) { p->params[i].name = strdup(s->params[i].name ? s->params[i].name : ""); p->params[i].value = s->params[i].value ? strdup(s->params[i].value) : NULL; }
  }
}
static dav_comp *copy_comp(const dav_comp *s) {
  dav_comp *c = new_comp(s->name); int i;
  for (i = 0; i < s->nprops; i++) copy_line(c, &s->props[i]);
  for (i = 0; i < s->nkids; i++) add_kid(c, copy_comp(s->kids[i]));
  return c;
}

static NSString *offset_text(int secs) {
  int a = secs < 0 ? -secs : secs;
  return [NSString stringWithFormat:@"%c%02d%02d", secs < 0 ? '-' : '+', a / 3600, (a % 3600) / 60];
}
static dav_comp *make_vtimezone(NSTimeZone *z) {
  dav_comp *vt = new_comp("VTIMEZONE"); int year = [[NSCalendarDate calendarDate] yearOfCommonEra], day, found = 0;
  NSDate *t0 = [NSCalendarDate dateWithYear:year month:1 day:1 hour:0 minute:0 second:0 timeZone:gmt()];
  int prev = [z secondsFromGMTForDate:t0];
  add_line(vt, "TZID", nil, [z name]);
  for (day = 1; day <= 366 && found < 4; day++) {
    NSDate *t = [t0 addTimeInterval:day * 86400.0]; int off = [z secondsFromGMTForDate:t];
    if (off != prev) {                                   /* a change in the last day: find the second */
      long lo = (day - 1) * 86400L, hi = day * 86400L; NSCalendarDate *loc; dav_comp *ob; int nth, wd, m, d1;
      while (hi - lo > 1) { long mid = (lo + hi) / 2; if ([z secondsFromGMTForDate:[t0 addTimeInterval:(double)mid]] == prev) lo = mid; else hi = mid; }
      hi -= hi % 60;                                     /* changes fall on a minute; NSTimeZone says a second late */
      loc = [NSCalendarDate dateWithTimeIntervalSinceReferenceDate:[t0 timeIntervalSinceReferenceDate] + hi + prev];
      [loc setTimeZone:gmt()];                           /* wall-clock time just before the change */
      ob = new_comp([z isDaylightSavingTimeForDate:[t0 addTimeInterval:hi]] ? "DAYLIGHT" : "STANDARD");
      m = [loc monthOfYear]; wd = [loc dayOfWeek]; nth = ([loc dayOfMonth] - 1) / 7 + 1;
      if ([loc dayOfMonth] + 7 > days_in(year, m)) nth = -1;
      /* the same rule's first date in 1970 */
      { NSCalendarDate *f = [NSCalendarDate dateWithYear:1970 month:m day:1 hour:0 minute:0 second:0 timeZone:gmt()];
        int fw = [f dayOfWeek];
        d1 = 1 + (wd - fw + 7) % 7;
        if (nth > 0) d1 += (nth - 1) * 7; else while (d1 + 7 <= days_in(1970, m)) d1 += 7; }
      add_line(ob, "DTSTART", nil, [NSString stringWithFormat:@"1970%02d%02dT%02d%02d%02d", m, d1, [loc hourOfDay], [loc minuteOfHour], [loc secondOfMinute]]);
      add_line(ob, "TZOFFSETFROM", nil, offset_text(prev));
      add_line(ob, "TZOFFSETTO", nil, offset_text(off));
      add_line(ob, "RRULE", nil, [NSString stringWithFormat:@"FREQ=YEARLY;BYMONTH=%d;BYDAY=%d%@", m, nth, WD[wd]]);
      { NSString *ab = [z abbreviationForDate:[t0 addTimeInterval:hi]]; if (ab) add_line(ob, "TZNAME", nil, ab); }
      add_kid(vt, ob); found++;
      prev = off;
    }
  }
  if (!found) {
    dav_comp *ob = new_comp("STANDARD"); NSString *ab = [z abbreviationForDate:t0];
    add_line(ob, "DTSTART", nil, @"19700101T000000");
    add_line(ob, "TZOFFSETFROM", nil, offset_text(prev)); add_line(ob, "TZOFFSETTO", nil, offset_text(prev));
    if (ab) add_line(ob, "TZNAME", nil, ab);
    add_kid(vt, ob);
  }
  return vt;
}

/* ---- reading: components -> records ------------------------------------------------------ */
static NSDictionary *K_FREQ;
static void init_tables(void) {
  if (K_FREQ) return;
  K_FREQ = [[NSDictionary alloc] initWithObjectsAndKeys:@"daily", @"DAILY", @"weekly", @"WEEKLY", @"monthly", @"MONTHLY", @"yearly", @"YEARLY", nil];
}
static NSString *const DAYNAME[] = { @"sunday", @"monday", @"tuesday", @"wednesday", @"thursday", @"friday", @"saturday" };
static int day_index(NSString *two) { int i; for (i = 0; i < 7; i++) if ([two caseInsensitiveCompare:WD[i]] == NSOrderedSame) return i; return -1; }
static int dayname_index(NSString *n) { int i; for (i = 0; i < 7; i++) if ([n caseInsensitiveCompare:DAYNAME[i]] == NSOrderedSame) return i; return -1; }
static NSArray *numbers(NSString *list) {
  NSArray *p = [list componentsSeparatedByString:@","]; NSMutableArray *o = [NSMutableArray array]; unsigned i;
  for (i = 0; i < [p count]; i++) if ([[p objectAtIndex:i] length]) [o addObject:[NSNumber numberWithInt:[[p objectAtIndex:i] intValue]]];
  return o;
}

/* RRULE -> Recurrence fields (nil if iCal can't hold it: HOURLY and finer, BYHOUR, ...) */
static NSMutableDictionary *recurrence_from(const char *rule, NSCalendarDate *start, BOOL allDay, const dav_comp *root) {
  NSMutableDictionary *r = [NSMutableDictionary dictionaryWithObject:IC_RECUR forKey:IC_ENTITY];
  NSArray *parts; unsigned i;
  init_tables();
  if (!rule) return nil;
  parts = [str(rule) componentsSeparatedByString:@";"];
  [r setObject:[NSNumber numberWithInt:1] forKey:@"interval"];
  for (i = 0; i < [parts count]; i++) {
    NSString *kv = [parts objectAtIndex:i]; NSRange eq = [kv rangeOfString:@"="]; NSString *k, *v;
    if (eq.location == NSNotFound) continue;
    k = [[kv substringToIndex:eq.location] uppercaseString]; v = [kv substringFromIndex:eq.location + 1];
    if ([k isEqualToString:@"FREQ"]) { NSString *f = [K_FREQ objectForKey:[v uppercaseString]]; if (!f) return nil; [r setObject:f forKey:@"frequency"]; }
    else if ([k isEqualToString:@"INTERVAL"]) [r setObject:[NSNumber numberWithInt:[v intValue] > 0 ? [v intValue] : 1] forKey:@"interval"];
    else if ([k isEqualToString:@"COUNT"]) [r setObject:[NSNumber numberWithInt:[v intValue]] forKey:@"count"];
    else if ([k isEqualToString:@"UNTIL"]) {
      BOOL ad; NSCalendarDate *u = ICMapParseDate([v UTF8String], NULL, NO, root, &ad);
      if (u && ad) {                                     /* a DATE: the end of that day where the event is */
        NSTimeZone *z = allDay || ![start timeZone] ? gmt() : [start timeZone];
        u = [NSCalendarDate dateWithYear:[u yearOfCommonEra] month:[u monthOfYear] day:[u dayOfMonth] hour:23 minute:59 second:59 timeZone:z];
      }
      if (u) [r setObject:u forKey:@"until"];
    }
    else if ([k isEqualToString:@"BYMONTH"]) [r setObject:numbers(v) forKey:@"bymonth"];
    else if ([k isEqualToString:@"BYMONTHDAY"]) [r setObject:numbers(v) forKey:@"bymonthday"];
    else if ([k isEqualToString:@"BYYEARDAY"]) [r setObject:numbers(v) forKey:@"byyearday"];
    else if ([k isEqualToString:@"BYWEEKNO"]) [r setObject:numbers(v) forKey:@"byweeknumber"];
    else if ([k isEqualToString:@"BYSETPOS"]) [r setObject:numbers(v) forKey:@"bysetpos"];
    else if ([k isEqualToString:@"WKST"]) { int d = day_index(v); if (d < 0) return nil; [r setObject:DAYNAME[d] forKey:@"weekstartday"]; }
    else if ([k isEqualToString:@"BYDAY"]) {
      NSArray *ds = [v componentsSeparatedByString:@","]; NSMutableArray *names = [NSMutableArray array], *freqs = [NSMutableArray array]; unsigned j;
      for (j = 0; j < [ds count]; j++) {
        NSString *d = [[ds objectAtIndex:j] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]; int wd;
        if ([d length] < 2) continue;
        wd = day_index([d substringFromIndex:[d length] - 2]);
        if (wd < 0) return nil;
        [names addObject:DAYNAME[wd]];
        [freqs addObject:[NSNumber numberWithInt:[d length] > 2 ? [[d substringToIndex:[d length] - 2] intValue] : 0]];
      }
      [r setObject:names forKey:@"bydaydays"]; [r setObject:freqs forKey:@"bydayfreq"];
    }
    else return nil;                                     /* BYHOUR, BYMINUTE, BYSECOND, RSCALE ...: not for iCal */
  }
  return [r objectForKey:@"frequency"] ? r : nil;
}
static NSString *rrule_text(NSDictionary *r, BOOL allDay) {
  NSMutableArray *o = [NSMutableArray array]; NSString *f = [r objectForKey:@"frequency"]; id v;
  [o addObject:[NSString stringWithFormat:@"FREQ=%@", [f uppercaseString]]];
  if ((v = [r objectForKey:@"interval"]) && [v intValue] > 1) [o addObject:[NSString stringWithFormat:@"INTERVAL=%d", [v intValue]]];
  if ((v = [r objectForKey:@"until"]) && !empty(v)) {
    NSCalendarDate *u = [[v copy] autorelease];
    [u setTimeZone:gmt()];
    [o addObject:[NSString stringWithFormat:@"UNTIL=%@", allDay ? [u descriptionWithCalendarFormat:@"%Y%m%d"] : [u descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]]];
  } else if ((v = [r objectForKey:@"count"]) && [v intValue] > 0) [o addObject:[NSString stringWithFormat:@"COUNT=%d", [v intValue]]];
  if (!empty(v = [r objectForKey:@"bydaydays"])) {
    NSArray *fr = [r objectForKey:@"bydayfreq"]; NSMutableArray *d = [NSMutableArray array]; unsigned i;
    for (i = 0; i < [v count]; i++) {
      int wd = dayname_index([v objectAtIndex:i]), n = i < [fr count] ? [[fr objectAtIndex:i] intValue] : 0;
      if (wd < 0) continue;
      [d addObject:n ? [NSString stringWithFormat:@"%d%@", n, WD[wd]] : WD[wd]];
    }
    if ([d count]) [o addObject:[NSString stringWithFormat:@"BYDAY=%@", [d componentsJoinedByString:@","]]];
  }
  if (!empty(v = [r objectForKey:@"bymonthday"])) [o addObject:[NSString stringWithFormat:@"BYMONTHDAY=%@", [v componentsJoinedByString:@","]]];
  if (!empty(v = [r objectForKey:@"bymonth"])) [o addObject:[NSString stringWithFormat:@"BYMONTH=%@", [v componentsJoinedByString:@","]]];
  if (!empty(v = [r objectForKey:@"byyearday"])) [o addObject:[NSString stringWithFormat:@"BYYEARDAY=%@", [v componentsJoinedByString:@","]]];
  if (!empty(v = [r objectForKey:@"byweeknumber"])) [o addObject:[NSString stringWithFormat:@"BYWEEKNO=%@", [v componentsJoinedByString:@","]]];
  if (!empty(v = [r objectForKey:@"bysetpos"])) [o addObject:[NSString stringWithFormat:@"BYSETPOS=%@", [v componentsJoinedByString:@","]]];
  if (!empty(v = [r objectForKey:@"weekstartday"])) { int wd = dayname_index(v); if (wd >= 0) [o addObject:[NSString stringWithFormat:@"WKST=%@", WD[wd]]]; }
  return [o componentsJoinedByString:@";"];
}

/* role -> existing record id, for reusing ids. Roles: "" main, "recur", "dalarm1", "att:a@b",
 * "org", "det:<instant>" a detached event, "det:<instant>/dalarm1" its alarm, ... */
static NSString *alarm_rel(NSString *kind) {
  if ([kind isEqualToString:@"dalarm"]) return @"display alarms";
  if ([kind isEqualToString:@"aalarm"]) return @"audio alarms";
  return @"mail alarms";
}
static NSMutableDictionary *roles_of(NSDictionary *recs) {
  NSMutableDictionary *roles = [NSMutableDictionary dictionary]; NSString *mainId = ICMapMainId(recs); NSEnumerator *en; NSString *rid;
  NSMutableDictionary *ownerRole = [NSMutableDictionary dictionary];          /* event id -> its role prefix */
  if (!mainId) return roles;
  [roles setObject:mainId forKey:@""]; [ownerRole setObject:@"" forKey:mainId];
  en = [recs keyEnumerator];
  while ((rid = [en nextObject])) {
    NSDictionary *r = [recs objectForKey:rid];
    if (([[r objectForKey:IC_ENTITY] isEqualToString:IC_EVENT] || [[r objectForKey:IC_ENTITY] isEqualToString:IC_TASK]) &&
        ![rid isEqualToString:mainId] && [r objectForKey:@"original date"]) {
      NSString *role = [@"det:" stringByAppendingString:instant_key([r objectForKey:@"original date"])];
      [roles setObject:rid forKey:role]; [ownerRole setObject:role forKey:rid];
    }
  }
  en = [ownerRole keyEnumerator];
  while ((rid = [en nextObject])) {                     /* what each event owns, in the order it lists them */
    NSDictionary *ev = [recs objectForKey:rid]; NSString *pre = [ownerRole objectForKey:rid]; NSArray *kinds = [NSArray arrayWithObjects:@"dalarm", @"aalarm", @"malarm", nil]; unsigned k, i;
    NSString *sep = [pre length] ? @"/" : @"";
    NSString *rec = first([ev objectForKey:@"recurrences"]), *org = first([ev objectForKey:@"organizer"]); NSArray *atts = [ev objectForKey:@"attendees"];
    if (rec && [recs objectForKey:rec]) [roles setObject:rec forKey:[NSString stringWithFormat:@"%@%@recur", pre, sep]];
    if (org && [recs objectForKey:org]) [roles setObject:org forKey:[NSString stringWithFormat:@"%@%@org", pre, sep]];
    for (k = 0; k < [kinds count]; k++) {
      NSArray *as = [ev objectForKey:alarm_rel([kinds objectAtIndex:k])];
      for (i = 0; i < [as count]; i++) if ([recs objectForKey:[as objectAtIndex:i]])
        [roles setObject:[as objectAtIndex:i] forKey:[NSString stringWithFormat:@"%@%@%@%u", pre, sep, [kinds objectAtIndex:k], i + 1]];
    }
    for (i = 0; i < [atts count]; i++) {
      NSDictionary *a = [recs objectForKey:[atts objectAtIndex:i]];
      if (a) [roles setObject:[atts objectAtIndex:i] forKey:[NSString stringWithFormat:@"%@%@att:%@", pre, sep, [[a objectForKey:@"email"] lowercaseString]]];
    }
  }
  return roles;
}

typedef struct {
  NSMutableDictionary *out, *roles;   /* records being built; role -> existing id */
  NSString *prefix, *calId;
  const dav_comp *root;
} rd_t;
static NSString *id_for(rd_t *x, NSString *role) {
  NSString *e = [x->roles objectForKey:role];
  if (e) return e;
  return [role length] ? [NSString stringWithFormat:@"%@#%@", x->prefix, role] : x->prefix;
}

static void put_text(NSMutableDictionary *r, NSString *key, const dav_comp *c, const char *name) {
  const dav_prop *p = dav_comp_prop(c, name); NSString *v = p ? text(p->value) : nil;
  if ([v length]) [r setObject:v forKey:key];
}
/* iCal's words for ROLE and PARTSTAT (it rewrites anything else to its default) */
static NSString *const ROLES[][2] = { { @"REQ-PARTICIPANT", @"requiredparticipant" }, { @"OPT-PARTICIPANT", @"optionalparticipant" },
  { @"NON-PARTICIPANT", @"nonparticipant" }, { @"CHAIR", @"chair" }, { nil, nil } };
static NSString *const PARTSTATS[][2] = { { @"NEEDS-ACTION", @"needsaction" }, { @"ACCEPTED", @"accepted" }, { @"DECLINED", @"declined" },
  { @"TENTATIVE", @"tentative" }, { @"DELEGATED", @"delegated" }, { @"COMPLETED", @"completed" }, { @"IN-PROCESS", @"inprocess" }, { nil, nil } };
static NSString *to_ical(NSString *const t[][2], const char *v) {
  int i; NSString *s = str(v);
  for (i = 0; t[i][0]; i++) if ([s caseInsensitiveCompare:t[i][0]] == NSOrderedSame) return t[i][1];
  return [s lowercaseString];
}
static NSString *from_ical(NSString *const t[][2], NSString *v) {
  int i;
  for (i = 0; t[i][0]; i++) if ([v caseInsensitiveCompare:t[i][1]] == NSOrderedSame) return t[i][0];
  return [v uppercaseString];
}
static NSMutableDictionary *party(const dav_prop *p, NSString *entity) {
  NSMutableDictionary *a = [NSMutableDictionary dictionaryWithObject:entity forKey:IC_ENTITY]; const char *v;
  NSString *em = email_of(p->value);
  if ([em length]) [a setObject:em forKey:@"email"];
  if ((v = dav_prop_param(p, "CN"))) { NSString *cn = str(v); if ([cn hasPrefix:@"\""] && [cn length] > 1) cn = [cn substringWithRange:NSMakeRange(1, [cn length] - 2)]; [a setObject:cn forKey:@"common name"]; }
  if ([entity isEqualToString:IC_ATTENDEE]) {
    [a setObject:(v = dav_prop_param(p, "CUTYPE")) ? lower(v) : @"individual" forKey:@"user type"];
    if ((v = dav_prop_param(p, "ROLE"))) [a setObject:to_ical(ROLES, v) forKey:@"role"];
    if ((v = dav_prop_param(p, "PARTSTAT"))) [a setObject:to_ical(PARTSTATS, v) forKey:@"status"];
    /* RSVP: iCal keeps no such field; the line keeps it */
  }
  return a;
}

/* one VEVENT/VTODO -> its record + sub-records; role prefix "" (main) or "det:<instant>" */
static NSString *read_item(rd_t *x, const dav_comp *c, NSString *pre, NSString *mainId) {
  BOOL todo = is(c->name, "VTODO"), allDay = NO, ad2;
  NSMutableDictionary *r = [NSMutableDictionary dictionaryWithObject:todo ? IC_TASK : IC_EVENT forKey:IC_ENTITY];
  NSString *rid = id_for(x, pre), *sep = [pre length] ? @"/" : @""; const dav_prop *p; NSCalendarDate *start, *end = nil;
  NSMutableArray *ex = [NSMutableArray array]; int i, n[3] = { 0, 0, 0 };
  NSMutableArray *rels[3]; NSMutableArray *atts = [NSMutableArray array];
  rels[0] = [NSMutableArray array]; rels[1] = [NSMutableArray array]; rels[2] = [NSMutableArray array];
  [r setObject:[NSArray arrayWithObject:x->calId] forKey:@"calendar"];
  put_text(r, @"summary", c, "SUMMARY"); put_text(r, @"description", c, "DESCRIPTION");
  if (!todo) put_text(r, @"location", c, "LOCATION");
  if ((p = dav_comp_prop(c, "URL")) && p->value && *p->value) { NSURL *u = [NSURL URLWithString:str(p->value)]; if (u) [r setObject:u forKey:@"url"]; }
  if ((p = dav_comp_prop(c, "STATUS")) && p->value) [r setObject:lower(p->value) forKey:@"status"];
  if ((p = dav_comp_prop(c, "PRIORITY")) && p->value) [r setObject:[NSNumber numberWithInt:atoi(p->value)] forKey:@"priority"];
  if ((p = dav_comp_prop(c, "CLASS")) && p->value) [r setObject:lower(p->value) forKey:@"classification"];
  start = prop_date(dav_comp_prop(c, "DTSTART"), x->root, &allDay);
  if (start) [r setObject:start forKey:@"start date"];
  if (todo) {
    NSCalendarDate *due = prop_date(dav_comp_prop(c, "DUE"), x->root, &ad2), *done = prop_date(dav_comp_prop(c, "COMPLETED"), x->root, NULL);
    if (due) { [r setObject:due forKey:@"due date"]; [r setObject:[NSNumber numberWithBool:ad2] forKey:@"due date is date only"]; }
    if (done) [r setObject:done forKey:@"completion date"];
  } else {
    if ((p = dav_comp_prop(c, "DTEND"))) end = prop_date(p, x->root, &ad2);
    else if (start && (p = dav_comp_prop(c, "DURATION"))) { BOOL ok; long d = parse_duration(p->value, &ok); if (ok) end = [start dateByAddingYears:0 months:0 days:0 hours:0 minutes:0 seconds:(int)d]; }
    else if (start) end = allDay ? [start dateByAddingYears:0 months:0 days:1 hours:0 minutes:0 seconds:0] : start;
    if (end) [r setObject:end forKey:@"end date"];
    if (allDay) [r setObject:[NSNumber numberWithBool:YES] forKey:@"all day"];
  }
  for (i = 0; i < c->nprops; i++) {                       /* EXDATEs, ORGANIZER, ATTENDEEs */
    const dav_prop *q = &c->props[i];
    if (!q->name) continue;
    if (!strcasecmp(q->name, "EXDATE") && ![pre length]) {
      NSArray *vs = [str(q->value) componentsSeparatedByString:@","]; unsigned j;
      for (j = 0; j < [vs count]; j++) {
        NSCalendarDate *d = ICMapParseDate([[vs objectAtIndex:j] UTF8String], dav_prop_param(q, "TZID"), is(dav_prop_param(q, "VALUE"), "DATE"), x->root, NULL);
        if (d) [ex addObject:d];
      }
    } else if (!strcasecmp(q->name, "ORGANIZER")) {
      NSString *oid = id_for(x, [NSString stringWithFormat:@"%@%@org", pre, sep]); NSMutableDictionary *o = party(q, IC_ORGANIZER);
      [o setObject:[NSArray arrayWithObject:rid] forKey:@"owner"];
      [x->out setObject:o forKey:oid]; [r setObject:[NSArray arrayWithObject:oid] forKey:@"organizer"];
    } else if (!strcasecmp(q->name, "ATTENDEE")) {
      NSMutableDictionary *a = party(q, IC_ATTENDEE); NSString *aid;
      if (![a objectForKey:@"email"]) continue;
      aid = id_for(x, [NSString stringWithFormat:@"%@%@att:%@", pre, sep, [[a objectForKey:@"email"] lowercaseString]]);
      if ([x->out objectForKey:aid]) continue;              /* the same person twice */
      [a setObject:[NSArray arrayWithObject:rid] forKey:@"owner"];
      [x->out setObject:a forKey:aid]; [atts addObject:aid];
    }
  }
  if ([ex count]) [r setObject:ex forKey:@"exception dates"];
  if ([atts count]) [r setObject:atts forKey:@"attendees"];
  if (![pre length] && (p = dav_comp_prop(c, "RRULE"))) {
    NSMutableDictionary *rec = recurrence_from(p->value, start, allDay, x->root);
    if (rec) {
      NSString *recId = id_for(x, @"recur");
      [rec setObject:[NSArray arrayWithObject:rid] forKey:@"owner"];
      [x->out setObject:rec forKey:recId]; [r setObject:[NSArray arrayWithObject:recId] forKey:@"recurrences"];
    }
  }
  for (i = 0; i < c->nkids; i++) {                         /* VALARMs */
    const dav_comp *a = c->kids[i]; const dav_prop *act = dav_comp_prop(a, "ACTION"), *trig = dav_comp_prop(a, "TRIGGER");
    NSString *kind = nil, *ent = nil, *aid; NSMutableDictionary *al; int k;
    if (!is(a->name, "VALARM") || !act || !trig) continue;
    if (is(act->value, "DISPLAY")) { kind = @"dalarm"; ent = IC_DALARM; k = 0; }
    else if (is(act->value, "AUDIO")) { kind = @"aalarm"; ent = IC_AALARM; k = 1; }
    else if (is(act->value, "EMAIL")) { kind = @"malarm"; ent = IC_MALARM; k = 2; }
    else continue;                                          /* PROCEDURE etc.: kept on write, not shown */
    al = [NSMutableDictionary dictionaryWithObject:ent forKey:IC_ENTITY];
    if (is(dav_prop_param(trig, "VALUE"), "DATE-TIME")) { NSCalendarDate *d = prop_date(trig, x->root, NULL); if (!d) continue; [al setObject:d forKey:@"triggerdate"]; }
    else {
      BOOL ok; long d = parse_duration(trig->value, &ok);
      if (!ok) continue;
      if (is(dav_prop_param(trig, "RELATED"), "END") && start && end) d += (long)[end timeIntervalSinceDate:start];
      [al setObject:[NSNumber numberWithLong:d] forKey:@"triggerduration"];
    }
    { const dav_prop *rp = dav_comp_prop(a, "REPEAT"), *dp = dav_comp_prop(a, "DURATION");
      if (rp && rp->value && atoi(rp->value) > 0) {
        BOOL ok; long iv = dp ? parse_duration(dp->value, &ok) : 0;
        [al setObject:[NSNumber numberWithInt:atoi(rp->value)] forKey:@"repeat count"];
        if (iv) [al setObject:[NSNumber numberWithLong:iv] forKey:@"repeat interval"];
      } }
    put_text(al, @"description", a, "DESCRIPTION");
    if (k == 0 && [[al objectForKey:@"description"] isEqualToString:@"Reminder"]) [al removeObjectForKey:@"description"];   /* our filler */
    if (k != 0) put_text(al, @"summary", a, "SUMMARY");
    if (k == 1) { const dav_prop *at = dav_comp_prop(a, "ATTACH"); if (at && at->value && *at->value) [al setObject:str(at->value) forKey:@"sound"]; }
    if (k == 2) {
      NSMutableArray *to = [NSMutableArray array]; int j;
      for (j = 0; j < a->nprops; j++) if (a->props[j].name && !strcasecmp(a->props[j].name, "ATTENDEE")) [to addObject:email_of(a->props[j].value)];
      if ([to count]) [al setObject:to forKey:@"recipients"];
    }
    n[k]++;
    aid = id_for(x, [NSString stringWithFormat:@"%@%@%@%d", pre, sep, kind, n[k]]);
    [al setObject:[NSArray arrayWithObject:rid] forKey:@"owner"];
    [x->out setObject:al forKey:aid]; [rels[k] addObject:aid];
  }
  if ([rels[0] count]) [r setObject:rels[0] forKey:@"display alarms"];
  if ([rels[1] count]) [r setObject:rels[1] forKey:@"audio alarms"];
  if ([rels[2] count]) [r setObject:rels[2] forKey:@"mail alarms"];
  if (mainId) [r setObject:[NSArray arrayWithObject:mainId] forKey:todo ? @"main task" : @"main event"];
  [x->out setObject:r forKey:rid];
  return rid;
}

static BOOL is_item(const dav_comp *c) { return is(c->name, "VEVENT") || is(c->name, "VTODO"); }

NSDictionary *ICMapRecords(const dav_comp *cal, NSString *calendarId, NSString *prefix, NSDictionary *existing) {
  rd_t x; int i; const dav_comp *mainc = NULL; NSString *mainId; NSMutableArray *dets = [NSMutableArray array];
  NSAutoreleasePool *pool; NSDictionary *res;
  if (!cal) return nil;
  for (i = 0; i < cal->nkids; i++) if (is_item(cal->kids[i]) && !dav_comp_prop(cal->kids[i], "RECURRENCE-ID")) { mainc = cal->kids[i]; break; }
  if (!mainc) return nil;                                  /* only overrides (an invitation to one occurrence) */
  pool = [[NSAutoreleasePool alloc] init];
  x.out = [NSMutableDictionary dictionary]; x.roles = existing ? roles_of(existing) : [NSMutableDictionary dictionary];
  x.prefix = prefix; x.calId = calendarId; x.root = cal;
  mainId = read_item(&x, mainc, @"", nil);
  for (i = 0; i < cal->nkids; i++) {
    const dav_comp *c = cal->kids[i]; const dav_prop *rid; NSCalendarDate *od; NSString *did;
    if (!is_item(c) || !(rid = dav_comp_prop(c, "RECURRENCE-ID")) || !(od = prop_date(rid, cal, NULL))) continue;
    did = read_item(&x, c, [@"det:" stringByAppendingString:instant_key(od)], mainId);
    [[x.out objectForKey:did] setObject:od forKey:@"original date"];
    [dets addObject:did];
  }
  if ([dets count]) [[x.out objectForKey:mainId] setObject:dets forKey:is(mainc->name, "VTODO") ? @"detached tasks" : @"detached events"];
  res = [x.out retain];
  [pool release];
  return [res autorelease];
}

NSString *ICMapMainId(NSDictionary *recs) {
  NSEnumerator *en = [recs keyEnumerator]; NSString *rid;
  while ((rid = [en nextObject])) {
    NSDictionary *r = [recs objectForKey:rid]; NSString *e = [r objectForKey:IC_ENTITY];
    if (([e isEqualToString:IC_EVENT] || [e isEqualToString:IC_TASK]) && ![r objectForKey:@"original date"] &&
        ![r objectForKey:@"main event"] && ![r objectForKey:@"main task"]) return rid;
  }
  return nil;
}

NSDictionary *ICMapObjectRecords(NSDictionary *all, NSString *mainId) {
  NSMutableDictionary *o = [NSMutableDictionary dictionary]; NSMutableArray *todo;
  if (!mainId) return o;
  todo = [NSMutableArray arrayWithObject:mainId];
  NSArray *rels = [NSArray arrayWithObjects:@"recurrences", @"display alarms", @"audio alarms", @"mail alarms", @"organizer", @"attendees",
                   @"detached events", @"detached tasks", nil];
  while ([todo count]) {
    NSString *rid = [todo lastObject]; NSDictionary *r; unsigned k, i;
    [[rid retain] autorelease]; [todo removeLastObject];
    if ([o objectForKey:rid] || !(r = [all objectForKey:rid])) continue;
    [o setObject:r forKey:rid];
    for (k = 0; k < [rels count]; k++) { NSArray *l = [r objectForKey:[rels objectAtIndex:k]]; for (i = 0; i < [l count]; i++) [todo addObject:[l objectAtIndex:i]]; }
  }
  return o;
}

/* ---- comparing --------------------------------------------------------------------------- */
static BOOL same_value(NSString *key, id a, id b) {
  if (empty(a) || empty(b)) {
    if ([key isEqualToString:@"all day"] || [key isEqualToString:@"rsvp"] || [key isEqualToString:@"due date is date only"])
      return [a boolValue] == [b boolValue];
    if ([key isEqualToString:@"interval"]) return (empty(a) ? 1 : [a intValue]) == (empty(b) ? 1 : [b intValue]);
    return empty(a) && empty(b);
  }
  if ([a isKindOfClass:[NSDate class]]) return same_instant(a, b);
  if ([a isKindOfClass:[NSArray class]] && [b isKindOfClass:[NSArray class]]) {
    NSMutableSet *sa = [NSMutableSet set], *sb = [NSMutableSet set]; unsigned i;
    if ([a count] != [b count]) return NO;
    if ([key isEqualToString:@"bydaydays"] || [key isEqualToString:@"bydayfreq"]) return [a isEqual:b];   /* paired by position */
    for (i = 0; i < [a count]; i++) { id v = [a objectAtIndex:i]; [sa addObject:[v isKindOfClass:[NSDate class]] ? instant_key(v) : [v description]]; }
    for (i = 0; i < [b count]; i++) { id v = [b objectAtIndex:i]; [sb addObject:[v isKindOfClass:[NSDate class]] ? instant_key(v) : [v description]]; }
    return [sa isEqualToSet:sb];
  }
  if ([a isKindOfClass:[NSURL class]] || [b isKindOfClass:[NSURL class]]) return [[a description] isEqualToString:[b description]];
  if ([a isKindOfClass:[NSString class]] && [b isKindOfClass:[NSString class]] &&
      ([key isEqualToString:@"status"] || [key isEqualToString:@"classification"] || [key isEqualToString:@"role"] || [key isEqualToString:@"email"]))
    return [a caseInsensitiveCompare:b] == NSOrderedSame;
  return [a isEqual:b];
}
BOOL ICMapSameRecord(NSDictionary *a, NSDictionary *b) {
  NSMutableSet *keys = [NSMutableSet setWithArray:[a allKeys]]; NSEnumerator *en; NSString *k;
  [keys addObjectsFromArray:[b allKeys]];
  en = [keys objectEnumerator];
  while ((k = [en nextObject])) if (![k isEqualToString:@"floatingGMTDate"] && ![k isEqualToString:@"floatingOffset"] &&
                                    !same_value(k, [a objectForKey:k], [b objectForKey:k])) return NO;
  return YES;
}

/* ---- writing: records -> components ------------------------------------------------------ */
typedef struct {
  NSDictionary *cur, *old;        /* records now (from iCal) and as the server copy says */
  NSMutableSet *tzids;            /* TZIDs the written lines use */
} wr_t;

static void drop_lines(dav_comp *c, const char *name) {
  int i, j = 0;
  for (i = 0; i < c->nprops; i++) {
    dav_prop *p = &c->props[i];
    if (p->name && !strcasecmp(p->name, name)) {
      int k; free(p->group); free(p->name); free(p->value);
      for (k = 0; k < p->nparams; k++) { free(p->params[k].name); free(p->params[k].value); }
      free(p->params); continue;
    }
    c->props[j++] = *p;
  }
  c->nprops = j;
}
static void add_date_line(wr_t *w, dav_comp *c, const char *name, NSCalendarDate *d, BOOL allDay) {
  NSString *tz, *v = date_value(d, allDay, &tz);
  if (allDay) add_line(c, name, [NSArray arrayWithObjects:@"VALUE", @"DATE", nil], v);
  else if (tz) { add_line(c, name, [NSArray arrayWithObjects:@"TZID", tz, nil], v); [w->tzids addObject:tz]; }
  else add_line(c, name, nil, v);
}
/* the date as the same instant in another date's zone (EXDATE and RECURRENCE-ID follow DTSTART:
 * other apps match them more reliably that way, and no extra VTIMEZONE is needed) */
static NSCalendarDate *in_zone_of(NSCalendarDate *d, NSCalendarDate *like) {
  NSCalendarDate *c = [[d copy] autorelease];
  if ([like timeZone]) [c setTimeZone:[like timeZone]];
  return c;
}
static void set_text(dav_comp *c, const char *name, id v) {
  drop_lines(c, name);
  if (!empty(v)) { char *e = dav_text_escape([[v description] UTF8String]); add_line(c, name, nil, str(e)); free(e); }
}
static NSString *party_line(NSDictionary *a, NSMutableArray *params) {
  id v;
  if (!empty(v = [a objectForKey:@"common name"])) { [params addObject:@"CN"]; [params addObject:[v rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",;:"]].location != NSNotFound ? [NSString stringWithFormat:@"\"%@\"", v] : v]; }
  if ([[a objectForKey:IC_ENTITY] isEqualToString:IC_ATTENDEE]) {
    if (!empty(v = [a objectForKey:@"user type"]) && ![v isEqualToString:@"individual"]) { [params addObject:@"CUTYPE"]; [params addObject:[v uppercaseString]]; }
    if (!empty(v = [a objectForKey:@"role"])) { [params addObject:@"ROLE"]; [params addObject:from_ical(ROLES, v)]; }
    if (!empty(v = [a objectForKey:@"status"])) { [params addObject:@"PARTSTAT"]; [params addObject:from_ical(PARTSTATS, v)]; }
  }
  return [@"mailto:" stringByAppendingString:[a objectForKey:@"email"] ? [a objectForKey:@"email"] : @""];
}
static dav_comp *alarm_comp(wr_t *w, NSDictionary *al) {
  NSString *e = [al objectForKey:IC_ENTITY]; dav_comp *a = new_comp("VALARM"); id v;
  add_line(a, "ACTION", nil, [e isEqualToString:IC_DALARM] ? @"DISPLAY" : [e isEqualToString:IC_AALARM] ? @"AUDIO" : @"EMAIL");
  if (!empty(v = [al objectForKey:@"triggerdate"])) {
    NSCalendarDate *d = [[v copy] autorelease]; [d setTimeZone:gmt()];
    add_line(a, "TRIGGER", [NSArray arrayWithObjects:@"VALUE", @"DATE-TIME", nil], [d descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]);
  } else add_line(a, "TRIGGER", nil, duration_text([[al objectForKey:@"triggerduration"] longValue]));
  if ([[al objectForKey:@"repeat count"] intValue] > 0) {
    add_line(a, "REPEAT", nil, [[al objectForKey:@"repeat count"] description]);
    add_line(a, "DURATION", nil, duration_text([[al objectForKey:@"repeat interval"] longValue]));
  }
  if ([e isEqualToString:IC_AALARM] && !empty(v = [al objectForKey:@"sound"])) add_line(a, "ATTACH", [NSArray arrayWithObjects:@"VALUE", @"URI", nil], v);
  set_text(a, "DESCRIPTION", [al objectForKey:@"description"]);
  if ([e isEqualToString:IC_DALARM] && empty([al objectForKey:@"description"])) add_line(a, "DESCRIPTION", nil, @"Reminder");  /* required */
  if (![e isEqualToString:IC_DALARM]) set_text(a, "SUMMARY", [al objectForKey:@"summary"]);
  if ([e isEqualToString:IC_MALARM]) {
    NSArray *to = [al objectForKey:@"recipients"]; unsigned i;
    if (empty([al objectForKey:@"summary"])) add_line(a, "SUMMARY", nil, @"Reminder");
    for (i = 0; i < [to count]; i++) add_line(a, "ATTENDEE", nil, [@"mailto:" stringByAppendingString:email_of([[to objectAtIndex:i] UTF8String])]);
  }
  (void)w;
  return a;
}

/* the VALARMs of base component b that map to records, in record-role order */
static NSArray *alarm_roles(NSString *pre) {
  (void)pre; return [NSArray arrayWithObjects:@"dalarm", @"aalarm", @"malarm", nil];
}

/* Write one item: start from the base component (or nothing) and change what differs. */
static dav_comp *write_item(wr_t *w, NSString *rid, const dav_comp *b, NSString *mainRid, NSDictionary *mainRec) {
  NSDictionary *r = [w->cur objectForKey:rid], *o = b ? [w->old objectForKey:rid] : nil;
  BOOL todo = [[r objectForKey:IC_ENTITY] isEqualToString:IC_TASK], allDay = [[r objectForKey:@"all day"] boolValue], changed = NO;
  dav_comp *c; int i; id v; unsigned k;
  static const char *texts[][2] = { { "summary", "SUMMARY" }, { "description", "DESCRIPTION" }, { "location", "LOCATION" }, { NULL, NULL } };
  if (b) { c = new_comp(b->name); for (i = 0; i < b->nprops; i++) copy_line(c, &b->props[i]); }
  else {
    NSCalendarDate *now = [NSCalendarDate calendarDate]; [now setTimeZone:gmt()];
    c = new_comp(todo ? "VTODO" : "VEVENT");
    add_line(c, "UID", nil, @"");                         /* filled in by the caller's uid */
    add_line(c, "DTSTAMP", nil, [now descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]);
    o = [NSDictionary dictionary];
  }
  for (i = 0; texts[i][0]; i++) {
    NSString *key = str(texts[i][0]);
    if (todo && [key isEqualToString:@"location"]) continue;
    if (!same_value(key, [r objectForKey:key], [o objectForKey:key])) { set_text(c, texts[i][1], [r objectForKey:key]); [g_changes addObject:str(texts[i][1])]; changed = YES; }
  }
  if (!same_value(@"url", [r objectForKey:@"url"], [o objectForKey:@"url"])) {
    drop_lines(c, "URL"); if (!empty(v = [r objectForKey:@"url"])) add_line(c, "URL", nil, [v description]);
    [g_changes addObject:@"URL"]; changed = YES;
  }
  if (!same_value(@"status", [r objectForKey:@"status"], [o objectForKey:@"status"])) {
    drop_lines(c, "STATUS"); if (!empty(v = [r objectForKey:@"status"])) add_line(c, "STATUS", nil, [v uppercaseString]);
    [g_changes addObject:@"STATUS"]; changed = YES;
  }
  if (!same_value(@"classification", [r objectForKey:@"classification"], [o objectForKey:@"classification"])) {
    drop_lines(c, "CLASS"); if (!empty(v = [r objectForKey:@"classification"])) add_line(c, "CLASS", nil, [v uppercaseString]);
    [g_changes addObject:@"CLASS"]; changed = YES;
  }
  if (!same_value(@"priority", [r objectForKey:@"priority"], [o objectForKey:@"priority"])) {
    drop_lines(c, "PRIORITY"); if (!empty(v = [r objectForKey:@"priority"])) add_line(c, "PRIORITY", nil, [v description]);
    [g_changes addObject:@"PRIORITY"]; changed = YES;
  }
  /* dates: DTSTART (+ all day), DTEND/DURATION, DUE, COMPLETED */
  { BOOL sameStart = same_value(@"start date", [r objectForKey:@"start date"], [o objectForKey:@"start date"]) &&
                     same_value(@"all day", [r objectForKey:@"all day"], [o objectForKey:@"all day"]);
    if (!sameStart) {
      drop_lines(c, "DTSTART");
      if (!empty(v = [r objectForKey:@"start date"])) add_date_line(w, c, "DTSTART", v, allDay);
      [g_changes addObject:@"DTSTART"]; changed = YES;
    }
    if (!todo && (!sameStart || !same_value(@"end date", [r objectForKey:@"end date"], [o objectForKey:@"end date"]))) {
      NSCalendarDate *s = [r objectForKey:@"start date"], *e = [r objectForKey:@"end date"];
      const dav_prop *dur = b ? dav_comp_prop(b, "DURATION") : NULL;
      drop_lines(c, "DTEND"); drop_lines(c, "DURATION");
      if (!empty(e) && !empty(s)) {
        if (dur && !allDay) add_line(c, "DURATION", nil, duration_text((long)[e timeIntervalSinceDate:s]));   /* keep the server's style */
        else add_date_line(w, c, "DTEND", e, allDay);
      }
      [g_changes addObject:@"DTEND"]; changed = YES;
    }
  }
  if (todo) {
    if (!same_value(@"due date", [r objectForKey:@"due date"], [o objectForKey:@"due date"]) ||
        !same_value(@"due date is date only", [r objectForKey:@"due date is date only"], [o objectForKey:@"due date is date only"])) {
      drop_lines(c, "DUE"); if (!empty(v = [r objectForKey:@"due date"])) add_date_line(w, c, "DUE", v, [[r objectForKey:@"due date is date only"] boolValue]);
      [g_changes addObject:@"DUE"]; changed = YES;
    }
    if (!same_value(@"completion date", [r objectForKey:@"completion date"], [o objectForKey:@"completion date"])) {
      drop_lines(c, "COMPLETED");
      if (!empty(v = [r objectForKey:@"completion date"])) { NSCalendarDate *d = [[v copy] autorelease]; [d setTimeZone:gmt()]; add_line(c, "COMPLETED", nil, [d descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]); }
      [g_changes addObject:@"COMPLETED"]; changed = YES;
    }
  }
  /* RECURRENCE-ID of a detached item */
  if ([r objectForKey:@"original date"] && !b) {
    BOOL mainAllDay = [[mainRec objectForKey:@"all day"] boolValue];
    add_date_line(w, c, "RECURRENCE-ID", in_zone_of([r objectForKey:@"original date"], [mainRec objectForKey:@"start date"]), mainAllDay);
  }
  /* EXDATE and RRULE (main item only) */
  if (!mainRid) {
    if (!same_value(@"exception dates", [r objectForKey:@"exception dates"], [o objectForKey:@"exception dates"])) {
      NSArray *ex = [r objectForKey:@"exception dates"]; unsigned j;
      drop_lines(c, "EXDATE");
      for (j = 0; j < [ex count]; j++) add_date_line(w, c, "EXDATE", in_zone_of([ex objectAtIndex:j], [r objectForKey:@"start date"]), allDay);
      [g_changes addObject:@"EXDATE"]; changed = YES;
    }
    { NSDictionary *rc = [w->cur objectForKey:first([r objectForKey:@"recurrences"])], *ro = [w->old objectForKey:first([o objectForKey:@"recurrences"])];
      BOOL sameRule = (!rc && !ro) || (rc && ro && ICMapSameRecord(rc, ro));
      if (!sameRule || (b && !rc && !ro && dav_comp_prop(b, "RRULE") && first([o objectForKey:@"recurrences"]))) {
        drop_lines(c, "RRULE");
        if (rc) add_line(c, "RRULE", nil, rrule_text(rc, allDay));
        [g_changes addObject:@"RRULE"]; changed = YES;
      } }
  }
  /* ORGANIZER and ATTENDEEs: kept line by line while the person's record is unchanged */
  { NSDictionary *orc = [w->cur objectForKey:first([r objectForKey:@"organizer"])], *oro = [w->old objectForKey:first([o objectForKey:@"organizer"])];
    if (!((!orc && !oro) || (orc && oro && ICMapSameRecord(orc, oro)))) {
      drop_lines(c, "ORGANIZER");
      if (orc) { NSMutableArray *pa = [NSMutableArray array]; NSString *val = party_line(orc, pa); add_line(c, "ORGANIZER", pa, val); }
      [g_changes addObject:@"ORGANIZER"]; changed = YES;
    } }
  { NSArray *ca = [r objectForKey:@"attendees"], *oa = [o objectForKey:@"attendees"]; NSMutableDictionary *oldBy = [NSMutableDictionary dictionary], *curBy = [NSMutableDictionary dictionary];
    BOOL attChanged = NO; unsigned j;
    for (j = 0; j < [oa count]; j++) { NSDictionary *x = [w->old objectForKey:[oa objectAtIndex:j]]; if (x) [oldBy setObject:x forKey:[[x objectForKey:@"email"] lowercaseString]]; }
    for (j = 0; j < [ca count]; j++) { NSDictionary *x = [w->cur objectForKey:[ca objectAtIndex:j]]; if (x && [x objectForKey:@"email"]) [curBy setObject:x forKey:[[x objectForKey:@"email"] lowercaseString]]; }
    if ([oldBy count] != [curBy count]) attChanged = YES;
    { NSEnumerator *en = [curBy keyEnumerator]; NSString *em;
      while ((em = [en nextObject])) if (![oldBy objectForKey:em] || !ICMapSameRecord([curBy objectForKey:em], [oldBy objectForKey:em])) attChanged = YES; }
    if (attChanged) {                                      /* keep unchanged people's lines, rewrite the rest */
      int n2 = 0; dav_comp tmp; memset(&tmp, 0, sizeof tmp);
      for (i = 0; i < c->nprops; i++) {
        const dav_prop *p = &c->props[i]; NSString *em;
        if (!p->name || strcasecmp(p->name, "ATTENDEE")) continue;
        em = [email_of(p->value) lowercaseString];
        if ([curBy objectForKey:em] && [oldBy objectForKey:em] && ICMapSameRecord([curBy objectForKey:em], [oldBy objectForKey:em])) { copy_line(&tmp, p); [curBy removeObjectForKey:em]; }
      }
      drop_lines(c, "ATTENDEE");
      for (i = 0; i < tmp.nprops; i++) copy_line(c, &tmp.props[i]);
      { NSEnumerator *en = [curBy objectEnumerator]; NSDictionary *a;
        while ((a = [en nextObject])) {
          NSMutableArray *pa = [NSMutableArray array]; NSString *val = party_line(a, pa); const dav_prop *bl = NULL; int q;
          for (q = 0; b && q < b->nprops && !bl; q++)           /* the person's old line: keep its other parameters */
            if (b->props[q].name && !strcasecmp(b->props[q].name, "ATTENDEE") && [[email_of(b->props[q].value) lowercaseString] isEqualToString:[[a objectForKey:@"email"] lowercaseString]]) bl = &b->props[q];
          if (bl) for (q = 0; q < bl->nparams; q++) {
            const char *pn = bl->params[q].name;
            if (is(pn, "CN") || is(pn, "CUTYPE") || is(pn, "ROLE") || is(pn, "PARTSTAT")) continue;
            [pa addObject:str(pn)]; [pa addObject:bl->params[q].value ? str(bl->params[q].value) : @""];
          }
          add_line(c, "ATTENDEE", pa, val); n2++;
        } }
      for (i = 0; i < tmp.nprops; i++) { free(tmp.props[i].name); free(tmp.props[i].value); free(tmp.props[i].group);
        { int q; for (q = 0; q < tmp.props[i].nparams; q++) { free(tmp.props[i].params[q].name); free(tmp.props[i].params[q].value); } free(tmp.props[i].params); } }
      free(tmp.props);
      [g_changes addObject:@"ATTENDEE"]; changed = YES; (void)n2;
    } }
  /* VALARMs: base alarms kept while their record is unchanged; others written anew */
  { NSArray *kinds = alarm_roles(nil); NSMutableSet *keptKids = [NSMutableSet set]; NSMutableArray *newKids = [NSMutableArray array];
    BOOL alarmsChanged = NO;
    for (k = 0; k < [kinds count]; k++) {
      NSString *kind = [kinds objectAtIndex:k], *rel = alarm_rel(kind); NSArray *cl = [r objectForKey:rel], *ol = [o objectForKey:rel];
      const char *act = [kind isEqualToString:@"dalarm"] ? "DISPLAY" : [kind isEqualToString:@"aalarm"] ? "AUDIO" : "EMAIL";
      int nb = 0; unsigned j;
      /* base VALARMs of this kind, in order: the n-th maps to the n-th old record */
      for (i = 0; b && i < b->nkids; i++) {
        const dav_comp *a = b->kids[i]; const dav_prop *ap = dav_comp_prop(a, "ACTION");
        if (!is(a->name, "VALARM") || !ap || !is(ap->value, act) || !dav_comp_prop(a, "TRIGGER")) continue;
        if (nb < (int)[ol count]) {
          NSString *oid = [ol objectAtIndex:nb]; NSDictionary *orec = [w->old objectForKey:oid], *crec = nil; unsigned q;
          for (q = 0; q < [cl count]; q++) if ([[cl objectAtIndex:q] isEqualToString:oid]) crec = [w->cur objectForKey:oid];
          if (crec && ICMapSameRecord(crec, orec)) [keptKids addObject:[NSValue valueWithPointer:a]];
          else alarmsChanged = YES;
        }
        nb++;
      }
      for (j = 0; j < [cl count]; j++) {                  /* current alarms with no unchanged base twin */
        NSString *cid = [cl objectAtIndex:j]; unsigned q; BOOL had = NO;
        for (q = 0; q < [ol count]; q++) if ([[ol objectAtIndex:q] isEqualToString:cid] && ICMapSameRecord([w->cur objectForKey:cid], [w->old objectForKey:cid])) had = YES;
        if (!had && [w->cur objectForKey:cid]) { [newKids addObject:[w->cur objectForKey:cid]]; alarmsChanged = YES; }
      }
    }
    for (i = 0; b && i < b->nkids; i++) {                  /* keep: unchanged alarms, alarms we don't map, other kids */
      const dav_comp *a = b->kids[i]; const dav_prop *ap = dav_comp_prop(a, "ACTION");
      BOOL mapped = is(a->name, "VALARM") && ap && dav_comp_prop(a, "TRIGGER") && (is(ap->value, "DISPLAY") || is(ap->value, "AUDIO") || is(ap->value, "EMAIL"));
      if (!mapped || [keptKids containsObject:[NSValue valueWithPointer:a]]) add_kid(c, copy_comp(a));
    }
    for (k = 0; k < [newKids count]; k++) add_kid(c, alarm_comp(w, [newKids objectAtIndex:k]));
    if (alarmsChanged) { [g_changes addObject:@"VALARM"]; changed = YES; }
  }
  if (changed && b) {                                       /* stamps */
    NSCalendarDate *now = [NSCalendarDate calendarDate]; [now setTimeZone:gmt()];
    if (dav_comp_prop(c, "LAST-MODIFIED")) { drop_lines(c, "LAST-MODIFIED"); add_line(c, "LAST-MODIFIED", nil, [now descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]); }
    drop_lines(c, "DTSTAMP"); add_line(c, "DTSTAMP", nil, [now descriptionWithCalendarFormat:@"%Y%m%dT%H%M%SZ"]);
    if (dav_comp_prop(c, "SEQUENCE") && ([g_changes containsObject:@"DTSTART"] || [g_changes containsObject:@"DTEND"] || [g_changes containsObject:@"RRULE"])) {
      const dav_prop *sq = dav_comp_prop(c, "SEQUENCE"); int n = atoi(sq->value ? sq->value : "0") + 1;
      drop_lines(c, "SEQUENCE"); add_line(c, "SEQUENCE", nil, [NSString stringWithFormat:@"%d", n]);
    }
  }
  return c;
}

static void comp_free_shallow(dav_comp *c) { dav_comp_free(c); }

char *ICMapWrite(NSDictionary *records, const dav_comp *base, const char *uid, size_t *len) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSString *mainId = ICMapMainId(records), *calId; wr_t w; dav_comp *out; char *res = NULL; int i;
  NSDictionary *mainRec; NSArray *dets; const dav_comp *bmain = NULL; NSMutableSet *haveTz = [NSMutableSet set];
  if (!g_changes) g_changes = [[NSMutableSet alloc] init];
  [g_changes removeAllObjects];
  if (!mainId) { [pool release]; return NULL; }
  mainRec = [records objectForKey:mainId]; calId = first([mainRec objectForKey:@"calendar"]);
  w.cur = records; w.tzids = [NSMutableSet set];
  w.old = base ? ICMapRecords(base, calId ? calId : @"", @"base", records) : [NSDictionary dictionary];
  if (base && !ICMapMainId(w.old)) base = NULL;            /* nothing usable in it */
  if (!base) w.old = [NSDictionary dictionary];

  out = new_comp("VCALENDAR");
  if (base) {
    for (i = 0; i < base->nprops; i++) copy_line(out, &base->props[i]);
    for (i = 0; i < base->nkids; i++) {
      const dav_comp *k = base->kids[i];
      if (is(k->name, "VTIMEZONE")) { const dav_prop *t = dav_comp_prop(k, "TZID"); if (t && t->value) [haveTz addObject:str(t->value)]; add_kid(out, copy_comp(k)); }
      else if (!is_item(k)) add_kid(out, copy_comp(k));
      else if (!dav_comp_prop(k, "RECURRENCE-ID") && !bmain) bmain = k;
    }
  } else {
    add_line(out, "VERSION", nil, @"2.0");
    add_line(out, "PRODID", nil, @"-//PPC//davbridge//EN");
  }
  /* the main item */
  { dav_comp *m = write_item(&w, mainId, bmain, nil, mainRec);
    if (!bmain) { for (i = 0; i < m->nprops; i++) if (m->props[i].name && !strcasecmp(m->props[i].name, "UID")) { free(m->props[i].value); m->props[i].value = strdup(uid ? uid : ""); } }
    add_kid(out, m); }
  /* detached items: base overrides kept/changed by original date; new ones added; gone ones dropped */
  dets = [mainRec objectForKey:[[mainRec objectForKey:IC_ENTITY] isEqualToString:IC_TASK] ? @"detached tasks" : @"detached events"];
  { NSMutableDictionary *byInstant = [NSMutableDictionary dictionary]; unsigned j;
    for (j = 0; j < [dets count]; j++) { NSDictionary *d = [records objectForKey:[dets objectAtIndex:j]]; if ([d objectForKey:@"original date"]) [byInstant setObject:[dets objectAtIndex:j] forKey:instant_key([d objectForKey:@"original date"])]; }
    for (i = 0; base && i < base->nkids; i++) {
      const dav_comp *k = base->kids[i]; const dav_prop *rp; NSCalendarDate *od; NSString *did;
      if (!is_item(k) || !(rp = dav_comp_prop(k, "RECURRENCE-ID"))) continue;
      od = prop_date(rp, base, NULL);
      did = od ? [byInstant objectForKey:instant_key(od)] : nil;
      if (!did) { if (od && ICMapMainId(w.old)) [g_changes addObject:@"RECURRENCE-ID"]; continue; }    /* the change to that occurrence is gone */
      add_kid(out, write_item(&w, did, k, mainId, mainRec));
      [byInstant removeObjectForKey:instant_key(od)];
    }
    { NSEnumerator *en = [byInstant objectEnumerator]; NSString *did;
      while ((did = [en nextObject])) {
        NSSet *before = [[g_changes copy] autorelease];      /* a new item: "RECURRENCE-ID", not each field */
        dav_comp *d = write_item(&w, did, NULL, mainId, mainRec);
        [g_changes setSet:before];
        for (i = 0; i < d->nprops; i++) if (d->props[i].name && !strcasecmp(d->props[i].name, "UID")) { free(d->props[i].value); d->props[i].value = strdup(uid ? uid : ""); }
        add_kid(out, d); [g_changes addObject:@"RECURRENCE-ID"];
      } }
  }
  /* time zones the new lines name but the object doesn't define */
  { NSEnumerator *en = [w.tzids objectEnumerator]; NSString *tz;
    while ((tz = [en nextObject])) if (![haveTz containsObject:tz]) {
      NSTimeZone *z = [NSTimeZone timeZoneWithName:tz];
      if (z) {                                             /* VTIMEZONEs go before the items */
        dav_comp *vt = make_vtimezone(z); int at = 0;
        while (at < out->nkids && !is_item(out->kids[at])) at++;
        out->kids = realloc(out->kids, sizeof *out->kids * (size_t)(out->nkids + 1));
        memmove(out->kids + at + 1, out->kids + at, sizeof *out->kids * (size_t)(out->nkids - at));
        out->kids[at] = vt; out->nkids++;
        if (base) [g_changes addObject:@"VTIMEZONE"];
      }
    } }
  res = dav_card_write(out, len);
  comp_free_shallow(out);
  [pool release];
  return res;
}

NSArray *ICMapLastChanges(void) {
  return g_changes ? [[g_changes allObjects] sortedArrayUsingSelector:@selector(compare:)] : [NSArray array];
}
