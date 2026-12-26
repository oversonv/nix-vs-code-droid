package com.vscodroid

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.view.View
import android.webkit.WebView
import android.widget.Button
import android.widget.ProgressBar
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.doOnLayout
import androidx.core.widget.NestedScrollView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import com.google.android.play.core.assetpacks.model.AssetPackStatus
import com.vscodroid.setup.FirstRunSetup
import com.vscodroid.setup.ToolchainFailure
import com.vscodroid.setup.ToolchainManager
import com.vscodroid.storage.SafStorageManager
import com.vscodroid.util.drawBehindSystemBars
import com.vscodroid.util.isLightColor
import com.vscodroid.util.Logger
import com.vscodroid.util.padForSystemBars
import com.vscodroid.util.paintWindow
import com.vscodroid.util.PortFinder
import com.vscodroid.webview.hasKeptPageColor
import com.vscodroid.webview.keepStartColor
import com.vscodroid.webview.lastPageColor
import com.vscodroid.webview.readSavedPageColor
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import com.vscodroid.service.NodeService
import com.vscodroid.util.AppNotices


@SuppressLint("CustomSplashScreen")
class SplashActivity : AppCompatActivity() {
    private val tag = "SplashActivity"

    /**
     * The progress closure this instance installed, or null if it never got as
     * far as installing one.
     *
     * Held so [onDestroy] can take it back, and compared by identity there: the
     * sink lives in the companion of [FirstRunSetup] because the extraction
     * outlives the screen that started it, so a departing instance must not
     * silence the one that replaced it.
     */
    private var progressSink: ((String, Int) -> Unit)? = null

    /** The view reading the editor's last colour while it does; see [readSavedPageColor]. */
    private var colorProbe: WebView? = null

    /**
     * Between [onStop] and the next [onStart]: the user has left this screen.
     *
     * Not the lifecycle state, which reads CREATED inside `onCreate`, where a cold
     * launch starts the editor and must keep doing so.
     */
    private var stopped = false

    /** [launchMain] was asked while [stopped]; [onStart] runs it when the user is back. */
    private var launchPending = false

    /**
     * The setup hold a first run took ahead of its launch repairs, until a setup
     * run takes it over ([runSetupWithRetry]) or the launch gives it back.
     */
    private var heldThroughRepairs = false

