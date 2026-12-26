package com.vscodroid.setup

import android.content.Context
import android.system.Os
import com.vscodroid.util.Logger
import java.io.File
import java.io.FileInputStream
import java.security.DigestInputStream
import java.security.MessageDigest
import java.util.zip.ZipInputStream

object BootstrapInstaller {

    private const val BOOTSTRAP_ASSET = "bootstrap-aarch64.zip"
    private const val MARKER_NAME = "bootstrap.sha256"
    private const val TAG = "BootstrapInstaller"

    fun prefixDir(context: Context): File = File(context.filesDir, "usr")

    fun isInstalled(context: Context): Boolean =
        isInstalledAt(prefixDir(context), readExpectedSha(context))

    /**
     * Nix-bootstrap installed check, split from [isInstalled] so unit tests can
     * exercise it against a temp tree without a [Context]/assets.
     *
     * Installed means: our sha marker exists and still matches the shipped
     * `bootstrap.marker`, and the pieces only the Nix bootstrap provides are
     * present (`bin/login`, `bin/proot-static`, `.l2s/`).
     *
     * The old Termux checks are gone on purpose: the Nix zip has no
     * `bin/bash` and no `bin/snowman-update`, and no `bin/pkg` either, so
     * requiring those (or rejecting a `bin/pkg` that names
     * `/data/data/com.termux`) would brand every Nix install uninstalled and
     * reinstall it on every launch. Dropping the `bin/pkg` rejection is safe
     * for the same reason: there is no `pkg` in the Nix tree to reject, and
     * the sha marker plus `login`/`proot-static`/`.l2s` probe is stronger.
     */
    internal fun isInstalledAt(prefix: File, expectedSha: String?): Boolean {
        if (expectedSha.isNullOrBlank()) return false
        val marker = File(prefix, MARKER_NAME)
        if (!marker.exists()) return false
        val storedSha = runCatching { marker.readText().trim().split(" ").firstOrNull() }.getOrNull()
        if (storedSha != expectedSha) return false
        if (!File(prefix, "bin/login").exists()) return false
        if (!File(prefix, "bin/proot-static").exists()) return false
        if (!File(prefix, ".l2s").isDirectory) return false
        return true
    }

    /** One relpath per line; blank lines and surrounding whitespace are dropped. */
    internal fun parseExecutablesManifest(text: String?): List<String> =
        text?.lineSequence()?.map { it.trim() }?.filter { it.isNotEmpty() }?.toList() ?: emptyList()

    fun installIfNeeded(context: Context): Boolean {
        if (isInstalled(context)) {
            try {
                fixHardcodedPrefix(prefixDir(context), context)
            } catch (t: Throwable) {
                Logger.w(TAG, "Prefix fixup on installed tree failed: ${t.message}")
            }
            return true
        }
        val staging = File(context.filesDir, "usr-staging")
        return try {
            installInternal(context, staging)
        } catch (t: Throwable) {
            staging.deleteRecursively()
            Logger.w(TAG, "Bootstrap install failed: ${t.message}")
            false
        }
    }

