# Copyright (c) 2019-2024, see AUTHORS. Licensed under MIT License, see LICENSE.
# FORK (vscodroid.nixos): seeded-profile wiring added below (targetPkgs /
# seededPackages / seededClosure passed to pkgs/bootstrap.nix);
# see nix-build/FORK-NOTES.md.

{ nixpkgs
, system  # system to compile for, user-facing name of targetSystem
, _nativeSystem ? null  # system to cross-compile from, see flake.nix
, nixOnDroidChannelURL ? null
, nixpkgsChannelURL ? null
, nixOnDroidFlakeURL ? null
}:

let
  nativeSystem = if _nativeSystem == null then system else _nativeSystem;

  pkgs = import nixpkgs { system = nativeSystem; };

  # FORK (vscodroid.nixos): the static Nix builder tool must NOT be passed
  # through overrideAttrs here. Any overrideAttrs changes the derivation
  # hash, so no substituter (cache.nixos.org / nix-on-droid cachix) has the
  # result and CI rebuilds Nix + LLVM from source (4274 ninja edges).
  # On a native build (system == nativeSystem, which is how CI runs on
  # ubuntu-24.04-arm) we use the prebuilt tarball nix-store instead and
  # never reference pkgsStatic.nix at all — see useTarballNix in
  # nix-directory.nix and the conditional bind in bootstrap.nix. Passing
  # the *unmodified* pkgsStatic therefore costs nothing on the native
  # path (lazy attrset: it is only realised for cross builds) and keeps
  # the cross path substitutable. Do not reintroduce doCheck overrides
  # on this set; upstream's own CI built it this way.
  # FORK (vscodroid.nixos): use the prebuilt upstream prootTermux store
  # path instead of rebuilding the Android cross toolchain locally.
  # callPackage ./cross-compiling/proot-termux.nix on the ubuntu-24.04-arm
  # runner pulls the full aarch64-unknown-linux-android LLVM/binutils
  # cross graph, for which neither cache.nixos.org nor the nix-on-droid
  # cachix carries the (locally patched) derivations -- CI spent >1h
  # building llvm-17.0.6 from source (runs 52111239126, 52127660919).
  # The path below is exactly the derivation upstream's cachix already
  # built and serves, and it is also the literal path the login module
  # installs from on activation (modules/environment/login/default.nix),
  # so the bootstrap zip and on-device generations stay consistent.
  # No derivation is constructed for it: a plain path string in the
  # closure forces substitution from the public caches.
  prootTermuxStorePath = {
    aarch64-linux = "/nix/store/dvf2ck9bkw7yyrlkjk87xz1anaxsgrd6-proot-termux-static-aarch64-unknown-linux-android-unstable-2026-02-20";
    x86_64-linux = "/nix/store/w7fksni07fhss7hzkyf4knn5171prj88-proot-termux-static-x86_64-unknown-linux-android-unstable-2026-02-20";
  }.${system};

  prootTermux = builtins.storePath prootTermuxStorePath;

  nixDirectory = callPackage ./nix-directory.nix {
    inherit system nativeSystem;
    pkgsStatic = pkgs.pkgsStatic;
    prootTermux = prootTermux;
  };
  initialPackageInfo = import "${nixDirectory}/nix-support/package-info.nix";

  # FORK (vscodroid.nixos): packages for the *target* system (e.g.
  # aarch64-linux), realised on the builder via substituters
  # (cache.nixos.org / nix-on-droid.cachix.org); see FORK-NOTES.md
  # "Seeded profile". Same pinned nixpkgs-for-bootstrap as upstream, so
  # the literal proot store paths in
  # modules/environment/login/default.nix stay valid.
  targetPkgs = import nixpkgs { system = system; };

  # FORK (vscodroid.nixos): Node 24 from a second pinned nixpkgs.
  # nixpkgs-for-bootstrap (nixos-24.05) tops out at nodejs_22, and its
  # nodejs_22 is 22.2.0: VS Code 1.141.2's server-main.js statically imports
  # `registerHooks` from `node:module` (added in Node 22.15 / Node 24), so
  # 22.2.0 dies at module instantiation ("does not provide an export named
  # 'registerHooks'", observed on device, exit 1). Upstream VS Code 1.141.2
  # targets Node 24.21.0; nixos-26.05 (rev 505a3d0ea1cf) ships nodejs_24
  # 24.22.3, same major/ABI 137 and the version the previous bundled
  # nodejs-lts shipped. Only Node is taken from this pin; its full runtime
  # closure is seeded alongside the other packages, so its newer glibc
  # lives in the store next to the 24.05 packages. Do NOT bump
  # nixpkgs-for-bootstrap itself: the literal proot-termux store paths in
  # modules/environment/login/default.nix are tied to it.
  nodePkgs = import (builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/505a3d0ea1cff0c36bfe65abd7497257969d9071.tar.gz";
    sha256 = "sha256-e0jogXX42wvpUDI79vi/0GgBs1K/xAJu6daHdp/55ac=";
  }) { system = system; };

  # FORK: modules must see the same Node as the seeded profile, so the
  # default environment (modules/environment/path.nix) and a later
  # nix-on-droid switch do not install the old 22.2.0 into ~/.nix-profile.
  # Adding only nodejs_24 leaves every other 24.05 derivation untouched.
  modulePkgs = pkgs.extend (_final: _prev: {
    nodejs_24 = nodePkgs.nodejs_24;
  });

  seededNixOnDroid = pkgs.callPackage ../nix-on-droid {
    bash = targetPkgs.bashInteractive;
    coreutils = targetPkgs.coreutils;
    nix = targetPkgs.nix;
  };

  seededPackages = [
    seededNixOnDroid
    targetPkgs.bashInteractive
    targetPkgs.cacert
    targetPkgs.coreutils
    targetPkgs.less
    targetPkgs.nix
    targetPkgs.git
    nodePkgs.nodejs_24
    targetPkgs.python3
    targetPkgs.ripgrep
    targetPkgs.tmux
    targetPkgs.gnumake
    targetPkgs.openssh
    targetPkgs.glibcLocales
  ];

  seededClosure = targetPkgs.closureInfo { rootPaths = seededPackages; };

  # FORK: seeded session-init. Mirrors the exports of
  # modules/environment/session-init.nix, but PATH points at the seeded
  # symlink farm and nix.sh is taken from that farm (guarded), because
  # ~/.nix-profile does not exist until the first real `nix-on-droid switch`.
  seededSessionInit = pkgs.writeText "nix-on-droid-seeded-session-init.sh" ''
    # FORK (vscodroid.nixos) seeded profile session-init. See FORK-NOTES.md.
    [ -n "$__NOD_SESS_INIT_SOURCED" ] && return
    export __NOD_SESS_INIT_SOURCED=1
    _nod_seeded_profile="${modules.config.build.installationDir}/seeded-profile"
    export PATH="$_nod_seeded_profile/bin:${targetPkgs.coreutils}/bin:$PATH"
    if [ -e "$_nod_seeded_profile/etc/profile.d/nix.sh" ]; then
      . "$_nod_seeded_profile/etc/profile.d/nix.sh"
    fi
    if [[ ":$NIX_PATH:" != *":${modules.config.user.home}/.nix-defexpr/channels:"* ]]; then
      export NIX_PATH="${modules.config.user.home}/.nix-defexpr/channels''${NIX_PATH:+:}$NIX_PATH"
    fi
    export HOME="${modules.config.user.home}"
    export USER="${modules.config.user.userName}"
    export GC_NPROCS=1
    export LOCALE_ARCHIVE="${targetPkgs.glibcLocales}/lib/locale/locale-archive"
    export NIX_SSL_CERT_FILE="${targetPkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
  '';

  urlOptionValue = url: envVar:
    let
      envValue = builtins.getEnv envVar;
    in
    pkgs.lib.mkIf
      (envValue != "" || url != null)
      (if url == null then envValue else url);

  modules = import ../modules {
    pkgs = modulePkgs;
    targetSystem = system;

    isFlake = true;

    config = {
      imports = [ ../modules/build/initial-build.nix ];

      _module.args = {
        inherit initialPackageInfo;
        pkgs = modulePkgs.lib.mkForce modulePkgs; # to override ./modules/nixpkgs/config.nix
      };

      system.stateVersion = "24.05";

      # Fix invoking bash after initial build.
      user.shell = "${initialPackageInfo.bash}/bin/bash";

      build = {
        channel = {
          nixpkgs = urlOptionValue nixpkgsChannelURL "NIXPKGS_CHANNEL_URL";
          nix-on-droid = urlOptionValue nixOnDroidChannelURL "NIX_ON_DROID_CHANNEL_URL";
        };

        flake.nix-on-droid = urlOptionValue nixOnDroidFlakeURL "NIX_ON_DROID_FLAKE_URL";
      };
    };
  };

  callPackage = pkgs.lib.callPackageWith (
    pkgs // customPkgs // {
      inherit (modules) config;
      inherit callPackage nixpkgs nixDirectory initialPackageInfo prootTermux;
      targetSystem = system;
    }
  );

  customPkgs = {
    bootstrap = callPackage ./bootstrap.nix {
      inherit seededClosure seededSessionInit;
      pkgsStatic = pkgs.pkgsStatic;
      targetCoreutilsEnv = "${targetPkgs.coreutils}/bin/env";
      inherit system nativeSystem;
      seededTop = pkgs.lib.concatStringsSep " " (map (p: "${p}") seededPackages);
    };
    bootstrapZip = callPackage ./bootstrap-zip.nix { };
    # FORK: prootTermux is the prebuilt store path above, not a local
    # cross build (see prootTermuxStorePath).
    tallocStatic = callPackage ./cross-compiling/talloc-static.nix { };
  };
in

{
  inherit (modules) config;
  inherit customPkgs;
}
