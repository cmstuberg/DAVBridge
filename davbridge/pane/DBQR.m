/* DBQR: a QR code for the sign-in link, so the phone's camera can open it (Nayuki's MIT-licensed
 * qrcodegen, vendor/qrcodegen). 10.4+. */
#import <Cocoa/Cocoa.h>
#include "qrcodegen.h"

/* black modules on white with the standard 4-module quiet zone, sharp at any size (whole
 * pixels per module); nil if the text doesn't fit a QR code */
NSImage *DBQRImage(NSString *text, float side) {
  uint8_t qr[qrcodegen_BUFFER_LEN_MAX], tmp[qrcodegen_BUFFER_LEN_MAX];
  int n, x, y, px; float off; NSImage *img;
  if (!qrcodegen_encodeText([text UTF8String], tmp, qr, qrcodegen_Ecc_MEDIUM, qrcodegen_VERSION_MIN, qrcodegen_VERSION_MAX, qrcodegen_Mask_AUTO, true)) return nil;
  n = qrcodegen_getSize(qr);
  px = (int)(side / (n + 8)); if (px < 1) px = 1;
  off = (side - px * n) / 2;
  img = [[[NSImage alloc] initWithSize:NSMakeSize(side, side)] autorelease];
  [img lockFocus];
  [[NSColor whiteColor] set]; NSRectFill(NSMakeRect(0, 0, side, side));
  [[NSColor blackColor] set];
  for (y = 0; y < n; y++) for (x = 0; x < n; x++)
    if (qrcodegen_getModule(qr, x, y)) NSRectFill(NSMakeRect((int)off + x * px, (int)off + (n - 1 - y) * px, px, px));
  [img unlockFocus];
  return img;
}
