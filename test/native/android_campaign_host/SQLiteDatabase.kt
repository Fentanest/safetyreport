package android.database.sqlite
import android.content.ContentValues
import android.database.Cursor
import android.database.SQLException
import java.sql.DriverManager
/** Host-only SQL adapter. Authority/state transitions are the unchanged Android
 * CampaignLedger/CampaignInput source. Not Android SQLite/JNI or an OS fixture. */
class SQLiteDatabase(path:String):java.io.Closeable {
    private val db=DriverManager.getConnection("jdbc:sqlite:$path")
    private var successful=false
    // Journal mode only, matched to the phone default: the product opens the control DB without naming a journal
    // mode (CampaignControl.kt openOrCreateDatabase; it sets only PRAGMA synchronous=FULL, CampaignLedger.kt), and
    // Android API 28+ then opens such a DB in compatibility WAL (framework SQLiteDatabase/SQLiteCompatibilityWalFlags;
    // the Robolectric host shows -wal/-shm). Plain JDBC would default to DELETE (about 3-4 fsyncs per commit instead
    // of 1). Not checked on a real device; a device configured without compatibility WAL would differ.
    // synchronous is not touched here: the product's own PRAGMA synchronous=FULL still applies.
    init { db.createStatement().use { it.execute("PRAGMA journal_mode=WAL") } }
    companion object {
        const val CONFLICT_REPLACE=5
        fun openOrCreateDatabase(file:java.io.File,factory:Any?)=SQLiteDatabase(file.path)
    }
    private fun <T> sql(body:()->T):T=try{body()}catch(e:java.sql.SQLException){throw SQLException(e.message,e)}
    fun execSQL(text:String,args:Array<out Any?> = emptyArray())=sql {
        db.prepareStatement(text).use { s -> args.forEachIndexed { i,v -> s.setObject(i+1,v) };s.execute();Unit }
    }
    fun rawQuery(text:String,args:Array<String>?):Cursor=sql {
        val s=db.prepareStatement(text)
        try{args?.forEachIndexed { i,v -> s.setString(i+1,v) };Cursor(s.executeQuery(),s)}catch(e:Exception){s.close();throw e}
    }
    fun delete(table:String,where:String?,args:Array<String>?):Int=sql {
        db.prepareStatement("DELETE FROM $table"+(where?.let {" WHERE $it"} ?: "")).use {s->args?.forEachIndexed { i,v ->s.setString(i+1,v)};s.executeUpdate()}
    }
    fun insertWithOnConflict(table:String,nullColumnHack:String?,values:ContentValues,conflict:Int):Long=sql {
        require(conflict==CONFLICT_REPLACE)
        val keys=values.values.keys.toList()
        db.prepareStatement("INSERT OR REPLACE INTO $table ("+keys.joinToString(",")+") VALUES ("+keys.joinToString(","){"?"}+")").use {s->keys.forEachIndexed {i,k->s.setString(i+1,values.values[k])};s.executeUpdate().toLong()}
    }
    fun beginTransaction()=sql {db.autoCommit=false;successful=false}
    fun setTransactionSuccessful(){successful=true}
    fun endTransaction()=sql {try{if(successful)db.commit()else db.rollback()}finally{db.autoCommit=true}}
    override fun close(){db.close()}
}
