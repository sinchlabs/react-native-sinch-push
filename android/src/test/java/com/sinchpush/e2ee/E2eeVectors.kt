package com.sinchpush.e2ee

import com.sinchpush.socket.TestJson
import com.sinchpush.socket.jsonArray
import com.sinchpush.socket.jsonObject
import java.io.File

/**
 * `testdata/e2ee/vectors.v1.json`, read at test time (never hard-coded, never skipped: the file is
 * tracked in this repository, see `testdata/e2ee/VECTORS_PIN.md`). `E2EE_VECTORS` overrides the path.
 */
internal object E2eeVectors {
    private const val RELATIVE = "testdata/e2ee/vectors.v1.json"

    val root: Map<String, Any?> by lazy {
        val file = locate() ?: error("E2EE vectors not found (looked for $RELATIVE above ${File("").absolutePath}); set E2EE_VECTORS")
        TestJson.parse(file.readText()).jsonObject()
    }

    private fun locate(): File? {
        System.getenv("E2EE_VECTORS")?.let { return File(it).takeIf(File::isFile) }
        var dir: File? = File("").absoluteFile
        while (dir != null) {
            File(dir, RELATIVE).takeIf(File::isFile)?.let { return it }
            dir = dir.parentFile
        }
        return null
    }

    fun rows(section: String): List<Map<String, Any?>> = root[section].jsonArray().map { it.jsonObject() }

    fun obj(section: String): Map<String, Any?> = root[section].jsonObject()

    val nowSeconds: Long get() = (root["now_unix_seconds"] as Long)

    /** The named key of the `keys` section. */
    fun key(name: String): Map<String, Any?> =
        rows("keys").firstOrNull { it["name"] == name } ?: error("no key named $name")
}

internal fun String.hexToBytes(): ByteArray {
    require(length % 2 == 0) { "odd hex length" }
    return ByteArray(length / 2) { i -> (Character.digit(this[2 * i], 16) shl 4 or Character.digit(this[2 * i + 1], 16)).toByte() }
}

internal fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

internal fun Map<String, Any?>.str(name: String): String = this[name] as? String ?: error("missing string '$name'")

internal fun Map<String, Any?>.long(name: String): Long = this[name] as? Long ?: error("missing integer '$name'")

@Suppress("UNCHECKED_CAST")
internal fun Map<String, Any?>.strings(name: String): List<String> = (this[name] as List<Any?>).map { it as String }
