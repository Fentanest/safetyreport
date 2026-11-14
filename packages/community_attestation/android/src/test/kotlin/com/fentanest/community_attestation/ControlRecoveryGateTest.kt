package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryGateTest {
    private class World(val kind:RecoveryProgramKind=RecoveryProgramKind.BOOTSTRAP):AutoCloseable {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000L},{1000L});val session=NativeCompletionSession.engine();val consumer=uuid();val database=uuid();val target=if(kind==RecoveryProgramKind.DB_RESET)uuid() else null
        val gate=ControlRecoveryGate(session,consumer,RecoveryProgram(kind,database,if(kind==RecoveryProgramKind.BOOTSTRAP)null else "original-op",if(kind==RecoveryProgramKind.BOOTSTRAP)null else "a".repeat(64),if(kind==RecoveryProgramKind.AUTH_PENDING)2 else null,target))
        val owner:CampaignAttachment
        init {
            ledger.v2Transaction {val c=ledger.v2Read("control","1")!!.put("recoveryGatePhase","awaiting_source");ledger.v2Write("control","1",c)}
            assertThrows(ControlError::class.java){ledger.v2.attach(session.engineId,session)}
            ledger.v2.installRecoveryProgram(gate);owner=ledger.v2.attach(session.engineId,session)
            if(kind==RecoveryProgramKind.DB_RESET)ledger.v2Transaction {val c=ledger.v2Read("control","1")!!.put("health","Ready").put("boundDbUuid",database).put("resetState","InProgress").put("resetTargetUuid",target);ledger.v2Write("control","1",c)}
        }
        fun prepare(method:String,payload:JSONObject,who:String=consumer):JSONObject {
            val s=ledger.v2.call(owner,"status",obj("protocol" to 2));val lane=controlV2Lane(method)
            val t=ledger.v2.call(owner,"issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to s.text("ledgerEpoch"),"processEpoch" to s.text("processEpoch"),"rootId" to owner.rootId,"producer" to "dartRoot","producerCapability" to owner.capabilities.getValue("dartRoot"),"intentOrdinal" to s.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to who,"lane" to lane)).getJSONObject("ticket")
            return ledger.v2.call(owner,"stageRequest",obj("ticket" to t,"expectedNext" to s.getJSONObject("lanes").getJSONObject(lane).number("nextSeq"),"command" to obj("businessMethod" to method,"payload" to payload))).getJSONObject("handle")
        }
        fun call(method:String,payload:JSONObject=obj()):JSONObject {
            val h=prepare(method,payload);val result=ledger.v2.call(owner,"executeRequest",obj("handle" to h)).getJSONObject("reply").getJSONObject("result")
            ledger.v2.call(owner,"consumeRequest",obj("handle" to h,"consumption" to "observed"));ledger.v2.call(owner,"ackRequest",obj("handle" to h));return result
        }
        fun bootstrap(){val b=call("beginBootstrap");call("bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))}
        override fun close(){db.close()}
    }
    @Test fun originalBootstrapReadonlyPreparationWorksButSameConsumerBusinessWriteIsStillForbidden()=World().use {w ->
        w.bootstrap();val d=w.call("enterOrCoalesceDriver",obj("dbUuid" to w.database)).text("handle")
        assertTrue(w.call("enterUnit",obj("handle" to d)).flag("grant"))
        val child=w.call("reserveUnit",obj("dbUuid" to w.database,"parentHandle" to d,"unit" to "U-C.local","covered" to true)).text("handle")
        assertTrue(w.call("enterUnit",obj("handle" to child)).flag("grant"))
        assertThrows(ControlError::class.java){w.prepare("beginWrite",obj("handle" to child,"dbUuid" to w.database))}
        assertEquals(0L,w.ledger.v2Count("permit"));assertEquals("awaiting_source",w.ledger.v2Read("control","1")!!.text("recoveryGatePhase"))
    }
    @Test fun foreignActualSessionAndDifferentConsumerCannotObtainRecoveryAuthority()=World().use {w ->
        val other=NativeCompletionSession.engine();assertThrows(ControlError::class.java){w.ledger.v2.attach(other.engineId,other)}
        assertThrows(ControlError::class.java){w.prepare("beginBootstrap",obj(),uuid())}
        assertEquals(1L,w.ledger.v2Count("request_stream"))
    }
    @Test fun originalResetProtectionActuallyCompletesOnlyItsTargetWhileNormalGateStaysClosed()=World(RecoveryProgramKind.DB_RESET).use {w ->
        val b=w.call("acquireStop",obj("ownerId" to "original-reset","ttlMs" to 30000L))
        val p=w.call("beginProtected",obj("barrierId" to b.text("barrierId"),"ownerId" to "original-reset","generation" to b.number("generation"),"dbUuid" to w.database,"kind" to "db_reset")).text("permitId")
        assertTrue(w.call("enterProtected",obj("permitId" to p)).flag("grant"))
        w.call("dbResetBegin",obj("permitId" to p,"newDbUuid" to w.target))
        w.call("dbResetComplete",obj("permitId" to p,"newDbUuid" to w.target))
        w.call("closeProtected",obj("permitId" to p));w.call("releaseStop",obj("barrierId" to b.text("barrierId"),"ownerId" to "original-reset","generation" to b.number("generation")))
        val c=w.ledger.v2Read("control","1")!!;assertEquals(w.target,c.text("boundDbUuid"));assertEquals("Ready",c.text("resetState"));assertEquals("awaiting_source",c.text("recoveryGatePhase"))
        assertEquals(0L,w.ledger.v2Count("permit"));assertEquals(0L,w.ledger.v2Count("barrier"))
    }
    @Test fun originalAuthProgramCanRetryItsOwnProtectionAfterAConfirmedRelease()=World(RecoveryProgramKind.AUTH_PENDING).use {w ->
        w.bootstrap()
        repeat(2){
            val b=w.call("acquireStop",obj("ownerId" to "original-auth-pending","ttlMs" to 30000L))
            val p=w.call("beginProtected",obj("barrierId" to b.text("barrierId"),"ownerId" to "original-auth-pending","generation" to b.number("generation"),"dbUuid" to w.database,"kind" to "community_prepare")).text("permitId")
            assertTrue(w.call("enterProtected",obj("permitId" to p)).flag("grant"));w.call("closeProtected",obj("permitId" to p))
            w.call("releaseStop",obj("barrierId" to b.text("barrierId"),"ownerId" to "original-auth-pending","generation" to b.number("generation")))
        }
        assertEquals(0L,w.ledger.v2Count("barrier"))
    }
    @Test fun chainFactsRollbackWithTheActualExecutionReceiptAndRetryTheSameIntent()=World().use {w ->
        w.bootstrap();val h=w.prepare("enterOrCoalesceDriver",obj("dbUuid" to w.database))
        w.ledger.v2.beforeReceiptForTest={throw ControlError("StorageWait")}
        assertThrows(ControlError::class.java){w.ledger.v2.call(w.owner,"executeRequest",obj("handle" to h))}
        assertEquals(0L,w.ledger.v2Count("participant"));assertFalse(w.ledger.v2Read("control","1")!!.getJSONObject("recoveryChain").has("driverIntent"))
        w.ledger.v2.beforeReceiptForTest=null
        assertEquals("Reserved",w.ledger.v2.call(w.owner,"executeRequest",obj("handle" to h)).getJSONObject("reply").getJSONObject("result").text("code"))
        assertEquals(h.text("intentNonce"),w.ledger.v2Read("control","1")!!.getJSONObject("recoveryChain").text("driverIntent"))
    }
    @Test fun inProgressOnlyAllowsOriginalDbResetTargetAndKindNotBootstrapOrCommunityPreparation()=World(RecoveryProgramKind.DB_RESET).use {w ->
        assertThrows(ControlError::class.java){w.prepare("beginBootstrap",obj())}
        assertEquals("InProgress",w.ledger.v2Read("control","1")!!.text("resetState"));assertEquals(w.target,w.ledger.v2Read("control","1")!!.text("resetTargetUuid"))
        assertEquals(0L,w.ledger.v2Count("permit"))
    }
}
