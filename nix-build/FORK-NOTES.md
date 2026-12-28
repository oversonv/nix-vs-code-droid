# FORK-NOTES — nix-on-droid fork for `vscodroid.nixos`

## Provenance

- Upstream: <https://github.com/nix-community/nix-on-droid>, branch `master`
- Vendored rev: `3264519d7df25f82e716e83607acf5e61f89b1ea`
  (".github/workflows: update CI actions", author date 2026-10-25T23:04:39+01:00;
  `git ls-remote` HEAD at vendor time)
- Vendored (date): 2026-12-26
- Vendored by: nix-build lane of `oversonv/nix-vs-code-droid` (working tree only;
  coordinator commits)
- License: MIT, unchanged. `LICENSE` and `AUTHORS` are byte-identical to upstream
  (verified with `diff`). All vendored files retain their upstream
  `# Copyright (c) ..., see AUTHORS. Licensed under MIT License, see LICENSE.`
  header; fork changes are marked with `# FORK` comments in each modified file.
- Target applicationId: `vscodroid.nixos`
  - installationDir (PREFIX): `/data/data/vscodroid.nixos/files/usr`
  - user home: `/data/data/vscodroid.nixos/files/home`

## What is vendored / omitted

Vendored (57 files before this note, ~317 KiB, excluding `.git`):

- `flake.nix` (trimmed, see deviations), `flake.lock` (**byte-identical** to upstream)
- `default.nix`, `LICENSE`, `AUTHORS`, `.editorconfig` (byte-identical)
- `modules/` (whole tree), `pkgs/` (whole tree), `overlays/` (whole tree),
  `nix-on-droid/` (whole tree)

Omitted from upstream, with justification — none are referenced by the
`bootstrapZip-aarch64` build path (`flake.nix → pkgs/default.nix →
pkgs/bootstrap.nix + pkgs/bootstrap-zip.nix`; `modules/module-list.nix` imports
only `modules/**`, `pkgs/**`, `overlays/**` and nixpkgs itself):

| Omitted | Why it is not needed |
|---|---|
| `.github/` | Upstream CI; this repo has its own workflows |
| `docs/` (`default.nix`, `man-pages.xml`, `manual.xml`) | Only used by upstream `packages.<system>.docs` output, dropped from the forked flake |
| `tests/` (emulator + on-device) | Upstream device tests target `com.termux.nix`; not part of the build |
| `templates/` | Upstream flake templates; dropped from forked flake outputs |
| `scripts/` (`deploy.nix`, `deploy.sh`) | Only used by upstream `apps.<system>.deploy` output, dropped from the forked flake |
| `README.md`, `CHANGELOG.md` | Upstream documentation/history (also contains F-Droid links for `com.termux.nix`); superseded by this file |

The forked `flake.nix` still declares all upstream inputs (so `flake.lock`
stays valid untouched) but its `outputs` no longer reference `docs/`,
`scripts/`, `templates/`, the formatter pack, or checks. Nix evaluates
outputs lazily, so those inputs are not fetched to build
`bootstrapZip-aarch64`.

## Deviations from upstream

Every modified file carries a `# FORK` header/inline comment. Upstream
file:line refers to rev `3264519` above.

### 1. `installationDir` — direct edit (mkForce cannot work)

- File: `modules/build/config.nix` (implementation line 46 upstream)
- Upstream: `build.installationDir = "/data/data/com.termux.nix/files/usr";`
  with the option declared `readOnly = true` at upstream :25-30.
- Fork: `"/data/data/vscodroid.nixos/files/usr"`.
- Why direct edit, not `mkForce`: NixOS-style module evaluation rejects any
  definition of a `readOnly` option from another module ("option
  `build.installationDir` is read-only" — readOnly options may only be
  defined in the module that declares them, regardless of priority).
  `mkForce` changes priority, not permission. The option declaration is
  unchanged (still `readOnly`); only the defining module's value changed.
- Effect: flows into `bin/login` (`HOME`, `PROOT_TMP_DIR`, `PROOT_L2S_DIR`,
  all binds, `proot-static`/`sh`/`login-inner` paths —
  `modules/environment/login/login.nix:6,20-23,49-62`), `/etc/passwd` root
  home (`modules/user.nix:87`), and activation link targets.

