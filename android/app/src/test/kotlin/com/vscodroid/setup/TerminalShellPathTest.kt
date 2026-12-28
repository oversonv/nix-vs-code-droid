package com.vscodroid.setup

import android.content.Context
import android.content.pm.ApplicationInfo
import com.google.android.play.core.assetpacks.AssetPackManagerFactory
import com.vscodroid.util.Environment
import com.vscodroid.util.Logger
import io.mockk.Runs
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.mockkStatic
import io.mockk.unmockkAll
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Nested
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.nio.file.Files

/**
 * Both places the bundled shell is named have to name the symlink, not the
 * binary it points at.
 *
 * The ptyHost decides whether to inject shell integration by switching on the
 * executable's *basename*: `bash` selects `["--init-file", …]` and `libbash.so`
 * matches no case at all, so the injection is skipped without a word. Command
 * decorations, cwd detection and command duration all quietly stop working, and
 * the terminal still opens and still runs commands; there is nothing to notice.
 *
 * `getTerminalShellPath` exists for that single reason and had no test, while
 * `getBashPath`, which returns the `.so` and has no caller in production at all,
 * had two. The coverage was not thin, it was inverted: the value nothing used
 * was pinned precisely, and the value three call sites depend on was pinned
 * nowhere. Swapping one for the other is the obvious tidy-up, and nothing in the
 * suite moved when it was tried.
 *
 * Nix-first resolution, in order: a Nix bootstrap's `usr/bin/login` wins;
 * else the seeded farm's `bin/bash`; else `/system/bin/sh`. The bundled
 * `usr/bin/bash` symlink and the `libbash.so` it pointed at are gone — the
 * APK ships no jniLibs tool binaries — so neither is seeded here any more.
 * The `bash` terminal profile is distinct from the `nix` profile and must
 * never alias `login`; `python.defaultInterpreterPath` names the profile
 * Python (seeded farm `bin/python3`, else `home/.nix-profile/bin/python3`).
 *
 * These assert the basename rather than the whole path, because the basename is
 * the part that carries the behaviour. A test spelling out the full string would
 * repeat the mistake it exists to catch: it would pass just as happily against a
 * `.so`, since the value would still be exactly what the function returns.
 */
class TerminalShellPathTest {

    @TempDir
    lateinit var tempDir: File

    private lateinit var context: Context
    private lateinit var nativeLibDir: File

    @BeforeEach
    fun setUp() {
        mockkObject(Logger)
        every { Logger.i(any(), any()) } just Runs
        every { Logger.w(any(), any()) } just Runs
        every { Logger.d(any(), any()) } just Runs

        // A real directory, because the production code decides which shell to
        // name by asking whether the bundled one is on disk.
        nativeLibDir = File(tempDir, "nativeLibs").apply { mkdirs() }
        context = mockk(relaxed = true)
        every { context.applicationInfo } returns
            ApplicationInfo().apply { nativeLibraryDir = nativeLibDir.absolutePath }
        every { context.filesDir } returns tempDir
        every { context.cacheDir } returns tempDir
        // A relaxed mock answers this with a mocked File whose path is null, and
        // getProjectsDir builds a File from it -- so it fails inside the code
        // under test for a reason that has nothing to do with the shell.
        every { context.getExternalFilesDir(any()) } returns File(tempDir, "external")

        // buildProcessEnvironment folds in the installed toolchains, and
        // ToolchainManager takes an asset-pack manager in a field initialiser, so
        // merely constructing it runs Play Core's static setup -- which cannot
        // complete off-device. The caller guards that lookup with
        // catch(Exception) and what arrives is an Error, so the guard does not
        // apply here; on a device the classes are present and it never comes up.
        // Stubbing the factory is enough: nothing further in Play Core loads.
        mockkStatic(AssetPackManagerFactory::class)
        every { AssetPackManagerFactory.getInstance(any()) } returns mockk(relaxed = true)
    }

    @AfterEach
    fun tearDown() = unmockkAll()

    /** Seeds the farm bash the Nix-first fallback names. */
    private fun seedBash() =
        File(tempDir, "usr/seeded-profile/bin/bash").apply {
            parentFile.mkdirs()
            writeText("")
        }

