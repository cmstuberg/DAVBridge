/* unit tests for the iCalendar / vCard code; #included by unit.c */

/* the hard cases: time zone, weekly repeat with an exception and a moved occurrence, alarm,
 * all-day, Apple structured location (quoted params with ':' and ','), long UTF-8 text */
static const char HARD_ICS[] =
  "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Apple Inc.//iCal 3.0//EN\r\nCALSCALE:GREGORIAN\r\n"
  "BEGIN:VTIMEZONE\r\nTZID:America/Denver\r\n"
  "BEGIN:DAYLIGHT\r\nTZOFFSETFROM:-0700\r\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU\r\nDTSTART:20070311T020000\r\nTZNAME:MDT\r\nTZOFFSETTO:-0600\r\nEND:DAYLIGHT\r\n"
  "BEGIN:STANDARD\r\nTZOFFSETFROM:-0600\r\nRRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU\r\nDTSTART:20071104T020000\r\nTZNAME:MST\r\nTZOFFSETTO:-0700\r\nEND:STANDARD\r\n"
  "END:VTIMEZONE\r\n"
  "BEGIN:VEVENT\r\nUID:hard-1@ppc\r\nDTSTAMP:20261130T200000Z\r\nDTSTART;TZID=America/Denver:20261201T090000\r\n"
  "DTEND;TZID=America/Denver:20261201T100000\r\nRRULE:FREQ=WEEKLY;COUNT=10;BYDAY=TU\r\nEXDATE;TZID=America/Denver:20261215T090000\r\n"
  "SUMMARY:Standup\\, weekly\r\n"
  "DESCRIPTION:Caf\xC3\xA9 notes \xE2\x80\x94 line one\\nline two\\; with a semicolon and a long tail to force folding across multibyte characters \xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9\xC3\xA9 \xF0\x9F\x8E\x82\xF0\x9F\x8E\x82\xF0\x9F\x8E\x82 end\r\n"
  "X-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-ADDRESS=\"1 Main St, Denver: CO\";X-TITLE=Office:geo:39.7,-104.9\r\n"
  "BEGIN:VALARM\r\nACTION:DISPLAY\r\nDESCRIPTION:Reminder\r\nTRIGGER:-PT15M\r\nEND:VALARM\r\n"
  "END:VEVENT\r\n"
  "BEGIN:VEVENT\r\nUID:hard-1@ppc\r\nRECURRENCE-ID;TZID=America/Denver:20261208T090000\r\nDTSTAMP:20261130T200000Z\r\n"
  "DTSTART;TZID=America/Denver:20261208T110000\r\nDTEND;TZID=America/Denver:20261208T120000\r\nSUMMARY:Standup (moved)\r\nEND:VEVENT\r\n"
  "BEGIN:VEVENT\r\nUID:hard-2@ppc\r\nDTSTAMP:20261130T200000Z\r\nDTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261226\r\nSUMMARY:Holiday\r\nTRANSP:TRANSPARENT\r\nEND:VEVENT\r\n"
  "END:VCALENDAR\r\n";

static const char PHOTO_VCF_HEAD[] =
  "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//Apple Inc.//Address Book 4.1//EN\r\nN:Green;Leon;;;\r\nFN:Leon Green\r\n"
  "ORG:Example\\, Inc.;R&D\r\nitem1.EMAIL;type=INTERNET;type=pref:leon@example.org\r\nitem1.X-ABLabel:_$!<Other>!$_\r\n"
  "ADR;type=HOME:;;1 Main St;Denver;CO;80202;USA\r\nNOTE:Met at the caf\xC3\xA9\\nSecond line\r\nUID:card-1@ppc\r\nREV:2026-11-30T20:00:00Z\r\n"
  "PHOTO;ENCODING=b;TYPE=JPEG:";
static const char GROUP_VCF[] =
  "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Family\r\nFN:Family\r\nX-ADDRESSBOOKSERVER-KIND:group\r\n"
  "X-ADDRESSBOOKSERVER-MEMBER:urn:uuid:card-1@ppc\r\nX-ADDRESSBOOKSERVER-MEMBER:urn:uuid:card-2@ppc\r\nUID:group-1@ppc\r\nEND:VCARD\r\n";
