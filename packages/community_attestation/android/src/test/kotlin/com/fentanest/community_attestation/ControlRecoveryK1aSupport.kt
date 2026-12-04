package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.robolectric.RuntimeEnvironment
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files

/** D221 K1a fixtures: actual product ledgers and real byte damage, no hand-made recovery state. */
internal class K1aWorld(private val withOwner:Boolean):AutoCloseable {
    val base=RuntimeEnvironment.getApplication();val root:File=Files.createTempDirectory("k1a-").toFile();private val prefix=uuid()
    val app=object:ContextWrapper(base) {
        override fun getApplicationInfo() = android.content.pm.ApplicationInfo(base.applicationInfo).apply {
            dataDir = root.path
        }
        override fun getApplicationContext():Context=this
        override fun getNoBackupFilesDir()=root
        override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
        override fun getDatabasePath(name:String)=File(root,"databases/$name")
        override fun getSharedPreferences(name: String, mode: Int) =
            if (name == "community_native_work") nativeWorkPrefsAt(base, root)
            else base.getSharedPreferences("$prefix-$name", mode)
    }
    val control=File(root,"campaign_control_v1.db")
    var owner:CampaignOwnerLock?=null
    init {
        installStorageHostIo();resetCampaignControlForTest()
        // Host-only JKS (as the other recovery tests): Robolectric has no AndroidKeyStore; read-only key identity.
        AttestationRuntime.get(app).inspectionKeyStoreForTest={java.security.KeyStore.getInstance("JKS").apply {load(null,null)}}
        if(withOwner)owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
    }
    fun coordinator()=ControlRecoveryCoordinator(app,owner!!){null}
    fun observe(c:ControlRecoveryCoordinator,s:NativeCompletionSession=NativeCompletionSession.engine())=c.call(s,ControlRecoveryRequest(RecoveryAction.OBSERVE,obj("protocol" to 2)))
    /** The actual product ledger, bootstrapped to an original bound DB, then closed (process exit). */
    fun ledger(bound:Boolean=true,wal:Boolean=false):String? {
        var d:String?=null
        SQLiteDatabase.openOrCreateDatabase(control,null).use {db ->
            if(wal)check(db.enableWriteAheadLogging()) else db.disableWriteAheadLogging()
            val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val a=ledger.v2.attach(uuid())
            try {
                if(bound) {
                    val boot=ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject());d=uuid()
                    ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to d))
                }
            }finally {a.completionSession.serial.shutdownNow()}
        }
        return d
    }
    fun damageJson() {SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READWRITE).use {it.execSQL("INSERT INTO barrier(id,body) VALUES(?,?)",arrayOf(uuid(),"{broken"))}}
    /** Overwrites the barrier table's root page; the control table's pages stay intact. */
    fun damagePage() {
        var size=0L;var page=0L;var controlPage=0L
        SQLiteDatabase.openDatabase(control.path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
            size=db.rawQuery("PRAGMA page_size",null).use {it.moveToFirst();it.getLong(0)}
            page=db.rawQuery("SELECT rootpage FROM sqlite_master WHERE name='barrier'",null).use {it.moveToFirst();it.getLong(0)}
            controlPage=db.rawQuery("SELECT rootpage FROM sqlite_master WHERE name='control'",null).use {it.moveToFirst();it.getLong(0)}
        }
        check(page>1 && page!=controlPage)
        RandomAccessFile(control,"rw").use {it.seek((page-1)*size);it.write(ByteArray(size.toInt()){0xa5.toByte()});it.fd.sync()}
    }
    fun bytes(name:String)=File(root,name).takeIf {it.exists()}?.readBytes()?.toList()
    fun journal()=File(root,"campaign_control_recovery_v1.json").takeIf {it.exists()}?.let {RecoveryPlan.parse(JSONObject(it.readText()))}
    override fun close(){AttestationRuntime.get(app).inspectionKeyStoreForTest=null;resetCampaignControlForTest();owner?.let {closeOwnerForTest(it)};root.deleteRecursively();clearStorageHostIo();ControlRecoveryIo.processCutForTest=null}
}
internal fun closeOwnerForTest(owner:CampaignOwnerLock) {
    (owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close() // fixture-only process death
}
/** Fixture-only process death of the singleton (the product has no release API). */
internal fun resetCampaignControlForTest() {
    CampaignControl::class.java.getDeclaredField("recoveryInstance").apply {isAccessible=true}.setBoolean(null,false)
    for(name in listOf("instance","recovery","owner","failed")) {
        val field=CampaignControl::class.java.getDeclaredField(name).apply {isAccessible=true}
        if(name=="instance")(field.get(null) as? CampaignLedger)?.db?.close()
        if(name=="owner")(field.get(null) as? CampaignOwnerLock)?.let {closeOwnerForTest(it)}
        field.set(null,null)
    }
}

/** Host-only bridge to Android's file-based SharedPreferences implementation. */
internal fun nativeWorkPrefsAt(base: Context, dataDir: File): android.content.SharedPreferences {
    val file = File(dataDir, com.fentanest.app_file_storage.PersonalLoginWork.LEGACY_PATH)
    return Context::class.java.getMethod("getSharedPreferences", File::class.java, Int::class.javaPrimitiveType)
        .invoke(base, file, Context.MODE_PRIVATE) as android.content.SharedPreferences
}
