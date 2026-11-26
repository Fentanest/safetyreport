package com.fentanest.community_attestation;

import java.io.File;
import com.fentanest.app_file_storage.NativeFileLocks;
import java.io.IOException;
import java.util.HashMap;
import java.util.Map;

/** Non-expiring OS lock shared by engines/processes. Pending secure writes must
 * never outlive a timed lease. Engine detach does not unlock a live writer;
 * process death closes the descriptor and the OS releases the lock. */
public final class SessionOperationFence {
    private static final class Held {
        final String id;
        final String engine;
        final NativeFileLocks.Handle descriptor;
        Held(String id, String engine, NativeFileLocks.Handle descriptor) {
            this.id = id;
            this.engine = engine;
            this.descriptor = descriptor;
        }
    }
    private static final Map<String, Held> held = new HashMap<>();
    private SessionOperationFence() {}
    private static String path(File root) throws IOException {
        return new File(root, "community_auth_session.lock").getCanonicalPath();
    }
    public static boolean acquire(File root, String id) throws IOException {
        return acquire(root, id, null);
    }
    public static synchronized boolean acquire(File root, String id, String engine) throws IOException {
        if (!id.matches("[0-9a-f-]{36}")) throw new IllegalArgumentException("session_owner_invalid");
        String path = path(root);
        Held current = held.get(path);
        if (current != null) return current.id.equals(id) && java.util.Objects.equals(current.engine, engine) && current.descriptor.valid();
        NativeFileLocks.Handle descriptor=NativeFileLocks.tryAcquire(root,"community_auth_session.lock");
        if(descriptor==null)return false;
        held.put(path, new Held(id, engine, descriptor));
        return true;
    }
    static synchronized String requireEngineHold(File root, String engine) throws IOException {
        Held current = held.get(path(root));
        if (current == null || !engine.equals(current.engine) || !current.descriptor.valid()) {
            throw new IOException("session_owner_changed");
        }
        return current.id;
    }
    public static synchronized void release(File root, String id) throws IOException {
        String path = path(root);
        Held current = held.get(path);
        if (current == null || !current.id.equals(id)) return;
        try {current.descriptor.close();} finally {held.remove(path);}
    }
}
