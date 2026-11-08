package com.fentanest.community_attestation;

import org.junit.Test;
import org.junit.Before;
import org.junit.After;
import static org.junit.Assert.*;
import java.io.File;
import java.nio.file.Files;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.concurrent.*;

public class PublicationLockStorageTest {
    private static final String A="11111111-1111-4111-8111-111111111111";
    private static final String B="22222222-2222-4222-8222-222222222222";
    @Before public void setup(){StorageHostLockIdentity.install();}
    @After public void cleanup(){StorageHostLockIdentity.clear();}
    @Test public void detachReleasesOnlyItsEngineAndNeverChangesLockInode() throws Exception {
        File root=Files.createTempDirectory("pub-lock-").toFile();File file=new File(root,"community_ownership_publication.lock");
        Files.write(file.toPath(),"preserve contents".getBytes());Object inode=Files.readAttributes(file.toPath(),BasicFileAttributes.class).fileKey();
        String engine="engine-"+java.util.UUID.randomUUID();
        try {
            assertTrue(OwnershipPublicationFence.acquire(root,A,engine));
            assertTrue(OwnershipPublicationFence.acquire(root,A,engine));
            OwnershipPublicationFence.releaseEngine("other-"+engine);
            assertFalse(OwnershipPublicationFence.acquire(root,B,"new-"+engine));
            OwnershipPublicationFence.release(root,B);
            assertFalse(OwnershipPublicationFence.acquire(root,B,"new-"+engine));
            OwnershipPublicationFence.releaseEngine(engine);
            assertTrue(OwnershipPublicationFence.acquire(root,B,"new-"+engine));
            assertEquals(inode,Files.readAttributes(file.toPath(),BasicFileAttributes.class).fileKey());
            assertEquals("preserve contents",new String(Files.readAllBytes(file.toPath())));
        }finally{OwnershipPublicationFence.release(root,A);OwnershipPublicationFence.release(root,B);}
    }
    @Test public void queuedAcquireCannotRegisterAfterDetach() throws Exception {
        File root=Files.createTempDirectory("pub-queued-").toFile();String engine="queued-"+java.util.UUID.randomUUID();
        ExecutorService worker=Executors.newSingleThreadExecutor();CountDownLatch queued=new CountDownLatch(1);Future<Boolean> result;
        try {
            synchronized(OwnershipPublicationFence.class) {
                result=worker.submit(()->{queued.countDown();return OwnershipPublicationFence.acquire(root,A,engine);});
                assertTrue(queued.await(2,TimeUnit.SECONDS));OwnershipPublicationFence.releaseEngine(engine);
            }
            try {result.get(5,TimeUnit.SECONDS);fail("detached acquire");}
            catch(ExecutionException expected){assertTrue(expected.getCause() instanceof IllegalStateException);}
            assertFalse(new File(root,"community_ownership_publication.lock").exists());
        }finally{worker.shutdownNow();OwnershipPublicationFence.release(root,A);}
    }
    @Test public void aliasesShareOwnershipAndLinksBelowRootCannotBeOpened() throws Exception {
        File dir=Files.createTempDirectory("pub-alias-").toFile();File root=new File(dir,"real");assertTrue(root.mkdir());
        File alias=new File(dir,"alias");Files.createSymbolicLink(alias.toPath(),root.toPath());
        try {assertTrue(SessionOperationFence.acquire(alias,A));assertTrue(SessionOperationFence.acquire(root,A));}
        finally{SessionOperationFence.release(root,A);}
        File victim=new File(dir,"victim");Files.write(victim.toPath(),"keep".getBytes());
        File name=new File(root,"community_ownership_publication.lock");Files.createSymbolicLink(name.toPath(),victim.toPath());
        try{OwnershipPublicationFence.acquire(root,A,"link");fail("link");}catch(java.io.IOException expected){}
        assertEquals("keep",new String(Files.readAllBytes(victim.toPath())));
    }
    @Test public void replacedSessionPathCannotPretendItsOwnerIsStillValid() throws Exception {
        File root=Files.createTempDirectory("session-replaced-").toFile();File path=new File(root,"community_auth_session.lock");
        try {
            assertTrue(SessionOperationFence.acquire(root,A));Files.move(path.toPath(),new File(root,"old.lock").toPath());Files.write(path.toPath(),new byte[0]);
            assertFalse(SessionOperationFence.acquire(root,A));assertFalse(SessionOperationFence.acquire(root,B));
            SessionOperationFence.release(root,A);assertTrue(SessionOperationFence.acquire(root,B));
        }finally{SessionOperationFence.release(root,A);SessionOperationFence.release(root,B);}
    }    @Test public void acquisitionFailureClosesTheDescriptorAndDoesNotCreateAnOwner() throws Exception {
        File root=Files.createTempDirectory("failed-lock-").toFile();
        StorageHostLockIdentity real=new StorageHostLockIdentity();final java.io.RandomAccessFile[] opened={null};
        com.fentanest.app_file_storage.NativeFileLocks.identityForTest=new com.fentanest.app_file_storage.NativeFileLocks.Identity() {
            public String path(File f) throws java.io.IOException{return real.path(f);}
            public boolean isLink(File f) throws java.io.IOException{return real.isLink(f);}
            public String descriptor(java.io.RandomAccessFile f) throws java.io.IOException {opened[0]=f;throw new java.io.IOException("fstat failure");}
        };
        try{SessionOperationFence.acquire(root,A);fail("fstat");}catch(java.io.IOException expected){}
        assertNotNull(opened[0]);assertFalse(opened[0].getChannel().isOpen());StorageHostLockIdentity.install();
        try {assertTrue(SessionOperationFence.acquire(root,B));}finally{SessionOperationFence.release(root,B);}
    }

}
