package com.vscodroid

import android.os.Bundle
import androidx.appcompat.app.AppCompatActivity

/**
 * Bare host for instrumented tests that need a real window but neither
 * first-run setup (SplashActivity) nor the editor server (MainActivity).
 *
 * This replaces the deleted ToolchainActivity as the androidTest host: the
 * toolchain picker/manager screens are gone, so nothing in production
 * serves this role any more. Declared only in androidTest/AndroidManifest.xml.
 */
class TestHostActivity : AppCompatActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(android.widget.FrameLayout(this))
    }
}
