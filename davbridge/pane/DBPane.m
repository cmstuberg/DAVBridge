/* DAV Bridge preference pane (board e55, slice 6). 10.4+, ObjC 1, built in code (no nib).
 *
 * The pane is only the face: every action runs the davbridge engine (DBTask), the same copy the
 * background agent runs, in ~/Library/Application Support/davbridge/ (so Keychain items it makes
 * are the agent's to read without asking). The pane keeps that copy current with the one in its
 * Resources. What it shows comes from `davbridge status` (a property list), every few seconds
 * while the pane is open.
 *
 * Layout fits 10.4's 595-pixel System Preferences window and stretches on 10.5's 668. */
#import <Cocoa/Cocoa.h>
#import <PreferencePanes/PreferencePanes.h>
#import "DBTask.h"
#import <Sparkle/Sparkle.h>

NSImage *DBQRImage(NSString *text, float side);

#define W 595.0
#define H 430.0

@interface DBPane : NSPreferencePane {
  NSString *engine;                 /* the installed davbridge */
  NSDictionary *status;             /* the last `davbridge status` */
  NSArray *accounts;
  int selected;
  NSTimer *timer;
  BOOL busy;                        /* a sync or change is running */
  /* main view */
  NSTableView *accTable, *calTable;
  NSButton *addBtn, *removeBtn, *bgCheck, *syncBtn, *refreshBtn, *logBtn, *updateBtn;
  SUUpdater *updater;
  NSTextField *titleField, *statusField, *contactsField, *calLabel, *footField, *emptyField;
  NSProgressIndicator *spinner;
  /* the add sheet */
  NSWindow *sheet;
  NSPopUpButton *kindPopup;
  NSTextField *serverField, *userField, *bookField, *sheetNote, *serverLabel, *userLabel, *passLabel, *linkField, *waitField;
  NSSecureTextField *passField;
  NSButton *contactsCheck, *okBtn, *cancelBtn, *copyBtn, *openBtn;
  NSImageView *qrView;
  NSProgressIndicator *sheetSpin;
  DBTask *signin;
  NSString *link;
}
@end
@interface DBPane (Order)
- (void)updateControls;
- (void)refresh:(NSTimer *)tm;
- (void)kindChanged:(id)s;
- (void)sheetAlert:(NSString *)msg info:(NSString *)info;
@end

/* ---- building views in code ---- */
static NSTextField *label(NSView *in, NSRect r, NSString *s, float size, BOOL bold) {
  NSTextField *f = [[[NSTextField alloc] initWithFrame:r] autorelease];
  [f setStringValue:s ? s : @""]; [f setBezeled:NO]; [f setDrawsBackground:NO]; [f setEditable:NO]; [f setSelectable:NO];
  [f setFont:bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size]];
  [in addSubview:f];
  return f;
}
static NSButton *button(NSView *in, NSRect r, NSString *title, id target, SEL action) {
  NSButton *b = [[[NSButton alloc] initWithFrame:r] autorelease];
  [b setTitle:title]; [b setBezelStyle:NSRoundedBezelStyle]; [b setTarget:target]; [b setAction:action];
  [in addSubview:b];
  return b;
}
static NSButton *checkbox(NSView *in, NSRect r, NSString *title, id target, SEL action) {
  NSButton *b = [[[NSButton alloc] initWithFrame:r] autorelease];
  [b setButtonType:NSSwitchButton]; [b setTitle:title]; [b setTarget:target]; [b setAction:action];
  [in addSubview:b];
  return b;
}
static NSTextField *field(NSView *in, NSRect r, NSString *placeholder) {
  NSTextField *f = [[[NSTextField alloc] initWithFrame:r] autorelease];
  if ([[f cell] respondsToSelector:@selector(setPlaceholderString:)]) [[f cell] setPlaceholderString:placeholder];
  [in addSubview:f];
  return f;
}
static NSTableView *table(NSView *in, NSRect r, id owner, BOOL checks) {
  NSScrollView *sv = [[[NSScrollView alloc] initWithFrame:r] autorelease];
  NSTableView *t = [[[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, r.size.width, r.size.height)] autorelease];
  NSTableColumn *c;
  [sv setHasVerticalScroller:YES]; [sv setBorderType:NSBezelBorder]; [sv setAutoresizingMask:NSViewHeightSizable | (checks ? NSViewWidthSizable : 0)];
  if (checks) {
    NSButtonCell *bc = [[[NSButtonCell alloc] init] autorelease];
    [bc setButtonType:NSSwitchButton]; [bc setTitle:@""];
    c = [[[NSTableColumn alloc] initWithIdentifier:@"on"] autorelease]; [c setWidth:22]; [c setDataCell:bc]; [t addTableColumn:c];
  }
  c = [[[NSTableColumn alloc] initWithIdentifier:@"name"] autorelease];
  [c setWidth:r.size.width - (checks ? 30 : 6)]; [[c dataCell] setFont:[NSFont systemFontOfSize:12]];
  [c setResizingMask:NSTableColumnAutoresizingMask]; [t addTableColumn:c];
  [t setHeaderView:nil]; [t setDataSource:owner]; [t setDelegate:owner]; [t setRowHeight:18];
  [t setColumnAutoresizingStyle:NSTableViewLastColumnOnlyAutoresizingStyle];
  [sv setDocumentView:t];
  [in addSubview:sv];
  return t;
}
static NSString *host_of(NSString *u) { NSURL *x = [NSURL URLWithString:u]; return [x host] ? [x host] : (u ? u : @""); }

