// A small JSON reader (objects -> Map, arrays -> List, numbers -> Double), so the library needs nothing outside Kotlin's own library
// and the loader can be unit-tested on a desktop JVM (android's org.json is not available there).
package ai.stork.live

internal class Json private constructor(private val s: String) {
    private var p = 0

    companion object {
        fun parse(text: String): Any? {
            val j = Json(text); val v = j.value(); j.ws()
            if (j.p != text.length) throw IllegalArgumentException("unexpected text after JSON value at ${j.p}")
            return v
        }
    }

    private fun ws() { while (p < s.length && (s[p] == ' ' || s[p] == '\n' || s[p] == '\r' || s[p] == '\t')) p++ }
    private fun fail(what: String): Nothing = throw IllegalArgumentException("bad JSON: $what at $p")

    private fun value(): Any? {
        ws(); if (p >= s.length) fail("unexpected end")
        return when (val c = s[p]) {
            '{' -> obj()
            '[' -> arr()
            '"' -> str()
            't' -> lit("true", true)
            'f' -> lit("false", false)
            'n' -> lit("null", null)
            else -> if (c == '-' || c in '0'..'9') num() else fail("unexpected '$c'")
        }
    }

    private fun lit(word: String, v: Any?): Any? { if (!s.startsWith(word, p)) fail("expected $word"); p += word.length; return v }

    private fun num(): Double {
        val a = p
        while (p < s.length && (s[p] in '0'..'9' || s[p] == '-' || s[p] == '+' || s[p] == '.' || s[p] == 'e' || s[p] == 'E')) p++
        return s.substring(a, p).toDoubleOrNull() ?: fail("bad number")
    }

    private fun str(): String {
        p++; val b = StringBuilder()
        while (true) {
            if (p >= s.length) fail("unterminated string")
            val c = s[p++]
            if (c == '"') return b.toString()
            if (c != '\\') { b.append(c); continue }
            if (p >= s.length) fail("unterminated escape")
            when (val e = s[p++]) {
                'n' -> b.append('\n'); 't' -> b.append('\t'); 'r' -> b.append('\r'); 'b' -> b.append('\b'); 'f' -> b.append('\u000c')
                'u' -> { if (p + 4 > s.length) fail("bad \\u escape"); b.append(s.substring(p, p + 4).toInt(16).toChar()); p += 4 }
                else -> b.append(e)
            }
        }
    }

    private fun arr(): List<Any?> {
        p++; val out = ArrayList<Any?>(); ws()
        if (p < s.length && s[p] == ']') { p++; return out }
        while (true) {
            out.add(value()); ws()
            if (p >= s.length) fail("unterminated array")
            when (s[p++]) { ',' -> {}; ']' -> return out; else -> fail("expected , or ]") }
        }
    }

    private fun obj(): Map<String, Any?> {
        p++; val out = LinkedHashMap<String, Any?>(); ws()
        if (p < s.length && s[p] == '}') { p++; return out }
        while (true) {
            ws(); if (p >= s.length || s[p] != '"') fail("expected a key")
            val k = str(); ws()
            if (p >= s.length || s[p++] != ':') fail("expected :")
            out[k] = value(); ws()
            if (p >= s.length) fail("unterminated object")
            when (s[p++]) { ',' -> {}; '}' -> return out; else -> fail("expected , or }") }
        }
    }
}
