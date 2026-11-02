package com.fentanest.community_attestation;

import org.junit.Test;
import static org.junit.Assert.*;
import java.io.File;
import java.nio.file.Files;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.TimeUnit;

public class SessionOperationFenceTest {
    private static final String A = "11111111-1111-4111-8111-111111111111";
    private static final String B = "22222222-2222-4222-8222-222222222222";
    @Test public void ownerOnlyReleaseAndEngineExclusion() throws Exception {
        File root = Files.createTempDirectory("session-fence-").toFile();
        try {
            assertTrue(SessionOperationFence.acquire(root,A));
            assertTrue(SessionOperationFence.acquire(root,A));
            assertFalse(SessionOperationFence.acquire(root,B));
            SessionOperationFence.release(root,B);
            assertFalse(SessionOperationFence.acquire(root,B));
            SessionOperationFence.release(root,A);
            assertTrue(SessionOperationFence.acquire(root,B));
        } finally { SessionOperationFence.release(root,A); SessionOperationFence.release(root,B); }
    }
    public static class Child {
        public static void main(String[] args) throws Exception {
            File root = new File(args[0]);
            boolean ok = SessionOperationFence.acquire(root,A);
            Files.write(new File(root,"ready").toPath(),Boolean.toString(ok).getBytes(StandardCharsets.UTF_8));
            if (ok) System.in.read();
        }
    }
    private static Process child(File root) throws Exception {
        // Gradle's worker java.class.path may only contain its launcher jar. Keep
        // the real child process, and explicitly include the test + product code.
        String childClasspath = System.getProperty("java.class.path") + File.pathSeparator +
            new File(SessionOperationFenceTest.class.getProtectionDomain().getCodeSource().getLocation().toURI()).getPath() + File.pathSeparator +
            new File(SessionOperationFence.class.getProtectionDomain().getCodeSource().getLocation().toURI()).getPath();
        return new ProcessBuilder(new File(System.getProperty("java.home"),"bin/java").getPath(),
            "-cp",childClasspath,Child.class.getName(),root.getPath())
            .redirectErrorStream(true).start();
    }
    private static void ready(File root, Process process) throws Exception {
        long until = System.nanoTime()+TimeUnit.SECONDS.toNanos(10);
        while((!new File(root,"ready").exists() || new File(root,"ready").length()==0) && process.isAlive() && System.nanoTime()<until) Thread.sleep(10);
        assertTrue("child reached acquisition",new File(root,"ready").exists() && new File(root,"ready").length()>0);
    }
    @Test public void processDeathReleasesDescriptorWithoutTimeout() throws Exception {
        File root=Files.createTempDirectory("session-fence-death-").toFile();
        Process process=child(root);
        try {
            ready(root,process);
            assertEquals("true",new String(Files.readAllBytes(new File(root,"ready").toPath()),StandardCharsets.UTF_8));
            assertFalse(SessionOperationFence.acquire(root,B));
            process.destroyForcibly();assertTrue(process.waitFor(10,TimeUnit.SECONDS));
            assertTrue(SessionOperationFence.acquire(root,B));
        } finally { process.destroyForcibly(); SessionOperationFence.release(root,B); }
    }
    @Test public void separateProcessCannotEnterLiveWriter() throws Exception {
        File root=Files.createTempDirectory("session-fence-process-").toFile();
        assertTrue(SessionOperationFence.acquire(root,B));
        Process process=child(root);
        try {
            ready(root,process);assertEquals("false",new String(Files.readAllBytes(new File(root,"ready").toPath()),StandardCharsets.UTF_8));
        } finally { process.destroyForcibly(); SessionOperationFence.release(root,B); }
    }
    @Test public void invalidOwnerDoesNotAcquire() throws Exception {
        File root=Files.createTempDirectory("session-fence-invalid-").toFile();
        try { SessionOperationFence.acquire(root,"invalid");fail("invalid token"); }
        catch(IllegalArgumentException expected) { assertTrue(SessionOperationFence.acquire(root,A)); }
        finally { SessionOperationFence.release(root,A); }
    }
}
