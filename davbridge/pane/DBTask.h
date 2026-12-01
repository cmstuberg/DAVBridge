/* DBTask: runs the davbridge engine for the preference pane, without blocking System Preferences.
 * 10.4+, ObjC 1. Output arrives line by line (stdout) and the end with the exit status and the
 * last thing it said on stderr (the human-readable error). */
#import <Cocoa/Cocoa.h>

@interface DBTask : NSObject {
  NSTask *task;
  NSPipe *outPipe, *errPipe, *inPipe;
  NSMutableString *outBuf, *allOut, *errText;
  id target; SEL lineSel, doneSel;     /* -line:(NSString *)l task:(DBTask *)t ; -taskDone:(DBTask *)t */
  NSString *tag;
  BOOL outClosed, errClosed, exited;
  int status;
}
/* runs `engine args...`; input (may be nil) goes to its stdin and stdin is closed */
+ (DBTask *)run:(NSString *)engine args:(NSArray *)args input:(NSString *)input
         target:(id)t line:(SEL)ls done:(SEL)ds tag:(NSString *)tag;
- (int)status;
- (NSString *)output;                  /* all of stdout */
- (NSString *)errorText;               /* the last non-empty stderr line */
- (NSString *)tag;
- (void)stop;
@end
