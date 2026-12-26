package com.vscodroid.setup

import android.content.Context
import android.content.Intent
import android.net.Uri
import com.vscodroid.SourceScan
import com.vscodroid.SplashActivity
import com.vscodroid.util.Logger
import io.mockk.Runs
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkConstructor
import io.mockk.mockkObject
import io.mockk.unmockkAll
import io.mockk.verify
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test

/**
 * What `SplashActivity` may still do once the user has left the download screen,
 * and what it may not.
 *
 * The download queue outlives this screen. Only Cancel sets `cancelled`, so
 * pressing Back on the first-run download screen finishes the activity while the
 * transfer carries on: the HTTP path reports straight through `onStateChange`
 * rather than through the Play Core listener `onDestroy` unregisters, so minutes
 * later drains and calls `launchMain`. Starting
 * MainActivity from there either pops the app into the foreground long after the
 * user left it or is dropped by the background-activity-start rules with nothing
 * said.
 *
 * Guarding the whole method is the obvious fix and it costs more than it saves.
 *
 * Covered in two ways: the structural checks read the source through
 * [SourceScan], and the behavioral cases invoke `launchMain`, `onStop`, and
 * `onStart` directly on a mocked [SplashActivity] instance to verify the
 * `stopped` and `launchPending` state machine and the `startActivity`,
 * and `finish` call order.
 */
class SplashLaunchGuardTest {

    private val source = SourceScan.read("src/main/kotlin/com/vscodroid/SplashActivity.kt")

    /**
     * The body of a declaration, bounded so an extraction that ran on cannot
     * satisfy an assertion by finding a name somewhere else.
     *
     * [SourceScan.body] has no bound of its own -- its brace match is
     * string-unaware, so overrunning is the failure mode it names -- and every
     * case here is a search for a token, which an overrun makes easier to satisfy
     * rather than harder.
     */
    private fun bodyOf(declaration: String): String {
        val body = SourceScan.body(source, declaration)
        check(body.length in 200..6_000) {
            "extracted ${body.length} characters of $declaration, which means the extraction " +
                "is wrong rather than the code"
        }
        return body
    }

    /** Comments name most of this, so the checks below read code only. */
    private fun code(body: String) = SourceScan.withoutComments(body)

    @Test
    fun `the editor is not started from a screen the user has already left`() {
        val body = code(bodyOf("private fun launchMain("))

        assertTrue(
            "isFinishing" in body && "isDestroyed" in body,
            "launchMain no longer asks whether this screen is still alive, so a download " +
                "queue draining minutes after Back starts MainActivity behind the user",
        )
        val guard = body.indexOf("isFinishing")
        val start = body.indexOf("startActivity(")
        assertTrue(start > guard, "startActivity is reached before the liveness check")
    }

    private lateinit var act: SplashActivity
    private var finishing = false
    private var destroyed = false
    private val events = mutableListOf<String>()
    private lateinit var incomingUri: Uri

    private fun field(name: String) =
        SplashActivity::class.java.getDeclaredField(name).apply { isAccessible = true }

    private fun flag(name: String) = field(name).getBoolean(act)

    /** Runs the compiled body of a SplashActivity method and returns what it threw, if anything. */
    private fun runReal(name: String): Throwable? {
        every { act[name]() } answers { callOriginal() }
        val m = SplashActivity::class.java.getDeclaredMethod(name).apply { isAccessible = true }
        return try {
            m.invoke(act)
            null
        } catch (e: java.lang.reflect.InvocationTargetException) {
            e.targetException
        }
    }

    @BeforeEach
    fun setUp() {
        mockkObject(Logger)
        every { Logger.d(any(), any()) } just Runs
        every { Logger.i(any(), any()) } just Runs
        every { Logger.w(any(), any(), any()) } just Runs
        every { Logger.e(any(), any(), any()) } just Runs
        mockkConstructor(Intent::class)
        every { anyConstructed<Intent>().setData(any()) } returns mockk(relaxed = true)

        finishing = false
        destroyed = false
        events.clear()
        act = mockk(relaxed = true)
        val appContext = mockk<Context>(relaxed = true)
        every { act.applicationContext } returns appContext
        incomingUri = mockk(relaxed = true)
        val incoming = mockk<Intent>(relaxed = true)
        every { incoming.data } returns incomingUri
        every { act.intent } returns incoming
        every { act.isFinishing } answers { finishing }
        every { act.isDestroyed } answers { destroyed }
        every { act.finish() } answers { events += "finish"; finishing = true }
        every { act.startActivity(any<Intent>()) } answers { events += "startActivity(MainActivity)" }
    }

