package android.content
class ContentValues {
    val values = linkedMapOf<String,String>()
    fun put(key:String,value:String) { values[key]=value }
}