    override fun onCreate(savedInstanceState: Bundle?) {
        // Before super.onCreate(), as the call it replaces required.
        drawBehindSystemBars()
        super.onCreate(savedInstanceState)
        // Once, on the screen the tap made: one made again in its place (a turn, a font size) carries
        // the same intent, and a notice still up is handed on to it by AppNotices.
        // The colour the editor last showed, for the window this screen and the
        // setup it hosts are drawn on; see lastPageColor.
        paintWindow(lastPageColor(this))

        val setup = FirstRunSetup(this)

        // The file repairs, one block that a first run runs off the main thread.
        fun repairFiles() {
            // Always validate tool symlinks: Android changes nativeLibraryDir
            // path on every reinstall, which breaks absolute symlinks in usr/bin/.
            //
            // These touch the filesystem at launch, on an I/O thread (below).
            // Letting one throw would crash the
            // app, leaving a launch loop with no explanation. What survives a
            // failure here is degraded rather than dead (tools missing from PATH, a
            // stale terminal profile), and logcat is the only trace, so keep the
            // message specific.
            //
            // Guarded one at a time rather than as a block, because they share
            // nothing but the launch they run in and a single catch made the first
            // failure cost all of them. The likeliest thrower is not last: writing
            // .npmrc is a certainty on the first launch after any reinstall, because
            // its contents name nativeLibraryDir and that path is new every time, and
            // a full disk turns that write into an exception. Behind it sat the
            // repair that repoints git and the Claude Code wrapper at the directory
            // the app has just moved to, and the reclaim of SAF mirrors whose
            // permission the user withdrew, the only pass here that gives disk back.
            // A full disk therefore stopped its own remedy, and did it again on every
            // launch.
            repair("tool symlinks") { setup.setupToolSymlinks() }
            repair("git core") { setup.setupGitCore() }
            repair("the git CA bundle") { setup.setupGitCaBundle() }
            repair("the OpenSSL configuration") { setup.setupOpensslConfig() }
            repair("the ripgrep symlink") { setup.setupRipgrepVscodeSymlink() }
            repair("the Copilot aliases") { setup.setupCopilotAndroidAliases() }
            // Before the three below, all of which extend .bashrc only when it
            // already exists. An install broken by an older release carries a
            // truncated one, and every writer skipped it because it was there;
            // this clears and rewrites it so the appenders have something whole
            // to append to. It is confined to evidence that cannot be a user's
            // own edit, see the method for where that line is drawn. It also
            // writes the file a dotfile link names when that file has gone.
            repair("the truncated-file repair") { setup.repairTruncatedSetupFiles() }
            repair("the npm wrappers") { setup.createNpmWrappers() }
            repair("the toolchain env sourcing") { setup.ensureToolchainEnvSourcing() }
            repair("the prompt block") { setup.ensurePromptFix() }
            repair("the startup directory guard") { setup.ensureStartupDirGuard() }
            // The same commands for shells that never read .bashrc. Outside the
            // three above rather than inside them: it writes its own file whole, so
            // it neither needs a .bashrc to exist nor leaves anything behind in one.
            repair("the non-interactive shell env") { setup.createBashEnvFile() }
            // Beside the shell writers rather than inside them: pip.conf is its own
            // file with its own format, and it has to be reconciled every launch so a
            // changed wheelhouse URL reaches a device already installed.
            repair("the pip configuration") { setup.ensurePipConfig() }
            // Ahead of the settings refresh, which writes the preload's LD_PRELOAD
            // line only when this file is there. That guard is what keeps the line
            // from ever standing alone (a preload the linker cannot find kills
            // every terminal rather than degrading one); the order is what gets
            // the file and the line in the same launch. A same-version reinstall
            // runs no extraction, so with the two reversed the first build carrying
            // the library would put the file down after the refresh had looked, and
            // the line would wait for the launch after.
            repair("the exec preload") { setup.ensureExecPreload() }
            repair("the native library paths in settings.json") { setup.updateSettingsNativeLibPaths() }
            // Beside the other idempotent repairs, for the same reason they are
            // here: it can disappear between launches. This one because it is
            // reachable from outside the app by some routes, and wiped by Clear
            // Data, not because the app moved it.
            repair("the projects directory") { setup.ensureProjectsDir() }
            // Immediately after it, because it points AT it. The link was written
            // once, at first run, behind a guard that follows it -- so a projects
            // directory deleted from outside the app left `~/projects` dangling,
            // reading as present to every check, until the next app update. The
            // terminal starts there.
            repair("the projects symlink") { setup.createStorageSymlinks() }
            // After both, so a fresh install finds the projects directory made and empty. The first
            // launch of the build that asks before it opens a folder trusts what the earlier release
            // had in use, once, so that an update asks about nothing the person was working in.
            repair("the workspace trust seed") { setup.seedWorkspaceTrust() }
        }

        // The rest, as another block; its returns end the launch, as they did.
        fun continueAfterRepairs() {
            showRepairNotices()
            // A toolchain keeps the manifest it was installed with, so a
            // packaging fix never reaches an install that already exists. This
            // gives those binaries back the execute bit they should have had.
            // It returns immediately, the walk itself runs on the toolchain
            // I/O thread, because the trees involved have thousands of files
            // and this block is on the main thread.
            //
            // applicationContext, not this, and that is not a style choice: the
            // walk it submits runs on the toolchain I/O thread over thousands of
            // files, and this Activity finishes for MainActivity moments later, so
            // handing it our own Context keeps a finished Activity, its Window and
            // its ContextImpl reachable for the whole walk -- exactly while the
            // editor, the WebView renderer and Node are all starting. Every
            // ToolchainManager built in this file passes applicationContext for the
            // same reason; the toolchains screen and AndroidBridge already did.
            //
            // The Context is only half of it, and this line is the half that needs
            // nothing else: it hands the manager no callback, so there is no closure
            // to name this screen. Where there is one, in [the download queue], the
            // closure holds this screen strongly on purpose, because it is the only
            // thing that advances the queue; [queue end] is what bounds that
            // retention.
            repair("the toolchain repair pass") { ToolchainManager(applicationContext).repairInstalledToolchains() }
            // Finish earlier committed removals and orphan metadata cleanup. Ordinary
            // copies survive revoked permissions because terminals may still write to them.
            repair("the SAF mirror reclaim") { SafStorageManager(this).reclaimRevokedMirrors() }

            if (!setup.isFirstRun()) {
                // The interpreter ships in the APK and every install replaces it,
                // while its runtime and stdlib are extracted only when [isFirstRun]
                // sees a changed versionName, versionCode, or lastUpdateTime. If the
                // runtime in filesDir ever falls out of step with the packaged
                // interpreter, "not first run" still has work to do.
                // The check is two directory listings; the work it gates is 23 MB, so
                // it runs off the main thread and holds this activity open while it
                // does: lifecycleScope is cancelled the moment we finish for
                // MainActivity.
                if (setup.pythonRuntimeNeedsWork()) {
                    Logger.i(tag, "Bundled Python changed since the last extraction; reconciling")
                    showSplashLayout()
                    findViewById<TextView>(R.id.statusText).text = getString(R.string.status_updating_python)
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) { setup.reconcilePythonRuntime() }
                        continueAfterSetup()
                    }
                    return
                }
                Logger.i(tag, "Not first run, setup is already behind this launch")
                continueAfterSetup()
                return
            }