    private fun seedLogin() =
        File(tempDir, "usr/bin/login").apply {
            parentFile.mkdirs()
            writeText("")
        }

    @Nested
    inner class ShellVariableTest {

        @Test
        fun `SHELL names the profile bash even when a nix bootstrap login exists`() {
            seedLogin()
            seedBash()

            val shell = Environment.buildProcessEnvironment(context, 1234)["SHELL"]

            assertTrue(shell != null && shell.isNotEmpty(), "SHELL must be set")
            assertEquals(
                "bash", File(shell!!).name,
                "the server already runs inside proot; naming login would nest proot " +
                    "inside itself and terminals would die; got $shell"
            )
            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/bash").absolutePath, shell,
                "SHELL is the guest profile bash, not the host login entry; got $shell",
            )
        }

        @Test
        fun `SHELL names the seeded farm bash when there is no nix bootstrap login`() {
            seedBash()

            val shell = Environment.buildProcessEnvironment(context, 1234)["SHELL"]

            assertTrue(shell != null && shell.isNotEmpty(), "SHELL must be set")
            assertEquals(
                "bash", File(shell!!).name,
                "SHELL is what a terminal falls back to with no profile, and the ptyHost " +
                    "keys shell integration off this basename; got $shell"
            )
            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/bash").absolutePath, shell,
                "with no login the fallback is the seeded farm bash, not a bundled symlink; got $shell",
            )
        }

        @Test
        fun `a dangling Nix store symlink still names the profile bash, not the system shell`() {
            // Profile entries are symlinks to absolute /nix/store targets that
            // only exist inside proot. From the host, File.exists() follows the
            // link, sees no target, and used to fall back to /system/bin/sh
            // (mksh: no .bashrc prompt, bare "$PWD $" prompt). lstat sees the
            // link itself, which is what the guest needs to execute.
            val bash = File(tempDir, "usr/seeded-profile/bin/bash").apply {
                parentFile.mkdirs()
                Files.createSymbolicLink(
                    toPath(),
                    File("/nix/store/00000000000000000000000000000000-bash/bin/bash").toPath(),
                )
            }

            assertEquals(
                bash.absolutePath,
                Environment.buildProcessEnvironment(context, 1234)["SHELL"],
                "the host-side dangling link must be treated as the installed guest bash",
            )
            createDefaultSettings()
            assertEquals(
                bash.absolutePath,
                profilePath(),
                "the terminal profile must point at bash so .bashrc sets the green prompt",
            )
            assertEquals(
                bash.absolutePath,
                bashProfilePath(),
                "the bash terminal profile must not fall back to /system/bin/sh",
            )
        }

        @Test
        fun `falls back to the system shell when neither login nor farm bash is present`() {
            // The other half of the same branch. Without it, an inverted
            // condition would still satisfy the test above on a device that
            // happens to have the file.
            assertEquals(
                "/system/bin/sh", Environment.buildProcessEnvironment(context, 1234)["SHELL"],
                "with no login and no farm bash on disk there is nothing else to fall back to"
            )
        }
    }

    @Nested
    inner class TerminalProfileTest {

        @Test
        fun `the nix profile path names the guest profile bash, not the login`() {
            seedLogin()
            seedBash()
            createDefaultSettings()

            val path = profilePath()
            assertEquals(
                "bash", File(path).name,
                "the default terminal runs inside the server guest; naming login " +
                    "would nest proot inside itself; got $path"
            )
            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/bash").absolutePath, path,
                "the nix profile names the seeded farm bash; got $path",
            )
        }

        @Test
        fun `the profile path names something called bash without a nix bootstrap`() {
            seedBash()
            createDefaultSettings()

            val path = profilePath()
            assertEquals(
                "bash", File(path).name,
                "the workbench looks up injection arguments by this basename; got $path"
            )
            assertNotEquals(
                "libbash.so", File(path).name,
                "naming the library directly is the regression this exists for"
            )
            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/bash").absolutePath, path,
                "without a login the profile names the farm bash; got $path",
            )
        }

        @Test
        fun `the bash profile does not alias the nix login`() {
            seedLogin()
            seedBash()
            createDefaultSettings()

            val bashPath = bashProfilePath()
            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/bash").absolutePath, bashPath,
                "the bash profile keeps naming farm bash on a Nix install; got $bashPath",
            )
            assertEquals(
                "bash", File(profilePath()).name,
                "the nix profile names the guest bash, never the host login entry; got ${profilePath()}",
            )
        }

        @Test
        fun `the bash profile falls back to the system shell when no farm bash is present`() {
            seedLogin()
            createDefaultSettings()

            assertEquals(
                "/system/bin/sh", bashProfilePath(),
                "with no farm bash the bash profile names the system shell, never login",
            )
        }

        @Test
        fun `the python default interpreter is the seeded profile python`() {
            File(tempDir, "usr/seeded-profile/bin/python3").apply {
                parentFile.mkdirs()
                writeText("")
            }
            createDefaultSettings()

            assertEquals(
                File(tempDir, "usr/seeded-profile/bin/python3").absolutePath,
                pythonInterpreterPath(),
            )
        }

        @Test
        fun `the python default interpreter is the nix-profile python without a seeded farm`() {
            createDefaultSettings()

            assertEquals(
                File(tempDir, "home/.nix-profile/bin/python3").absolutePath,
                pythonInterpreterPath(),
                "never the bundled usr/bin/python3 symlink, which is no longer created",
            )
        }

        /**
         * Runs the real writer rather than asserting on the string it embeds.
         *
         * The point is the value reaching the file the workbench reads, and the
         * method is private; reflection reaches it the same way
         * [com.vscodroid.service.ProcessManager]'s tests reach private state,
         * rather than widening production API for a test.
         */
        private fun createDefaultSettings() {
            FirstRunSetup::class.java
                .getDeclaredMethod("createDefaultSettings")
                .apply { isAccessible = true }
                .invoke(FirstRunSetup(context))
        }

        private fun profilePath(): String {
            val settings = File(Environment.getMachineSettingsPath(context))
            assertTrue(settings.isFile, "no settings file was written at $settings")
            val text = settings.readText()

            // Scoped to the nix profile block when present (the default
            // profile in a Nix install), else the profiles block: `path`
            // appears under other keys, and matching the first one anywhere
            // in the file would pass or fail for reasons unrelated to the
            // terminal.
            val profiles = text.substringAfter("\"terminal.integrated.profiles.linux\"", "")
            assertTrue(profiles.isNotEmpty(), "the terminal profile block is missing")
            val nixBlock = Regex("\"nix\"\\s*:\\s*\\{([^{}]*)\\}").find(profiles)?.groupValues?.get(1)
            val scope = nixBlock ?: profiles
            return Regex("\"path\"\\s*:\\s*\"([^\"]+)\"").find(scope)
                ?.groupValues?.get(1)
                ?: error("the terminal profile has no path; block was: ${profiles.take(200)}")
        }

        private fun bashProfilePath(): String {
            val settings = File(Environment.getMachineSettingsPath(context))
            assertTrue(settings.isFile, "no settings file was written at $settings")
            val profiles = settings.readText()
                .substringAfter("\"terminal.integrated.profiles.linux\"", "")
            val bashBlock = Regex("\"bash\"\\s*:\\s*\\{([^{}]*)\\}").find(profiles)?.groupValues?.get(1)
                ?: error("the bash terminal profile is missing; block was: ${profiles.take(200)}")
            return Regex("\"path\"\\s*:\\s*\"([^\"]+)\"").find(bashBlock)
                ?.groupValues?.get(1)
                ?: error("the bash terminal profile has no path; block was: ${bashBlock.take(200)}")
        }

        private fun pythonInterpreterPath(): String {
            val settings = File(Environment.getMachineSettingsPath(context))
            assertTrue(settings.isFile, "no settings file was written at $settings")
            return Regex("\"python\\.defaultInterpreterPath\"\\s*:\\s*\"([^\"]+)\"")
                .find(settings.readText())?.groupValues?.get(1)
                ?: error("python.defaultInterpreterPath is missing")
        }
    }
}
