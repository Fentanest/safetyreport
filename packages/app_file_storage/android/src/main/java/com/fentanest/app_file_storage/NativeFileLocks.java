package com.fentanest.app_file_storage;

import android.system.Os;
import android.system.OsConstants;
import android.system.ErrnoException;
import android.system.StructStat;
import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.channels.FileLock;
import java.nio.channels.OverlappingFileLockException;

/** Descriptor IO only. Owner ids, maps, TTL, detach and queues stay in callers.
 * Lock files are never truncated, renamed or deleted. The supplied root may
 * itself be an alias, but links below that canonical root are forbidden.
 */
public final class NativeFileLocks {
    public interface Identity {
        String path(File file) throws IOException;
        String descriptor(RandomAccessFile file) throws IOException;
        boolean isLink(File file) throws IOException;
    }
    /** Explicit checked host test port; Android product default remains null. */
    public static volatile Identity identityForTest;
    private NativeFileLocks() {}
    private static String id(StructStat s) { return s.st_dev+":"+s.st_ino; }
    private static String pathIdentity(File file) throws IOException {
        Identity test=identityForTest;
        if(test!=null)return test.path(file);
        try { return id(Os.lstat(file.getPath())); }
        catch(ErrnoException e) { throw new IOException("lock_path_identity",e); }
    }
    private static String descriptorIdentity(RandomAccessFile file) throws IOException {
        Identity test=identityForTest;
        if(test!=null)return test.descriptor(file);
        try { return id(Os.fstat(file.getFD())); }
        catch(ErrnoException e) { throw new IOException("lock_fd_identity",e); }
    }
    private static boolean isLink(File file) throws IOException {
        Identity test=identityForTest;
        if(test!=null)return test.isLink(file);
        try { return OsConstants.S_ISLNK(Os.lstat(file.getPath()).st_mode); }
        catch(ErrnoException e) {if(e.errno==OsConstants.ENOENT)return false;throw new IOException("lock_path_type",e);}
    }
    public static boolean sameDescriptor(File path,RandomAccessFile handle) throws IOException {
        return !isLink(path)&&path.exists()&&pathIdentity(path).equals(descriptorIdentity(handle));
    }
    private static File path(File root,String name) throws IOException {
        if(!name.matches("(?:runtime|writer|community_install|campaign_owner|community_auth_session|community_ownership_publication|community_auth_refresh)\\.lock") &&
            !name.matches("send-[0-9a-f-]{36}\\.lock"))throw new IllegalArgumentException("lock_role_invalid");
        File parent=root.getCanonicalFile();
        if(!parent.isDirectory())throw new IOException("lock_root_missing");
        File result=new File(parent,name).getAbsoluteFile();
        if(isLink(result)||!result.getCanonicalFile().equals(result))throw new IOException("lock_link_forbidden");
        return result;
    }
    public static Handle tryAcquire(File root,String name) throws IOException {return acquire(root,name,false);}
    public static Handle acquire(File root,String name) throws IOException {return acquire(root,name,true);}
    private static Handle acquire(File root,String name,boolean blocking) throws IOException {
        File path=path(root,name);
        RandomAccessFile file=new RandomAccessFile(path,"rw");
        FileLock lock=null;
        try {
            if(!sameDescriptor(path,file))throw new IOException("lock_inode_changed");
            try {lock=blocking?file.getChannel().lock():file.getChannel().tryLock();}
            catch(OverlappingFileLockException busy) {if(blocking)throw busy;file.close();return null;}
            if(lock==null){file.close();return null;}
            Handle held=new Handle(path,file,lock,descriptorIdentity(file));held.check();return held;
        } catch(IOException|RuntimeException failure) {
            try {if(lock!=null)lock.release();} catch(IOException close) {failure.addSuppressed(close);}
            try {file.close();} catch(IOException close) {failure.addSuppressed(close);}
            throw failure;
        }
    }
    public static final class Handle implements AutoCloseable {
        private final File path;
        private final RandomAccessFile file;
        private final FileLock lock;
        private final String inode;
        private boolean closed;
        private Handle(File path,RandomAccessFile file,FileLock lock,String inode) {this.path=path;this.file=file;this.lock=lock;this.inode=inode;}
        public File path() {return path;}
        public synchronized void check() throws IOException {
            if(closed||!lock.isValid()||!file.getChannel().isOpen()||!inode.equals(descriptorIdentity(file))||!sameDescriptor(path,file))throw new IOException("lock_inode_changed");
        }
        public synchronized boolean valid() {try{check();return true;}catch(IOException e){return false;}}
        public synchronized HeldStateLock stateProof() throws IOException {check();return new HeldStateLock(path,file,lock);}
        @Override public synchronized void close() throws IOException {
            if(closed)return;
            try {lock.release();} finally {try{file.close();}finally{closed=true;}}
        }
    }
}