    @AfterEach
    fun tearDown() = unmockkAll()

    @Test
    fun `a cold launch on a visible screen starts the editor and finishes`() {
        assertNull(runReal("launchMain"))

        assertEquals(listOf("startActivity(MainActivity)", "finish"), events)
        assertFalse(flag("launchPending"))
        verify(exactly = 1) { anyConstructed<Intent>().setData(incomingUri) }
    }

    @Test
    fun `onStop records that the user has left`() {
        runReal("onStop")

        assertTrue(flag("stopped"), "onStop did not record that the user has left")
    }

    @Test
    fun `a launch asked for after onStop is held without starting or finishing`() {
        runReal("onStop")

        assertNull(runReal("launchMain"))

        assertEquals(emptyList<String>(), events, "nothing may start or finish while the user is away")
        assertTrue(flag("launchPending"), "a launch asked for while away was not remembered")
    }

    @Test
    fun `a finishing or destroyed screen starts nothing`() {
        finishing = true
        assertNull(runReal("launchMain"))
        assertEquals(emptyList<String>(), events)

        events.clear()
        finishing = false
        destroyed = true
        assertNull(runReal("launchMain"))
        assertEquals(emptyList<String>(), events)
    }

    /**
     * Setup that ends while the user is in another app.
     *
     * The screen is stopped but not finishing, so the liveness guard above lets the
     * launch through: the platform drops a background `startActivity` or shows the
     * editor over whatever the user is doing, and `finish()` then closes the task with
     * nothing started. The launch is held instead and `onStart` runs it on return.
     *
     * The flag is not `lifecycle.currentState`, which reads CREATED inside `onCreate`,
     * where a cold launch starts the editor and has to keep doing so.
     */
    @Test
    fun `a stopped screen holds the launch until the user is back`() {
        val body = code(bodyOf("private fun launchMain("))

        val held = body.indexOf("stopped")
        assertTrue(held in 0 until body.indexOf("startActivity("),
            "launchMain no longer asks whether the user has left before it starts the editor")
        assertTrue("launchPending = true" in body, "a launch asked for while away is not remembered")

        val onStart = code(SourceScan.body(source, "override fun onStart("))
        val clearStopped = onStart.indexOf("stopped = false")
        val askPending = onStart.indexOf("if (launchPending) {")
        val clearPending = onStart.indexOf("launchPending = false")
        val callLaunch = onStart.indexOf("launchMain()")
        assertTrue(
            clearStopped in 0 until askPending &&
                askPending in 0 until clearPending &&
                clearPending in 0 until callLaunch,
            "onStart no longer clears stopped, checks launchPending, clears launchPending, " +
                "and replays launchMain in order",
        )
        val onStop = code(SourceScan.body(source, "override fun onStop("))
        assertTrue(
            Regex("""(?m)^\s*stopped = true\s*$""").containsMatchIn(onStop) &&
                !Regex("""\b(if|when)\b""").containsMatchIn(onStop),
            "onStop no longer unconditionally records that the user has left",
        )
    }

    /**
     * A notice raised while the user was away waits for this screen's next start,
     * where it goes on a dialog, and the launch held over the same absence finishes
     * the screen. Replayed first, it took the dialog down before it was drawn, and
     * the reason for a failed toolchain was never shown whole.
     *
     * Source order because `onStart` calls its super first, which a JVM mock of the
     * framework refuses. NEGATIVE CONTROL: move `AppNotices.flush(this)` below the
     * replay and this reddens.
     */
    @Test
    fun `the notices held while away go up before the held launch is replayed`() {
        val onStart = code(SourceScan.body(source, "override fun onStart("))
        val flush = onStart.indexOf("AppNotices.flush(this)")
        val replay = onStart.indexOf("if (launchPending) {")

        assertTrue(
            flush in 0 until replay,
            "onStart replays the held launch before it shows the notices held while the user " +
                "was away, so the screen finishes under a dialog nobody has seen",
        )
    }

    /**
     * The control for every extraction above, because a body that ran past its
     * own declaration would satisfy the token searches by finding them somewhere
     * else.
     */
    @Test
    fun `each extracted body stops at the declaration that follows it`() {
        assertFalse(
            "private fun continueAfterSetup" in bodyOf("private fun launchMain("),
            "bodyOf ran past launchMain and swallowed the next declaration, so its " +
                "assertions are really a file-wide search",
        )
    }
}
