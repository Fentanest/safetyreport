#import "IOSDocumentImport.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
@interface IOSDocumentImport ()
@property(nonatomic, copy) FlutterResult pending;
@property(nonatomic, strong) NSObject<FlutterPluginRegistrar> *registrar;
@end
@implementation IOSDocumentImport
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  IOSDocumentImport *instance = [IOSDocumentImport new];
  instance.registrar = registrar;
  FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:@"com.fentanest.mysafetyreport/ios_documents" binaryMessenger:registrar.messenger];
  [registrar addMethodCallDelegate:instance channel:channel];
}
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if (![call.method isEqualToString:@"pick"]) { result(FlutterMethodNotImplemented); return; }
  if (self.pending || !self.registrar.viewController) {
    result([FlutterError errorWithCode:@"document_busy" message:@"파일 선택 창을 닫은 뒤 다시 시도해 주세요." details:nil]); return;
  }
  // Open-in-place gives a security-scoped URL. Never return it to Dart/SQLite.
  UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:NO];
  picker.delegate = self;
  picker.allowsMultipleSelection = YES;
  self.pending = result;
  UIViewController *presenter = self.registrar.viewController;
  while (presenter.presentedViewController) presenter = presenter.presentedViewController;
  [presenter presentViewController:picker animated:YES completion:nil];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
  if (self.pending) self.pending(@[]);
  self.pending = nil;
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  FlutterResult reply = self.pending;
  if (!reply) return;
  // Copy on a serial worker while the grant is alive; coordinated reads also
  // materialize cloud-provider files. A failure returns no partial selection.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *root = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"ios-documents-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
    NSError *error = nil;
    [fm createDirectoryAtURL:root withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:&error];
    NSMutableArray *files = [NSMutableArray new];
    for (NSURL *url in urls) {
      if (error) break;
      BOOL scoped = [url startAccessingSecurityScopedResource];
      @try {
        NSURL *slot = [root URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        [fm createDirectoryAtURL:slot withIntermediateDirectories:YES attributes:nil error:&error];
        if (error) break;
        NSURL *destination = [slot URLByAppendingPathComponent:url.lastPathComponent];
        NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        __block NSError *copyError = nil;
        [coordinator coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges error:&error byAccessor:^(NSURL *readURL) {
          NSNumber *regular = nil;
          [readURL getResourceValue:&regular forKey:NSURLIsRegularFileKey error:&copyError];
          if (!regular.boolValue) {
            if (!copyError) copyError = [NSError errorWithDomain:@"IOSDocumentImport" code:1 userInfo:nil];
            return;
          }
          [fm copyItemAtURL:readURL toURL:destination error:&copyError];
        }];
        if (!error) error = copyError;
        if (!error) [files addObject:@{@"path":destination.path, @"name":url.lastPathComponent, @"size":@([[fm attributesOfItemAtPath:destination.path error:&error] fileSize])}];
      } @finally {
        if (scoped) [url stopAccessingSecurityScopedResource];
      }
    }
    if (error) [fm removeItemAtURL:root error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
      self.pending = nil;
      if (error) reply([FlutterError errorWithCode:@"document_copy_failed" message:@"파일을 가져오지 못했어요. 파일 앱에서 내려받은 뒤 다시 선택해 주세요." details:nil]);
      else reply(files);
    });
  });
}
@end
