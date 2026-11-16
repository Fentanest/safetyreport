package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeDecisive
import com.fentanest.app_file_storage.TransferDecisive
import com.fentanest.app_file_storage.TransferDecisiveReader
import com.fentanest.app_file_storage.TransferLedger
import com.fentanest.app_file_storage.TransferRead
import org.json.JSONObject
import java.io.File
import java.util.UUID

/** F6 T2 결정 묶음 native 판독. 쓰기 0: 만들기·복구·이름 바꾸기·id()·WorkManager 초기화 없음.
 * community_native_work prefs와 attestation_spike 파일/prefs는 옮겨지는 공유 묶음이라 세지 않는다(D247).
 * SQLite 원본은 절대 열지 않는다: base+-wal/-journal을 cache 아래 임시 복사본으로 읽고 지운다(§5.2 sharedDbIncarnation과 같은 규칙). */
class TransferDecisiveEvidence : TransferDecisiveReader {
    override fun read(context:Context):NativeDecisive {
        val root=context.noBackupFilesDir
        val scratch=File(context.cacheDir,"transfer-decisive-"+UUID.randomUUID())
        try {
            com.fentanest.app_file_storage.PrivateFiles.ensureDirectory(context, scratch.path)
            return NativeDecisive(controlFamily(root),sequenceFamily(root),workState(context,scratch),ledgerState(context,root,scratch))
        } finally { com.fentanest.app_file_storage.PrivateFiles.remove(context, scratch.path, true) }
    }
    companion object {
        fun install() {TransferDecisive.reader=TransferDecisiveEvidence()}
        fun uninstall() {TransferDecisive.reader=null}
    }
}
/** base+-wal/-journal을 scratch 아래 같은 이름으로 복사한다. shm은 다시 만들므로 복사하지 않는다. */
private fun copyDbFamily(src:File,scratch:File,context:Context):File {
    val dst=File(scratch,src.name)
    com.fentanest.app_file_storage.PrivateFiles.write(context,dst.path,src.readBytes(),false)
    for(suffix in listOf("-wal","-journal")) {
        val s=File(src.path+suffix)
        if(s.isFile)com.fentanest.app_file_storage.PrivateFiles.write(context,File(dst.path+suffix).path,s.readBytes(),false)
    }
    return dst
}
private fun isPlainFile(f:File):Boolean = try {f.isFile && f.canonicalFile==f.absoluteFile} catch(e:java.io.IOException){false}
private fun TransferDecisiveEvidence.controlFamily(root:File):TransferRead {
    val base=setOf("campaign_control_v1.db","campaign_control_v1.db-wal","campaign_control_v1.db-shm","campaign_control_v1.db-journal")
    val files=try {root.listFiles() ?: return TransferRead.UNREADABLE} catch(e:SecurityException){return TransferRead.UNREADABLE}
    var present=false
    for(f in files) {
        val n=f.name
        if(n in base) {
            if(!isPlainFile(f))return TransferRead.UNREADABLE
            present=true
        } else if(n.startsWith("campaign_control") && !n.startsWith("campaign_control_probe-")) {
            if(!(n.startsWith("campaign_control_recovery_v1.json")||n.contains(".manifest.json")||n.contains(".stage-")||n.contains(".corrupt.")||n in ControlPublishNames.ALL))return TransferRead.UNREADABLE
            if(!isPlainFile(f))return TransferRead.UNREADABLE
            present=true
        }
    }
    return if(present)TransferRead.PRESENT else TransferRead.ABSENT
}
private fun TransferDecisiveEvidence.sequenceFamily(root:File):TransferRead {
    val dir=File(root,"community_attestation")
    try { if(dir.canonicalFile.name!=dir.name)return TransferRead.UNREADABLE } catch(e:java.io.IOException){return TransferRead.UNREADABLE}
    if(!dir.exists())return TransferRead.ABSENT
    if(!dir.isDirectory)return TransferRead.UNREADABLE
    val files=try {dir.listFiles() ?: return TransferRead.UNREADABLE} catch(e:SecurityException){return TransferRead.UNREADABLE}
    var present=false
    for(f in files) {
        if(f.name=="runtime.lock") { if(!isPlainFile(f))return TransferRead.UNREADABLE; continue }
        if(!f.name.startsWith("sequence-")||!isPlainFile(f))return TransferRead.UNREADABLE
        present=true
    }
    return if(present)TransferRead.PRESENT else TransferRead.ABSENT
}
private fun TransferDecisiveEvidence.workState(app:Context,scratch:File):TransferRead = try {
    val candidates=listOf(File(app.noBackupFilesDir,"androidx.work.workdb")).distinctBy {it.canonicalPath}
    val copies=candidates.filter {it.exists()}.map {copyDbFamily(it,scratch,app)}
    if(readCommunityWorkDbTagsFiles(copies))TransferRead.PRESENT else TransferRead.ABSENT
} catch(e:Exception){TransferRead.UNREADABLE}
private fun TransferDecisiveEvidence.ledgerState(context:Context,root:File,scratch:File):TransferLedger {
    val file=File(root,"campaign_control_v1.db")
    try { if(file.canonicalFile.name!=file.name)return TransferLedger.UNREADABLE } catch(e:java.io.IOException){return TransferLedger.UNREADABLE}
    if(!file.exists())return TransferLedger.NEVER_BOUND
    if(!file.isFile)return TransferLedger.UNREADABLE
    if(file.length()==0L) {
        // An empty main file with non-empty WAL/journal siblings is a torn family:
        // undecidable without guessing, never Absent. (Empty siblings are harmless.)
        val torn=listOf("-wal","-journal").map {File(file.path+it)}.any {it.exists() && (!it.isFile || it.length()>0)}
        if(torn)return TransferLedger.UNREADABLE
        return TransferLedger.NEVER_BOUND
    }
    val copy=try {copyDbFamily(file,scratch,context)} catch(e:Exception){return TransferLedger.UNREADABLE}
    try {
        SQLiteDatabase.openDatabase(copy.path,null,SQLiteDatabase.OPEN_READONLY,android.database.DatabaseErrorHandler { }).use {db ->
            val tables=db.rawQuery("SELECT name FROM sqlite_master WHERE type='table'",null).use {c ->buildSet {while(c.moveToNext())add(c.getString(0))}}
            if(!tables.contains("control"))return TransferLedger.NEVER_BOUND
            val body=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {c ->if(!c.moveToFirst())null else c.getString(0)}
                ?: return TransferLedger.NEVER_BOUND
            val row=try {JSONObject(body)}catch(e:RuntimeException){return TransferLedger.UNREADABLE}
            if(row.has("boundDbUuid")||row.has("bootstrapVerified")||row.has("recoveryCandidate")||row.has("recoveryGatePhase"))return TransferLedger.BOUND
            for(t in listOf("request_head","operation_receipt")) {
                if(t !in tables)continue
                val n=db.rawQuery("SELECT count(*) FROM $t",null).use {c ->c.moveToFirst();c.getLong(0)}
                if(n>0)return TransferLedger.PENDING
            }
            if(row.optString("resetState")!="Ready")return TransferLedger.PENDING
            return TransferLedger.NEVER_BOUND
        }
    } catch(e:Exception){return TransferLedger.UNREADABLE}
}