            showSplashLayout()
            val statusText = findViewById<TextView>(R.id.statusText)
            val progressBar = findViewById<ProgressBar>(R.id.progressBar)
            progressBar.isIndeterminate = true

            if (setup.getPreviousVersionCode() > 0) {
                statusText.text = getString(R.string.status_updating_app)
            }

            // A colour is kept once the workbench first shows one, so none is kept on
            // the first start after an update from a build that kept none, and setup
            // then runs for a minute on the dark window whatever the editor's theme.
            // Only with a port remembered: a fresh install, or one after Clear storage,
            // has no workbench storage to read either.
            if (!hasKeptPageColor(this)) {
                val port = PortFinder.rememberedPort(this)
                if (port > 0) {
                    colorProbe = readSavedPageColor(this, port) { color ->
                        colorProbe?.destroy()
                        colorProbe = null
                        if (color != null) showSavedPageColor(color)
                    }
                }
            }

            // Named rather than assigned inline, so [onDestroy] can hand back exactly
            // this closure and nobody else's.
            val sink: (String, Int) -> Unit = { message, percent ->
                statusText.post {
                    applySetupProgress(statusText, progressBar, message, percent)
                }
            }
            progressSink = sink
            // After onResume on a first run, which had no sink to attach then.
            if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                FirstRunSetup.attachProgress(sink)
            }

            runSetupWithRetry(setup, statusText, progressBar)
        }

        // Every launch puts the splash up and repairs off the main thread. None skips the repairs:
        // what they mend can change while the process lives (a certificate authority installed in
        // Android Settings, a shell file a person edits), and the service keeps the process alive.
        if (setup.isFirstRun()) {
            showFirstRunSplash(setup)
            startFirstRunRepairs(::repairFiles, ::continueAfterRepairs)
            return
        }
        showLaunchSplash()
        startLaunchRepairs(::repairFiles, ::continueAfterRepairs)
    }

    /**
     * The launch repairs of an ordinary launch: [files] on an I/O thread under the
     * splash, then [after] on this one, as on a first run.
     */
    private fun startLaunchRepairs(files: () -> Unit, after: () -> Unit) {
        lifecycleScope.launch {
            repairFilesOffMain(Dispatchers.IO, files, after) { !isFinishing && !isDestroyed }
        }
    }

    /**
     * The launch repairs of a first run: [files] on an I/O thread, then [after]
     * on this one ([repairFilesOffMain]). The setup hold is taken here, while the
     * activity is starting, because the platform refuses a foreground service
     * start from an app the user left more than a few seconds before, and the
     * repairs take longer than that on a slow phone; [runSetupWithRetry] takes it
     * over, and a launch that ends without a setup run gives it back here.
     */
    private fun startFirstRunRepairs(files: () -> Unit, after: () -> Unit) {
        heldThroughRepairs = holdProcessForSetup()
        lifecycleScope.launch {
            try {
                repairFilesOffMain(Dispatchers.IO, files, after) { !isFinishing && !isDestroyed }
            } finally {
                if (heldThroughRepairs) {
                    heldThroughRepairs = false
                    releaseSetupHold()
                }
            }
        }
    }

    /**
     * Runs one launch-time repair, so a failure costs that repair and no other.
     *
     * [what] names the repair in the log, and that is the second half of the
     * reason this exists: the single catch it replaced logged one message for
     * fourteen calls, so the trace said something had failed without saying
     * which, and the next line of the log was whatever the app did after
     * skipping the rest.
     *
     * Swallowing is still deliberate. A throw that escapes here, on the I/O
     * thread of the file repairs or on the main thread of the rest, crashes
     * the app, which is a launch loop with no explanation. Degraded is the
     * acceptable outcome; dead is not.
     */
    private fun repair(what: String, action: () -> Unit) {
        try {
            action()
        } catch (t: Throwable) {
            Logger.e(tag, "Launch-time refresh of $what failed", t)
        }
    }

    /**
     * Says what the file repairs recorded for the person, for example that a `.bashrc` they could miss was replaced.
     *
     * The repairs ran off the main thread, where nothing can be shown, so it is said from here once they have ended
     * ([FirstRunSetup.takeRepairNotices]), through [AppNotices] like every other notice: a text too long for a toast
     * is a dialog, and [launchMain] waits for it instead of finishing the screen over it.
     */
    private fun showRepairNotices() {
        FirstRunSetup.takeRepairNotices().forEach { AppNotices.showNotice(this, it) }
    }

    /**
     * The splash layout, padded for the system bars the window draws behind.
     *
     * Every other full-screen root in the app is padded at its own
     * `setContentView` ([the picker], [the download queue],
     * [the toolchains screen]); this one was the exception, because its root carried
     * no id to look up. Nothing else keeps a child off the navigation bar once
     * `drawBehindSystemBars()` has run, and the one child that can reach it is
     * the Retry button, which activity_splash.xml anchors to the bottom.
     *
     * A method rather than two padded call sites, so a third cannot arrive
     * unpadded.
     */
    private fun showSplashLayout() {
        // Already the screen when a first run put it up ahead of the launch
        // repairs: laid out again, the bar would start over.
        if (findViewById<View>(R.id.splashRoot) != null) return
        setContentView(R.layout.activity_splash)
        findViewById<View>(R.id.splashRoot).padForSystemBars()
        tintSplashText()
    }

    /**
     * The splash as the first-run branch of [onCreate] sets it up, the text and
     * the bar included, for the launch repairs to run under. Only existing
     * strings: the update line on an upgrade, the layout's own text on a fresh
     * install.
     */
    private fun showFirstRunSplash(setup: FirstRunSetup) {
        showSplashLayout()
        findViewById<ProgressBar>(R.id.progressBar).isIndeterminate = true
        if (setup.getPreviousVersionCode() > 0) {
            findViewById<TextView>(R.id.statusText).text = getString(R.string.status_updating_app)
        }
    }

    /**
     * The splash an ordinary launch waits under while its repairs run off the
     * main thread: the icon, the name and a moving bar. No status line, since the
     * layout's own says files are being extracted and none are.
     */
    private fun showLaunchSplash() {
        showSplashLayout()
        findViewById<ProgressBar>(R.id.progressBar).isIndeterminate = true
        findViewById<TextView>(R.id.statusText).text = ""
    }

    /**
     * The layout's text is light, for the theme's dark window, and the window is
     * the editor's colour now. Dimmed as the status line is, 6.2:1 on white.
     */
    private fun tintSplashText() {
        if (isLightColor(lastPageColor(this))) {
            val text = getColor(R.color.colorOnLightBackground)
            findViewById<TextView>(R.id.appName).setTextColor(text)
            findViewById<TextView>(R.id.statusText).setTextColor(text)
        }
    }

    /**
     * Takes the colour [readSavedPageColor] found as the editor's: kept for the
     * screens after this one, and given to the setup screen if that is still up.
     * A screen that replaced it keeps the colour it is drawn for: the toolchain
     * picker, whose text is light.
     */
    private fun showSavedPageColor(color: Int) {
        if (isDestroyed) return
        keepStartColor(color)
        if (findViewById<View>(R.id.splashRoot) == null) return
        paintWindow(color)
        tintSplashText()
    }

    /**
     * Promotes [NodeService] to the foreground for the length of the unpack.
     *
     * Starts no server: the service answers this action by promoting and nothing
     * else, and leaves its own running flag alone so the real start that follows
     * is still answered with a launch. Reported rather than thrown on: a refused
     * promotion costs the protection, not the setup, and the run continues
     * exactly as it did before this existed.
     */
    private fun holdProcessForSetup(): Boolean = try {
        startForegroundService(
            Intent(this, NodeService::class.java).apply { action = NodeService.ACTION_HOLD }
        )
        SetupHolds.taken()
        true
    } catch (e: Exception) {
        Logger.w(tag, "Could not hold the process for setup: ${e.message}")
        false
    }

    /**
     * Gives that hold back, to the service only when no other holder in this
     * process still needs it ([SetupHolds]). Plain [startService]: the service
     * is already up.
     */
    private fun releaseSetupHold() {
        if (!SetupHolds.givenBack()) return
        try {
            startService(
                Intent(this, NodeService::class.java).apply {
                    action = NodeService.ACTION_RELEASE_HOLD
                }
            )
        } catch (e: Exception) {
            Logger.w(tag, "Could not release the setup hold: ${e.message}")
        }
    }

    private fun runSetupWithRetry(
        setup: FirstRunSetup,
        statusText: TextView,
        progressBar: ProgressBar
    ) {
        // The hold a first run took ahead of its repairs, kept until this run ends.
        val heldEarlier = heldThroughRepairs.also { heldThroughRepairs = false }
        lifecycleScope.launch {
            // Held across the unpack, and only across it. Until this existed the
            // process wrote 810 MiB with no started component behind it, so a
            // user who pressed Home during the first run handed the low-memory
            // killer a process it was free to take mid-write. The run resumes
            // rather than restarting now, but resuming still costs the wait
            // twice, and the hold is what stops it being paid.
            //
            // try/finally rather than a release after the `when`, because a
            // destroyed Activity cancels this scope. The unpack itself blocks
            // with no suspension point in it, so for the instance running it the
            // cancellation is only observed once it has RETURNED, which is to
            // say once the unpack is finished: the finally then gives the hold
            // back at the right moment on both roads, and never in the middle
            // of a write.
            //
            // Taken inside `runSetup` rather than before it, because that
            // argument covers only the instance that runs the unpack. A second
            // Splash created during it (a locale change mid-extraction, or
            // MainActivity handing a VIEW launch back here) parks on the setup
            // lock, and parking is a suspension point: destroying that one
            // throws it out of the lock at once, so a hold it had taken here
            // was given back by its finally while the first instance was still
            // writing. The service answers that release by leaving the
            // foreground and stopping, which is the exact state the hold exists
            // to prevent, and a Back press on the waiter left nothing to take it
            // again. `runSetup` calls this only from the instance that has the
            // lock and work to do, so `held` stays false for a waiter and its
            // finally releases nothing.
            var held = false
            val result = try {
                setup.runSetup { held = holdProcessForSetup() }
            } finally {
                if (held) releaseSetupHold()
                if (heldEarlier) releaseSetupHold()
            }
            when (result) {
                FirstRunSetup.SetupResult.SUCCESS -> {
                    continueAfterSetup()
                }
                FirstRunSetup.SetupResult.LOW_STORAGE -> {
                    val message = getString(
                        R.string.error_storage_full, FirstRunSetup.storageToFreeMb()
                    )
                    showSetupError(statusText, progressBar, message, setup)
                }
                FirstRunSetup.SetupResult.ERROR -> {
                    // The cause, when setup got far enough to know one. It reached
                    // Logger.e and nothing else before this, so a release build
                    // left the user with "Setup failed" and a Retry button that
                    // walks into the same wall.
                    val message = setupFailureMessage(this@SplashActivity, setup.lastFailure)
                    showSetupError(statusText, progressBar, message, setup)
                }
            }
        }
    }

    private fun showSetupError(
        statusText: TextView,
        progressBar: ProgressBar,
        message: String,
        setup: FirstRunSetup
    ) {
        runOnUiThread {
            statusText.text = message
            progressBar.visibility = View.GONE
            // Nothing is in flight from here, and this screen changes only when a
            // person taps, so the reason activity_splash.xml holds the display
            // awake has just expired. Left held, a phone put down or pocketed on
            // this screen lights until the battery is flat. The layout's own
            // comment makes this argument for the picker one screen later; the
            // failure state is the wait it did not cover, because the same layout
            // hosts it. Retry below turns it back on, and a Retry that succeeds
            // leaves this layout for one that never had the flag.
            val root = findViewById<View>(R.id.splashRoot)
            root.keepScreenOn = false
            // Spoken, because the screen alone cannot say it. Setup writes into one
            // label for minutes; a user not touching the screen hears nothing between
            // the window opening and MainActivity arriving, so "still extracting" and
            // "gave up" sound identical and they wait on a screen that is finished.
            //
            // announceForAccessibility rather than a live region on the label: a live
            // region would speak every progress update too, and a percentage read
            // aloud every few hundred milliseconds is a way of saying nothing while
            // making noise. What has to be spoken is the transition, and this is the
            // only place a failure passes through.
            statusText.announceForAccessibility(message)
            // The button is in activity_splash.xml, gone until now, and the scroll
            // container above it ends at its top, so a long message scrolls
            // instead of pushing the only control out of the window. Its own click
            // hides it again, so the progress screen carries no dead button.
            val retryButton = findViewById<Button>(R.id.retryButton) ?: return@runOnUiThread
            retryButton.setOnClickListener {
                // Reset UI and retry
                statusText.text = getString(R.string.extracting_message)
                progressBar.visibility = View.VISIBLE
                progressBar.isIndeterminate = true
                progressBar.progress = 0
                // Extraction is about to run again, so the reason the flag
                // exists is back.
                root.keepScreenOn = true
                retryButton.visibility = View.GONE
                runSetupWithRetry(setup, statusText, progressBar)
            }
            retryButton.visibility = View.VISIBLE
            // A message taller than the window is read from its first line, and the
            // icon and the name above it are what scrolls away. After the next
            // layout, when the message has its new height; the scroll view clamps
            // the offset, so a message that fits moves nothing. Short of the fade
            // by its own length, or the first line would sit inside the fading edge.
            val scroll = findViewById<NestedScrollView>(R.id.splashScroll)
            scroll.doOnLayout { scroll.scrollTo(0, statusText.top - scroll.verticalFadingEdgeLength) }
            // Deliberately NOT moving accessibility focus to the Retry button, and
            // that is a reversal: the first attempt did, and lint's AccessibilityFocus
            // check refused it. It is right. Stealing focus contradicts what a screen
            // reader user expects of every other app, and it drops them somewhere they
            // did not navigate to. What they need instead is to know the screen has
            // changed and what to do about it, and both failure strings already end in
            // "Tap Retry", so the announcement above carries the instruction and
            // ordinary swiping reaches the control.
        }
    }

    /** Shows notices held while away, then runs a held launch / confirmation. */
    override fun onStart() {
        super.onStart()
        stopped = false
        // Before the launch held while the user was away: a notice raised meanwhile goes on a
        // dialog now, and the launch then waits for it rather than finishing the screen under it.
        AppNotices.flush(this)
        if (launchPending) {
            launchPending = false
            launchMain()
        }
    }

    // A paused screen can return without another onStart.
    override fun onResume() {
        super.onResume()
        progressSink?.let { FirstRunSetup.attachProgress(it) }
        // From here and not from onStart or onCreate: a screen counts as started only once onStart
        // has returned, and until then a text too long for a toast is cut to a toast now and kept
        // as a dialog for a later start, which a setup that ends first never reaches.
    }

    override fun onStop() {
        stopped = true
        FirstRunSetup.detachProgress(progressSink)
        super.onStop()
    }

    override fun onDestroy() {
        // A question kept for a start this screen will not have. The platform marks the screen
        // destroyed before it calls this, so handleDownloadState reads the question as one it
        // cannot put, ends the pack and moves the queue on; left waiting, the queue stopped on it
        // for good. First, so a queue that ends here gives back the listener released below.
        // Without this the extraction goes on reporting into a destroyed
        // activity's closure, which keeps that Activity and its whole view
        // hierarchy reachable for the rest of a run measured in minutes.
        //
        // Identity-checked on the far side, and the case that needs it is two
        // Splash instances existing at once. Not noHistory, which the manifest
        // deliberately does not set: MainActivity.handOffToSetup starts a fresh
        // Splash from a VIEW launch while a launcher-task Splash may be
        // mid-setup, and then the departing one's onDestroy can run after the
        // replacement has installed its own sink, so a blanket clear would
        // silence the screen the user is looking at. A config-change relaunch
        // runs the other way round -- the old instance is destroyed before the
        // new one is created -- so ordering alone would have covered that one.
        FirstRunSetup.detachProgress(progressSink)
        progressSink = null
        colorProbe?.destroy()
        colorProbe = null
        AppNotices.drop(this, carry = true)
        super.onDestroy()
    }

    // -- After setup --

    private fun continueAfterSetup() {
        repair("the delivered toolchain reconcile") { ToolchainManager(applicationContext).reconcileDeliveredPacks() }
        launchMain()
    }

    // -- Navigation --

    private fun launchMain() {
        // The download queue outlives this screen, and nothing else stops it.
        // Only Cancel sets `cancelled`, so pressing Back on the first-run
        // download screen finishes this Activity while the transfer carries on:
        // the download still reports through `onStateChange`, so minutes later
        // `downloadNext()` drains the queue and a destroyed Activity calls
        // startActivity. Either the app pops itself into the foreground long
        // after the user left it, or Android's background-activity-start rules
        // drop the launch and nothing says so.
        //
        // The navigation alone, never the whole method: an early return here also
        // skipped shortcut publishing() below, and that is the only publisher
        // of the one route to the Toolchains screen that needs no editor. Pressing
        // Back during the first-run downloads therefore cost the user that route
        // for the session, which is a worse trade than the stray launch this guard
        // exists to stop.
        val gone = isFinishing || isDestroyed
        // A stopped screen is one the user has left. Setup that ends then used to start
        // the editor from the background, which the platform either drops or shows over
        // whatever they are doing, and the finish() below closed the task with nothing
        // started. [onStart] runs this again when they come back.
        val away = !gone && stopped
        // A dialog on this screen is a notice too long for a toast, most often why a toolchain
        // the queue just ended on could not be installed, and the finish() below takes it down
        // with the screen, read or not. The editor starts when the person closes it instead.
        val held = !gone && !away && AppNotices.afterDialog(this) { launchMain() }
        if (gone) {
            Logger.i(tag, "The splash screen is gone; not launching the editor behind the user")
        } else if (away) {
            Logger.i(tag, "The splash screen is in the background; the editor starts when it returns")
            launchPending = true
        } else if (held) {
            Logger.i(tag, "A notice is on the splash screen; the editor starts when it is closed")
        } else {
            startActivity(Intent(this, MainActivity::class.java).apply {
                data = intent?.data
            })
        }
        // After the editor is on its way, never before.
        //
        // pushDynamicShortcut is a synchronous binder round trip to the system
        // server, and running it first made the editor wait for it: measured on
        // an idle API 36 emulator over 20 cold starts, the delay before
        // startActivity returned was a median of 49.6 ms with it in front and
        // 15.2 ms behind. The call itself costs the same either way -- 19.9 ms
        // against 20.1 ms -- so what changed is who waits for it.
        //
        // startActivity got faster on its own too, 26.4 ms to 15.2 ms, which is
        // the same effect from the other side: it had been issued immediately
        // after a round trip the system server was still unwinding.
        //
        // Those are floor numbers. The devices this project exists for have a
        // busier system server than an idle emulator does.
        if (!gone && !away && !held) finish()
    }

}

