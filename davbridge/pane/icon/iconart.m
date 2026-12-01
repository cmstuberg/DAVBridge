/* iconart: draws DAV Bridge's icon (512 px PNG): an address card behind a calendar page, with
 * two sync arrows around them. Run once (needs the WindowServer: tools/gui-run); the PNG and the
 * .icns made from it are committed. */
#import <Cocoa/Cocoa.h>

static NSBezierPath *rounded(NSRect r, float rad) {
  NSBezierPath *p = [NSBezierPath bezierPath];
  [p appendBezierPathWithRoundedRect:r xRadius:rad yRadius:rad];
  return p;
}
static void arrow(NSPoint c, float r, float a0, float a1, BOOL cw, NSColor *col) {
  NSBezierPath *p = [NSBezierPath bezierPath]; float ae = a1 * M_PI / 180, tip = 34;
  NSPoint e = NSMakePoint(c.x + r * cos(ae), c.y + r * sin(ae)), t; NSBezierPath *h = [NSBezierPath bezierPath];
  float dir = cw ? -1 : 1;                                  /* the tangent at the end */
  [p appendBezierPathWithArcWithCenter:c radius:r startAngle:a0 endAngle:a1 clockwise:cw];
  [p setLineWidth:26]; [p setLineCapStyle:NSRoundLineCapStyle]; [col set]; [p stroke];
  t = NSMakePoint(-sin(ae) * dir, cos(ae) * dir);
  [h moveToPoint:NSMakePoint(e.x + t.x * tip, e.y + t.y * tip)];
  [h lineToPoint:NSMakePoint(e.x + cos(ae) * tip, e.y + sin(ae) * tip)];
  [h lineToPoint:NSMakePoint(e.x - cos(ae) * tip, e.y - sin(ae) * tip)];
  [h closePath]; [h fill];
}
int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSImage *img; NSBitmapImageRep *rep; NSShadow *sh; NSColor *blue = [NSColor colorWithCalibratedRed:0.13 green:0.45 blue:0.86 alpha:1];
  [NSApplication sharedApplication];
  img = [[NSImage alloc] initWithSize:NSMakeSize(512, 512)];
  [img lockFocus];
  [[NSColor clearColor] set]; NSRectFill(NSMakeRect(0, 0, 512, 512));
  arrow(NSMakePoint(256, 256), 214, 200, 340, NO, blue);       /* lower arc, left to right */
  arrow(NSMakePoint(256, 256), 214, 20, 160, NO, blue);        /* upper arc, right to left */
  sh = [[[NSShadow alloc] init] autorelease]; [sh setShadowOffset:NSMakeSize(0, -6)]; [sh setShadowBlurRadius:12];
  [sh setShadowColor:[NSColor colorWithCalibratedWhite:0 alpha:0.35]]; [sh set];
  /* the address card, tilted behind */
  [NSGraphicsContext saveGraphicsState];
  { NSAffineTransform *t = [NSAffineTransform transform]; [t translateXBy:200 yBy:250]; [t rotateByDegrees:-10]; [t concat]; }
  [[NSColor colorWithCalibratedRed:0.86 green:0.74 blue:0.52 alpha:1] set]; [rounded(NSMakeRect(-130, -90, 230, 170), 18) fill];
  [[NSColor colorWithCalibratedWhite:1 alpha:0.9] set]; [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(-105, -20, 62, 62)] fill];
  [[NSColor colorWithCalibratedWhite:0.35 alpha:0.6] set];
  NSRectFill(NSMakeRect(-30, 30, 105, 12)); NSRectFill(NSMakeRect(-30, 6, 85, 10)); NSRectFill(NSMakeRect(-30, -16, 95, 10));
  [NSGraphicsContext restoreGraphicsState];
  /* the calendar page in front */
  [[NSColor whiteColor] set]; [rounded(NSMakeRect(232, 118, 170, 190), 16) fill];
  [NSGraphicsContext saveGraphicsState]; [[NSShadow new] autorelease]; { NSShadow *none = [[[NSShadow alloc] init] autorelease]; [none set]; }
  [[NSColor colorWithCalibratedRed:0.86 green:0.16 blue:0.16 alpha:1] set];
  { NSBezierPath *top = rounded(NSMakeRect(232, 252, 170, 56), 16); [top fill]; NSRectFill(NSMakeRect(232, 252, 170, 24)); }
  { NSDictionary *at = [NSDictionary dictionaryWithObjectsAndKeys:[NSFont boldSystemFontOfSize:110], NSFontAttributeName,
                        [NSColor colorWithCalibratedWhite:0.15 alpha:1], NSForegroundColorAttributeName, nil];
    NSString *d = @"1"; NSSize ds = [d sizeWithAttributes:at];
    [d drawAtPoint:NSMakePoint(317 - ds.width / 2, 120) withAttributes:at]; }
  [NSGraphicsContext restoreGraphicsState];
  rep = [[NSBitmapImageRep alloc] initWithFocusedViewRect:NSMakeRect(0, 0, 512, 512)];
  [img unlockFocus];
  [[rep representationUsingType:NSPNGFileType properties:nil] writeToFile:[NSString stringWithUTF8String:argc > 1 ? argv[1] : "DAVBridge.png"] atomically:YES];
  [pool release];
  return 0;
}
