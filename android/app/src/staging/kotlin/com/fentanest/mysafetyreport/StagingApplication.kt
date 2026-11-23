package com.fentanest.mysafetyreport

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import android.content.pm.ApplicationInfo
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import androidx.work.Configuration
import java.io.File
import java.io.FileInputStream
import com.fentanest.app_file_storage.ContextFileStorage

/** This file is compiled only into the explicit staging flavor. */
class StagingApplication : SafetyReportApplication(), Configuration.Provider {
    // The base context stays the platform ContextImpl: ActivityThread.handleReceiver casts
    // app.getBaseContext() to ContextImpl when it creates a manifest receiver, so wrapping the base
    // killed the process for every manifest receiver (CommunityPackageUpdatedReceiver after a Play
    // update, WorkManager's reschedule/force-stop receivers). The staging storage scope is applied on
    // this Application object instead: everything that reaches storage through the application
    // context (Flutter plugins, WorkManager, getApplicationContext()) gets the same isolated paths.
    private lateinit var storage:StagingStorageContext
    override fun attachBaseContext(base:Context) {
        StorageContextHooks.wrap={if(it is StagingStorageContext)it else StagingStorageContext(it)}
        storage=StagingStorageContext(base)
        super.attachBaseContext(base)
    }
    override val workManagerConfiguration: Configuration
        get()=Configuration.Builder().setJobSchedulerJobIdRange(1000000000,1000100000).build()
    override fun getDataDir():File=storage.dataDir
    override fun getFilesDir():File=storage.filesDir
    override fun getCacheDir():File=storage.cacheDir
    override fun getCodeCacheDir():File=storage.codeCacheDir
    override fun getNoBackupFilesDir():File=storage.noBackupFilesDir
    override fun getDir(name:String,mode:Int):File=storage.getDir(name,mode)
    override fun getApplicationInfo():ApplicationInfo=storage.applicationInfo
    override fun getSharedPreferences(name:String,mode:Int):SharedPreferences=storage.getSharedPreferences(name,mode)
    override fun deleteSharedPreferences(name:String):Boolean=storage.deleteSharedPreferences(name)
    override fun getExternalFilesDir(type:String?):File?=storage.getExternalFilesDir(type)
    override fun getExternalFilesDirs(type:String?):Array<File> = storage.getExternalFilesDirs(type)
    override fun getExternalCacheDir():File?=storage.externalCacheDir
    override fun getExternalCacheDirs():Array<File> = storage.externalCacheDirs
    override fun getDatabasePath(name:String):File=storage.getDatabasePath(name)
    override fun databaseList():Array<String> = storage.databaseList()
    override fun deleteDatabase(name:String):Boolean=storage.deleteDatabase(name)
    override fun openOrCreateDatabase(name:String,mode:Int,factory:SQLiteDatabase.CursorFactory?):SQLiteDatabase =
        storage.openOrCreateDatabase(name,mode,factory)
    override fun openOrCreateDatabase(name:String,mode:Int,factory:SQLiteDatabase.CursorFactory?,errorHandler:DatabaseErrorHandler?):SQLiteDatabase =
        storage.openOrCreateDatabase(name,mode,factory,errorHandler)
    override fun getFileStreamPath(name:String):File=storage.getFileStreamPath(name)
    override fun openFileInput(name:String)=storage.openFileInput(name)
    override fun openFileOutput(name:String,mode:Int)=storage.platformOutput(name,mode)
    override fun deleteFile(name:String)=storage.deleteFile(name)
    override fun fileList():Array<String> = storage.fileList()
}