/**
 * Whether [status] means the pack will not arrive on its own.
 *
 * Only five states are still going somewhere: the two transfer states, the two
 * waiting states, and the confirmation prompt. Everything else counts as
 * finished -- including states this build has never heard of -- because the cost
 * of being wrong is not symmetric, though neither side is free.
 *
 * A pack wrongly treated as finished costs that toolchain until the user
 * installs it again, which they now can: shortcut publishing() gives
 * the toolchains screen a launcher shortcut. Until that existed the loss was
 * permanent -- the screen's only caller was a BroadcastChannel command that at
 * the time had no sender (AndroidBridge.openToolchainSettings, dispatched by
 * the relay MainActivity injects; saf-bridge sends it now) -- so this paragraph
 * used to read "and costs it for good".
 *
 * A pack wrongly waited on costs that toolchain and every one queued behind it,
 * because the queue stops rather than skips, and leaves the screen sitting there
 * until the user finds the Cancel button. Losing one is better than losing the
 * remainder, which is the only reason this defaults to advancing.
 *
 * A second caller reads it for a different decision: [shouldReleaseSubscription]
 * asks the same question of one pack to decide whether the Toolchains screen's
 * Play Core subscription still has anything to hear. The two agree on what the
 * word means, which is why they share this rather than each spelling out a list.
 *
 * File scope so it can be tested without an Activity; this project's unit tests
 * have no Robolectric.
 */
