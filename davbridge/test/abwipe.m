/* abwipe: empty Address Book (tests only; refuses to run for anyone but the claude test user). */
#import <Foundation/Foundation.h>
#import <AddressBook/AddressBook.h>
#include <stdio.h>
int main(void) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  ABAddressBook *ab; NSArray *a; unsigned i;
  if (![NSUserName() isEqualToString:@"claude"]) { fprintf(stderr, "abwipe: only for the claude test user\n"); return 2; }
  ab = [ABAddressBook sharedAddressBook];
  a = [ab people]; for (i = 0; i < [a count]; i++) [ab removeRecord:[a objectAtIndex:i]];
  a = [ab groups]; for (i = 0; i < [a count]; i++) [ab removeRecord:[a objectAtIndex:i]];
  [ab save];
  printf("abwipe: %u people, %u groups left\n", [[ab people] count], [[ab groups] count]);
  [pool release]; return 0;
}