class StagingStorageContext(base:Context):ContextWrapper(base) {
    private val scopeRoot:File get()=ContextFileStorage.ensureDirectory(baseContext, File(baseContext.packageManager.getApplicationInfo(packageName,0).dataDir,"app_staging_runtime"))
    private fun directory(name:String)=ContextFileStorage.ensureDirectory(baseContext, File(scopeRoot,name))
    override fun getDataDir():File=scopeRoot
    override fun getFilesDir():File=directory("files")
    override fun getCacheDir():File=directory("cache")
    override fun getCodeCacheDir():File=directory("code_cache")
    override fun getNoBackupFilesDir():File=directory("no_backup")
    override fun getDir(name:String,mode:Int):File=directory("app_$name")
    override fun getApplicationInfo():ApplicationInfo=ApplicationInfo(super.getApplicationInfo()).apply {dataDir=scopeRoot.path}
    private fun preferenceName(name:String):String = if(name.startsWith("staging."))name else "staging." + when(name) {
        "FlutterSecureStorage" -> "staging"
        "FlutterSecureKeyStorage" -> "FlutterSecureKeyStorage:staging"
        "FlutterSecureStorageConfiguration", "FlutterSecureStorageConfiguration:FlutterSecureStorage" -> "FlutterSecureStorageConfiguration:staging"
        else -> name
    }
    override fun getSharedPreferences(name:String,mode:Int):SharedPreferences=baseContext.getSharedPreferences(preferenceName(name),mode)
    override fun deleteSharedPreferences(name:String):Boolean=baseContext.deleteSharedPreferences(preferenceName(name))
    private fun external(file:File?):File?=file?.let {ContextFileStorage.ensureDirectory(baseContext, if(it.name=="sr_staging_v3")it else File(it,"sr_staging_v3"))}
    override fun getExternalFilesDir(type:String?):File?=external(baseContext.getExternalFilesDir(type))
    override fun getExternalFilesDirs(type:String?):Array<File> = baseContext.getExternalFilesDirs(type).mapNotNull {external(it)}.toTypedArray()
    override fun getExternalCacheDir():File?=external(baseContext.externalCacheDir)
    override fun getExternalCacheDirs():Array<File> = baseContext.externalCacheDirs.mapNotNull {external(it)}.toTypedArray()
    override fun getDatabasePath(name:String):File {
        val file=File(name)
        if(file.isAbsolute) {
            require(file.canonicalPath.startsWith(scopeRoot.canonicalPath+File.separator)) {"staging_database_outside_scope"}
            return file
        }
        require(!name.contains('/')&&!name.contains('\\'))
        return File(directory("databases"),name)
    }
    override fun databaseList():Array<String> = directory("databases").list()?:emptyArray()
    override fun deleteDatabase(name:String):Boolean=SQLiteDatabase.deleteDatabase(getDatabasePath(name))
    override fun openOrCreateDatabase(name:String,mode:Int,factory:SQLiteDatabase.CursorFactory?):SQLiteDatabase =
        openOrCreateDatabase(name,mode,factory,null)
    override fun openOrCreateDatabase(name:String,mode:Int,factory:SQLiteDatabase.CursorFactory?,errorHandler:DatabaseErrorHandler?):SQLiteDatabase {
        val flags=SQLiteDatabase.CREATE_IF_NECESSARY or (if(mode and Context.MODE_ENABLE_WRITE_AHEAD_LOGGING!=0)SQLiteDatabase.ENABLE_WRITE_AHEAD_LOGGING else 0)
        return SQLiteDatabase.openDatabase(getDatabasePath(name).path,factory,flags,errorHandler)
    }
    private fun ownFile(name:String):File {require(!name.contains('/')&&!name.contains('\\'));return File(filesDir,name)}
    override fun getFileStreamPath(name:String):File=ownFile(name)
    override fun openFileInput(name:String)=FileInputStream(ownFile(name))
    /** The one staged file-output path (storage module), shared with [StagingApplication]. */
    fun platformOutput(name:String,mode:Int)=ContextFileStorage.openPlatformOutput(baseContext,ownFile(name),mode and Context.MODE_APPEND!=0)
    override fun openFileOutput(name:String,mode:Int)=platformOutput(name,mode)
    override fun deleteFile(name:String)=ContextFileStorage.deletePlatformFile(baseContext,ownFile(name))
    override fun fileList():Array<String> = filesDir.list()?:emptyArray()
}
