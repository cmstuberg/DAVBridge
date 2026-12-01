/* ICMap: one CalDAV object <-> the Sync Services records iCal uses (board e55, slice 5).
 * 10.4+, ObjC 1, Foundation only.
 *
 * A CalDAV object is a VCALENDAR holding one event (VEVENT) or to-do (VTODO) with one UID: the
 * main component, plus one component per changed occurrence (RECURRENCE-ID), plus the VTIMEZONEs
 * they use. iCal (2 on 10.4, 3 on 10.5) sees the same thing through Sync Services as a small
 * graph of records (schema com.apple.calendars):
 *
 *   Event / Task           the main component; "calendar" -> the Calendar record
 *     Recurrence           its RRULE (one at most)
 *     DisplayAlarm, AudioAlarm, MailAlarm     its VALARMs
 *     Organizer, Attendee  ORGANIZER / ATTENDEE lines
 *     detached events      one Event per RECURRENCE-ID component ("main event" -> the main one,
 *                          "original date" = the occurrence it replaces), with its own sub-records
 *
 * Reading (server -> iCal): ICMapRecords() builds that graph. Record ids are stable: a record
 * that already exists for the object (passed in `existing`) keeps its id when it plays the same
 * part (the main event, its recurrence, the n-th alarm of a kind, the attendee with that email,
 * the detached event for that occurrence); new ones get `prefix` + a role suffix.
 *
 * Writing (iCal -> server) is lossless, like ABMap: ICMapWrite() starts from the server's copy
 * and keeps every line whose meaning iCal didn't change (same text, same parameters, same
 * folding); only changed fields are written anew, and everything iCal has no field for
 * (X- properties, CATEGORIES, SEQUENCE, VTIMEZONEs, ATTACH, ...) is kept. A new object is
 * written from scratch, with VTIMEZONEs made from the Mac's time zone rules. */
#import <Foundation/Foundation.h>
#include "ppcdav.h"

#define IC_CALENDAR  @"com.apple.calendars.Calendar"
#define IC_EVENT     @"com.apple.calendars.Event"
#define IC_TASK      @"com.apple.calendars.Task"
#define IC_RECUR     @"com.apple.calendars.Recurrence"
#define IC_DALARM    @"com.apple.calendars.DisplayAlarm"
#define IC_AALARM    @"com.apple.calendars.AudioAlarm"
#define IC_MALARM    @"com.apple.calendars.MailAlarm"
#define IC_ORGANIZER @"com.apple.calendars.Organizer"
#define IC_ATTENDEE  @"com.apple.calendars.Attendee"
#define IC_ENTITY    @"com.apple.syncservices.RecordEntityName"

/* Every entity the bridge syncs, in an order where owners come before what they own. */
NSArray *ICMapEntities(void);

/* The records for one server object, id -> record (each with IC_ENTITY set). NULL `existing`
 * = none yet. Returns nil if the object has no event or to-do in it. */
NSDictionary *ICMapRecords(const dav_comp *vcalendar, NSString *calendarId, NSString *prefix, NSDictionary *existing);

/* The id of the main record (Event or Task) among an object's records, or nil. */
NSString *ICMapMainId(NSDictionary *records);

/* All records belonging to the object whose main record is mainId, from a larger set (the
 * main record, its detached events, and everything they own). */
NSDictionary *ICMapObjectRecords(NSDictionary *all, NSString *mainId);

/* The object as iCalendar text (malloc'd, *len set), from its records; `base` = the server's
 * copy (NULL for a new object), uid = its UID. NULL if there is no main record. */
char *ICMapWrite(NSDictionary *records, const dav_comp *base, const char *uid, size_t *len);

/* The names of the things the last ICMapWrite changed against its base (SUMMARY, DTSTART,
 * RRULE, VALARM, ...): empty = the base came out unchanged. For the log: names only. */
NSArray *ICMapLastChanges(void);

/* Are two records the same for syncing purposes? (dates compared as instants, all-day dates by
 * day, relationship lists as sets) */
BOOL ICMapSameRecord(NSDictionary *a, NSDictionary *b);

/* iCalendar date-time text -> NSCalendarDate (tests and tools). tzid may be NULL; root is the
 * VCALENDAR (for its VTIMEZONEs) and may be NULL. *allDay is set for a DATE value. */
NSCalendarDate *ICMapParseDate(const char *value, const char *tzid, BOOL isDate, const dav_comp *root, BOOL *allDay);