### 2. `user.home` — direct edit (same readOnly argument)

- File: `modules/user.nix` (implementation line 93 upstream)
- Upstream: `home = "/data/data/com.termux.nix/files/home";` with the option
  declared `readOnly = true` at upstream :44-48.
- Fork: `"/data/data/vscodroid.nixos/files/home"`.
- Effect: `HOME` in `bin/login` and seeded session-init, `/etc/passwd` user
  entry (`modules/user.nix:88`), `~/.nix-profile` source paths in
  `session-init.nix:28-33` and `login-inner.nix`, home-manager
  `home.homeDirectory` if enabled.

### 3. Default packages extended

- File: `modules/environment/path.nix` (upstream :66-74)
- Upstream defaults: `nix-on-droid` (callPackage), `bashInteractive`,
  `cacert`, `coreutils`, `less`, `config.nix.package` (nix).
- Fork adds: `pkgs.git`, `pkgs.nodejs_24`, `pkgs.python3`, `pkgs.ripgrep`,
  `pkgs.tmux`, `pkgs.gnumake`, `pkgs.openssh`.
- Node.js comes from the Nix profile: `nodejs_24` 24.22.3, injected into the
  module `pkgs` set by `pkgs/default.nix` (`modulePkgs`) from a second pinned
  nixpkgs (nixos-26.05 rev `505a3d0ea1cf`) because pinned
  nixpkgs-for-bootstrap only has nodejs_22 22.2.0, which dies on VS Code
  1.141.2's `import { registerHooks } from "node:module"` (`registerHooks`
  landed in Node 22.15 / Node 24; upstream 1.141.2 targets Node 24.21.0).
  Only Node is taken from that pin; its closure is seeded whole and the
  native-addon CI marker declares 24.22.3 (same major/ABI 137). There is no
  bundled `libnode.so` in the APK. The editor server is spawned through the
  Nix profile tools; see `Environment.getNodePath`.
- The same list is mirrored for the seeded profile in `pkgs/default.nix`
  (`seededPackages`, deviation 6). Keep the two lists in sync when rebasing.
- Substituters unchanged (`modules/environment/nix.nix:154-163`:
  `cache.nixos.org`, `nix-on-droid.cachix.org` + keys).

### 4. Seeded first login — forked `login-inner.nix`

- File: `modules/environment/login/login-inner.nix`
- Upstream: the `config.build.initialBuild` branch (upstream :28-142) runs
  when `/etc/UNINTIALISED` exists: it interactively asks
  "Do you want to set it up with flakes? (y/N)" (upstream :46-56), downloads
  channels or a flake template, builds and switches the first generation,
  then upstream :144 unconditionally sources
  `${user.home}/.nix-profile/etc/profile.d/nix-on-droid-session-init.sh`.
- Fork:
  - The whole interactive initial branch is replaced by: if the real
    profile session-init does not exist AND the seeded one (below) exists,
    export `HOME`/`USER`/`GC_NPROCS`, `mkdir -p $HOME`, and source the
    seeded session-init. No prompt, no channel/flake download.
  - Upstream :144 unconditional source becomes an if/elif: real
    `~/.nix-profile/etc/profile.d/nix-on-droid-session-init.sh` if present,
    else the seeded one. (The seeded script sets
    `__NOD_SESS_INIT_SOURCED=1`, so double-sourcing from the initial branch
    and this line is a no-op, matching upstream session-init's own guard at
    `modules/environment/session-init.nix:25`.)
  - The `exec /usr/bin/env bash` for initial builds (upstream :146-148) is
    kept; with the seeded PATH it resolves to the seeded bash.
- Non-initial configurations (what a user's own `nix-on-droid switch`
  generates) are unaffected except for the if/elif fallback at the former
  :144, which prefers the real profile whenever it exists.

### 5. No UNINTIALISED in the zip

- Files: `modules/build/initial-build.nix` (**no functional change**, header
  comment only; it still adds `environment.etc."UNINTIALISED".text = ""` at
  upstream :80 and disables build-time `passwd`/`group` generation at
  upstream :77-80, which we keep — uid/gid must be generated on-device at
  first real switch), and `pkgs/bootstrap.nix` (deviation 7) which deletes
  `$out/etc/static/UNINTIALISED` and `$out/etc/UNINTIALISED` after
  `setup-etc.sh` materialises them, before the
  `EXECUTABLES.txt`/`SYMLINKS.txt` generation loops.

