#import <Foundation/Foundation.h>
#import "../../packages/app_file_storage/ios/Classes/IOSDocumentCopy.h"
#import <sys/stat.h>
#import <unistd.h>

static NSURL *SRPath(NSURL *root, NSString *name) { return [root URLByAppendingPathComponent:name]; }
static BOOL SRCheck(BOOL ok, NSString *message, NSError **error) {
  if (!ok && !*error) *error = [NSError errorWithDomain:message code:1 userInfo:nil];
  return ok;
}
static NSData *SRBytes(void) {
  NSMutableData *data = [NSMutableData dataWithLength:150000];
  for (NSUInteger i=0;i<data.length;i++) ((unsigned char *)data.mutableBytes)[i]=(unsigned char)(i % 251);
  return data;
}
static IOSDocumentCopy *SRService(NSURL *root) {
  // Runtime lookup also verifies the product uses the plugin-linked class;
  // XCTest never compiles a second copy into the app/test binary.
  return [[NSClassFromString(@"IOSDocumentCopy") alloc] initWithDirectory:SRPath(root,@"scratch")];
}
static BOOL SRCase(NSString *name, NSURL *root, NSError **error) {
  NSFileManager *fm = NSFileManager.defaultManager;
  if (![fm createDirectoryAtURL:root withIntermediateDirectories:YES attributes:nil error:error]) return NO;
  NSURL *source = SRPath(root,@"backup.db");
  NSData *bytes = SRBytes();
  if (![bytes writeToURL:source options:0 error:error]) return NO;
  IOSDocumentCopy *service = SRService(root);
  if (!SRCheck(service != nil,@"product-copy-class-missing",error)) return NO;
  if ([name isEqualToString:@"normal"]) {
    NSArray *rows = [service copySelection:@[source] error:error];
    if (!rows) return NO;
    NSURL *copy = [NSURL fileURLWithPath:rows[0][@"path"]];
    if (!SRCheck([bytes isEqualToData:[NSData dataWithContentsOfURL:copy]] &&
       [bytes isEqualToData:[NSData dataWithContentsOfURL:source]] && [rows[0][@"size"] unsignedLongLongValue]==bytes.length,@"normal-values",error)) return NO;
    NSError *sweepError = nil;
    if (!SRCheck([SRService(root) sweepOrphans:&sweepError]==0 && !sweepError && [fm fileExistsAtPath:copy.path],@"active-selection-retained",error)) return NO;
    return [service releasePaths:@[copy.path] error:error] && SRCheck(![fm fileExistsAtPath:copy.path],@"released-selection-removed",error);
  }
  if ([name isEqualToString:@"interrupted"]) {
    NSArray *rows = [service copySelection:@[source] error:error];
    if (!rows) return NO;
    NSString *copy = rows[0][@"path"];
    // Simulate an unfinished session after its owner has gone away. Actual
    // process SIGKILL during copy is additionally run by the Mac executable.
    if (truncate(copy.fileSystemRepresentation, 3)) return NO;
    if (!SRCheck([SRService(root) sweepOrphans:error]==0 && !*error,@"live-partial-retained",error)) return NO;
    // Foundation may retain the accessor past this scope on iOS. Do not infer
    // OS lease close from ARC lifetime. Model process death by closing the
    // exact fixture-owned lease, and independently check the old inode is no
    // longer attached to that FD. Mac additionally SIGKILLs a real child midcopy.
    NSMutableDictionary *leases = [service valueForKey:@"leases"];
    for (NSDictionary *lease in leases.allValues) {
      int fd = [lease[@"fd"] intValue];
      struct stat held, afterClose;
      if (!SRCheck(!fstat(fd,&held) && !close(fd),@"fixture-owner-close",error)) return NO;
      if (!SRCheck(fstat(fd,&afterClose) != 0 || held.st_dev != afterClose.st_dev || held.st_ino != afterClose.st_ino,@"fixture-close-observed",error)) return NO;
    }
    [leases removeAllObjects]; // never double-close an FD reused by the engine
    service = nil;
    IOSDocumentCopy *next = SRService(root);
    if (!SRCheck([next sweepOrphans:error]==1 && !*error && ![fm fileExistsAtPath:copy],@"orphan-partial-swept",error)) return NO;
    NSURL *unknown = SRPath(SRPath(root,@"scratch"),NSUUID.UUID.UUIDString);
    [fm createDirectoryAtURL:unknown withIntermediateDirectories:YES attributes:nil error:error];
    [bytes writeToURL:SRPath(unknown,@"unknown.db") options:0 error:error];
    return SRCheck([next sweepOrphans:error]==0 && !*error && [fm fileExistsAtPath:unknown.path],@"unknown-provenance-retained",error);
  }
  if ([name isEqualToString:@"changed"]) {
    __block BOOL changedOnce = NO;
    service.checkpoint = ^(NSString *point, NSURL *input, NSURL *output) {
      (void)output;
      if (![point isEqualToString:@"chunk"] || changedOnce) return;
      changedOnce = YES;
      NSMutableData *changed = [bytes mutableCopy]; ((unsigned char *)changed.mutableBytes)[0] ^= 127;
      [changed writeToURL:input atomically:NO];
    };
  } else if ([name isEqualToString:@"identity"]) {
    service.checkpoint = ^(NSString *point, NSURL *input, NSURL *output) {
      (void)output;
      if (![point isEqualToString:@"chunk"]) return;
      [fm removeItemAtURL:input error:nil]; [bytes writeToURL:input atomically:NO];
    };
  } else if ([name isEqualToString:@"length"]) {
    service.checkpoint = ^(NSString *point, NSURL *input, NSURL *output) {
      (void)input; if ([point isEqualToString:@"copied"]) truncate(output.fileSystemRepresentation,1);
    };
  } else if ([name isEqualToString:@"hash"]) {
    service.checkpoint = ^(NSString *point, NSURL *input, NSURL *output) {
      (void)input; if (![point isEqualToString:@"copied"]) return;
      NSMutableData *changed = [bytes mutableCopy]; ((unsigned char *)changed.mutableBytes)[0] ^= 127;
      [changed writeToURL:output atomically:NO];
    };
  } else if ([name isEqualToString:@"denied"]) {
    chmod(source.fileSystemRepresentation,0000);
  } else if ([name isEqualToString:@"companions"]) {
    [bytes writeToURL:SRPath(root,@"backup.db-wal") atomically:NO];
  } else if ([name isEqualToString:@"wal-mode"]) {
    unsigned char header[20] = "SQLite format 3"; header[18]=2;header[19]=2;
    [[NSData dataWithBytes:header length:sizeof header] writeToURL:source atomically:NO];
  } else if ([name isEqualToString:@"directory"]) {
    [fm removeItemAtURL:source error:nil]; [fm createDirectoryAtURL:source withIntermediateDirectories:NO attributes:nil error:error];
  } else if ([name isEqualToString:@"symlink"]) {
    [fm removeItemAtURL:source error:nil];
    [bytes writeToURL:SRPath(root,@"real") atomically:NO];
    symlink(SRPath(root,@"real").fileSystemRepresentation,source.fileSystemRepresentation);
  } else if ([name isEqualToString:@"multi"]) {
    NSError *rejection = nil;
    NSArray *result = [service copySelection:@[source,source] error:&rejection];
    return SRCheck(!result && rejection != nil,@"multiple-family-refused",error);
  } else { return SRCheck(NO,@"unknown-case",error); }
  NSError *rejection = nil;
  NSArray *result = [service copySelection:@[source] error:&rejection];
  if ([name isEqualToString:@"denied"]) chmod(source.fileSystemRepresentation,0600);
  if (!SRCheck(!result && rejection != nil,@"copy-must-refuse",error)) return NO;
  NSArray *remaining = [fm contentsOfDirectoryAtPath:SRPath(root,@"scratch").path error:error];
  return SRCheck(!*error && remaining.count==0,@"failure-removes-own-partial",error);
}
