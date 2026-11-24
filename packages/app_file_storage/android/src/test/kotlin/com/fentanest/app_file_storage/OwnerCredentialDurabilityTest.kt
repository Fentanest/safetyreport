package com.fentanest.app_file_storage

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class OwnerCredentialDurabilityTest {
    private class ObservedPreferences(context: Context) : ContextWrapper(context) {
        val committed = mutableListOf<String>()
        var failing: String? = null

        override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
            val delegate = super.getSharedPreferences(name, mode)
            return object : SharedPreferences by delegate {
                override fun edit(): SharedPreferences.Editor {
                    val editor = delegate.edit()
                    return object : SharedPreferences.Editor by editor {
                        override fun commit(): Boolean {
                            committed += name
                            return name != failing && editor.commit()
                        }
                    }
                }
            }
        }
    }

    @Test
    fun acknowledgesEarlierWritesInTheCorrectNamespaceWithoutChangingValues() {
        val base = RuntimeEnvironment.getApplication()
        val observed = ObservedPreferences(base)
        for (namespace in listOf(null, "staging")) {
            val data = namespace ?: "FlutterSecureStorage"
            val key = if (namespace == null) "FlutterSecureKeyStorage" else "FlutterSecureKeyStorage:$namespace"
            val expected = listOf(key, "FlutterSecureStorageConfiguration:$data", data)
            val stores = expected.map { base.getSharedPreferences(it, Context.MODE_PRIVATE) }
            stores.forEach { it.edit().putString("fixture", "opaque").apply() }
            observed.committed.clear()

            OwnerCredentialDurability.commit(observed, namespace)

            assertEquals(expected.flatMap { listOf(it, it) }, observed.committed)
            stores.forEach { assertEquals(mapOf("fixture" to "opaque"), it.all) }
        }
        observed.committed.clear()
        OwnerCredentialDurability.commit(observed, null, includeOwnerPreferences = true)
        assertEquals(listOf("FlutterSharedPreferences", "FlutterSharedPreferences"), observed.committed.takeLast(2))
    }

    @Test
    fun falseCommitOrUnexpectedNamespaceIsRejected() {
        val observed = ObservedPreferences(RuntimeEnvironment.getApplication())
        observed.failing = "FlutterSecureStorageConfiguration:FlutterSecureStorage"
        assertThrows(IllegalStateException::class.java) {
            OwnerCredentialDurability.commit(observed, null)
        }
        assertEquals(
            listOf(
                "FlutterSecureKeyStorage",
                "FlutterSecureKeyStorage",
                "FlutterSecureStorageConfiguration:FlutterSecureStorage",
            ),
            observed.committed,
        )
        assertThrows(IllegalArgumentException::class.java) {
            OwnerCredentialDurability.commit(observed, "other")
        }
    }
}
