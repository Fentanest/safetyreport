#import "document_copy_cases.h"
#import <signal.h>

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSFileManager *fm=NSFileManager.defaultManager;
    if (argc==3 && !strcmp(argv[1],"--child")) {
      NSURL *root=[NSURL fileURLWithPath:@(argv[2])];
      IOSDocumentCopy *service=SRService(root);
      service.checkpoint=^(NSString *point, NSURL *input, NSURL *output) {
        (void)input;(void)output;
        if ([point isEqualToString:@"chunk"]) {
          [@"ready" writeToURL:SRPath(root,@"ready") atomically:YES encoding:NSUTF8StringEncoding error:nil];
          for (;;) pause();
        }
      };
      NSError *error=nil;
      [service copySelection:@[SRPath(root,@"backup.db")] error:&error];
      return 2;
    }
    NSURL *base=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[@"s5-native-" stringByAppendingString:NSUUID.UUID.UUIDString]]];
    NSArray *cases=@[@"normal",@"changed",@"identity",@"length",@"hash",@"denied",@"companions",@"wal-mode",@"directory",@"symlink",@"multi",@"interrupted"];
    for (NSString *name in cases) {
      NSError *error=nil;
      if (!SRCase(name,SRPath(base,name),&error)) { fprintf(stderr,"FAIL %s: %s\n",name.UTF8String,error.description.UTF8String); return 1; }
      printf("PASS %s\n",name.UTF8String);fflush(stdout);
    }
    NSURL *root=SRPath(base,@"actual-kill");NSError *error=nil;
    [fm createDirectoryAtURL:root withIntermediateDirectories:YES attributes:nil error:&error];
    [SRBytes() writeToURL:SRPath(root,@"backup.db") atomically:NO];
    NSTask *child=[NSTask new]; child.executableURL=[NSURL fileURLWithPath:@(argv[0])];
    child.arguments=@[@"--child",root.path];
    if (![child launchAndReturnError:&error]) return 1;
    NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:15];
    while (![fm fileExistsAtPath:SRPath(root,@"ready").path] && child.running && deadline.timeIntervalSinceNow>0) [NSThread sleepForTimeInterval:0.05];
    if (![fm fileExistsAtPath:SRPath(root,@"ready").path]) { kill(child.processIdentifier,SIGKILL); return 1; }
    IOSDocumentCopy *observer=SRService(root);
    if ([observer sweepOrphans:&error] || error) { kill(child.processIdentifier,SIGKILL); return 1; }
    kill(child.processIdentifier,SIGKILL);
    [child waitUntilExit];
    if ([observer sweepOrphans:&error]!=1 || error || ![SRBytes() isEqualToData:[NSData dataWithContentsOfURL:SRPath(root,@"backup.db")]]) return 1;
    printf("PASS actual SIGKILL during native copy; live lease retained, next-process orphan cleaned, source unchanged\n");
    [fm removeItemAtURL:base error:&error];
    return error?1:0;
  }
}
