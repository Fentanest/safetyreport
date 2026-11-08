package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.Closeable
import java.util.UUID

/** Dart connection lifetimes use C1's existing coordinator. No native business
 * journal/sequence/owner lock is migrated. Leases survive engine detach until
 * actual SQLite-close ACK; unknown/dead engines remain fail-closed until death.
 */
internal object DatabaseBridge {
    private data class Held(val path: File,val value: Closeable)
    private val held=mutableMapOf<String,Held>()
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
    private fun add(path:File,value:Closeable):String=UUID.randomUUID().toString().also { held[it]=Held(path,value) }
    @Synchronized fun call(context:Context,method:String,args:Map<*,*>):Any? {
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
