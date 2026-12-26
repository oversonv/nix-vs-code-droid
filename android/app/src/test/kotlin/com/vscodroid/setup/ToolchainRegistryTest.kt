package com.vscodroid.setup

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.ValueSource
import java.io.File

/**
 * Tests for [ToolchainRegistry]: the catalog is empty and every former pack is retired.
 */
class ToolchainRegistryTest {

    @Test
    fun `offers no toolchains`() {
        assertTrue(ToolchainRegistry.available.isEmpty())
    }

    @Test
    fun `the bundle carries no toolchain asset packs`() {
        // Unit tests run with the module as the working directory.
        val buildScript = File("build.gradle.kts")
        assertTrue(buildScript.isFile, "app/build.gradle.kts was not where tests run")
        val list = Regex("""(?m)^\s*assetPacks\s*\+=\s*listOf\(([^)]*)\)""")
            .find(buildScript.readText())?.groupValues?.get(1)
        // Either no assetPacks line at all, or one naming no pack.
        val packed = if (list == null) emptySet() else
            Regex(""""\s*:(toolchain_\w+)\s*"""").findAll(list).map { it.groupValues[1] }.toSet()
        assertEquals(ToolchainRegistry.available.map { it.packName }.toSet(), packed)
    }

    @Test
    fun `every withdrawn pack is in the retired sweep with its recorded size`() {
        assertEquals(
            mapOf(
                "go" to 179_000_000L,
                "ruby" to 41_000_000L,
                "java" to 192_000_000L,
                "cpp" to 280_000_000L,
                "codex" to 395_000_000L,
            ),
            RETIRED_TOOLCHAINS,
        )
    }

    @ParameterizedTest(name = "find returns null for withdrawn or unknown: {0}")
    @ValueSource(strings = ["toolchain_ruby", "toolchain_java", "toolchain_cpp", "toolchain_codex", "ruby", "java", "cpp", "codex", "rust", ""])
    fun `find returns null`(name: String) {
        assertNull(ToolchainRegistry.find(name), "Should return null for unknown: $name")
    }
}
