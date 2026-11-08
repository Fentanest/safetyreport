package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.Closeable
import java.util.UUID

/** Dart connection lifetimes use C1's existing coordinator. No native business
 * journal/sequence/owner lock is migrated. A lease is released by the Dart SQLite-close
 * ACK, or when the FlutterEngine that took it is destroyed ([detach]): a destroyed engine
 * runs no more Dart/SQL, so keeping its lease would only lock every later engine of this
 * process out of the database until the process dies (2026-11-08 fold: back on the first
 * screen destroyed the main engine; the next engine could not open the DB until force-stop).
 */
internal object DatabaseBridge {
    private data class Held(val path: File,val value: Closeable,val owner:String,val at:Long)
    private val held=mutableMapOf<String,Held>()
    private val attached=mutableSetOf<String>()
    private fun kind(value:Closeable)=when(value){is DatabaseCoordinator.Connection->"connection";is DatabaseCoordinator.Write->"write";is DatabaseCoordinator.Drain->"drain";is DatabaseCoordinator.Exchange->"exchange";else->"other"}
    @Synchronized fun attach(owner:String) { attached.add(owner) }
    /** Releases every lease the destroyed engine still holds (inner leases first). Returns the count. */
    @Synchronized fun detach(owner:String):Int {
        attached.remove(owner)
        val order=listOf("write","exchange","drain","connection","other")
        val mine=held.filterValues { it.owner==owner }.entries.sortedBy { order.indexOf(kind(it.value.value)) }
        var released=0
        for((id,h) in mine) {
            try { h.value.close();released++ } catch(_:Exception) { /* keep the entry: still fail-closed */ continue }
            held.remove(id)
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
                try { NativeStorage.quarantineFiles(context,p.path).beforeOpen(connection);add(p,connection) } catch(e:Exception){connection.close();throw e}}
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
