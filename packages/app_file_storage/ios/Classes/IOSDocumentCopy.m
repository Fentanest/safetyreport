#import "IOSDocumentCopy.h"
#import <CommonCrypto/CommonDigest.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <TargetConditionals.h>

static NSString *const provenance = @"IOS-DOCUMENT-SCRATCH-V2\n";
static NSError *failure(NSInteger code) {
  return [NSError errorWithDomain:@"IOSDocumentCopy" code:code userInfo:@{
    NSLocalizedDescriptionKey: code == 2
      ? @"백업과 함께 쓰는 다른 자료가 있어 가져오지 않았어요. 이 앱에서 백업을 새로 만든 뒤 파일 하나를 선택해 주세요."
      : @"파일이 바뀌었거나 끝까지 읽지 못해 가져오지 않았어요. 파일 앱에서 내려받은 뒤 다시 선택해 주세요."
  }];
}
static BOOL sameStat(struct stat a, struct stat b) {
  return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
    a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
    a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}
static NSData *digest(int fd, NSError **error) {
  if (lseek(fd, 0, SEEK_SET) < 0) { *error = failure(1); return nil; }
  CC_SHA256_CTX ctx; CC_SHA256_Init(&ctx);
  unsigned char buffer[65536], output[CC_SHA256_DIGEST_LENGTH]; ssize_t n;
  while ((n = read(fd, buffer, sizeof buffer)) != 0) {
    if (n < 0) { if (errno == EINTR) continue; *error = failure(1); return nil; }
    CC_SHA256_Update(&ctx, buffer, (CC_LONG)n);
  }
  CC_SHA256_Final(output, &ctx);
  return [NSData dataWithBytes:output length:sizeof output];
}
static BOOL noCompanions(NSURL *url, int fd, NSError **error) {
  // Unlike independent main/WAL copies, a single closed snapshot cannot mix
  // generations. Refuse even empty companions, and fail closed on denied probe.
  for (NSString *suffix in @[@"-wal", @"-shm", @"-journal"]) {
    struct stat info;
    if (!lstat([url.path stringByAppendingString:suffix].fileSystemRepresentation, &info) || errno != ENOENT) {
      *error = failure(2); return NO;
    }
  }
  unsigned char header[20]; ssize_t n = pread(fd, header, sizeof header, 0);
  if (n < 0) { *error = failure(1); return NO; }
  if (n == sizeof header && !memcmp(header, "SQLite format 3\0", 16) && (header[18] != 1 || header[19] != 1)) {
    *error = failure(2); return NO;
  }
  return YES;
}
@interface IOSDocumentCopy ()
@property(nonatomic, strong) NSURL *directory;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *leases;
@end
@implementation IOSDocumentCopy
+ (instancetype)shared {
  static IOSDocumentCopy *value; static dispatch_once_t once;
  dispatch_once(&once, ^{ value = [[self alloc] initWithDirectory:
    [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"ios-document-import-v2" isDirectory:YES]]; });
  return value;
}
- (instancetype)initWithDirectory:(NSURL *)directory {
  if ((self = [super init])) { _directory = directory; _leases = [NSMutableDictionary new]; }
  return self;
}
- (void)dealloc { for (NSDictionary *lease in _leases.allValues) close([lease[@"fd"] intValue]); }
- (BOOL)prepare:(NSError **)error {
  NSFileManager *fm = NSFileManager.defaultManager;
  if (![fm createDirectoryAtURL:self.directory withIntermediateDirectories:YES attributes:nil error:error]) return NO;
  struct stat st;
  if (lstat(self.directory.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode)) { *error = failure(1); return NO; }
#if TARGET_OS_IPHONE
  return [fm setAttributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:self.directory.path error:error];
#else
  return YES;
#endif
}
- (NSUInteger)sweepOrphans:(NSError **)error {
  @synchronized (self) {
    if (![self prepare:error]) return 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSURL *> *entries = [fm contentsOfDirectoryAtURL:self.directory includingPropertiesForKeys:nil options:0 error:error];
    NSUInteger count = 0;
    for (NSURL *root in entries) {
      if (![[NSUUID alloc] initWithUUIDString:root.lastPathComponent]) continue;
      struct stat st;
      if (lstat(root.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode)) continue;
      NSURL *marker = [root URLByAppendingPathComponent:@".origin"];
      if (lstat(marker.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1) continue;
      if (![[NSString stringWithContentsOfURL:marker encoding:NSUTF8StringEncoding error:nil] isEqualToString:provenance]) continue;
      NSURL *lock = [root URLByAppendingPathComponent:@".lease"];
      int fd = open(lock.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
      if (fd < 0) continue;
      struct stat opened;
      if (fstat(fd, &opened) || !S_ISREG(opened.st_mode) || opened.st_nlink != 1 ||
          lstat(lock.fileSystemRepresentation, &st) || opened.st_ino != st.st_ino || opened.st_dev != st.st_dev) { close(fd); continue; }
      if (flock(fd, LOCK_EX | LOCK_NB)) { close(fd); continue; }
      // Only our versioned, never-persisted initial scratch is swept. A live
      // selection (including another engine/process) still holds this flock.
      if ([fm removeItemAtURL:root error:error]) count++;
      flock(fd, LOCK_UN); close(fd);
      if (*error) break;
    }
    return count;
  }
}
- (BOOL)releasePaths:(NSArray<NSString *> *)paths error:(NSError **)error {
  @synchronized (self) {
    for (NSString *root in self.leases.allKeys) {
      NSDictionary *lease = self.leases[root];
      if (![paths containsObject:lease[@"path"]]) continue;
      if (![NSFileManager.defaultManager removeItemAtPath:root error:error]) return NO;
      close([lease[@"fd"] intValue]); [self.leases removeObjectForKey:root];
    }
    return YES;
  }
}
- (BOOL)copyURL:(NSURL *)source to:(NSURL *)destination error:(NSError **)error {
  int input = open(source.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (input < 0) { *error = failure(1); return NO; }
  int output = -1; BOOL ok = NO;
  @try {
    struct stat before, after, named, copied, namedCopy;
    if (fstat(input, &before) || !S_ISREG(before.st_mode) ||
        lstat(source.fileSystemRepresentation, &named) || !sameStat(before, named) ||
        !noCompanions(source, input, error)) { if (!*error) *error = failure(1); return NO; }
    NSData *originalHash = digest(input, error);
    if (!originalHash || lseek(input, 0, SEEK_SET) < 0) { if (!*error) *error = failure(1); return NO; }
    output = open(destination.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (output < 0) { *error = failure(1); return NO; }
    unsigned char buffer[65536]; ssize_t n;
    while ((n = read(input, buffer, sizeof buffer)) != 0) {
      if (n < 0) { if (errno == EINTR) continue; *error = failure(1); return NO; }
      ssize_t offset = 0;
      while (offset < n) {
        ssize_t wrote = write(output, buffer + offset, (size_t)(n - offset));
        if (wrote < 0 && errno == EINTR) continue;
        if (wrote <= 0) { *error = failure(1); return NO; }
        offset += wrote;
      }
      if (self.checkpoint) self.checkpoint(@"chunk", source, destination);
    }
    if (self.checkpoint) self.checkpoint(@"copied", source, destination);
    if (fsync(output) || fstat(input, &after) || fstat(output, &copied) ||
        lstat(source.fileSystemRepresentation, &named) || !sameStat(before, after) ||
        !sameStat(before, named) || before.st_size != copied.st_size ||
        lstat(destination.fileSystemRepresentation, &namedCopy) || !sameStat(copied, namedCopy) ||
        ![originalHash isEqualToData:digest(output, error)] ||
        ![originalHash isEqualToData:digest(input, error)] ||
        !noCompanions(source, input, error) || fstat(input, &after) ||
        lstat(source.fileSystemRepresentation, &named) || !sameStat(before, after) || !sameStat(before, named) ||
        fstat(output, &namedCopy) || !sameStat(copied, namedCopy) ||
        lstat(destination.fileSystemRepresentation, &namedCopy) || !sameStat(copied, namedCopy)) {
      if (!*error) *error = failure(1); return NO;
    }
    ok = YES;
  } @finally {
    if (output >= 0 && close(output) && ok) { *error = failure(1); ok = NO; }
    if (close(input) && ok) { *error = failure(1); ok = NO; }
  }
  return ok;
}
- (NSArray<NSDictionary *> *)copySelection:(NSArray<NSURL *> *)urls error:(NSError **)error {
  @synchronized (self) {
    if (urls.count != 1 || [urls.firstObject.lastPathComponent.lowercaseString hasSuffix:@"-wal"] ||
        [urls.firstObject.lastPathComponent.lowercaseString hasSuffix:@"-shm"] ||
        [urls.firstObject.lastPathComponent.lowercaseString hasSuffix:@"-journal"]) { *error = failure(2); return nil; }
    if (![self prepare:error]) return nil;
    NSURL *root = [self.directory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtURL:root withIntermediateDirectories:NO attributes:nil error:error]) return nil;
    int lease = open([root URLByAppendingPathComponent:@".lease"].fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lease < 0 || flock(lease, LOCK_EX | LOCK_NB)) {
      if (lease >= 0) close(lease); *error = failure(1); [fm removeItemAtURL:root error:nil]; return nil;
    }
    NSURL *source = urls.firstObject;
    NSURL *slot = [root URLByAppendingPathComponent:@"data" isDirectory:YES];
    NSURL *destination = [slot URLByAppendingPathComponent:source.lastPathComponent];
    BOOL scoped = [source startAccessingSecurityScopedResource];
    @try {
      [provenance writeToURL:[root URLByAppendingPathComponent:@".origin"] atomically:YES encoding:NSUTF8StringEncoding error:error];
      if (!*error) [fm createDirectoryAtURL:slot withIntermediateDirectories:NO attributes:nil error:error];
      if (!*error) {
        NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        __block NSError *copyError = nil;
        [coordinator coordinateReadingItemAtURL:source options:0 error:error byAccessor:^(NSURL *readURL) {
          [self copyURL:readURL to:destination error:&copyError];
        }];
        if (!*error) *error = copyError;
      }
      if (!*error) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:destination.path error:error];
        if (!*error) {
          self.leases[root.path] = @{@"fd":@(lease), @"path":destination.path};
          return @[@{@"path":destination.path, @"name":source.lastPathComponent, @"size":attributes[NSFileSize]}];
        }
      }
    } @finally {
      if (scoped) [source stopAccessingSecurityScopedResource];
      if (!self.leases[root.path]) { [fm removeItemAtURL:root error:nil]; close(lease); }
    }
    return nil;
  }
}
@end
