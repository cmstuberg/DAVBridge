/* DBTask: see DBTask.h */
#import "DBTask.h"

@implementation DBTask

+ (DBTask *)run:(NSString *)engine args:(NSArray *)args input:(NSString *)input
         target:(id)t line:(SEL)ls done:(SEL)ds tag:(NSString *)tg {
  DBTask *d = [[DBTask alloc] init];               /* releases itself when it's done */
  NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
  d->task = [[NSTask alloc] init]; d->outPipe = [[NSPipe pipe] retain]; d->errPipe = [[NSPipe pipe] retain]; d->inPipe = [[NSPipe pipe] retain];
  d->outBuf = [[NSMutableString alloc] init]; d->allOut = [[NSMutableString alloc] init]; d->errText = [[NSMutableString alloc] init];
  d->target = t; d->lineSel = ls; d->doneSel = ds; d->tag = [tg copy];
  [d->task setLaunchPath:engine];
  [d->task setArguments:args];
  [d->task setCurrentDirectoryPath:[engine stringByDeletingLastPathComponent]];
  [d->task setStandardOutput:d->outPipe]; [d->task setStandardError:d->errPipe]; [d->task setStandardInput:d->inPipe];
  [nc addObserver:d selector:@selector(readOut:) name:NSFileHandleReadCompletionNotification object:[d->outPipe fileHandleForReading]];
  [nc addObserver:d selector:@selector(readErr:) name:NSFileHandleReadCompletionNotification object:[d->errPipe fileHandleForReading]];
  [nc addObserver:d selector:@selector(exited:) name:NSTaskDidTerminateNotification object:d->task];
  NS_DURING
    [d->task launch];
  NS_HANDLER
    d->status = 127; d->exited = d->outClosed = d->errClosed = YES;
    [d->errText setString:[NSString stringWithFormat:@"Couldn't start the sync engine (%@).", [localException reason]]];
    [d performSelector:@selector(finish) withObject:nil afterDelay:0];
    return d;
  NS_ENDHANDLER
  if (input) [[d->inPipe fileHandleForWriting] writeData:[input dataUsingEncoding:NSUTF8StringEncoding]];
  [[d->inPipe fileHandleForWriting] closeFile];
  [[d->outPipe fileHandleForReading] readInBackgroundAndNotify];
  [[d->errPipe fileHandleForReading] readInBackgroundAndNotify];
  return d;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [task release]; [outPipe release]; [errPipe release]; [inPipe release];
  [outBuf release]; [allOut release]; [errText release]; [tag release];
  [super dealloc];
}
- (int)status { return status; }
- (NSString *)output { return allOut; }
- (NSString *)tag { return tag; }
- (NSString *)errorText {
  NSArray *l = [errText componentsSeparatedByString:@"\n"]; int i;
  for (i = (int)[l count] - 1; i >= 0; i--) {
    NSString *s = [[l objectAtIndex:i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([s length] && [s rangeOfString:@"MachMessagePort"].location == NSNotFound && [s rangeOfString:@"AddressBookSync"].location == NSNotFound) return s;
  }
  return @"";
}
- (void)stop { if (task && [task isRunning]) [task terminate]; }

- (void)finish {
  id t = target;
  if (!(outClosed && errClosed && exited)) return;
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  target = nil;
  if (t && doneSel) [t performSelector:doneSel withObject:self];
  [self autorelease];
}
- (void)deliverLines {
  NSRange r;
  while ((r = [outBuf rangeOfString:@"\n"]).location != NSNotFound) {
    NSString *l = [[outBuf substringToIndex:r.location] retain];
    [outBuf deleteCharactersInRange:NSMakeRange(0, r.location + 1)];
    if (target && lineSel) [target performSelector:lineSel withObject:l withObject:self];
    [l release];
  }
}
- (void)readOut:(NSNotification *)n {
  NSData *d = [[n userInfo] objectForKey:NSFileHandleNotificationDataItem];
  if ([d length]) {
    NSString *s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    if (s) { [outBuf appendString:s]; [allOut appendString:s]; }
    [self deliverLines];
    [[outPipe fileHandleForReading] readInBackgroundAndNotify];
  } else {
    if ([outBuf length]) { [outBuf appendString:@"\n"]; [self deliverLines]; }
    outClosed = YES; [self finish];
  }
}
- (void)readErr:(NSNotification *)n {
  NSData *d = [[n userInfo] objectForKey:NSFileHandleNotificationDataItem];
  if ([d length]) {
    NSString *s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    if (s) [errText appendString:s];
    [[errPipe fileHandleForReading] readInBackgroundAndNotify];
  } else { errClosed = YES; [self finish]; }
}
- (void)exited:(NSNotification *)n { (void)n; status = [task terminationStatus]; exited = YES; [self finish]; }
@end