### 6. Seeded profile realised at build time — `pkgs/default.nix`

- File: `pkgs/default.nix` (new `targetPkgs`, `seededPackages`,
  `seededClosure`, `seededSessionInit`, and extra args to
  `callPackage ./bootstrap.nix`).
- `targetPkgs = import nixpkgs { system = system; }` evaluates the same
  pinned `nixpkgs-for-bootstrap` for the *target* system (aarch64-linux).
  `seededPackages` = the extended default set (deviation 3) for the target
  system, plus `glibcLocales` (for `LOCALE_ARCHIVE`, mirroring
  `session-init.nix:128`). The `nix-on-droid` script package is built with
  the *native* builder (`pkgs.callPackage ../nix-on-droid` with target
  bash/coreutils/nix substituted in as strings) because its builder is a
  `runCommand` that only substitutes paths into a shell script — building
  it with the target stdenv on an x86_64 builder would require executing
  aarch64 binaries.
- `seededClosure = targetPkgs.closureInfo { rootPaths = seededPackages; }`
  forces realisation of the full target closure on the builder. Expected
  sources: `cache.nixos.org` (aarch64-linux Hydra cache) and
  `nix-on-droid.cachix.org` (registered pull-only by the CI lane). See
  "Risks" — anything not substitutable will try to cross-build on x86_64.
- `seededSessionInit` is a `pkgs.writeText` mirroring
  `modules/environment/session-init.nix` exports (`HOME`, `USER`,
  `GC_NPROCS=1`, `LOCALE_ARCHIVE`, `NIX_PATH` channels entry), except
  `PATH` is prefixed with `${installationDir}/seeded-profile/bin` and
  `nix.sh` is sourced from the seeded farm (`etc/profile.d/nix.sh`,
  guarded by `-e`) instead of `~/.nix-profile/etc/profile.d/nix.sh`
  (upstream `session-init.nix:28`), which does not exist yet.

### 7. Bootstrap assembly — `pkgs/bootstrap.nix`

- File: `pkgs/bootstrap.nix`. All upstream steps preserved verbatim and in
  order (copy static store/var, `bin/sh` link, `proot-static`, `login`,
  `login-inner`, `setup-etc.sh`, dereference `etc/static`). Fork additions,
  inserted after the dereference step and **before** the upstream
  `EXECUTABLES.txt` (upstream :28) and `SYMLINKS.txt` (upstream :30-35,
  `target←link` with U+2190, links deleted from the tree) loops — those two
  loops are byte-identical to upstream:
  1. Snapshot pre-existing tarball store paths (`/nix/store/<name>` lines).
  2. Copy every path in `${seededClosure}/store-paths` into `$out/nix/store`
     (skipping ones already present), then `chmod -R u+w $out/nix/store`.
  3. Filter `${seededClosure}/registration` (nix `dump-db` block format:
     first line of each blank-line-separated block is the store path) with
     a small Python filter to drop blocks already in the tarball store.
  4. Register the filtered closure into the copied nix DB by running a
     native static `nix-store --load-db` under proot rooted at `$out`,
     following the exact pattern of upstream `pkgs/nix-directory.nix:16-22,63-65`
     (`-b ${pkgsStatic.nix}:/static-nix -b /proc:/proc -r <root> -w /`,
     `PROOT_NO_SECCOMP=1` — added here too, as upstream `nix-directory.nix:46`).
     DB registration is architecture-independent (SQLite rows), so the
     x86_64 builder's static nix can register aarch64 paths.
  5. Assemble `$out/seeded-profile/` as a plain symlink farm: for each
     seeded top-level package (in `seededPackages` order, first wins on
     conflict — mirroring buildEnv priority), link every regular file /
     symlink of the package to `$out/seeded-profile/<relpath>` with an
     absolute `/nix/store/...` target. This replicates the relevant parts
     of a buildEnv merge (`bin/*`, `etc/profile.d/*`, `share/*`, …)
     without running a target-arch buildEnv builder.
  6. Install the seeded session-init at
     `$out/seeded-profile/etc/profile.d/nix-on-droid-session-init.sh`.
  7. Remove `UNINTIALISED` (deviation 5).
