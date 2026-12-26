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

  # Nix and its LLVM dependency are used only as bootstrap tools here.
  # Disable their upstream test suites in this build context: the LLVM suite
  # builds thousands of test binaries and runs tens of thousands of tests.
  pkgs = import nixpkgs {
    system = nativeSystem;
    overlays = [
      (final: prev: {
        llvmPackages_17 = prev.llvmPackages_17 // {
          llvm = prev.llvmPackages_17.llvm.overrideAttrs (_: {
            doCheck = false;
            doInstallCheck = false;
          });
        };
      })
    ];
  };

  # Nixpkgs' static Nix package runs functional install checks that expect a
  # complete test environment. We only need nix-store as a host-side tool for
  # bootstrap DB setup; those checks fail with Error 127 on the arm runner.
  pkgsStaticNoChecks = pkgs.pkgsStatic // {
    nix = pkgs.pkgsStatic.nix.overrideAttrs (_: {
      doCheck = false;
      doInstallCheck = false;
    });
  };

  nixDirectory = callPackage ./nix-directory.nix {
    inherit system;
    pkgsStatic = pkgsStaticNoChecks;
  };
  initialPackageInfo = import "${nixDirectory}/nix-support/package-info.nix";

  # FORK (vscodroid.nixos): packages for the *target* system (e.g.
  # aarch64-linux), realised on the builder via substituters
  # (cache.nixos.org / nix-on-droid.cachix.org); see FORK-NOTES.md
  # "Seeded profile". Same pinned nixpkgs-for-bootstrap as upstream, so
  # the literal proot store paths in
  # modules/environment/login/default.nix stay valid.
  targetPkgs = import nixpkgs { system = system; };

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
    export PATH="$_nod_seeded_profile/bin:$PATH"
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
    inherit pkgs;
    targetSystem = system;

    isFlake = true;

    config = {
      imports = [ ../modules/build/initial-build.nix ];

      _module.args = {
        inherit initialPackageInfo;
        pkgs = pkgs.lib.mkForce pkgs; # to override ./modules/nixpkgs/config.nix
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
      inherit callPackage nixpkgs nixDirectory initialPackageInfo;
      targetSystem = system;
    }
  );

  customPkgs = {
    bootstrap = callPackage ./bootstrap.nix {
      inherit seededClosure seededSessionInit;
      pkgsStatic = pkgsStaticNoChecks;
      seededTop = pkgs.lib.concatStringsSep " " (map (p: "${p}") seededPackages);
    };
    bootstrapZip = callPackage ./bootstrap-zip.nix { };
    prootTermux = callPackage ./cross-compiling/proot-termux.nix { };
    tallocStatic = callPackage ./cross-compiling/talloc-static.nix { };
  };
in

{
  inherit (modules) config;
  inherit customPkgs;
}
