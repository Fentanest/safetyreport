package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.NativeDecisive
import com.fentanest.app_file_storage.TransferDecisive
import com.fentanest.app_file_storage.TransferDecisiveReader

/** F6 T2 결정 묶음 native 판독. 쓰기 0: 만들기·복구·이름 바꾸기·id()·WorkManager 초기화 없음. */
class TransferDecisiveEvidence : TransferDecisiveReader {
    override fun read(context:Context):NativeDecisive = throw UnsupportedOperationException("F6 not implemented")
    companion object {
        fun install() {TransferDecisive.reader=TransferDecisiveEvidence()}
        fun uninstall() {TransferDecisive.reader=null}
    }
}
