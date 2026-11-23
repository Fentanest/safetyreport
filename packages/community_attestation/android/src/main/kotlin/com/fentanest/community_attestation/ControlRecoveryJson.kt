package com.fentanest.community_attestation

import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/** Strict, bounded recovery metadata. Android JSONObject alone silently accepts duplicate keys. */
internal object ControlRecoveryJson {
    fun objectFrom(bytes:ByteArray,maxBytes:Int=16384):JSONObject {
        require(bytes.isNotEmpty() && bytes.size<=maxBytes)
        val decoder=Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
        val parser=Parser(decoder.decode(ByteBuffer.wrap(bytes)).toString())
        val value=parser.value(0);parser.space();require(parser.done())
        return value as? JSONObject ?: throw IllegalArgumentException("recovery_object_required")
    }
    /** TORN-WRITES: bytes an interrupted write of a JSON object leaves — empty, or a strict prefix: the strict parser
     * runs out of input before the value ends (a cut inside a UTF-8 character included). A complete value, valid or
     * not, and malformed bytes before the end are never a prefix. */
    fun isTruncatedPrefix(bytes:ByteArray):Boolean {
        if(bytes.isEmpty())return true
        val decoder=Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
        val out=java.nio.CharBuffer.allocate(bytes.size)
        if(decoder.decode(ByteBuffer.wrap(bytes),out,false).isError)return false // malformed before the end
        out.flip()
        val parser=Parser(out.toString())
        return try {parser.value(0);false}catch(_:Exception){parser.hitEnd}
    }
    private class Parser(private val input:String) {
        private var at=0
        /** The input ended before the value did (only a strict prefix of some value does this). */
        var hitEnd=false
            private set
        fun done()=at==input.length
        fun space(){while(at<input.length && input[at] in " \t\r\n")at++}
        private fun take():Char {if(at>=input.length){hitEnd=true;throw IllegalArgumentException("recovery_json_end")};return input[at++]}
        fun value(depth:Int):Any {
            require(depth<32);space()
            return when(val c=take()) {
                '{'->{val out=JSONObject();val keys=hashSetOf<String>();space();if(at<input.length && input[at]=='}'){at++;out}else {
                    while(true){space();require(take()=='"');val key=string();require(keys.add(key)){"duplicate_recovery_key"};space();require(take()==':');out.put(key,value(depth+1));space();when(take()){'}'->break;','->Unit;else->throw IllegalArgumentException("invalid_recovery_object")}}
                    out
                }}
                '['->{val out=JSONArray();space();if(at<input.length && input[at]==']'){at++;out}else {while(true){out.put(value(depth+1));space();when(take()){']'->break;','->Unit;else->throw IllegalArgumentException("invalid_recovery_array")}};out}}
                '"'->string()
                't'->{literal("rue");true}
                'f'->{literal("alse");false}
                'n'->{literal("ull");JSONObject.NULL}
                else->{require(c=='-' || c in '0'..'9');val begin=at-1;while(at<input.length && input[at] !in ",]} \t\r\n")at++;val raw=input.substring(begin,at);if(at>=input.length && Regex("-|-?(0|[1-9][0-9]*)").matches(raw))hitEnd=true;require(Regex("-?(0|[1-9][0-9]*)").matches(raw));raw.toLong()}
            }
        }
        private fun literal(tail:String){if(input.length-at<tail.length && tail.startsWith(input.substring(at))){hitEnd=true};require(input.startsWith(tail,at));at+=tail.length}
        private fun string():String {
            val out=StringBuilder()
            while(true) {
                val c=take();if(c=='"')return out.toString();require(c.code>=32)
                if(c!='\\'){out.append(c);continue}
                when(val escaped=take()) {
                    '"','\\','/'->out.append(escaped)
                    'b'->out.append('\b');'f'->out.append('\u000c');'n'->out.append('\n');'r'->out.append('\r');'t'->out.append('\t')
                    'u'->{if(at+4>input.length)hitEnd=true;require(at+4<=input.length);val hex=input.substring(at,at+4);require(hex.all {it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F'});out.append(hex.toInt(16).toChar());at+=4}
                    else->throw IllegalArgumentException("invalid_recovery_escape")
                }
            }
        }
    }
}