    private fun installInternal(context: Context, staging: File): Boolean {
        staging.deleteRecursively()
        staging.mkdirs()
        val expectedSha = readExpectedSha(context) ?: return false
        val tmpZip = File(context.cacheDir, "bootstrap-download.zip")
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            context.assets.open(BOOTSTRAP_ASSET).use { input ->
                DigestInputStream(input, digest).use { stream ->
                    tmpZip.outputStream().use { out -> stream.copyTo(out) }
                }
            }
            val actualSha = digest.digest().joinToString("") { "%02x".format(it) }
            if (actualSha != expectedSha) {
                Logger.w(TAG, "Bootstrap sha256 mismatch: expected $expectedSha got $actualSha")
                return false
            }
            val symlinks = mutableListOf<Pair<String, File>>()
            val executables = mutableListOf<String>()
            ZipInputStream(FileInputStream(tmpZip)).use { zip ->
                var entry = zip.nextEntry
                while (entry != null) {
                    val target = File(staging, entry.name)
                    if (entry.name == "SYMLINKS.txt") {
                        val text = zip.readBytes().decodeToString()
                        for (line in text.lineSequence()) {
                            val parts = line.split("←")
                            if (parts.size == 2) symlinks.add(parts[0] to File(staging, parts[1]))
                        }
                    } else if (entry.name == "EXECUTABLES.txt") {
                        executables.addAll(parseExecutablesManifest(zip.readBytes().decodeToString()))
                    } else if (entry.isDirectory) {
                        target.mkdirs()
                    } else {
                        target.parentFile?.mkdirs()
                        target.outputStream().use { out -> zip.copyTo(out) }
                        if (entry.name.startsWith("bin/") || entry.name.startsWith("libexec") ||
                            entry.name.startsWith("lib/apt/methods/") || entry.name.startsWith("lib/apt/apt-helper") ||
                            entry.name.startsWith("opt/")
                        ) {
                            runCatching { Os.chmod(target.absolutePath, 448) }
                        }
                    }
                    zip.closeEntry()
                    entry = zip.nextEntry
                }
            }
            if (symlinks.isEmpty()) {
                staging.deleteRecursively()
                return false
            }
            for ((source, dest) in symlinks) {
                dest.parentFile?.mkdirs()
                runCatching { Os.symlink(source, dest.absolutePath) }
            }
            // Upstream parity: a bootstrap with no EXECUTABLES.txt manifest (or
            // an empty one) is not a bootstrap we can trust to be executable,
            // so fail here, before the staging tree can replace the prefix.
            // The sha check above and the staging->rename swap are unchanged.
            if (executables.isEmpty()) {
                Logger.w(TAG, "Bootstrap EXECUTABLES.txt missing or empty; refusing install")
                staging.deleteRecursively()
                return false
            }
            // 0700 = 448 decimal, as elsewhere in this file. Entries may name
            // files recreated as symlinks above; chmod follows to the target
            // under staging, which is the upstream behaviour too.
            for (relPath in executables) {
                runCatching { Os.chmod(File(staging, relPath).absolutePath, 448) }
            }
            if (!File(staging, "bin/login").exists() || !File(staging, "bin/proot-static").exists() ||
                !File(staging, "nix").isDirectory
            ) {
                staging.deleteRecursively()
                return false
            }
            fixHardcodedPrefix(staging, context)
            File(staging, MARKER_NAME).writeText(expectedSha)
            val prefix = prefixDir(context)
            val oldPrefix = File(context.filesDir, "usr-old")
            oldPrefix.deleteRecursively()
            if (prefix.exists()) {
                prefix.renameTo(oldPrefix)
            }
            if (!staging.renameTo(prefix)) {
                if (oldPrefix.exists()) oldPrefix.renameTo(prefix)
                staging.deleteRecursively()
                return false
            }
            oldPrefix.deleteRecursively()
            return true
        } finally {
            tmpZip.delete()
        }
    }

    private fun fixHardcodedPrefix(staging: File, context: Context) {
        // KEEP, unchanged: harmless for the Nix zip (nothing in it should name
        // the old com.termux prefix) and still needed if any Termux-built text
        // file sneaks into bin/libexec/etc. Do NOT extend this to
        // `/data/data/com.termux.nix`: the forked bootstrap is built for our
        // package id, and rewriting paths inside nix/store files would change
        // their contents and break the store hashes that name them.
        val oldPrefix = "/data/data/com.termux"
        var fixed = 0
        for (dirName in listOf("bin", "libexec", "etc")) {
            val dir = File(staging, dirName)
            if (!dir.exists()) continue
            dir.walkTopDown().forEach { file ->
                if (!file.isFile || file.length() > 2_000_000L) return@forEach
                val bytes = file.readBytes()
                if (bytes.size >= 4 && bytes[0] == 0x7f.toByte() && bytes[1] == 'E'.code.toByte()) return@forEach
                val text = bytes.decodeToString()
                if (oldPrefix in text) {
                    file.writeText(text.replace(oldPrefix, "/data/data/${context.packageName}"))
                    fixed++
                }
            }
        }
        Logger.i(TAG, "Rewrote hardcoded com.termux prefix in $fixed text files")
    }

    private fun readExpectedSha(context: Context): String? = runCatching {
        context.assets.open("bootstrap.marker").bufferedReader().use { it.readText() }
            .trim().split(" ").firstOrNull()
    }.getOrNull()

    fun sha256OfFile(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(8192)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}