internal fun isTerminalPackStatus(status: Int): Boolean = when (status) {
    AssetPackStatus.DOWNLOADING,
    AssetPackStatus.TRANSFERRING,
    AssetPackStatus.PENDING,
    AssetPackStatus.WAITING_FOR_WIFI,
    AssetPackStatus.REQUIRES_USER_CONFIRMATION -> false
    else -> true
}

/**
 * Whether [status] means another install in this process is already putting this
 * toolchain in place, rather than that the pack failed.
 *
 * `UNKNOWN` reaches this screen through the same callback a Play state does, and
 * it is what `ToolchainManager` reports when it declines a duplicate: the pack is
 * held by an install that is running right now, which is the opposite of a
 * failure. The screen reaches that case without anyone trying, because two
 * managers are live on every launch: the delivered-pack reconcile runs on one
 * while Continue queues installs on another, so Play answers COMPLETED for a pack
 * the first one is already copying and the second declines it.
 *
 * The status is tested as well as [heldElsewhere], and that is the load-bearing
 * half. Without it, a genuine FAILED arriving while some other pack happened to
 * be installing would be swallowed and the row would sit on "Installing..."
 * saying nothing, which is worse than the wrong word this fixes.
 *
 * `the toolchains screen` tells the same two apart by what it asked for; this screen
 * has no equivalent, because here every pack was asked for.
 *
 * File scope and a plain boolean argument for the reason [isTerminalPackStatus]
 * has them: this project's unit tests have no Robolectric, so a predicate inside
 * an Activity cannot be run. The flag is read on the main thread, after the other
 * install may already have released the pack; that race is lost only in the
 * microseconds between the loser's decline and the winner's release, against a
 * copy that runs for tens of seconds, and losing it means today's "Failed", so
 * the direction a mistake takes is unchanged.
 */
