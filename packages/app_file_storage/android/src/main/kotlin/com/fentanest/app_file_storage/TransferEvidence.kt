package com.fentanest.app_file_storage

import android.content.Context

enum class TransferRead(val wire:String){ABSENT("absent"),PRESENT("present"),UNREADABLE("unreadable")}
enum class TransferLedger(val wire:String){NEVER_BOUND("neverBound"),BOUND("bound"),PENDING("pending"),UNREADABLE("unreadable")}
/** community_attestation(Kotlin native 담당)이 구현. 읽기만 한다: 만들기·복구·이름 바꾸기·id()·WorkManager 초기화 0. */
interface TransferDecisiveReader {
    /** 원장 파일이 없다고 정확히 읽었으면 NEVER_BOUND. 0B나 문자 그대로 빈 제어 파일은 nativeControlFamily=PRESENT. */
    fun read(context:Context):NativeDecisive
}
data class NativeDecisive(
    val nativeControlFamily:TransferRead,   // campaign_control_v1.db(+wal/shm/journal), campaign_control* manifest·recovery journal·stage
    val attestationSequence:TransferRead,   // no_backup/community_attestation/sequence-* 전체 family
    val nativeWorkState:TransferRead,       // no_backup/androidx.work.workdb의 community 등록·worker만(DB가 있다는 것만으로는 ABSENT)
    val ledger:TransferLedger)              // BOUND = boundDbUuid/bootstrapVerified/candidate/recovery stamp, PENDING = 미완료 op·head·in-flight
object TransferDecisive { @Volatile var reader:TransferDecisiveReader?=null }  // attach 때 등록. null이면 모든 값을 UNREADABLE로 본다(절대 ABSENT 아님)
/** OWNER 구현(app_file_storage 안, CreationScopeRecord 옆). 읽기만. */
interface OwnerTransferReader {
    fun creationRecordFamily(context:Context):TransferRead       // no_backup/creation-scope 전체(.json/.tmp/.bak)
    fun cRowMismatch(context:Context):TransferRead               // PRESENT = 설치·관리 대상·op 불일치가 증명됨, ABSENT = 불일치 없음(영수증 없음 포함), UNREADABLE
    fun personalAccountChange(context:Context):TransferRead      // T4: official_account_change_phase/restart/pending, .exchange* 존재
}
object OwnerTransfer { @Volatile var reader:OwnerTransferReader?=null }
