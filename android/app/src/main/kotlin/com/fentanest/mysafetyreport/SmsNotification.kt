package com.fentanest.mysafetyreport

import android.app.Notification
import android.app.Person
import android.os.Build
import android.os.Bundle
import android.os.Parcelable

/** Sender metadata is examined before any message text. Never pass extras to diagnostics. */
object SmsNotification {
    enum class Sender { NUMBER, EXACT_NAME, PARTIAL_NAME, OTHER }
    data class Result(
        val sender: Sender,
        val reports: Set<String>,
        val presentFields: Int = 0,
        val nonemptyFields: Int = 0,
        val redactionMarker: Boolean = false,
        val groupSummary: Boolean = false,
    ) {
        val accepted get() = sender == Sender.NUMBER || sender == Sender.EXACT_NAME
    }
    // Digit boundaries exclude longer numbers. Spaces/hyphens and optional +82
    // change presentation only; a body mention is never passed to this matcher.
    private val number = Regex("(?<![0-9])(?:\\+82[ \\s-]*)?1600[ \\s-]*7395(?![0-9])")
    fun sender(labels: List<String?>): Sender = when {
        labels.filterNotNull().any { number.containsMatchIn(it) } -> Sender.NUMBER
        labels.filterNotNull().any { it.startsWith("tel:", ignoreCase = true) } -> Sender.OTHER
        labels.any { it?.trim() == "안전신문고" } -> Sender.EXACT_NAME
        labels.filterNotNull().any { it.contains("안전신문고") } -> Sender.PARTIAL_NAME
        else -> Sender.OTHER
    }
    // API 26 introduced this Bundle key; string lookup is also safe on API 24/25.
    private const val HISTORIC_MESSAGES = "android.messages.historic"
    // AOSP framework resource redacted_notification_message (values, values-ko).
    // This is only a marker, never proof that a particular sender's SMS was hidden.
    private val redactionTexts = setOf("Sensitive notification content hidden", "민감한 알림 콘텐츠 숨김")
    @Suppress("DEPRECATION")
    private fun bundles(extras: Bundle, key: String): List<Bundle> =
        extras.getParcelableArray(key)?.filterIsInstance<Bundle>().orEmpty()
    @Suppress("DEPRECATION")
    private fun personLabels(person: Parcelable?): List<String?> =
        if (Build.VERSION.SDK_INT >= 28 && person is Person) listOf(
            person.uri?.takeIf { it.startsWith("tel:", ignoreCase = true) },
            person.name?.toString(),
        ) else emptyList()
    @Suppress("DEPRECATION")
    fun read(notification: Notification): Result {
        val extras = notification.extras
        val messages = bundles(extras, Notification.EXTRA_MESSAGES)
        val historic = bundles(extras, HISTORIC_MESSAGES)
        val titleLabels = listOf(extras.getCharSequence(Notification.EXTRA_TITLE)?.toString(),
            extras.getCharSequence(Notification.EXTRA_TITLE_BIG)?.toString(),
            extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)?.toString())
        val people = if (Build.VERSION.SDK_INT >= 28) extras.getParcelableArrayList<Parcelable>(Notification.EXTRA_PEOPLE_LIST).orEmpty() else emptyList()
        val legacyPeople = extras.getStringArray(Notification.EXTRA_PEOPLE).orEmpty()
            .filter { it.startsWith("tel:", ignoreCase = true) }
        fun labels(message: Bundle) = personLabels(message.getParcelable("sender_person")) + message.getCharSequence("sender")?.toString()
        val peopleLabels = people.map(::personLabels)
        val senderLabels = titleLabels + peopleLabels.flatten() + legacyPeople
        val currentLabels = senderLabels + messages.flatMap(::labels)
        val currentVerified = sender(currentLabels) in setOf(Sender.NUMBER, Sender.EXACT_NAME)
        val allLabels = currentLabels + historic.flatMap(::labels)
        val sender = sender(allLabels)
        if (sender != Sender.NUMBER && sender != Sender.EXACT_NAME) return Result(sender, emptySet())
        // A mixed/private group must not borrow one participant's trusted identity.
        // Unknown nonempty message senders must not leak through aggregate EXTRA_TEXT.
        if (extras.getBoolean("android.isGroupConversation", false) || peopleLabels.any {
            it.any { label -> !label.isNullOrBlank() } && sender(it) !in setOf(Sender.NUMBER, Sender.EXACT_NAME)
        } || legacyPeople.any { sender(listOf(it)) != Sender.NUMBER } || (messages + historic).any {
            val peer = labels(it)
            peer.any { label -> !label.isNullOrBlank() } && sender(peer) !in setOf(Sender.NUMBER, Sender.EXACT_NAME)
        }) return Result(Sender.OTHER, emptySet())
        val parts = mutableListOf<String?>()
        val historicParts = mutableListOf<String?>()
        var present = 0
        var nonempty = 0
        // Stable bit order is documented in android-runtime.md.
        val keys = listOf(Notification.EXTRA_TITLE, Notification.EXTRA_TITLE_BIG,
            Notification.EXTRA_CONVERSATION_TITLE, Notification.EXTRA_TEXT, Notification.EXTRA_BIG_TEXT,
            Notification.EXTRA_SUB_TEXT, Notification.EXTRA_SUMMARY_TEXT,
            Notification.EXTRA_TEXT_LINES, Notification.EXTRA_MESSAGES, HISTORIC_MESSAGES)
        keys.forEachIndexed { index, key ->
            if (extras.containsKey(key)) present = present or (1 shl index)
            if (index < 7) {
                // A trusted historical sender cannot authorize today's unrelated body.
                val text = if (currentVerified) extras.getCharSequence(key)?.toString() else null
                if (!text.isNullOrBlank()) nonempty = nonempty or (1 shl index)
                parts.add(text)
            }
        }
        (if (currentVerified) extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES) else null)?.let {
            if (it.any { line -> line.isNotBlank() }) nonempty = nonempty or (1 shl 7)
            parts.addAll(it.map { line -> line.toString() })
        }
        for ((index, entries) in listOf(messages, historic).withIndex()) {
            entries.forEach { message ->
                val peer = labels(message)
                if (sender(peer) in setOf(Sender.NUMBER, Sender.EXACT_NAME) ||
                    (peer.all { it.isNullOrBlank() } && sender(senderLabels) in setOf(Sender.NUMBER, Sender.EXACT_NAME))) {
                    val text = message.getCharSequence("text")?.toString()
                    if (!text.isNullOrBlank()) nonempty = nonempty or (1 shl (8 + index))
                    if (index == 0) parts.add(text) else historicParts.add(text)
                }
            }
        }
        val currentRedacted = parts.any { it in redactionTexts }
        val redactionMarker = currentRedacted || historicParts.any { it in redactionTexts }
        // A visible current report number remains usable; never substitute an old
        // report number for the current message whose content was removed.
        val readable = parts + if (currentRedacted) emptyList() else historicParts
        return Result(sender, NotificationReports.extract(readable), present, nonempty,
            redactionMarker, notification.flags and Notification.FLAG_GROUP_SUMMARY != 0)
    }
}