@implementation DBPane

/* ---- the engine ---- */
- (NSString *)supportDir { return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/davbridge"]; }
/* the installed copy, made current from our Resources; returns NO if it can't be */
- (BOOL)ensureEngine {
  NSFileManager *fm = [NSFileManager defaultManager]; NSBundle *b = [self bundle];
  NSString *src = [b pathForResource:@"davbridge" ofType:nil], *ca = [b pathForResource:@"cacert" ofType:@"pem"], *dir = [self supportDir];
  NSString *dst = [dir stringByAppendingPathComponent:@"davbridge"], *dca = [dir stringByAppendingPathComponent:@"cacert.pem"];
  NSDictionary *as = src ? [fm fileAttributesAtPath:src traverseLink:YES] : nil, *ad = [fm fileAttributesAtPath:dst traverseLink:YES];
  BOOL fresh = NO;
  if (!engine) engine = [dst retain];
  if (!src) return [fm fileExistsAtPath:dst];
  if (!ad || ![[as objectForKey:NSFileSize] isEqual:[ad objectForKey:NSFileSize]] ||
      [[as objectForKey:NSFileModificationDate] compare:[ad objectForKey:NSFileModificationDate]] == NSOrderedDescending) {
    [fm createDirectoryAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"] attributes:nil];
    [fm createDirectoryAtPath:dir attributes:[NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions]];
    [fm removeFileAtPath:dst handler:nil]; [fm removeFileAtPath:dca handler:nil];
    if (![fm copyPath:src toPath:dst handler:nil] || (ca && ![fm copyPath:ca toPath:dca handler:nil])) return NO;
    fresh = YES;
  }
  /* a new engine while the agent runs the old one: restart the agent with it */
  if (fresh && [fm fileExistsAtPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/org.ppc.davbridge.plist"]])
    [DBTask run:engine args:[NSArray arrayWithObject:@"install"] input:nil target:self line:NULL done:@selector(changeDone:) tag:@"install"];
  return YES;
}
/* An alert as a sheet must outlive the sheet: it's released when the sheet ends. (Autoreleased
 * ones were freed while showing, and System Preferences crashed on quit.) */
- (void)sheetAlert:(NSString *)msg info:(NSString *)info {
  NSAlert *a = [[NSAlert alloc] init];
  [a setMessageText:msg]; [a setInformativeText:info ? info : @""];
  [a beginSheetModalForWindow:[[self mainView] window] modalDelegate:self didEndSelector:@selector(alertEnded:code:context:) contextInfo:NULL];
}
- (void)alertEnded:(NSAlert *)a code:(int)c context:(void *)x { (void)c; (void)x; [[a window] orderOut:nil]; [a autorelease]; }

/* the engine must be there before every run (an older davbridge deleted it on "uninstall") */
- (BOOL)engineReady {
  if (engine && [[NSFileManager defaultManager] isExecutableFileAtPath:engine]) return YES;
  if ([self ensureEngine] && [[NSFileManager defaultManager] isExecutableFileAtPath:engine]) return YES;
  [self sheetAlert:@"DAV Bridge's sync engine is missing."
              info:@"It couldn't be put back into ~/Library/Application Support/davbridge. Reinstalling the DAV Bridge pane should fix this."];
  return NO;
}
- (void)runEngine:(NSArray *)args tag:(NSString *)tag {
  if (![self engineReady]) { [self refresh:nil]; return; }
  busy = YES; [spinner startAnimation:nil]; [self updateControls];
  [DBTask run:engine args:args input:nil target:self line:NULL done:@selector(changeDone:) tag:tag];
}
- (void)changeDone:(DBTask *)t {
  busy = NO; [spinner stopAnimation:nil];
  if ([t status] && [[t errorText] length]) {
    [self sheetAlert:[[t tag] isEqual:@"sync"] ? @"The sync didn't finish." : @"That didn't work." info:[t errorText]];
  }
  if ([[t tag] isEqual:@"calendars"]) [self runEngine:[NSArray arrayWithObject:@"sync"] tag:@"sync"];   /* show the change in iCal now */
  [self refresh:nil];
}

/* ---- status ---- */
- (void)statusDone:(DBTask *)t {
  NSData *d = [[t output] dataUsingEncoding:NSUTF8StringEncoding]; NSString *err = nil; id pl;
  pl = d ? [NSPropertyListSerialization propertyListFromData:d mutabilityOption:NSPropertyListImmutable format:NULL errorDescription:&err] : nil;
  if ([pl isKindOfClass:[NSDictionary class]]) {
    [status release]; status = [pl retain];
    [accounts release]; accounts = [[status objectForKey:@"accounts"] retain];
    if (selected >= (int)[accounts count]) selected = (int)[accounts count] - 1;
    if (selected < 0 && [accounts count]) selected = 0;
    [accTable reloadData];
    if (selected >= 0) [accTable selectRow:selected byExtendingSelection:NO];
    [calTable reloadData];
    [self updateControls];
  }
}
- (void)refresh:(NSTimer *)tm {
  (void)tm;
  if (engine && [[NSFileManager defaultManager] isExecutableFileAtPath:engine])
    [DBTask run:engine args:[NSArray arrayWithObject:@"status"] input:nil target:self line:NULL done:@selector(statusDone:) tag:@"status"];
}
- (NSDictionary *)account { return selected >= 0 && selected < (int)[accounts count] ? [accounts objectAtIndex:selected] : nil; }
- (NSString *)kindName:(NSDictionary *)a {
  if ([[a objectForKey:@"method"] isEqual:@"nextcloud"]) return @"Nextcloud";
  if ([[a objectForKey:@"id"] hasPrefix:@"icloud"]) return @"iCloud";
  return host_of([a objectForKey:@"server"]);
}
- (void)updateControls {
  NSDictionary *a = [self account], *st = [a objectForKey:@"status"]; BOOL any = [accounts count] > 0;
  NSDictionary *contactsOwner = nil; unsigned i;
  for (i = 0; i < [accounts count]; i++) if ([[accounts objectAtIndex:i] objectForKey:@"collection"]) contactsOwner = [accounts objectAtIndex:i];
  [emptyField setHidden:any];
  [titleField setHidden:!a]; [statusField setHidden:!a]; [contactsField setHidden:!a]; [calLabel setHidden:!a];
  [[calTable enclosingScrollView] setHidden:!a]; [refreshBtn setHidden:!a];
  if (a) {
    if ([[self kindName:a] isEqualToString:host_of([a objectForKey:@"server"])])
      [titleField setStringValue:[NSString stringWithFormat:@"%@ on %@", [a objectForKey:@"user"], host_of([a objectForKey:@"server"])]];
    else [titleField setStringValue:[NSString stringWithFormat:@"%@ — %@ on %@", [self kindName:a], [a objectForKey:@"user"], host_of([a objectForKey:@"server"])]];
    if (st) {
      NSDate *w = [st objectForKey:@"when"]; NSString *m = [st objectForKey:@"message"]; NSRange r = [m rangeOfString:@": "];
      if (r.location != NSNotFound && r.location < 20) m = [m substringFromIndex:r.location + 2];      /* drop the account id */
      [statusField setStringValue:[NSString stringWithFormat:@"Last sync %@: %@",
        [[NSCalendarDate dateWithTimeIntervalSinceReferenceDate:[w timeIntervalSinceReferenceDate]] descriptionWithCalendarFormat:@"%b %e, %H:%M"], m]];
      [statusField setTextColor:[[st objectForKey:@"ok"] boolValue] ? [NSColor disabledControlTextColor] : [NSColor redColor]];
    } else { [statusField setStringValue:@"Not synced yet."]; [statusField setTextColor:[NSColor disabledControlTextColor]]; }
    if ([a objectForKey:@"collection"]) [contactsField setStringValue:[NSString stringWithFormat:@"Address Book: mirrors “%@” on the server (your whole Address Book).", [a objectForKey:@"collectionName"]]];
    else if (contactsOwner) [contactsField setStringValue:@"Address Book: synced by another account."];
    else [contactsField setStringValue:@"Address Book: not synced."];
    [calLabel setStringValue:[[a objectForKey:@"calendars"] count] ? @"Show these calendars in iCal (each as “Name (account)”):" : @"This account has no calendars."];
  }
  [removeBtn setEnabled:a != nil && !busy];
  [syncBtn setEnabled:any && !busy]; [refreshBtn setEnabled:!busy];
  [bgCheck setState:[[status objectForKey:@"installed"] boolValue] ? NSOnState : NSOffState]; [bgCheck setEnabled:any && !busy];
  [footField setStringValue:[NSString stringWithFormat:@"%@ DAV Bridge %@", [[status objectForKey:@"installed"] boolValue] ?
    ([[status objectForKey:@"running"] boolValue] ? @"Syncing in the background every 2 minutes and soon after changes. —" : @"Background sync is starting. —")
    : @"Background sync is off; use Sync Now. —", [status objectForKey:@"version"] ? [status objectForKey:@"version"] : @""]];
}

/* ---- tables ---- */
- (int)numberOfRowsInTableView:(NSTableView *)t {
  if (t == accTable) return (int)[accounts count];
  return (int)[[[self account] objectForKey:@"calendars"] count];
}
- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(int)r {
  if (t == accTable) { NSDictionary *a = [accounts objectAtIndex:r]; return [NSString stringWithFormat:@"%@ (%@)", [self kindName:a], [a objectForKey:@"user"]]; }
  { NSDictionary *cal = [[[self account] objectForKey:@"calendars"] objectAtIndex:r];
    if ([[c identifier] isEqual:@"on"]) return [NSNumber numberWithBool:![cal objectForKey:@"enabled"] || [[cal objectForKey:@"enabled"] boolValue]];
    return [NSString stringWithFormat:@"%@%@", [cal objectForKey:@"name"], [[cal objectForKey:@"readOnly"] boolValue] ? @"  (read-only)" : @""]; }
}
- (void)tableView:(NSTableView *)t setObjectValue:(id)v forTableColumn:(NSTableColumn *)c row:(int)r {
  NSMutableArray *args; NSArray *cals = [[self account] objectForKey:@"calendars"]; unsigned i;
  if (t != calTable || ![[c identifier] isEqual:@"on"] || busy) return;
  args = [NSMutableArray arrayWithObjects:@"set-calendars", [[self account] objectForKey:@"id"], nil];
  for (i = 0; i < [cals count]; i++) {
    BOOL on = (int)i == r ? [v boolValue] : (![[cals objectAtIndex:i] objectForKey:@"enabled"] || [[[cals objectAtIndex:i] objectForKey:@"enabled"] boolValue]);
    if (on) [args addObject:[[cals objectAtIndex:i] objectForKey:@"href"]];
  }
  [self runEngine:args tag:@"calendars"];
}
- (BOOL)tableView:(NSTableView *)t shouldEditTableColumn:(NSTableColumn *)c row:(int)r { (void)r; return t == calTable && [[c identifier] isEqual:@"on"]; }
- (void)tableViewSelectionDidChange:(NSNotification *)n {
  if ([n object] == accTable && [accTable selectedRow] >= 0) { selected = [accTable selectedRow]; [calTable reloadData]; [self updateControls]; }
}

/* ---- main actions ---- */
- (void)syncNow:(id)s { (void)s; [self runEngine:[NSArray arrayWithObject:@"sync"] tag:@"sync"]; }
- (void)toggleBackground:(id)s { (void)s; [self runEngine:[NSArray arrayWithObject:[bgCheck state] == NSOnState ? @"install" : @"uninstall"] tag:@"background"]; }
- (void)refreshCalendars:(id)s { (void)s; [self runEngine:[NSArray arrayWithObjects:@"refresh", [[self account] objectForKey:@"id"], nil] tag:@"calendars"]; }
- (void)checkForUpdates:(id)s { [updater checkForUpdates:s]; }
- (void)openLog:(id)s { (void)s; [[NSWorkspace sharedWorkspace] openFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/davbridge.log"] withApplication:@"Console"]; }
- (void)removeAccount:(id)s {
  NSDictionary *a = [self account]; NSAlert *al;
  (void)s; if (!a) return;
  al = [[NSAlert alloc] init];                           /* kept until the sheet ends (removeAlertDone) */
  [al setMessageText:[NSString stringWithFormat:@"Remove the %@ account %@?", [self kindName:a], [a objectForKey:@"user"]]];
  [al setInformativeText:@"Its calendars disappear from iCal and your contacts stop syncing. Nothing is deleted on the server or in Address Book."
                         @" A Nextcloud sign-in is revoked."];
  [al addButtonWithTitle:@"Remove"]; [al addButtonWithTitle:@"Cancel"];
  [al beginSheetModalForWindow:[[self mainView] window] modalDelegate:self didEndSelector:@selector(removeAlertDone:code:context:) contextInfo:NULL];
}
- (void)removeAlertDone:(NSAlert *)al code:(int)code context:(void *)ctx {
  (void)ctx;
  [[al window] orderOut:nil]; [al autorelease];
  if (code == NSAlertFirstButtonReturn) [self runEngine:[NSArray arrayWithObjects:@"remove", [[self account] objectForKey:@"id"], nil] tag:@"remove"];
}

/* ---- the add sheet ---- */
- (void)kindChanged:(id)s {
  int k = [kindPopup indexOfSelectedItem]; BOOL nc = k == 0, ic = k == 1;
  BOOL contactsFree = YES; unsigned i;
  (void)s;
  for (i = 0; i < [accounts count]; i++) if ([[accounts objectAtIndex:i] objectForKey:@"collection"]) contactsFree = NO;
  [serverLabel setHidden:ic]; [serverField setHidden:ic];
  [userLabel setHidden:nc]; [userField setHidden:nc]; [passLabel setHidden:nc]; [passField setHidden:nc];
  [userLabel setStringValue:ic ? @"Apple ID:" : @"User name:"];
  [passLabel setStringValue:ic ? @"App-specific password:" : @"App password:"];
  [contactsCheck setEnabled:contactsFree]; [contactsCheck setState:contactsFree ? NSOnState : NSOffState];
  [bookField setEnabled:contactsFree && !ic];
  [sheetNote setStringValue:nc ? @"You'll get a link to sign in with, on your phone or any computer. DAV Bridge never sees your Nextcloud password; it gets its own app password, which signing out revokes."
              : ic ? @"Make an app-specific password at appleid.apple.com (Sign-In and Security). iCloud contacts and calendars both work with it."
                   : @"Use an app password if your server offers them, not your main password."];
  if (!contactsFree) [contactsCheck setTitle:@"Sync contacts (another account already mirrors Address Book)"];
  else [contactsCheck setTitle:@"Sync contacts: the whole Address Book mirrors the server's address book"];
  [okBtn setTitle:nc ? @"Sign In" : @"Add"];
}
- (NSView *)sheetView {
  NSView *v = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 470, 360)] autorelease];
  label(v, NSMakeRect(20, 318, 120, 18), @"Account type:", 13, NO);
  kindPopup = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(140, 312, 250, 26) pullsDown:NO] autorelease];
  [kindPopup addItemsWithTitles:[NSArray arrayWithObjects:@"Nextcloud", @"iCloud", @"Other CalDAV / CardDAV server", nil]];
  [kindPopup setTarget:self]; [kindPopup setAction:@selector(kindChanged:)]; [v addSubview:kindPopup];
  serverLabel = label(v, NSMakeRect(20, 280, 120, 18), @"Server address:", 13, NO);
  serverField = field(v, NSMakeRect(140, 278, 300, 22), @"cloud.example.org");
  userLabel = label(v, NSMakeRect(20, 280, 120, 18), @"User name:", 13, NO);
  userField = field(v, NSMakeRect(140, 278, 300, 22), @"");
  passLabel = label(v, NSMakeRect(20, 248, 150, 18), @"App password:", 13, NO);
  passField = [[[NSSecureTextField alloc] initWithFrame:NSMakeRect(170, 246, 270, 22)] autorelease]; [v addSubview:passField];
  contactsCheck = checkbox(v, NSMakeRect(18, 210, 440, 20), @"", nil, NULL);
  label(v, NSMakeRect(38, 186, 140, 18), @"Address book:", 12, NO);
  bookField = field(v, NSMakeRect(140, 184, 180, 22), @"Contacts");
  [bookField setStringValue:@"Contacts"];
  sheetNote = label(v, NSMakeRect(20, 120, 430, 56), @"", 11, NO); [[sheetNote cell] setWraps:YES];
  /* the sign-in step (Nextcloud): QR code and link, shown instead of the form */
  qrView = [[[NSImageView alloc] initWithFrame:NSMakeRect(20, 110, 190, 190)] autorelease]; [qrView setHidden:YES]; [v addSubview:qrView];
  waitField = label(v, NSMakeRect(225, 210, 225, 90), @"Scan this with your phone's camera (or open the link on any computer), sign in, and allow access.", 12, NO);
  [[waitField cell] setWraps:YES]; [waitField setHidden:YES];
  linkField = label(v, NSMakeRect(225, 170, 225, 34), @"", 10, NO); [linkField setSelectable:YES]; [[linkField cell] setWraps:YES]; [linkField setHidden:YES];
  copyBtn = button(v, NSMakeRect(220, 134, 110, 32), @"Copy Link", self, @selector(copyLink:)); [copyBtn setHidden:YES];
  openBtn = button(v, NSMakeRect(330, 134, 130, 32), @"Open in Browser", self, @selector(openLink:)); [openBtn setHidden:YES];
  sheetSpin = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 70, 16, 16)] autorelease];
  [sheetSpin setStyle:NSProgressIndicatorSpinningStyle]; [sheetSpin setDisplayedWhenStopped:NO]; [sheetSpin setControlSize:NSSmallControlSize]; [v addSubview:sheetSpin];
  cancelBtn = button(v, NSMakeRect(250, 14, 100, 32), @"Cancel", self, @selector(cancelSheet:)); [cancelBtn setKeyEquivalent:@"\033"];
  okBtn = button(v, NSMakeRect(354, 14, 100, 32), @"Sign In", self, @selector(okSheet:)); [okBtn setKeyEquivalent:@"\r"];
  return v;
}
- (void)showSignInStep:(BOOL)on {
  NSArray *form = [NSArray arrayWithObjects:serverLabel, serverField, contactsCheck, bookField, sheetNote, kindPopup, nil]; unsigned i;
  for (i = 0; i < [form count]; i++) [[form objectAtIndex:i] setHidden:on];
  { NSArray *sv = [[sheet contentView] subviews]; for (i = 0; i < [sv count]; i++) {
      NSView *x = [sv objectAtIndex:i];
      if ([x isKindOfClass:[NSTextField class]] && [[(NSTextField *)x stringValue] isEqualToString:@"Address book:"]) [x setHidden:on];
      if ([x isKindOfClass:[NSTextField class]] && [[(NSTextField *)x stringValue] isEqualToString:@"Account type:"]) [x setHidden:on]; } }
  [qrView setHidden:!on]; [waitField setHidden:!on]; [linkField setHidden:!on]; [copyBtn setHidden:!on]; [openBtn setHidden:!on];
  [okBtn setHidden:on];
  if (!on) [self kindChanged:nil];
}
- (void)addAccount:(id)s {
  (void)s;
  if (!sheet) {
    sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 470, 360) styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES];
    [sheet setContentView:[self sheetView]];
  }
  [serverField setStringValue:@""]; [userField setStringValue:@""]; [passField setStringValue:@""];
  [kindPopup selectItemAtIndex:0]; [self showSignInStep:NO];
  [NSApp beginSheet:sheet modalForWindow:[[self mainView] window] modalDelegate:self didEndSelector:@selector(sheetDone:code:context:) contextInfo:NULL];
}
- (void)sheetDone:(NSWindow *)w code:(int)c context:(void *)x { (void)c; (void)x; [w orderOut:nil]; }
- (void)closeSheet { [signin stop]; signin = nil; [sheetSpin stopAnimation:nil]; [NSApp endSheet:sheet]; [self refresh:nil]; }
- (void)cancelSheet:(id)s { (void)s; [self closeSheet]; }
- (void)copyLink:(id)s {
  NSPasteboard *pb = [NSPasteboard generalPasteboard]; (void)s;
  [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil]; [pb setString:link ? link : @"" forType:NSStringPboardType];
}
- (void)openLink:(id)s { (void)s; if (link) [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:link]]; }
- (void)sheetError:(NSString *)msg {
  NSAlert *a = [[[NSAlert alloc] init] autorelease];
  [a setMessageText:@"The account couldn't be added."]; [a setInformativeText:msg ? msg : @""];
  [a runModal];
}
- (void)okSheet:(id)s {
  int k = [kindPopup indexOfSelectedItem]; NSMutableArray *args = [NSMutableArray arrayWithObject:@"-p"]; NSString *book;
  (void)s;
  book = [contactsCheck state] == NSOnState ? ([[bookField stringValue] length] ? [bookField stringValue] : @"Contacts") : @"--no-contacts";
  if (![self engineReady]) return;
  if (k == 0) {
    if (![[serverField stringValue] length]) { NSBeep(); return; }
    [args addObjectsFromArray:[NSArray arrayWithObjects:@"add-nextcloud", [serverField stringValue], book, nil]];
    [okBtn setEnabled:NO]; [sheetSpin startAnimation:nil];
    signin = [DBTask run:engine args:args input:nil target:self line:@selector(signinLine:task:) done:@selector(signinDone:) tag:@"signin"];
  } else {
    if (![[userField stringValue] length] || ![[passField stringValue] length] || (k == 2 && ![[serverField stringValue] length])) { NSBeep(); return; }
    if (k == 1) book = [contactsCheck state] == NSOnState ? @"Contacts" : @"--no-contacts";
    [args addObjectsFromArray:[NSArray arrayWithObjects:@"add-password", k == 1 ? @"icloud" : [serverField stringValue], [userField stringValue], book, nil]];
    [okBtn setEnabled:NO]; [sheetSpin startAnimation:nil];
    signin = [DBTask run:engine args:args input:[[passField stringValue] stringByAppendingString:@"\n"] target:self line:@selector(signinLine:task:) done:@selector(signinDone:) tag:@"signin"];
    [passField setStringValue:@""];
  }
}
- (void)signinLine:(NSString *)l task:(DBTask *)t {
  (void)t;
  if ([l hasPrefix:@"LINK "]) {
    [link release]; link = [[l substringFromIndex:5] copy];
    [qrView setImage:DBQRImage(link, 190)]; [linkField setStringValue:link];
    [self showSignInStep:YES];
  } else if ([l hasPrefix:@"USER "]) {
    [waitField setStringValue:[NSString stringWithFormat:@"Signed in as %@. Looking at the address books and calendars…", [l substringFromIndex:5]]];
  }
}
- (void)signinDone:(DBTask *)t {
  NSString *err = nil; NSArray *ls = [[t output] componentsSeparatedByString:@"\n"]; unsigned i;
  for (i = 0; i < [ls count]; i++) if ([[ls objectAtIndex:i] hasPrefix:@"ERROR "]) err = [[ls objectAtIndex:i] substringFromIndex:6];
  signin = nil; [sheetSpin stopAnimation:nil]; [okBtn setEnabled:YES];
  if ([t status] == 0) {                       /* added: first sync now, in the background */
    [self closeSheet];
    [self runEngine:[NSArray arrayWithObject:@"sync"] tag:@"sync"];
    return;
  }
  if ([t status] == 15 || [t status] == 143) return;   /* cancelled */
  [self showSignInStep:NO];
  [self sheetError:err ? err : ([[t errorText] length] ? [t errorText] : @"Something went wrong; see the log.")];
}

