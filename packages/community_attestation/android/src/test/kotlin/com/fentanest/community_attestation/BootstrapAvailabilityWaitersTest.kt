package com.fentanest.community_attestation

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.util.UUID

/** ENGINE-ORPHAN 4.1 waiter slot rules (W1–W3); the channel/ledger vertical is the Robolectric host test. */
@RunWith(RobolectricTestRunner::class)
class BootstrapAvailabilityWaitersTest {
    private val delivered=mutableListOf<Pair<String?,String?>>()
    private fun delivery(tag:String)=BootstrapAvailabilityWaiters.Delivery {v,code ->delivered.add(tag to (code ?: v?.optString("disposition")))}
    private fun code(body:()->Unit):String=try {body();fail("expected error");""}catch(e:ControlError){e.code}

    @Test fun parseIsStrict() {
        val id=UUID.randomUUID().toString()
        assertEquals(id to 3L,BootstrapAvailabilityWaiters.parse(JSONObject(mapOf("protocol" to 2,"waiterId" to id,"generation" to 3))))
        for(bad in listOf(mapOf("protocol" to 2,"waiterId" to id),mapOf("protocol" to 1,"waiterId" to id,"generation" to 1),
                mapOf("protocol" to 2,"waiterId" to id,"generation" to 0),mapOf("protocol" to 2,"waiterId" to "x","generation" to 1),
                mapOf("protocol" to 2,"waiterId" to id,"generation" to 1,"capability" to id)))
            assertEquals("Invalid",code {BootstrapAvailabilityWaiters.parse(JSONObject(bad))})
    }

    @Test fun fenceReplacementWakeAndReobservation() {
        val w=BootstrapAvailabilityWaiters();val s=NativeCompletionSession.engine()
        assertNull(w.register(s,"w1",1,"rowA",false,delivery("a1")))
        assertNull(w.register(s,"w1",1,"rowA",false,delivery("a2")))
        assertEquals(listOf<Pair<String?,String?>>("a1" to "CompletionUnavailable"),delivered)
        assertEquals("Retired",code {w.register(s,"w2",1,"rowA",false,delivery("x"))})
        assertEquals("Retired",code {w.register(s,"w0",0,"rowA",false,delivery("x"))})
        assertEquals("Busy",code {w.register(s,"w3",2,"rowA",false,delivery("x"))})
        w.rowRemoved("rowB");assertEquals(1,delivered.size)
        w.rowRemoved("rowA");assertEquals("a2" to "BootstrapAvailable",delivered.last())
        w.rowRemoved("rowA");assertEquals(2,delivered.size)
        assertEquals("BootstrapAvailable",w.register(s,"w1",1,"rowA",false,delivery("again"))!!.optString("disposition"))
        assertNull(w.register(s,"w3",2,"rowC",false,delivery("c")))
        w.sessionEnded(s);assertEquals("c" to "CompletionUnavailable",delivered.last())
    }

    @Test fun releasedNowIsImmediateAndEndedSessionCannotRegister() {
        val w=BootstrapAvailabilityWaiters();val s=NativeCompletionSession.engine()
        assertEquals("BootstrapAvailable",w.register(s,"w1",1,null,false,delivery("n"))!!.optString("disposition"))
        val ended=NativeCompletionSession.engine();ended.sealDetached()
        assertEquals("CompletionUnavailable",code {w.register(ended,"w1",1,"rowA",false,delivery("e"))})
    }
}
