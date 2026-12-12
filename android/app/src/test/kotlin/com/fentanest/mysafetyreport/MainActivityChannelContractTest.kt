package com.fentanest.mysafetyreport

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class MainActivityChannelContractTest {
    private fun packageDirectory(): File {
        for (candidate in listOf(
            "src/main/kotlin/com/fentanest/mysafetyreport",
            "app/src/main/kotlin/com/fentanest/mysafetyreport",
            "android/app/src/main/kotlin/com/fentanest/mysafetyreport",
        )) {
            val directory = File(candidate)
            if (directory.isDirectory) return directory
        }
        error("package directory not found")
    }

    private val packageSources by lazy {
        val files = packageDirectory().listFiles { file -> file.isFile && file.extension == "kt" }
            ?: error("package sources unreadable")
        files.sortedBy { it.name }.joinToString("\n") { it.readText() }
    }

    private fun has(token: String) =
        assertTrue("missing contract token: $token", packageSources.contains(token))

    @Test
    fun channelsAndMethodsKeepTheirNames() {
        has("com.fentanest.mysafetyreport/permissions")
        has("com.fentanest.mysafetyreport/secure_storage")
        has("com.fentanest.mysafetyreport/community_auth")

        for (method in listOf(
            "getAndroidSdkInt",
            "publishDbExport",
            "openDbExport",
            "notifyDbExport",
            "getDeviceName",
            "getDeviceModel",
            "isNotificationListenerEnabled",
            "openNotificationListenerSettings",
            "processingInboxPut",
            "processingInboxRead",
            "processingInboxAck",
            "showNotification",
            "cancelChangeNotifications",
            "refreshQuickActions",
            "dartReady",
            "startSyncFgs",
            "updateSyncFgs",
            "stopSyncFgs",
            "unmigratedLegacyEntries",
            "resetSecureStorageForReauthentication",
            "noteSecureStorageUnreadableStart",
            "clearSecureStorageUnreadableStarts",
            "secureStorageKeyMaterial",
            "secureStorageKeyNames",
            "storedSecureEntries",
            "takePendingLink",
        )) {
            has("\"$method\"")
        }

        has("invokeMethod(\"navigateToTab\"")
        has("invokeMethod(\"syncFgsStopped\"")
        has("invokeMethod(\"communityAccessChanged\"")
        has("invokeMethod(\"onCommunityAuthLink\"")
    }

    @Test
    fun argumentsAndErrorsKeepTheirKeys() {
        for (key in listOf(
            "message",
            "owner",
            "title",
            "body",
            "current",
            "total",
            "report_numbers",
            "group_ids",
            "all",
            "nav_tab",
            "nav_subtab",
            "nav_event_type",
            "payload_json",
            "event_type",
            "prefix",
            "value",
            "keys",
            "mirrors",
            "prefer",
            "path",
            "filename",
            "pickLocation",
            "directory",
            "uri",
            "downloads",
            "action",
            "namespace",
        )) {
            has("\"$key\"")
        }

        for (code in listOf(
            "SYNC_FGS_START_FAILED",
            "SYNC_FGS_UPDATE_FAILED",
            "SYNC_FGS_STOP_FAILED",
            "DB_EXPORT",
            "DB_NOTIFY",
            "EXPORT_LOCATION_REQUIRED",
            "PROCESSING_INBOX_FAILED",
            "secure_storage_unreadable_starts",
            "secure_storage_key_names",
        )) {
            has("\"$code\"")
        }

        has("\"tab\" to navTab")
        has("\"sub_tab\" to navSubTab")
        has("\"event_type\" to eventType")
        has("\"payload_json\" to payloadJson")
    }

    @Test
    fun notificationChannelAndDeepLinkIndicesStayPinned() {
        has("NOTIF_CHANNEL_APP = \"app_push_v2\"")
        has("val channel = \"app_push_v2\"")
        has("EVENT_QUICK_SYNC = \"quick_sync\"")
        has("EVENT_QUICK_CRAWL = \"quick_crawl\"")
        has("putExtra(\"nav_tab\", 6)")
        has("\"notificationBackgroundMain\"")
    }
}
