package com.fentanest.community_attestation;

import com.fentanest.app_file_storage.NativeFileLocks;
import java.io.File;
import java.io.FileDescriptor;
import java.io.RandomAccessFile;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Paths;
import java.util.Map;

/** Real Linux path/fd inode proof. Unsafe is TEST ONLY to obtain the JDK fd
 * without opening java.base; production uses Android Os.lstat/fstat. */
public final class StorageHostLockIdentity implements NativeFileLocks.Identity {
    private static final Object unsafe;
    private static final java.lang.reflect.Method getInt;
    private static final long offset;
    static {
        try {
            Class<?> type=Class.forName("sun.misc.Unsafe");
            java.lang.reflect.Field f=type.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=f.get(null);
            offset=(Long)type.getMethod("objectFieldOffset",java.lang.reflect.Field.class).invoke(unsafe,FileDescriptor.class.getDeclaredField("fd"));
            getInt=type.getMethod("getInt",Object.class,long.class);
        } catch(Exception e){throw new ExceptionInInitializerError(e);}
    }
    private static String identity(java.nio.file.Path path,LinkOption... options) throws IOException {
        Map<String,Object> a=Files.readAttributes(path,"unix:dev,ino",options);
        return a.get("dev")+":"+a.get("ino");
    }
    @Override public String path(File file) throws IOException {return identity(file.toPath(),LinkOption.NOFOLLOW_LINKS);}
    @Override public String descriptor(RandomAccessFile file) throws IOException {
        try {return identity(Paths.get("/proc/self/fd/"+getInt.invoke(unsafe,file.getFD(),offset)));}
        catch(ReflectiveOperationException e){throw new IOException(e);}
    }
    @Override public boolean isLink(File file) {return Files.isSymbolicLink(file.toPath());}
    public static void install(){NativeFileLocks.identityForTest=new StorageHostLockIdentity();}
    public static void clear(){NativeFileLocks.identityForTest=null;}
}
