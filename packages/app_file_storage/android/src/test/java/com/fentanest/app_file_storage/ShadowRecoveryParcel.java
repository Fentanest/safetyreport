package com.fentanest.app_file_storage;

import android.os.ParcelFileDescriptor;
import java.io.FileDescriptor;
import java.io.IOException;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.shadows.ShadowParcelFileDescriptor;

@Implements(ParcelFileDescriptor.class)
public final class ShadowRecoveryParcel extends ShadowParcelFileDescriptor {
    // Robolectric's default dup builds a wrapper without a backing file.
    @Implementation
    protected static ParcelFileDescriptor dup(FileDescriptor fd) throws IOException {
        return ShadowRecoveryOs.duplicate(fd);
    }
}
