package com.fentanest.community_attestation;
import org.junit.*;
import static org.junit.Assert.*;
import java.io.File;
import java.nio.file.Files;

/** Uses the public fence API only; also compiles before the module migration. */
public class LockPathReplacementRegressionTest {
    private final String id="11111111-1111-4111-8111-111111111111";
    @Before public void setup() throws Exception {try {Class.forName("com.fentanest.community_attestation.StorageHostLockIdentity").getMethod("install").invoke(null);}catch(ClassNotFoundException legacy){}}
    @After public void cleanup() throws Exception {try {Class.forName("com.fentanest.community_attestation.StorageHostLockIdentity").getMethod("clear").invoke(null);}catch(ClassNotFoundException legacy){}}
    @Test public void sessionOwnerCannotReenterAReplacedPath() throws Exception {
        File root=Files.createTempDirectory("session-regression-").toFile();File path=new File(root,"community_auth_session.lock");
        try {assertTrue(SessionOperationFence.acquire(root,id));Files.move(path.toPath(),new File(root,"old").toPath());Files.write(path.toPath(),new byte[0]);assertFalse(SessionOperationFence.acquire(root,id));}
        finally{SessionOperationFence.release(root,id);}
    }
    @Test public void publicationOwnerCannotReenterAReplacedPath() throws Exception {
        File root=Files.createTempDirectory("pub-regression-").toFile();File path=new File(root,"community_ownership_publication.lock");
        try {assertTrue(OwnershipPublicationFence.acquire(root,id,"engine"));Files.move(path.toPath(),new File(root,"old").toPath());Files.write(path.toPath(),new byte[0]);assertFalse(OwnershipPublicationFence.acquire(root,id,"engine"));}
        finally{OwnershipPublicationFence.release(root,id);}
    }
}
