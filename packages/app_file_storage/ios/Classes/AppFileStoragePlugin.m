#import "AppFileStoragePlugin.h"
#import <UIKit/UIKit.h>
#import "../../native/sr_storage.h"

@implementation AppFileStoragePlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel = [FlutterMethodChannel
      methodChannelWithName:@"com.fentanest.app_file_storage/darwin"
      binaryMessenger:[registrar messenger]];
  [registrar addMethodCallDelegate:[[self alloc] init] channel:channel];
}
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"environment"]) {
    NSFileManager *fm = NSFileManager.defaultManager;
    // sqflite_darwin 2.4.4 uses Documents on iOS. Report it unchanged; moving
    // an existing DB requires explicit lossless migration, not a new default.
    NSURL *documents = [fm URLsForDirectory:NSDocumentDirectory
                                 inDomains:NSUserDomainMask].firstObject;
    NSURL *support = [fm URLsForDirectory:NSApplicationSupportDirectory
                               inDomains:NSUserDomainMask].firstObject;
    result(@{@"abi": @(sr_storage_abi_version()),
             @"legacyDatabaseRoot": documents.path,
             @"applicationSupportRoot": support.path,
             @"protectedDataAvailable": @(UIApplication.sharedApplication.protectedDataAvailable)});
    return;
  }
  result(FlutterMethodNotImplemented);
}
@end
