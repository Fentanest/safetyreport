package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.Closeable
import java.util.UUID

/** Dart connection lifetimes use C1's existing coordinator. No native business
 * journal/sequence/owner lock is migrated. A lease is released only by the Dart
 * SQLite-close ACK (dbRelease). Engine detach is NOT a close ACK: sqflite_common_ffi
 * runs SQLite in a helper isolate that can outlive the engine's root isolate with an
 * open handle/transaction, so a destroyed engine's leases stay held (fail-closed for
 * exchange) until the process dies. [detach] only marks them as left by a destroyed
 * engine for diagnostics. Ordinary opens take only shared connection leases, so such
 * an orphan does not stop another engine from opening the DB (LocalDbService._open).
 */
internal object DatabaseBridge {
    /** [tag]: "handle:<sqflite helper db id>" for a SQLite handle's connection lease (set by dbTag after the
     * open reply), "activity" for a readActivity guard without a handle, null while an open is in flight. */
    private data class Held(val path: File,val value: Closeable,val owner:String,val at:Long,var tag:String?=null)
    private val held=mutableMapOf<String,Held>()
    private val attached=mutableSetOf<String>()
    private fun kind(value:Closeable)=when(value){is DatabaseCoordinator.Connection->"connection";is DatabaseCoordinator.Write->"write";is DatabaseCoordinator.Drain->"drain";is DatabaseCoordinator.Exchange->"exchange";else->"other"}
    @Synchronized fun attach(owner:String) { attached.add(owner) }
    /** The engine is being destroyed. Nothing is released (no close ACK); returns how many
     * leases it leaves behind, which later Busy diagnostics report as `*_detached`. */
    @Synchronized fun detach(owner:String):Int {
        attached.remove(owner)
        return held.values.count { it.owner==owner }
    }
    /** Destroyed engines that still hold leases on [path]'s family, with the helper db ids of their SQLite
     * handles. `provable` is false when some lease cannot be tied to a handle we can close (an untagged
     * connection = open in flight, or a drain/exchange whose borrowed handles have no own lease). */
    @Synchronized fun detachedOwners(family:File):List<Map<String,Any>> {
        val byOwner=held.values.filter { it.path==family && it.owner !in attached }.groupBy { it.owner }
        return byOwner.map { (owner,leases) ->
            val handles=leases.mapNotNull { it.tag?.removePrefix("handle:")?.takeIf { _ -> it.tag!!.startsWith("handle:") }?.toIntOrNull() }
            val untagged=leases.count { it.value is DatabaseCoordinator.Connection && it.tag==null }
            val exchange=leases.any { it.value is DatabaseCoordinator.Drain || it.value is DatabaseCoordinator.Exchange }
            mapOf("owner" to owner,"handles" to handles,"provable" to (untagged==0 && !exchange))
        }
    }
    /** After the destroyed engine's own helper isolate acknowledged closing every handle listed by
     * [detachedOwners], release that owner's leases on this family (writes first). Never touches an
     * attached (live) engine, another family, or an owner whose leases are not all provable. */
    @Synchronized fun releaseDetached(owner:String,family:File):Int {
        if(owner in attached) throw IllegalStateException("database_owner_attached")
        val mine=held.filterValues { it.owner==owner && it.path==family }
        if(mine.values.any { (it.value is DatabaseCoordinator.Connection && it.tag==null) || it.value is DatabaseCoordinator.Drain || it.value is DatabaseCoordinator.Exchange }) throw IllegalStateException("database_orphan_unprovable")
        val order=listOf("write","connection","other")
        var released=0
        for((id,h) in mine.entries.sortedBy { order.indexOf(kind(it.value.value)).let { i -> if(i<0) 2 else i } }) {
            h.value.close();held.remove(id);released++
        }
        return released
    }
    /** Identifier-free picture of who holds leases, for the Busy diagnostic. */
    @Synchronized fun holders(owner:String):Map<String,Any> {
        val now=System.currentTimeMillis()
        val out=linkedMapOf<String,Any>()
        for(h in held.values) {
            val who=when { h.owner==owner -> "self"; h.owner in attached -> "other"; else -> "detached" }
            val key="${kind(h.value)}_$who"
            out[key]=((out[key] as? Int) ?: 0)+1
            val age="${key}_max_age_s"
            out[age]=maxOf((out[age] as? Long) ?: 0L,(now-h.at)/1000)
        }
        return out
    }
    private val names=listOf("standalone_reports.db","standalone_reports_demo.db")
    private fun family(context:Context,path:String):File? {
        val requested=File(path).absoluteFile
        val root=context.getDatabasePath(names.first()).parentFile!!.canonicalFile
        val looksManaged=names.any { requested.name==it || requested.name.startsWith("$it.") || requested.name in listOf("$it-wal","$it-shm","$it-journal") }
        if(requested.parentFile?.canonicalFile==root && looksManaged) StoragePaths.within(root,requested)
        val file=requested.canonicalFile
        if(file.parentFile!=root)return null
        return names.firstOrNull { file.name==it || file.name.startsWith("$it.") || file.name in listOf("$it-wal","$it-shm","$it-journal") }?.let { File(root,it) }
    }
    @Synchronized fun call(context:Context,method:String,args:Map<*,*>,owner:String=""):Any? {
        fun add(path:File,value:Closeable):String=UUID.randomUUID().toString().also { held[it]=Held(path,value,owner,System.currentTimeMillis()) }
        fun path()=File(args["path"] as String).absoluteFile
        fun token()=held[args["token"] as String]?:error("database_lease_missing")
        return when(method) {
            "dbIdentity" -> {val file=StoragePaths.withinAny(StoragePaths.privateRoots(context)+listOf(context.getDatabasePath(names.first()).parentFile!!),path());android.system.Os.stat(file.path).let { "${it.st_dev}:${it.st_ino}" }}
            "dbResolve" -> {
                val file=path(); val family=family(context,file.path)
                mapOf("path" to file.canonicalPath,"family" to (family?.path?:""))
            }
            "dbConnect" -> {val p=family(context,path().path)?:error("database_scope");val connection=NativeStorage.personalDatabaseCoordinator(context,p.name).openConnection()
                try { NativeStorage.quarantineFiles(context,p.path).beforeOpen(connection);add(p,connection).also { if(args["role"]=="activity") held[it]!!.tag="activity" } } catch(e:Exception){connection.close();throw e}}
            "dbTag" -> {val t=token();check(t.owner==owner && t.value is DatabaseCoordinator.Connection && t.tag==null){"database_tag"}
                t.tag="handle:"+(args["sqliteId"] as Number).toInt();null}
            "dbOwner" -> owner
            "dbDetachedOwners" -> {val p=family(context,path().path)?:error("database_scope");detachedOwners(p)}
            "dbReleaseDetached" -> {val p=family(context,path().path)?:error("database_scope");releaseDetached(args["owner"] as String,p)}
            "dbCheckExclusiveOpen" -> {val t=token();(t.value as DatabaseCoordinator.Exchange).checkFor(t.path)
                val decision=NativeStorage.quarantineFiles(context,t.path.path).recoverBeforeOpen(t.value)
                check(decision.status in setOf("clean","clean_with_archive")){decision.status};null}
            "dbDrain" -> {val p=family(context,path().path)?:error("database_scope");add(p,NativeStorage.personalDatabaseCoordinator(context,p.name).beginDrain())}
            "dbExchange" -> {val t=token();add(t.path,(t.value as DatabaseCoordinator.Drain).tryExchange())}
            "dbWrite" -> {val t=token();add(t.path,if(args["exclusive"]==true)(t.value as DatabaseCoordinator.Connection).exclusiveWrites() else (t.value as DatabaseCoordinator.Connection).beginWrite())}
            "dbCheck" -> {val t=token();when(val v=t.value){is DatabaseCoordinator.Connection->v.checkFor(t.path);is DatabaseCoordinator.Exchange->v.checkFor(t.path);else->error("database_check_kind")};null}
            "dbRelease" -> {val id=args["token"] as String;val t=held[id];if(t!=null){t.value.close();held.remove(id)};null}
            "dbValidateFile" -> {
                val requested=path();val roots=StoragePaths.privateRoots(context)+listOf(context.getDatabasePath(names.first()).parentFile!!)
                val file=if(args["read"]==true)requested.canonicalFile.also { require(it.isFile) }else StoragePaths.withinAny(roots,requested)
                require(args["read"]==true||StoragePaths.privateRoots(context).none { it.canonicalFile==file })
                val dbRoot=context.getDatabasePath(names.first()).parentFile!!.canonicalFile
                if(args["read"]!=true&&(file==dbRoot||file.path.startsWith(dbRoot.path+"/"))) {
                    val t=token();(t.value as DatabaseCoordinator.Exchange).checkFor(t.path)
                    require(file!=dbRoot)
                    val relative=file.relativeTo(dbRoot).invariantSeparatorsPath
                    require(relative.startsWith(t.path.name+".")||relative==t.path.name||relative in listOf(t.path.name+"-wal",t.path.name+"-shm",t.path.name+"-journal")||relative=="backups"||relative.startsWith("backups/pre-rebuild-"))
                }
                file.path
            }
            else ->error("database_method")
        }
    }
}