internal fun handedToAnotherInstall(status: Int, heldElsewhere: Boolean): Boolean =
    status == AssetPackStatus.UNKNOWN && heldElsewhere

/**
 * Whether [packName] is the download the queue is currently waiting for.
 *
 * The one question the old code never asked. It deduplicated by pack name, which
 * stops the same pack advancing twice but does nothing about a different pack
 * advancing once -- and a different pack is exactly what a listener registered
 * for the whole app can deliver.
 *
 * Returns false once the queue has passed its end, so a late arrival cannot
 * reach launchMain() a second time.
 */
internal fun isCurrentDownload(packName: String, queue: List<String>, index: Int): Boolean =
    packName == queue.getOrNull(index)

/**
 * The reason worth putting on screen, or null when it has been said already.
 *
 * Toasts stack rather than replace: each one holds the screen for about three
 * and a half seconds, and the queue starts the next download the moment one
 * fails, so failures that share a cause arrive back to back. Three packs picked
 * at first run and one full disk meant three identical messages in a row, most
 * of them over the editor, because the splash screen is gone by then.
 *
 * Per reason and not per pack: a second pack failing for the same cause tells
 * the user nothing they cannot already act on, while a different cause does and
 * still gets through. [alreadySaid] belongs to one run of the queue, so a later
 * attempt says it again.
 *
 * File scope so it can be tested without an Activity; this project's unit tests
 * have no Robolectric.
 */
