#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Initial, disposable document-provider scratch only. Never owns a live DB or
/// prepared-imports. A returned selection holds its scratch lease until release.
@interface IOSDocumentCopy : NSObject
+ (instancetype)shared;
- (instancetype)initWithDirectory:(NSURL *)directory;
- (nullable NSArray<NSDictionary *> *)copySelection:(NSArray<NSURL *> *)urls
                                             error:(NSError **)error;
- (BOOL)releasePaths:(NSArray<NSString *> *)paths error:(NSError **)error;
- (NSUInteger)sweepOrphans:(NSError **)error;
/// Test dependency injection, never exposed on a Flutter channel. The production
/// singleton has no checkpoint. Tests exercise this exact implementation.
@property(nonatomic, copy, nullable) void (^checkpoint)(NSString *point, NSURL *source, NSURL *destination);
@end
NS_ASSUME_NONNULL_END
