/* abedit: another process editing Address Book, as the Address Book app would (for tests).
 *   abedit First Last "note text"     set the note of everyone called First Last
 *   abedit add First Last             add a contact
 *   abedit del First Last             remove everyone called First Last */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  ABAddressBook *ab = [ABAddressBook sharedAddressBook]; NSArray *a = [ab people]; unsigned i; int n = 0;
  if (argc != 4) return 2;
  if (!strcmp(argv[1], "add")) {
    ABPerson *p = [[[ABPerson alloc] init] autorelease];
    [p setValue:[NSString stringWithUTF8String:argv[2]] forProperty:kABFirstNameProperty];
    [p setValue:[NSString stringWithUTF8String:argv[3]] forProperty:kABLastNameProperty];
    [ab addRecord:p]; [ab save]; printf("abedit: added\n"); [pool release]; return 0;
  }
  if (!strcmp(argv[1], "del")) {
    for (i = 0; i < [a count]; i++) {
      ABPerson *p = [a objectAtIndex:i];
      if ([[p valueForProperty:kABFirstNameProperty] isEqual:[NSString stringWithUTF8String:argv[2]]] &&
          [[p valueForProperty:kABLastNameProperty] isEqual:[NSString stringWithUTF8String:argv[3]]]) { [ab removeRecord:p]; n++; }
    }
    [ab save]; printf("abedit: %d removed\n", n); [pool release]; return 0;
  }
  for (i = 0; i < [a count]; i++) {
    ABPerson *p = [a objectAtIndex:i];
    if ([[p valueForProperty:kABFirstNameProperty] isEqual:[NSString stringWithUTF8String:argv[1]]] &&
        [[p valueForProperty:kABLastNameProperty] isEqual:[NSString stringWithUTF8String:argv[2]]]) {
      [p setValue:[NSString stringWithUTF8String:argv[3]] forProperty:kABNoteProperty]; n++;
    }
  }
  [ab save];
  printf("abedit: %d edited\n", n);
  [pool release];
  return n ? 0 : 1;
}