internal fun reasonToAnnounce(
    why: ToolchainFailure?,
    alreadySaid: MutableSet<ToolchainFailure>,
): ToolchainFailure? = if (why != null && alreadySaid.add(why)) why else null

internal fun setupFailureMessage(context: Context, failure: FirstRunSetup.Failure?): String = when {
    failure == null -> context.getString(R.string.error_setup_failed)
    failure.step.isBlank() -> context.getString(R.string.error_setup_failed) + "\n" + failure.detail
    else -> context.getString(R.string.error_setup_failed_at, failure.step, failure.detail)
}

internal fun applySetupProgress(
    statusText: TextView,
    progressBar: ProgressBar,
    message: String,
    percent: Int,
) {
    statusText.text = message
    progressBar.isIndeterminate = percent <= 0
    progressBar.progress = percent
}

/**
 * The launch repairs of every launch: [files] on [io], so that the main thread
 * stays free to draw the splash and answer a touch however long they take, then
 * [after] back on the caller's thread if [alive] still says so. [files] is plain
 * file work and does not stop for a cancellation; one that comes meanwhile is
 * seen when it returns, and nothing after it runs. The next launch repairs, and
 * on a first run sets up, from the start.
 */
internal suspend fun repairFilesOffMain(
    io: CoroutineDispatcher,
    files: () -> Unit,
    after: () -> Unit,
    alive: () -> Boolean,
) {
    withContext(io) { oneLaunchRepairAtATime(files) }
    if (alive()) after()
}

private val launchRepairs = Any()

/**
 * Runs [repairs] while no other launch in this process runs its own. On the
 * main thread two launches' repairs could never overlap; they run off it now,
 * and a second Splash meanwhile (a re-creation, or MainActivity handing
 * a launch back) would run the same `.bashrc` appenders at once, where one's
 * read and the other's later write drop a block.
 */
internal fun oneLaunchRepairAtATime(repairs: () -> Unit) = synchronized(launchRepairs) { repairs() }

/**
 * The holds this process's Splash instances have on NodeService for setup.
 * The service keeps a single hold that any release ends, so a release is passed
 * on only by the last holder. Main thread only, as every caller is.
 */
internal object SetupHolds {
    private var holders = 0

    fun taken() {
        holders++
    }

    /** Whether that was the last hold, so that the service's should go. */
    fun givenBack(): Boolean {
        holders = (holders - 1).coerceAtLeast(0)
        return holders == 0
    }
}