- Resulting zip layout additions vs upstream: `seeded-profile/**`
  (symlinks, recorded in `SYMLINKS.txt` and recreated by the installer),
  plus the seeded closure under `nix/store/**` registered in
  `nix/var/nix/db`. No `etc/UNINTIALISED`.
- The seeded farm is deliberately **not** a nix profile generation: it has
  no `manifest.json`/`manifest.nix` and is not registered as
  `~/.nix-profile`. Consequences (intended): on the first real
  `nix-on-droid switch`, `modules/environment/path.nix:47-63`
  (`installPackages`) sees no `~/.nix-profile/manifest.json` and takes the
  `nix-env --install ${environment.path}` branch, creating a real profile
  cleanly; from then on forked `login-inner` prefers the real profile.

### 8. Android-integration paths — `pkgs/android-integration/`

- `termux-am.nix` (upstream :6): `appPath` `/data/data/com.termux.nix/files/apps/com.termux.nix`
  → `/data/data/vscodroid.nixos/files/apps/vscodroid.nixos`.
- `termux-tools.nix` (upstream :28-39): `@TERMUX_HOME@` replacement →
  `/data/data/vscodroid.nixos/files/home/`; `@TERMUX_APP_PACKAGE@` →
  `vscodroid.nixos` (4 sites); `@TERMUX_APP_PACKAGE@.app` replacement →
  `vscodroid.nixos.app`.
- These only take effect if a user enables `android-integration.*` options
  (all default `false`, `modules/environment/android-integration.nix:19-114`);
  they are not part of the seeded/default package set. Fixed anyway so a
  later on-device switch cannot regenerate `com.termux.nix` paths.
- `termux-tools.patch` is unchanged: its `com.termux` occurrences are on
  removed (`-`) lines of the patch (they become `@TERMUX_APP_PACKAGE@`
  after patching), i.e. they never appear in built output.

### 9. `flake.nix` trimmed

- Inputs and `flake.lock` unchanged. Outputs: `apps`, `checks`,
  `formatter`, `templates`, and the `docs` package set are dropped (they
  referenced the omitted `docs/`, `scripts/`, `templates/` trees).
  `lib.nixOnDroidConfiguration`, `overlays.default`, and
  `packages.<system>.nix-on-droid` + `packages.<system>.bootstrapZip-{aarch64,x86_64}`
  (via the unchanged `flattenArch`/`perArchCustomPkgs` wiring, upstream
  flake.nix:111-138) are kept, so `./nix-build#bootstrapZip-aarch64`
  resolves exactly as upstream `.​#bootstrapZip-aarch64` does.
- `pkgs/bootstrap-zip.nix` is byte-identical to upstream: output is
  `$out/bootstrap-${arch}` (no `.zip` suffix) via
  `zip -q -9 -r $out/bootstrap-${arch} ./* ./.l2s`. No sha256 marker is
  produced by the flake (CI lane generates it).

### 10. proot literal store paths — unchanged, pin unchanged

- `nixpkgs-for-bootstrap` pin kept at upstream `49ee0e94463abada1de470c9c07bfc12b36dcf40`
  (flake.nix input + lock). Therefore the literal per-arch proot paths in
  `modules/environment/login/default.nix:90-91` upstream
  (`dvf2ck9bkw7yyrlkjk87xz1anaxsgrd6-...-aarch64-...`,
  `w7fksni07fhss7hzkyf4knn5171prj88-...-x86_64-...`) are kept verbatim —
  no edit to that file. CI must verify at build time that the realised
  `prootTermux` output path equals the literal (see Risks).

## Seeding mechanism (summary)

Exact paths traced from source:

