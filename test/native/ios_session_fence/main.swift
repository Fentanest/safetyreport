import Foundation
import Darwin

// Subprocess probes share the production fence and C OFD implementation.
if CommandLine.arguments.count > 2 {
  let root = URL(fileURLWithPath: CommandLine.arguments[2])
  let acquired = try SessionOperationFence.acquire(root: root, id: "33333333-3333-4333-8333-333333333333")
  print(acquired ? "ACQUIRED" : "BUSY")
  fflush(stdout)
  if CommandLine.arguments[1] == "hold" && acquired { while true { pause() } }
  exit(acquired ? 0 : 2)
}
let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("s2-fence-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let a = "11111111-1111-4111-8111-111111111111"
let b = "22222222-2222-4222-8222-222222222222"
func check(_ v: Bool, _ label: String) { if !v { fatalError(label) }; print("PASS \(label)") }
check(try SessionOperationFence.acquire(root: root, id: a), "first actual callback")
check(try SessionOperationFence.acquire(root: root, id: a), "same callback idempotent")
check(try !SessionOperationFence.acquire(root: root, id: b), "other engine blocked")
try SessionOperationFence.release(root: root, id: b)
check(try !SessionOperationFence.acquire(root: root, id: b), "foreign release cannot unlock")
usleep(50000)
check(try !SessionOperationFence.acquire(root: root, id: b), "time does not unlock")
try SessionOperationFence.release(root: root, id: a)
check(try SessionOperationFence.acquire(root: root, id: b), "actual end admits next callback")
try SessionOperationFence.release(root: root, id: b)
do { _ = try SessionOperationFence.acquire(root: root, id: "invalid"); fatalError("invalid accepted") } catch { print("PASS invalid rejected") }
check(try SessionOperationFence.acquire(root: root, id: a), "reacquire")
try FileManager.default.moveItem(at: root.appendingPathComponent("community_auth_session.lock"), to: root.appendingPathComponent("moved.lock"))
FileManager.default.createFile(atPath: root.appendingPathComponent("community_auth_session.lock").path, contents: Data())
do { _ = try SessionOperationFence.acquire(root: root, id: a); fatalError("replacement accepted") } catch { print("PASS path replacement rejected") }
do { _ = try SessionOperationFence.acquire(root: root, id: b); fatalError("fault not sticky") } catch { print("PASS fault sticky") }
