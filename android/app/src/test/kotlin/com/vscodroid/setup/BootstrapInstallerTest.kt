package com.vscodroid.setup

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.nio.file.Files

class BootstrapInstallerTest {

    @Test
    fun sha256OfFileMatchesKnownDigest() {
        val file = File.createTempFile("bootstrap-test", ".bin")
        try {
            file.writeBytes("abc".toByteArray())
            assertEquals(
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                BootstrapInstaller.sha256OfFile(file)
            )
        } finally {
            Files.deleteIfExists(file.toPath())
        }
    }

    @Test
    fun sha256OfFileOfEmptyFile() {
        val file = File.createTempFile("bootstrap-test", ".bin")
        try {
            assertEquals(
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                BootstrapInstaller.sha256OfFile(file)
            )
        } finally {
            Files.deleteIfExists(file.toPath())
        }
    }

    // --- isInstalledAt (Nix semantics) -------------------------------------
    // Hermetic: a temp prefix tree plus an explicit expected sha, no Context
    // or Android assets. The old probes (bin/bash, bin/node, bin/pkg,
    // bin/snowman-update) are deliberately absent from these trees: the Nix
    // bootstrap has none of them.

    private fun nixTree(root: File, markerSha: String = EXPECTED_SHA): File {
        val prefix = File(root, "usr")
        File(prefix, "bin").mkdirs()
        File(prefix, "bin/login").writeText("")
        File(prefix, "bin/proot-static").writeText("")
        File(prefix, ".l2s").mkdirs()
        File(prefix, "nix").mkdirs()
        File(prefix, "bootstrap.sha256").writeText(markerSha)
        return prefix
    }

    @Test
    fun installedWhenMarkerShaMatchesAndNixPiecesPresent(@TempDir root: File) {
        assertTrue(BootstrapInstaller.isInstalledAt(nixTree(root), EXPECTED_SHA))
    }

    @Test
    fun notInstalledWhenMarkerShaMismatches(@TempDir root: File) {
        assertFalse(BootstrapInstaller.isInstalledAt(nixTree(root, markerSha = "deadbeef"), EXPECTED_SHA))
    }

    @Test
    fun notInstalledWithoutMarker(@TempDir root: File) {
        val prefix = nixTree(root)
        File(prefix, "bootstrap.sha256").delete()
        assertFalse(BootstrapInstaller.isInstalledAt(prefix, EXPECTED_SHA))
    }

    @Test
    fun notInstalledWithBlankExpectedSha(@TempDir root: File) {
        assertFalse(BootstrapInstaller.isInstalledAt(nixTree(root), null))
        assertFalse(BootstrapInstaller.isInstalledAt(nixTree(root), " "))
    }

    @Test
    fun notInstalledWhenBinLoginMissing(@TempDir root: File) {
        val prefix = nixTree(root)
        File(prefix, "bin/login").delete()
        assertFalse(BootstrapInstaller.isInstalledAt(prefix, EXPECTED_SHA))
    }

    @Test
    fun notInstalledWhenBinProotStaticMissing(@TempDir root: File) {
        val prefix = nixTree(root)
        File(prefix, "bin/proot-static").delete()
        assertFalse(BootstrapInstaller.isInstalledAt(prefix, EXPECTED_SHA))
    }

    @Test
    fun notInstalledWhenL2sMissing(@TempDir root: File) {
        val prefix = nixTree(root)
        File(prefix, ".l2s").deleteRecursively()
        assertFalse(BootstrapInstaller.isInstalledAt(prefix, EXPECTED_SHA))
    }

    // --- EXECUTABLES.txt parsing --------------------------------------------

    @Test
    fun executablesManifestParsesOneRelpathPerLine() {
        assertEquals(
            listOf("bin/sh", "bin/proot-static", "usr/lib/login-inner"),
            BootstrapInstaller.parseExecutablesManifest(
                "bin/sh\nbin/proot-static\nusr/lib/login-inner\n"
            ),
        )
    }

    @Test
    fun executablesManifestDropsBlankLinesAndSurroundingWhitespace() {
        assertEquals(
            listOf("bin/login"),
            BootstrapInstaller.parseExecutablesManifest("\n  bin/login  \n\n"),
        )
    }

    @Test
    fun executablesManifestMissingOrEmptyParsesToEmptyList() {
        // The installer fails the whole install when this list is empty.
        assertEquals(emptyList<String>(), BootstrapInstaller.parseExecutablesManifest(null))
        assertEquals(emptyList<String>(), BootstrapInstaller.parseExecutablesManifest(""))
        assertEquals(emptyList<String>(), BootstrapInstaller.parseExecutablesManifest("\n\n"))
    }

    private companion object {
        const val EXPECTED_SHA = "abc123"
    }
}
