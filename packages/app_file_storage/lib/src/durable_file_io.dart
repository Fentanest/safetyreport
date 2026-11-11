import 'dart:typed_data';

/// Immutable identity of an open, checked native handle. Device is the Darwin
/// volume/device value, not a Linux mount ID. The owning handle pins its inode.
class FileIdentity {
  const FileIdentity(this.device, this.inode, this.size, this.links);
  final int device, inode, size, links;
}

/// Root-relative checked IO. Implementations own descriptors and keep their
/// platform ABI private. Handles are opaque; close consumes even on IO failure
/// except an explicit busy result. Family admission is a separate platform duty.
abstract interface class DurableFileIo {
  Future<int> open(String relativePath, int purpose);
  Future<void> close(int handle);
  Future<FileIdentity> identity(int handle);
  Future<void> matches(String path, int handle);
  Future<Uint8List> read(int handle, {int length = 65536});
  Future<void> write(int handle, Uint8List bytes);
  Future<void> sync(int handle);
  Future<void> syncRoot();
  Future<void> mkdir(String path);
  Future<void> rename(String from, String to);
  Future<void> unlink(String path);
}