/* ---- the pane ---- */
- (NSView *)loadMainView {
  NSView *v = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)] autorelease]; NSView *x;
  label(v, NSMakeRect(20, H - 34, 200, 18), @"Accounts", 13, YES);
  accTable = table(v, NSMakeRect(20, 100, 180, H - 140), self, NO);
  addBtn = [[[NSButton alloc] initWithFrame:NSMakeRect(20, 76, 26, 23)] autorelease];
  [addBtn setBezelStyle:NSShadowlessSquareBezelStyle]; [addBtn setTitle:@"+"]; [addBtn setTarget:self]; [addBtn setAction:@selector(addAccount:)]; [v addSubview:addBtn];
  removeBtn = [[[NSButton alloc] initWithFrame:NSMakeRect(45, 76, 26, 23)] autorelease];
  [removeBtn setBezelStyle:NSShadowlessSquareBezelStyle]; [removeBtn setTitle:@"−"]; [removeBtn setTarget:self]; [removeBtn setAction:@selector(removeAccount:)]; [v addSubview:removeBtn];
  titleField = label(v, NSMakeRect(215, H - 36, W - 235, 20), @"", 13, YES); [titleField setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  statusField = label(v, NSMakeRect(215, H - 72, W - 235, 32), @"", 11, NO); [[statusField cell] setWraps:YES]; [statusField setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  contactsField = label(v, NSMakeRect(215, H - 100, W - 235, 18), @"", 12, NO); [contactsField setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  calLabel = label(v, NSMakeRect(215, H - 126, W - 235, 18), @"", 12, NO); [calLabel setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
  calTable = table(v, NSMakeRect(215, 136, W - 235, H - 266), self, YES);
  refreshBtn = button(v, NSMakeRect(209, 100, 210, 32), @"Look for New Calendars", self, @selector(refreshCalendars:));
  emptyField = label(v, NSMakeRect(215, H / 2, W - 235, 40), @"No accounts yet. Click + to add Nextcloud, iCloud or another CalDAV / CardDAV server.", 13, NO);
  [[emptyField cell] setWraps:YES]; [emptyField setTextColor:[NSColor disabledControlTextColor]];
  x = [[[NSBox alloc] initWithFrame:NSMakeRect(20, 62, W - 40, 1)] autorelease]; [(NSBox *)x setBoxType:NSBoxSeparator]; [x setAutoresizingMask:NSViewWidthSizable]; [v addSubview:x];
  bgCheck = checkbox(v, NSMakeRect(18, 34, 250, 20), @"Sync in the background", self, @selector(toggleBackground:));
  syncBtn = button(v, NSMakeRect(W - 120, 28, 106, 32), @"Sync Now", self, @selector(syncNow:)); [syncBtn setAutoresizingMask:NSViewMinXMargin];
  spinner = [[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(W - 142, 36, 16, 16)] autorelease];
  [spinner setStyle:NSProgressIndicatorSpinningStyle]; [spinner setDisplayedWhenStopped:NO]; [spinner setControlSize:NSSmallControlSize];
  [spinner setAutoresizingMask:NSViewMinXMargin]; [v addSubview:spinner];
  logBtn = button(v, NSMakeRect(W - 250, 28, 106, 32), @"Show Log", self, @selector(openLog:)); [logBtn setAutoresizingMask:NSViewMinXMargin];
  updateBtn = button(v, NSMakeRect(W - 140, 2, 126, 22), @"Check for Updates…", self, @selector(checkForUpdates:));
  [[updateBtn cell] setControlSize:NSSmallControlSize]; [updateBtn setFont:[NSFont systemFontOfSize:10]]; [updateBtn setAutoresizingMask:NSViewMinXMargin];
  footField = label(v, NSMakeRect(20, 8, W - 170, 16), @"", 10, NO); [footField setTextColor:[NSColor disabledControlTextColor]]; [footField setAutoresizingMask:NSViewWidthSizable];
  selected = -1;
  [self setMainView:v];
  [self mainViewDidLoad];                          /* NSPreferencePane only calls it after loading a nib */
  return v;
}
- (void)mainViewDidLoad {
  updater = [[SUUpdater updaterForBundle:[self bundle]] retain];     /* checks on its schedule while the pane is open */
  if (![self ensureEngine]) {
    NSAlert *a = [[[NSAlert alloc] init] autorelease];
    [a setMessageText:@"DAV Bridge couldn't set itself up."]; [a setInformativeText:@"Its sync engine couldn't be copied into ~/Library/Application Support/davbridge."];
    [a runModal];
  }
  [self updateControls];
  [self refresh:nil];
  /* tests only (screenshots without clicking): `defaults write org.ppc.davbridge.prefpane
   * DBTestSignIn <server>` opens the add sheet and starts a Nextcloud sign-in */
  { NSString *t = (NSString *)CFPreferencesCopyAppValue(CFSTR("DBTestSignIn"), CFSTR("org.ppc.davbridge.prefpane"));
    if ([t isKindOfClass:[NSString class]] && [t length]) [self performSelector:@selector(testSignIn:) withObject:t afterDelay:2];
    [t autorelease]; }
}
- (void)testSignIn:(NSString *)server {
  [self addAccount:nil];
  [serverField setStringValue:server];
  [self performSelector:@selector(okSheet:) withObject:nil afterDelay:2];
}
- (void)didSelect {
  timer = [[NSTimer scheduledTimerWithTimeInterval:5 target:self selector:@selector(refresh:) userInfo:nil repeats:YES] retain];
}
- (void)didUnselect { [timer invalidate]; [timer release]; timer = nil; }
- (void)dealloc { [timer invalidate]; [timer release]; [status release]; [accounts release]; [engine release]; [sheet release]; [link release]; [super dealloc]; }
@end
