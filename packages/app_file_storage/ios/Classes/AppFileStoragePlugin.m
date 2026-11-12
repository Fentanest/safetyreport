#import "AppFileStoragePlugin.h"
#import "IOSDocumentImport.h"
#import <UIKit/UIKit.h>
#import "../../native/sr_storage.h"

@interface AppFileStoragePlugin ()
@property(nonatomic, assign) uint64_t storageOwner;
@property(nonatomic, assign) int registrationError;
@end

@implementation AppFileStoragePlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  [IOSDocumentImport registerWithRegistrar:registrar];
  FlutterMethodChannel *channel = [FlutterMethodChannel
      methodChannelWithName:@"com.fentanest.app_file_storage/darwin"
      binaryMessenger:[registrar messenger]];
  AppFileStoragePlugin *instance = [[self alloc] init];
  instance.registrationError = sr_owner_register(&instance->_storageOwner);
  [registrar addMethodCallDelegate:instance channel:channel];
  // Flutter only delivers detachFromEngineForRegistrar to published plugins.
  [registrar publish:instance];
}
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"environment"]) {
    if (self.registrationError) {
      result([FlutterError errorWithCode:@"storage_owner_registration"
                                message:@"자료 저장 연결을 등록하지 못했어요."
                                details:@(self.registrationError)]);
      return;
    }
    uint32_t ownerState = 0;
    int ownerError = sr_owner_state(self.storageOwner, &ownerState);
    if (ownerError || ownerState != 0) {
      result([FlutterError errorWithCode:@"storage_owner_detached"
                                message:@"자료 저장 연결이 종료되었어요."
                                details:@(ownerError)]);
      return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    // sqflite_darwin 2.4.4 uses Documents on iOS. Report it unchanged; moving
    // an existing DB requires explicit lossless migration, not a new default.
    NSURL *documents = [fm URLsForDirectory:NSDocumentDirectory
                                 inDomains:NSUserDomainMask].firstObject;
    NSURL *support = [fm URLsForDirectory:NSApplicationSupportDirectory
                               inDomains:NSUserDomainMask].firstObject;
    result(@{@"abi": @(sr_storage_abi_version()),
             @"owner": [NSString stringWithFormat:@"%016llx", (unsigned long long)self.storageOwner],
             @"legacyDatabaseRoot": documents.path,
             @"applicationSupportRoot": support.path,
             @"protectedDataAvailable": @(UIApplication.sharedApplication.protectedDataAvailable)});
    return;
  }
  result(FlutterMethodNotImplemented);
}
- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  (void)registrar;
  // EBUSY closes admission. Last native worker ticket marks detached; neither
  // callback nor barrier completion is proof that SQLite has actually closed.
  if (self.storageOwner) sr_owner_detach(self.storageOwner);
}
- (void)dealloc {
  if (self.storageOwner) sr_owner_detach(self.storageOwner);
}
@end
