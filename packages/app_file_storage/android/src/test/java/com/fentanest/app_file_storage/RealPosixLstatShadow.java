package com.fentanest.app_file_storage;

import android.system.ErrnoException;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.shadows.ShadowPosix;

/** API 24-25 uses the static Posix bridge rather than Linux's instance bridge. */
@Implements(className = "libcore.io.Posix", isInAndroidSdk = false, maxSdk = 25)
public class RealPosixLstatShadow extends ShadowPosix {
    @Implementation
    protected static Object fstat(java.io.FileDescriptor fd) throws ErrnoException {
        return RealLstatShadowKt.realFstat(fd);
    }
    @Implementation
    protected static Object lstat(String path) throws ErrnoException {
        return RealLstatShadowKt.realLstat(path);
    }
}
