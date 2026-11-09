// Reviewer(sol) notifbackoff-75526eb3 test (source: .team/reviews/notifbackoff-75526eb3-evidence/NotificationActiveBindingReviewTest.kt), brought in unchanged except the nullable parent in the last print (see the comment there).
// Reviewer(sol) notifbackoff-84a66082 test, brought in unchanged (source: .team/reviews/notifbackoff-84a66082-evidence/NotificationBackoffReviewTest.kt). Needs work-testing/Room on the test classpath (init script, see the evidence RUN_NOTES).
package com.fentanest.mysafetyreport

import android.app.Application
import android.app.Notification
import android.service.notification.StatusBarNotification
import android.content.Context
import android.content.SharedPreferences
import android.os.Looper
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import androidx.work.impl.model.WorkName
import com.google.common.util.concurrent.ListenableFuture
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode

/** Real application preference listener, native inbox and WorkManager database. No Flutter engine or OS job execution. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=SafetyReportApplication::class,sdk=[28])
@LooperMode(LooperMode.Mode.PAUSED)
class NotificationActiveBindingReviewTest {
 private val context get()=RuntimeEnvironment.getApplication()
 private val prefs get()=context.getSharedPreferences("FlutterSharedPreferences",Context.MODE_PRIVATE)
 private lateinit var app:SafetyReportApplication
 private lateinit var wm:WorkManagerImpl
 private lateinit var oldId:String
 private lateinit var identity:JSONObject
 @Before fun setup(){
  app=RuntimeEnvironment.getApplication() as SafetyReportApplication
  ProcessingInboxStore::class.java.getDeclaredField("instance").apply{isAccessible=true;(get(null) as? ProcessingInboxStore)?.close();set(null,null)}
  context.deleteDatabase("processing_inbox.db")
  prefs.edit().clear().putString("flutter.appMode","standalone").putString("flutter.standaloneUsername","synthetic").commit()
  identity=JSONObject(mapOf("version" to 1,"owner" to "synthetic-owner","queue_owner" to "synthetic-owner:preserved-data","identity" to "old-login","native_generation" to 0,"last_success_at" to 1L))
  prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY,identity.toString()).commit()
  ProcessingInboxStore.get(context).put(PrefsInbox.QUEUE,"synthetic",scope=ProcessingInboxStore.get(context).scope(prefs,PrefsInbox.QUEUE))
  WorkManagerTestInitHelper.initializeTestWorkManager(context,Configuration.Builder().setExecutor(SynchronousExecutor()).build())
  wm=WorkManagerImpl.getInstance(context)
  val request=OneTimeWorkRequest.Builder(NotificationWork::class.java).setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).setBackoffCriteria(BackoffPolicy.EXPONENTIAL,30,TimeUnit.SECONDS).setInitialDelay(5,TimeUnit.HOURS).build()
  oldId=request.id.toString()
  val spec=request.workSpec
  spec.runAttemptCount=8
  spec.lastEnqueueTime=System.currentTimeMillis()
  wm.workDatabase.workSpecDao().insertWorkSpec(spec)
  wm.workDatabase.workNameDao().insert(WorkName("notification-processing",oldId))
  shadowOf(Looper.getMainLooper()).idle()
  assertEquals(oldId,live())
 }
 @After fun cleanup(){
  (NotificationWork::class.java.getDeclaredField("active").apply{isAccessible=true}.get(null) as java.util.concurrent.atomic.AtomicBoolean).set(false)
  val l=SafetyReportApplication::class.java.getDeclaredField("userActionListener").apply{isAccessible=true}.get(app) as SharedPreferences.OnSharedPreferenceChangeListener
  prefs.unregisterOnSharedPreferenceChangeListener(l)
  await(wm.cancelAllWork().result);wm.closeDatabase();WorkManagerImpl.setDelegate(null)
  ProcessingInboxStore::class.java.getDeclaredField("instance").apply{isAccessible=true;(get(null) as? ProcessingInboxStore)?.close();set(null,null)}
 }
 private fun <T> await(f:ListenableFuture<T>):T {repeat(500){shadowOf(Looper.getMainLooper()).idle();if(f.isDone)return f.get();Thread.sleep(5)};return f.get(1,TimeUnit.SECONDS)}
 private fun live():String=await(wm.getWorkInfosForUniqueWork("notification-processing")).single{!it.state.isFinished}.id.toString()
 private fun settle(){repeat(100){shadowOf(Looper.getMainLooper()).idle();Thread.sleep(5)}}
 @Test fun timestampRefreshMustPreserveWaitingRetryAndAttemptCount(){
  identity.put("last_success_at",2L)
  prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY,identity.toString()).commit();settle()
  val now=live();val count=wm.workDatabase.workSpecDao().getWorkSpec(now)!!.runAttemptCount
  println("refresh preservedId=${now==oldId} attempts=$count")
  assertEquals(oldId,now);assertEquals(8,count)
 }
 @Test fun newQueueScopeMustWakeImmediately(){
  identity.put("queue_owner","synthetic-owner:new-data")
  prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY,identity.toString()).commit();settle()
  assertNotEquals(oldId,live())
 }
 @Test fun renewedLoginWithSameQueueMustWakeWaitingRetry(){
  val oldQueue=ClientGateGuard.ownerScope(prefs);val oldExecution=ClientGateGuard.configStamp(prefs)
  identity.put("identity","new-login").put("last_success_at",2L)
  prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY,identity.toString()).commit();settle()
  assertEquals(oldQueue,ClientGateGuard.ownerScope(prefs));assertNotEquals(oldExecution,ClientGateGuard.configStamp(prefs))
  val now=live();println("renewed-login sameQueue=true executionChanged=true preservedId=${now==oldId} attempts=${wm.workDatabase.workSpecDao().getWorkSpec(now)!!.runAttemptCount}")
  assertNotEquals("a real renewed login must cut the old failed execution's wait",oldId,now)
 }
 private fun postAnswer(){
  val n=Notification.Builder(context).setSmallIcon(R.drawable.ic_stat_logo).setContentTitle("답변 SPP-2610-0000020").build()
  val sbn=StatusBarNotification("kr.go.safepeople","kr.go.safepeople",1,"synthetic",12345,0,0,n,android.os.Process.myUserHandle(),System.currentTimeMillis())
  val service=Robolectric.buildService(NotificationService::class.java).create().get()
  service.onNotificationPosted(sbn);settle()
 }
 @Test fun newAnswerCutsAnEnqueuedRetryWithoutIdentityRefresh(){
  postAnswer();val id=live()
  assertNotEquals(oldId,id)
  assertEquals(0,wm.workDatabase.workSpecDao().getWorkSpec(id)!!.runAttemptCount)
  assertEquals(0L,wm.workDatabase.workSpecDao().getWorkSpec(id)!!.initialDelay)
 }
 @Test fun firstAnswerEnqueuesWorkImmediately(){
  await(wm.cancelUniqueWork("notification-processing").result)
  ProcessingInboxStore.get(context).writableDatabase.delete("events",null,null)
  postAnswer();val id=live()
  assertEquals(1,ProcessingInboxStore.get(context).pendingCount(prefs,PrefsInbox.QUEUE))
  assertEquals(0,wm.workDatabase.workSpecDao().getWorkSpec(id)!!.runAttemptCount)
  assertEquals(0L,wm.workDatabase.workSpecDao().getWorkSpec(id)!!.initialDelay)
 }

 @Test fun activeOldBindingMustNotHoldNewBindingBehindItsRetry(){
  val dao=wm.workDatabase.workSpecDao()
  val oldStamp=ClientGateGuard.configStamp(prefs)
  dao.setState(WorkInfo.State.RUNNING,oldId)
  val flag=NotificationWork::class.java.getDeclaredField("active").apply{isAccessible=true}.get(null) as java.util.concurrent.atomic.AtomicBoolean
  flag.set(true)
  identity.put("identity","external-renewed-login").put("last_success_at",3L)
  prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY,identity.toString()).commit();settle()
  assertNotEquals(oldStamp,ClientGateGuard.configStamp(prefs))
  val queued=await(wm.getWorkInfosForUniqueWork("notification-processing")).filter{!it.state.isFinished}
  val successor=queued.single{it.id.toString()!=oldId}
  // NotificationWork.finish(false) returns Result.retry for the obsolete worker. Model the WorkManager
  // DB state after that result; the real enqueue above has already installed its dependency graph.
  dao.setState(WorkInfo.State.ENQUEUED,oldId);dao.setLastEnqueueTime(oldId,System.currentTimeMillis());flag.set(false)
  val child=dao.getWorkSpec(successor.id.toString())!!
  // Brought-in change (only this line pair): WorkManager REPLACE deletes the replaced row, so the obsolete run's
  // retry has no row to land in (the original `!!` threw on a null parent).
  val parent=dao.getWorkSpec(oldId)
  println("new binding: oldState=${parent?.state ?: "deleted"} attempts=${parent?.runAttemptCount} childState=${child.state} parentRemainingMs=${parent?.let{it.calculateNextRunTime()-System.currentTimeMillis()}}")
  assertEquals("new execution must not stay blocked behind the obsolete execution's retry",WorkInfo.State.ENQUEUED,child.state)
 }

}
