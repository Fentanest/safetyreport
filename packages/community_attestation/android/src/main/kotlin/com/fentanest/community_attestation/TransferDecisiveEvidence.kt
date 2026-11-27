package com.fentanest.community_attestation

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeDecisive
import com.fentanest.app_file_storage.TransferDecisive
import com.fentanest.app_file_storage.TransferDecisiveReader
import com.fentanest.app_file_storage.TransferLedger
import com.fentanest.app_file_storage.TransferRead
import org.json.JSONObject
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.RecoverySourceFailure

/** F6 T2 결정 묶음 native 판독. 쓰기 0: 만들기·복구·이름 바꾸기·id()·WorkManager 초기화 없음.
 * community_native_work prefs와 attestation_spike 파일/prefs는 옮겨지는 공유 묶음이라 세지 않는다(D247).
 * SQLite 원본은 절대 열지 않는다: base+-wal/-journal을 cache 아래 임시 복사본으로 읽고 지운다(§5.2 sharedDbIncarnation과 같은 규칙). */
class TransferDecisiveEvidence : TransferDecisiveReader {
    override fun read(context: Context): NativeDecisive {
        val source = RecoveryReadStorage(context)
        val root = RecoveryReadStorage.Root.NO_BACKUP
        val control = readStatus(TransferRead.UNREADABLE to TransferLedger.UNREADABLE) {
            source.sqlite(
                root, "campaign_control_v1.db",
                onSidecarOnly = { controlFamily(source, true) to TransferLedger.UNREADABLE },
            ) { copy ->
                controlFamily(source, copy != null) to ledgerState(copy)
            }
        }
        return NativeDecisive(
            control.first,
            readStatus(TransferRead.UNREADABLE) { sequenceFamily(source) },
            readStatus(TransferRead.UNREADABLE) {
                if (readWorkSnapshots(source, listOf(root))) TransferRead.PRESENT else TransferRead.ABSENT
            },
            control.second,
        )
    }
    companion object {
        fun install() {TransferDecisive.reader=TransferDecisiveEvidence()}
        fun uninstall() {TransferDecisive.reader=null}
    }
}
private inline fun <T> readStatus(unreadable: T, block: () -> T): T = try {
    block()
} catch (error: RecoverySourceFailure) {
    throw error
} catch (_: Exception) {
    unreadable
}

private fun controlFamily(source: RecoveryReadStorage, databasePresent: Boolean): TransferRead {
    val root = RecoveryReadStorage.Root.NO_BACKUP
    val dbNames = setOf("campaign_control_v1.db", "campaign_control_v1.db-wal",
        "campaign_control_v1.db-shm", "campaign_control_v1.db-journal")
    var present = databasePresent
    var unknown = false
    for (name in source.names(root).orEmpty()) {
        if (name in dbNames || !name.startsWith("campaign_control") || name.startsWith("campaign_control_probe-")) continue
        if (source.size(root, name) == null) throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
        if (!(name.startsWith("campaign_control_recovery_v1.json") || name.contains(".manifest.json") ||
            name.contains(".stage-") || name.contains(".corrupt.") || name in ControlPublishNames.ALL ||
            RestartControlPortImpl.isLineageName(name))) unknown = true
        present = true
    }
    return when {
        unknown -> TransferRead.UNREADABLE
        present -> TransferRead.PRESENT
        else -> TransferRead.ABSENT
    }
}

private fun sequenceFamily(source: RecoveryReadStorage): TransferRead {
    val root = RecoveryReadStorage.Root.NO_BACKUP
    return source.withInventoryLock(RecoveryReadStorage.InventoryLock.SEQUENCE) { names ->
        var present = false
        var unknown = false
        for (name in names) {
            if (name == "runtime.lock") continue
            if (source.size(root, "community_attestation/$name") == null) {
                throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            }
            if (!name.startsWith("sequence-")) unknown = true
            present = true
        }
        when {
            unknown -> TransferRead.UNREADABLE
            present -> TransferRead.PRESENT
            else -> TransferRead.ABSENT
        }
    } ?: TransferRead.ABSENT
}

private fun ledgerState(copy: RecoveryReadStorage.SqliteCopy?): TransferLedger {
    if (copy == null || copy.bytes == 0L) return TransferLedger.NEVER_BOUND
    try {
        SQLiteDatabase.openDatabase(copy.file.path,null,SQLiteDatabase.OPEN_READWRITE,android.database.DatabaseErrorHandler { }).use {db ->
            db.rawQuery("PRAGMA quick_check", null).use { require(it.moveToFirst() && it.getString(0) == "ok" && !it.moveToNext()) }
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
