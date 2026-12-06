package com.fluxget.engine

/** Minimal JSON reader/writer for engine state files (objects, arrays, strings, numbers, bool, null). */
object Json {
    fun quote(s: String): String = buildString {
        append('"')
        for (c in s) when {
            c == '"' -> append("\\\"")
            c == '\\' -> append("\\\\")
            c == '\n' -> append("\\n")
            c == '\r' -> append("\\r")
            c == '\t' -> append("\\t")
            c.code < 0x20 -> append(String.format("\\u%04x", c.code))
            else -> append(c)
        }
        append('"')
    }

    fun parse(text: String): Any? = Parser(text).run { val v = value(); ws(); require(i == t.length) { "trailing data" }; v }

    private class Parser(val t: String) {
        var i = 0
        fun ws() { while (i < t.length && t[i].isWhitespace()) i++ }
        fun value(): Any? {
            ws()
            require(i < t.length) { "unexpected end" }
            return when (val c = t[i]) {
                '{' -> obj()
                '[' -> arr()
                '"' -> str()
                't' -> lit("true", true)
                'f' -> lit("false", false)
                'n' -> lit("null", null)
                else -> if (c == '-' || c.isDigit()) num() else throw IllegalArgumentException("bad char $c at $i")
            }
        }
        fun lit(word: String, v: Any?): Any? { require(t.startsWith(word, i)); i += word.length; return v }
        fun num(): Number {
            val s = i
            while (i < t.length && (t[i].isDigit() || t[i] in "+-.eE")) i++
            val raw = t.substring(s, i)
            return raw.toLongOrNull() ?: raw.toDouble()
        }
        fun str(): String {
            i++
            val sb = StringBuilder()
            while (true) {
                require(i < t.length) { "unterminated string" }
                val c = t[i++]
                when (c) {
                    '"' -> return sb.toString()
                    '\\' -> when (val e = t[i++]) {
                        'n' -> sb.append('\n'); 't' -> sb.append('\t'); 'r' -> sb.append('\r')
                        'b' -> sb.append('\b'); 'f' -> sb.append('\u000c')
                        'u' -> { sb.append(t.substring(i, i + 4).toInt(16).toChar()); i += 4 }
                        else -> sb.append(e)
                    }
                    else -> sb.append(c)
                }
            }
        }
        fun arr(): List<Any?> {
            i++; val out = ArrayList<Any?>(); ws()
            if (t[i] == ']') { i++; return out }
            while (true) {
                out.add(value()); ws()
                when (t[i++]) { ',' -> continue; ']' -> return out; else -> throw IllegalArgumentException("expected , or ]") }
            }
        }
        fun obj(): Map<String, Any?> {
            i++; val out = LinkedHashMap<String, Any?>(); ws()
            if (t[i] == '}') { i++; return out }
            while (true) {
                ws(); val k = str(); ws()
                require(t[i++] == ':') { "expected :" }
                out[k] = value(); ws()
                when (t[i++]) { ',' -> continue; '}' -> return out; else -> throw IllegalArgumentException("expected , or }") }
            }
        }
    }
}
