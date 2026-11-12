#import "IOSDocumentImport.h"
#import "IOSDocumentCopy.h"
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
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSError *error = nil;
    [[IOSDocumentCopy shared] sweepOrphans:&error];
    if (error) NSLog(@"document_scratch_cleanup_deferred");
  });
}
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"release"]) {
    NSArray *paths = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments[@"paths"] : nil;
    if (![paths isKindOfClass:NSArray.class]) { result([FlutterError errorWithCode:@"document_argument" message:@"파일을 정리하지 못했어요." details:nil]); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      NSError *error = nil;
      [[IOSDocumentCopy shared] releasePaths:paths error:&error];
      dispatch_async(dispatch_get_main_queue(), ^{
        if (error) result([FlutterError errorWithCode:@"document_cleanup" message:@"임시 파일을 정리하지 못했어요. 앱을 다시 열면 정리해요." details:nil]);
        else result(nil);
      });
    });
    return;
  }
  if (![call.method isEqualToString:@"pick"]) { result(FlutterMethodNotImplemented); return; }
  if (self.pending || !self.registrar.viewController) {
    result([FlutterError errorWithCode:@"document_busy" message:@"파일 선택 창을 닫은 뒤 다시 시도해 주세요." details:nil]); return;
  }
  // Open-in-place gives a security-scoped URL. Never return it to Dart/SQLite.
  UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:NO];
  picker.delegate = self;
  picker.allowsMultipleSelection = NO;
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
  // Scope, whole-copy verification and scratch lifetime share one native layer.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *error = nil;
    NSArray *files = [[IOSDocumentCopy shared] copySelection:urls error:&error];
    dispatch_async(dispatch_get_main_queue(), ^{
      self.pending = nil;
      if (error) reply([FlutterError errorWithCode:@"document_copy_failed" message:[error.domain isEqualToString:@"IOSDocumentCopy"] ? error.localizedDescription : @"파일을 가져오지 못했어요. 파일 앱에서 내려받은 뒤 다시 선택해 주세요." details:nil]);
      else reply(files);
    });
  });
}
@end