- `bin/login` (generated by `modules/environment/login/login.nix`) exports
  `HOME=${user.home}`, `USER`, `PROOT_TMP_DIR=${installationDir}/tmp`,
  `PROOT_L2S_DIR=${installationDir}/.l2s`, then execs
  `${installationDir}/bin/proot-static` with `-b ${installationDir}/nix:/nix`,
  `-b ${installationDir}/bin:/bin!`, `-b ${installationDir}/etc:/etc!`,
  `-b ${installationDir}/tmp:/tmp`, `-b ${installationDir}/usr:/usr`,
  `-b /:/android`, `--link2symlink --sysvipc`, running
  `${installationDir}/bin/sh ${installationDir}/usr/lib/login-inner`.
  Because proot is used without `-r`, the host filesystem path
  `/data/data/vscodroid.nixos/files/usr/...` (== `${installationDir}`) is
  also directly visible in the guest, so the seeded farm is reachable both
  as `/usr/seeded-profile/...` (via the `/usr` bind) and as
  `${installationDir}/seeded-profile/...`. The forked scripts use the
  latter form.
- Forked `login-inner` sources, in order of preference:
  1. `${user.home}/.nix-profile/etc/profile.d/nix-on-droid-session-init.sh`
     (real profile, after first `nix-on-droid switch`), else
  2. `${installationDir}/seeded-profile/etc/profile.d/nix-on-droid-session-init.sh`
     (seeded farm shipped in the zip).
- The seeded session-init puts `${installationDir}/seeded-profile/bin` on
  `PATH` first (so `nix`, `bash`, `git`, `python3`, `rg`, `tmux`, `make`,
  `ssh`, … resolve to the seeded aarch64 binaries in `/nix/store/...`),
  then sources the farm's `etc/profile.d/nix.sh` (guarded), and exports
  `HOME`, `USER`, `GC_NPROCS=1`, `LOCALE_ARCHIVE`, `NIX_SSL_CERT_FILE`,
  `NIX_PATH` channels entry — mirroring
  `modules/environment/session-init.nix:20-43,121-129`.
- Why not run the real activation at build time (preferred upstream-style
  approach)? Activation (`config.build.activationPackage`) is built from
  the *native* (builder) package set in upstream `pkgs/default.nix`; on an
  x86_64 builder it would produce x86_64 binaries and a profile pointing
  at them — unusable on an aarch64 device, and proot provides no CPU
  emulation to run aarch64 activation binaries on x86_64 either. The
  symlink-farm + substituter-realised closure above is the alternative
  approach (pre-built generation content copied into the tree at the
  path login-inner sources), adapted to be arch-independent: only
  arch-independent file operations (copy/symlink/text) run on the builder;
  all target binaries arrive prebuilt from substituters.
