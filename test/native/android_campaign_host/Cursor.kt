package android.database
import java.sql.ResultSet
import java.sql.PreparedStatement
class SQLException(message:String?,cause:Throwable?=null):RuntimeException(message,cause)
class Cursor(private val rows:ResultSet,private val statement:PreparedStatement):java.io.Closeable {
    fun moveToFirst()=rows.next()
    fun moveToNext()=rows.next()
    fun getString(index:Int):String=rows.getString(index+1)
    fun getLong(index:Int):Long=rows.getLong(index+1)
    fun getInt(index:Int):Int=rows.getInt(index+1)
    override fun close(){try{rows.close()}finally{statement.close()}}
}
