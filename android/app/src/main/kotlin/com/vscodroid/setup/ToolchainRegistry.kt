package com.vscodroid.setup

import androidx.annotation.StringRes

/**
 * Catalog of available on-demand toolchains.
 *
 * Empty: every pack (ruby, java, cpp, codex) was withdrawn. Their payloads were
 * upstream bionic builds and the Play asset-pack modules and download-*.sh
 * producers do not exist in this fork, so nothing can be offered for install.
 * Installs that already exist are removed at launch by the retired sweep in
 * [ToolchainManager] (see `RETIRED_TOOLCHAINS` there, which carries the sizes
 * each withdrawn pack occupied). The catalog type is kept so existing lookups
 * resolve to null rather than dangling.
 */
object ToolchainRegistry {

    data class ToolchainInfo(
        val packName: String,
        val displayName: String,
        val shortLabel: String,
        @StringRes val descriptionRes: Int,
        val estimatedSize: Long,
        val downloadSize: Long,
        val downloadUrl: String? = null,
        val offeredInPicker: Boolean = true,
    )

    val available = emptyList<ToolchainInfo>()

    /** Look up toolchain info by pack name (e.g. "toolchain_ruby") or short name (e.g. "ruby"). */
    fun find(nameOrPack: String): ToolchainInfo? =
        available.find { it.packName == nameOrPack || it.packName == "toolchain_$nameOrPack" }
}