static const char V21_QP[] =
  "BEGIN:VCARD\nVERSION:2.1\nN:Old;Card\nNOTE;ENCODING=QUOTED-PRINTABLE:first=0D=0A=\nsecond\nTEL;HOME;VOICE:555-0100\nEND:VCARD\n";

static int lines_ok(const char *s, size_t n) {
  /* every physical line <= 75 octets, ends CRLF, and no continuation starts mid-character */
  const char *p = s, *e = s + n;
  while (p < e) {
    const char *nl = strstr(p, "\r\n");
    if (!nl || nl - p > 75) return 0;
    if (p > s && *p == ' ' && ((unsigned char)p[1] & 0xC0) == 0x80) return 0;
    p = nl + 2;
  }
  return 1;
}

static void test_card(void) {
  dav_comp *c, *c2, *ev; const dav_prop *p; char *out, *out2, *t; size_t n, n2; dav_err e; int i;

  /* the hard iCalendar object */
  c = dav_card_parse(HARD_ICS, sizeof HARD_ICS - 1, &e);
  CHECK(c != NULL);
  if (c) {
    CHECKS(c->name, "VCALENDAR");
    CHECK(c->nkids == 4);
    CHECKS(dav_object_uid(c), "hard-1@ppc");
    ev = dav_comp_kid(c, "VEVENT", 0);
    CHECK(ev && dav_comp_kid(ev, "VALARM", 0));
    p = dav_comp_prop(ev, "dtstart"); CHECK(p && !strcmp(dav_prop_param(p, "TZID"), "America/Denver") && !strcmp(p->value, "20261201T090000"));
    p = dav_comp_prop(ev, "X-APPLE-STRUCTURED-LOCATION");
    CHECK(p && p->nparams == 3); CHECKS(p ? p->value : "", "geo:39.7,-104.9");
    CHECKS(p ? dav_prop_param(p, "X-ADDRESS") : "", "\"1 Main St, Denver: CO\"");
    t = dav_text_unescape(dav_comp_prop(ev, "SUMMARY")->value); CHECKS(t, "Standup, weekly"); free(t);
    CHECK(dav_comp_prop(dav_comp_kid(c, "VEVENT", 1), "RECURRENCE-ID") != NULL);
    p = dav_comp_prop(dav_comp_kid(c, "VEVENT", 2), "DTSTART"); CHECKS(p ? dav_prop_param(p, "VALUE") : "", "DATE");
    out = dav_card_write(c, &n);
    CHECK(out && lines_ok(out, n));
    CHECK(dav_card_same(HARD_ICS, sizeof HARD_ICS - 1, out, n) == 1);
    c2 = dav_card_parse(out, n, &e); out2 = dav_card_write(c2, &n2);
    CHECK(out2 && n == n2 && !memcmp(out, out2, n));               /* write is stable */
    t = dav_text_unescape(dav_comp_prop(dav_comp_kid(c2, "VEVENT", 0), "DESCRIPTION")->value);
    CHECK(strstr(t, "line one\nline two; with") && strstr(t, "\xF0\x9F\x8E\x82\xF0\x9F\x8E\x82\xF0\x9F\x8E\x82 end"));   /* UTF-8 survived folding */
    free(t); free(out); free(out2); dav_comp_free(c2); dav_comp_free(c);
  }

  /* the same object with LF line ends, tab folding, lower-case names and different stamps */
  { dbuf b = {0, 0, 0, 0}; const char *s;
    for (s = HARD_ICS; *s; s++) {
      if (*s == '\r') continue;
      if (!strncmp(s, "SUMMARY:Holiday", 15)) { db_puts(&b, "summary:Holi\n\tday"); s += 14; continue; }
      if (!strncmp(s, "DTSTAMP:20261130T200000Z", 24)) { db_puts(&b, "DTSTAMP:20270101T000000Z"); s += 23; continue; }
      db_put(&b, s, 1);
    }
    CHECK(dav_card_same(HARD_ICS, sizeof HARD_ICS - 1, b.p, b.n) == 1);
    /* a real change is a change */
    { char *x = strstr(b.p, "COUNT=10"); if (x) x[6] = '2'; }
    CHECK(dav_card_same(HARD_ICS, sizeof HARD_ICS - 1, b.p, b.n) == 0);
    db_free(&b); }

  /* vCard with a large photo, grouped fields, escapes */
  { dbuf b = {0, 0, 0, 0};
    db_puts(&b, PHOTO_VCF_HEAD);
    for (i = 0; i < 4000; i++) db_put(&b, &"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"[i % 64], 1);
    db_puts(&b, "==\r\nEND:VCARD\r\n");
    c = dav_card_parse(b.p, b.n, &e);
    CHECK(c != NULL);
    if (c) {
      CHECKS(dav_object_uid(c), "card-1@ppc");
      p = dav_comp_prop(c, "PHOTO"); CHECK(p && strlen(p->value) == 4002);
      p = dav_comp_prop(c, "EMAIL"); CHECK(p && p->group && !strcmp(p->group, "item1") && p->nparams == 2);
      out = dav_card_write(c, &n);
      CHECK(out && lines_ok(out, n) && dav_card_same(b.p, b.n, out, n) == 1);
      c2 = dav_card_parse(out, n, &e);
      p = dav_comp_prop(c2, "PHOTO"); CHECK(p && !strcmp(p->value, dav_comp_prop(c, "PHOTO")->value));
      free(out); dav_comp_free(c2); dav_comp_free(c);
    }
    db_free(&b); }

  /* Apple-style group card */
  c = dav_card_parse(GROUP_VCF, sizeof GROUP_VCF - 1, &e);
  CHECK(c && c->nprops == 7);
  if (c) { out = dav_card_write(c, &n); CHECK(out && n == sizeof GROUP_VCF - 1 && !memcmp(out, GROUP_VCF, n)); free(out); dav_comp_free(c); }

  /* vCard 2.1: LF only, bare parameters, quoted-printable soft break */
  c = dav_card_parse(V21_QP, sizeof V21_QP - 1, &e);
  CHECK(c != NULL);
  if (c) {
    p = dav_comp_prop(c, "NOTE"); CHECKS(p ? p->value : "", "first=0D=0Asecond");
    p = dav_comp_prop(c, "TEL"); CHECK(p && p->nparams == 2 && dav_prop_param(p, "HOME") && !strcmp(dav_prop_param(p, "HOME"), ""));
    out = dav_card_write(c, &n); CHECK(out && strstr(out, "TEL;HOME;VOICE:555-0100\r\n")); free(out);
    dav_comp_free(c);
  }

  /* broken input */
  { const char *b1 = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\nEND:VCALENDAR\r\n";
    const char *b2 = "BEGIN:VCARD\r\nFN:x\r\n";
    const char *b3 = "FN:x\r\nEND:VCARD\r\n";
    CHECK(dav_card_parse(b1, strlen(b1), &e) == NULL && e.code == DAV_EPARSE);
    CHECK(dav_card_parse(b2, strlen(b2), &e) == NULL && e.code == DAV_EPARSE);
    CHECK(dav_card_parse(b3, strlen(b3), &e) == NULL && e.code == DAV_EPARSE);
    CHECK(dav_card_same(b1, strlen(b1), b1, strlen(b1)) == -1); }
  { /* a line we can't read is kept as it was */
    const char *s = "BEGIN:VCARD\r\nVERSION:3.0\r\nthis line has no colon\r\nEND:VCARD\r\n";
    c = dav_card_parse(s, strlen(s), &e);
    CHECK(c && c->nprops == 2 && c->props[1].name == NULL);
    if (c) { out = dav_card_write(c, &n); CHECK(out && !strcmp(out, s)); free(out); dav_comp_free(c); } }

  /* TEXT escaping round trip */
  { const char *raw = "a, b; c\\d\nnext"; char *esc = dav_text_escape(raw), *back = dav_text_unescape(esc);
    CHECKS(esc, "a\\, b\\; c\\\\d\\nnext"); CHECKS(back, raw); free(esc); free(back); }
}
