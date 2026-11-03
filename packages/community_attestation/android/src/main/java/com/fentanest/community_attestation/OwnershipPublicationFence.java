package com.fentanest.community_attestation;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.channels.FileLock;
import java.nio.channels.OverlappingFileLockException;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Map;

/**
 * D95/D100 `community_ownership_publication` resource: ONE exclusive lock per
 * physical files directory, shared by every Flutter engine of the process (the
 * JVM singleton map below) and by other processes (the file lock). It only
 * serialises ownership snapshot PUBLICATION against the final HTTP submission
 * window. It is not a write grant, auth generation or server authority.
 *
 * Never taken over by a TTL: the lease ends with its owner. Lease owners are
 * remembered per engine so a detached engine releases what it still holds
 * (the Dart side holds it only for one short synchronous window); process death
 * closes the descriptor and the OS drops the lock.
 */
public final class OwnershipPublicationFence {
    private static final class Held {
        final String id;
        final String engine;
        final RandomAccessFile file;
        final FileLock lock;
        Held(String id, String engine, RandomAccessFile file, FileLock lock) {
            this.id = id; this.engine = engine; this.file = file; this.lock = lock;
        }
    }
    private static final Map<String, Held> held = new HashMap<>();
    /** Engines whose lifecycle ended. Guarded by the SAME monitor as [held], so
     * an acquire that was queued on the lock executor BEFORE the detach cannot
     * register a lease for a dead engine AFTER it (EM-P2-I). Engine ids are
     * never reused (one random id per plugin instance). */
    private static final java.util.Set<String> detached = new HashSet<>();
    private OwnershipPublicationFence() {}
    private static String path(File root) throws IOException {
        return new File(root, "community_ownership_publication.lock").getCanonicalPath();
    }
    /** Non-blocking: true when [id] holds (or already held) the lock. */
    public static synchronized boolean acquire(File root, String id, String engine) throws IOException {
        if (!id.matches("[0-9a-f-]{36}")) throw new IllegalArgumentException("publication_owner_invalid");
        // A detached engine can never run its Dart `finally`/release: refuse.
        if (detached.contains(engine)) throw new IllegalStateException("publication_engine_detached");
        String path = path(root);
        Held current = held.get(path);
        if (current != null) return current.id.equals(id);
        RandomAccessFile file = new RandomAccessFile(path, "rw");
        FileLock lock;
        try { lock = file.getChannel().tryLock(); }
        catch (OverlappingFileLockException busy) { file.close(); return false; }
        catch (IOException failure) { file.close(); throw failure; }
        if (lock == null) { file.close(); return false; }
        held.put(path, new Held(id, engine, file, lock));
        return true;
    }
    public static synchronized void release(File root, String id) throws IOException {
        String path = path(root);
        Held current = held.get(path);
        if (current == null || !current.id.equals(id)) return;
        try { current.lock.release(); }
        finally { held.remove(path); current.file.close(); }
    }
    /** Engine detach: releases only leases that this engine still holds. */
    public static synchronized void releaseEngine(String engine) {
        detached.add(engine);
        Iterator<Map.Entry<String, Held>> it = held.entrySet().iterator();
        while (it.hasNext()) {
            Held h = it.next().getValue();
            if (!h.engine.equals(engine)) continue;
            try { h.lock.release(); } catch (IOException ignored) {}
            try { h.file.close(); } catch (IOException ignored) {}
            it.remove();
        }
    }
}