- Why not place the farm at `~/.nix-profile` inside the zip? The zip root
  is the PREFIX (`files/usr`, see the Android `BootstrapInstaller`, which
  extracts into `files/usr` and recreates `SYMLINKS.txt` entries relative
  to it). `~/.nix-profile` would be `files/home/.nix-profile` — outside
  the zip root (a `../home/...` zip entry would be path traversal and is
  not produced by upstream `bootstrap-zip.nix`'s `./*` glob). Hence the
  farm lives at `${installationDir}/seeded-profile` and forked
  `login-inner` is taught to source it. First login therefore drops
  straight into a shell (`exec /usr/bin/env bash` for initial builds)
  with nix on PATH, no prompt, and no downloads: every seeded binary is
  already in the zip's `/nix/store` and registered in its nix DB.

## Rebasing onto a newer upstream rev

1. Fetch the new upstream rev; copy `modules/`, `pkgs/`, `overlays/`,
   `nix-on-droid/`, `flake.lock`, `LICENSE`, `AUTHORS` over this tree
   (keep the omission list above).
2. Re-apply, in order: deviations 1-2 (values in `config.nix`/`user.nix`),
   3 (package list in `path.nix` **and** `seededPackages` in
   `pkgs/default.nix` — keep in sync), 4 (login-inner initial branch +
   if/elif source), 5 (UNINTIALISED removal point in `bootstrap.nix`),
   6-7 (`targetPkgs`/`seeded*` in `pkgs/default.nix`, seeded block in
   `pkgs/bootstrap.nix` — check the upstream steps around the insertion
   points, especially `setup-etc.sh` invocation and the
   `EXECUTABLES.txt`/`SYMLINKS.txt` loops, and re-verify those loops stay
   byte-identical), 8 (android-integration substitutions), 9 (flake
   output trimming).
3. If the `nixpkgs-for-bootstrap` pin moved: update the literal proot
   paths in `modules/environment/login/default.nix` to the newly realised
   `prootTermux` outPaths (upstream flake.nix warns about this coupling),
   and re-check `pkgs/nix-directory.nix` static-nix version/shas.
4. Re-run the static validation in the validation record (grep audit,
   flake wiring, SYMLINKS/EXECUTABLES diff, login-inner trace), update
   the rev/date at the top of this file, and build on CI.

## `com.termux.nix` remnant audit

Command: `grep -rn "com\.termux\.nix" nix-build/` — hits in vendored code are
comment-only (this file's own audit/deviation tables also mention the string
when quoting upstream values; documentation only):

| Location | Verdict |
|---|---|
| `modules/build/config.nix:47` (trailing `# FORK: was com.termux.nix ...`) | Comment only. The value on that line is `/data/data/vscodroid.nixos/files/usr`. |
| `modules/user.nix:94` (trailing `# FORK: was com.termux.nix ...`) | Comment only. The value is `/data/data/vscodroid.nixos/files/home`. |
| `pkgs/android-integration/termux-am.nix:6` (`# FORK: was com.termux.nix upstream`) | Comment only; `appPath` below it is the vscodroid.nixos path. |
| `FORK-NOTES.md` (this file) | Documentation quoting upstream values for the audit trail. |

Broader `grep -rn "com\.termux" nix-build/` additionally shows, all allowed:

| Location | Verdict |
|---|---|
| `modules/environment/android-integration.nix:39` | Docstring for the (default-off) `termux-open` option naming upstream's `com.termux.app.TermuxOpenReceiver` component. Documentation only; no generated path. |
| `pkgs/android-integration/termux-tools.patch` (10 hits) | Removed (`-`) lines of a patch; replaced by `@TERMUX_APP_PACKAGE@` placeholders before substitution. Never in built output. |

No remaining `com.termux.nix` in: `build.installationDir`, `user.home`,
`bin/login` generation, `login-inner` generation, `/etc/passwd`/`group`
generation, profile/session-init generation, or any store-path literal.

## Validation record (no nix binary in this environment)

Environment check: `which nix` → not found (exit 1). Per instructions nix
was not installed; `nix build` was not attempted. Static validation:

1. Remnant audit: commands and results as above (3 comment-only
   `com.termux.nix` hits; broader `com.termux` hits listed with verdicts).
2. Flake wiring read directly: `flake.nix` `packages =
   forEachSystem (system: { nix-on-droid = ...; } // (perArchCustomPkgs
   "aarch64") // (perArchCustomPkgs "x86_64"))` with
   `perArchCustomPkgs` = `flattenArch` over
   `(import ./pkgs { _nativeSystem = system; system = "${arch}-linux";
   nixpkgs = nixpkgs-for-bootstrap; }).customPkgs`, and
   `pkgs/default.nix` `customPkgs.bootstrapZip = callPackage
   ./bootstrap-zip.nix { }` → output name `bootstrapZip-aarch64` on an
   x86_64 builder, matching CI's `./nix-build#bootstrapZip-aarch64
   --impure`. `pkgs/bootstrap-zip.nix` is byte-identical to upstream
   (`diff` clean) and writes `$out/bootstrap-aarch64`.
3. `SYMLINKS.txt`/`EXECUTABLES.txt` generation: `diff` of the two loops
   in `pkgs/bootstrap.nix` against upstream (`find $out -executable -type
   f | sed s@^$out/@@ > $out/EXECUTABLES.txt`; `echo "$TGT←$LNK" >>
   $out/SYMLINKS.txt`, U+2190, links then removed) — byte-identical; the
   forked seeded block runs before them, so seeded symlinks are recorded
   the same way as upstream store symlinks. `diff -rq` upstream vs fork
   for `modules/`, `pkgs/`, `overlays/`, `nix-on-droid/`: only the 9 files
   listed as modified differ; `flake.lock`, `LICENSE`, `AUTHORS`,
   `default.nix`, `overlays/*`, `nix-on-droid/*` identical.
4. Seeded-path trace: `login-inner.nix` (forked) → seeded session-init →
   farm `etc/profile.d/nix.sh` (guarded) and `bin/*` on PATH;
   `session-init.nix:28` upstream source path accounted for (deviation 6);
   `bin/login` binds (`login.nix:49-62`) make both `/usr/seeded-profile`
   and `${installationDir}/seeded-profile` resolvable in the guest.
5. `UNINTIALISED`: `grep -rn UNINTIALISED nix-build/` shows only the
   generating line in `initial-build.nix:84` (upstream, kept), comments,
   and the `rm --force` in `pkgs/bootstrap.nix:96` executed after
   materialisation and before manifest generation.

## Risks for the CI lane

1. **Substituter coverage (highest risk).** `seededClosure` realisation on
   the x86_64 ubuntu builder fetches aarch64-linux paths from
   `cache.nixos.org` / `nix-on-droid.cachix.org` (CI registers the latter
   pull-only). Any seeded path not in either cache (e.g. an unusual
   `ripgrep`/`tmux`/`openssh`/`python3` closure member at the pinned
   24.05-era `nixpkgs-for-bootstrap` rev `49ee0e9`) will be attempted as a
   cross-build on x86_64 and will likely fail (target builder binaries
   cannot execute). Mitigation if hit: bump `nixpkgs-for-bootstrap`
   (and proot literals, deviation 10), drop/replace the offending
   package, or move the bootstrap job to an aarch64 runner / enable
   binfmt. First CI run must be watched for this.
2. **`nix-store --load-db` duplicate handling.** The Python filter drops
   registration blocks whose path already exists in the tarball store
   (snapshot taken before copying). If `--load-db` still errors (e.g.
   format drift in the static nix 2.20.5 vs `pkgsStatic.nix` used on the
   builder), fallback: register into a fresh DB (`--init` after removing
   `db.sqlite*`) and load tarball + seeded registrations together — but
   the tarball `.reginfo` is not currently passed into `bootstrap.nix`;
   it would need to be threaded through `nixDirectory` output.
3. **Proot literal mismatch.** If the realised `prootTermux` outPath on
   CI differs from the literals in `modules/environment/login/default.nix`
   (stdenv/compiler variations), activation on-device will reference a
   non-existent proot path. Verify in CI logs / a post-build `unzip -l`
   + grep of `usr/lib/login-inner`… actually of the activation package
   references. The zip itself ships `bin/proot-static` by
   `install -D` from `${prootTermux}`, so only later switches depend on
   the literal.
4. **Registration file format assumption.** The filter assumes
   `closureInfo`'s `registration` is `nix-store --dump-db` text
   (blank-line-separated blocks, path on first line). True for the pinned
   nixpkgs-for-bootstrap, but re-check on rebase (deviation 7.3).
5. **Seeded farm is not a nix profile.** `nix profile list`, `nix-env -q`,
   and GC rooting do not know about `seeded-profile` symlinks; store
   paths are kept alive only by being in the DB + zip (no gcroots added
   beyond upstream's per-user profile dirs). A user-run `nix-collect-garbage`
   before the first real switch could delete seeded-only paths. Accept
   for now; document for users. First real switch is unaffected (takes
   the `nix-env --install` branch, deviation 7).
6. **Zip size growth.** The seeded closure (python3, git, ripgrep,
   openssh, tmux, gnumake + deps for aarch64) will grow
   `bootstrap-aarch64` substantially beyond the static-nix-only upstream
   zip. APK asset size / install time impact is the coordinator's call;
   nothing in the flake controls it.
7. **Build time / sandbox.** `bootstrap.nix` now runs proot + static
   nix-store inside the Nix sandbox (upstream `nix-directory.nix` already
   does this with `PROOT_NO_SECCOMP=1`, so the pattern is proven on
   GitHub ubuntu runners, but our invocation additionally needs
   `/proc` bind and read access to `${seededClosure}` — both standard).
   `chmod -R u+w $out/nix/store` after copying the seeded closure makes
   store dirs writable in the zip; harmless for the installer but note
   store contents are no longer read-only in the artifact.
8. **`user.shell` in bootstrap config** still points at the static
   tarball bash (upstream `pkgs/default.nix:43` behaviour, unchanged);
   seeded login uses `exec /usr/bin/env bash` (initialBuild) so the
   seeded bashInteractive is what runs interactively. After the first
   real switch, shell handling returns to upstream defaults.
9. **`etc/passwd`/`group` absent from zip** (upstream initial-build
   behaviour kept): seeded bash may warn about missing passwd entry
   until first switch. Upstream initial login had the same property.
