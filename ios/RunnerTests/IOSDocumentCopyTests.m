#import <XCTest/XCTest.h>
#import "../../tool/ios_s5/document_copy_cases.h"
@interface IOSDocumentCopyTests : XCTestCase
@end
@implementation IOSDocumentCopyTests
- (void)runCase:(NSString *)name {
  NSURL *root=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[@"s5-xctest-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
  NSError *error=nil;
  BOOL ok=SRCase(name,root,&error);
  XCTAssertTrue(ok,@"%@: %@",name,error);
  [NSFileManager.defaultManager removeItemAtURL:root error:nil];
}
- (void)testNormalCopy { [self runCase:@"normal"]; }
- (void)testSourceChangedDuringCopy { [self runCase:@"changed"]; }
- (void)testSourceIdentityChanged { [self runCase:@"identity"]; }
- (void)testLengthMismatch { [self runCase:@"length"]; }
- (void)testHashMismatch { [self runCase:@"hash"]; }
- (void)testAccessDenied { [self runCase:@"denied"]; }
- (void)testCompanionsRefused { [self runCase:@"companions"]; }
- (void)testWalHeaderRefused { [self runCase:@"wal-mode"]; }
- (void)testDirectoryRefused { [self runCase:@"directory"]; }
- (void)testSymlinkRefused { [self runCase:@"symlink"]; }
- (void)testMultipleFilesRefused { [self runCase:@"multi"]; }
- (void)testInterruptedCleanupAndLiveLease { [self runCase:@"interrupted"]; }
@end
