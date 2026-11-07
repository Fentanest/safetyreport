package com.fentanest.community_attestation;

import android.app.Application;
import com.fentanest.app_file_storage.NativeStorage;
import com.fentanest.app_file_storage.CheckedAtomicState;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import static org.junit.Assert.*;

/** Native sibling linking from Java, with only an application Context. No
 * Activity, Flutter engine/plugin or channel registration is performed here. */
@RunWith(RobolectricTestRunner.class)
@Config(manifest=Config.NONE,application=Application.class,sdk={28,33})
public class StorageWorkerLinkTest {
    @Test public void workerCanResolveJavaFacadeWithoutEngine() throws Exception {
        Application app=RuntimeEnvironment.getApplication();
        java.util.concurrent.ExecutorService worker=java.util.concurrent.Executors.newSingleThreadExecutor();
        try {
            worker.submit(() -> {
                try (com.fentanest.app_file_storage.DatabaseCoordinator.Connection connection =
                    NativeStorage.personalDatabaseCoordinator(app.getApplicationContext(),"standalone_reports.db").openConnection()) {
                    assertNotNull(connection);
                }
                try { NativeStorage.personalDatabaseCoordinator(app,"other.db");fail(); }
                catch(IllegalArgumentException expected) { }
                assertNotNull(CheckedAtomicState.class);
            }).get(10,java.util.concurrent.TimeUnit.SECONDS);
        } finally { worker.shutdownNow(); }
    }
}
