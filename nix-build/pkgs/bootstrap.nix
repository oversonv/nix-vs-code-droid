# Copyright (c) 2019-2024, see AUTHORS. Licensed under MIT License, see LICENSE.
# FORK (vscodroid.nixos): seeded-profile assembly, nix DB registration of the
# seeded closure, and UNINTIALISED removal added below. Upstream steps are
# preserved verbatim (marked UPSTREAM); see nix-build/FORK-NOTES.md.

{ lib, runCommand, nixDirectory, prootTermux, bash, pkgs, config, initialPackageInfo
, seededClosure, seededSessionInit, seededTop, proot, pkgsStatic, python3
, system, nativeSystem }:

runCommand "bootstrap" { PROOT_NO_SECCOMP = 1; } ''
  mkdir --parents $out/{.l2s,bin,dev/shm,etc,root,tmp,usr/{bin,lib}}
  mkdir --parents $out/nix

  cp --recursive ${nixDirectory}/store $out/nix/store
  cp --recursive ${nixDirectory}/var $out/nix/var
  chmod --recursive u+w $out/nix

  mkdir --parents $out/nix/var/nix/{profiles,gcroots}/per-user/nix-on-droid

  ln --symbolic ${initialPackageInfo.bash}/bin/sh $out/bin/sh

  install -D -m 0755 ${prootTermux}/bin/proot-static $out/bin/proot-static

  # FORK (vscodroid.nixos): the guest /usr is bound from $out/usr, which
  # upstream leaves with only lib/login-inner -- /usr/bin/env is created
  # by activation (links.nix) on a real switch, not shipped in the
  # bootstrap zip. Without it every login-inner dispatch fails with
  # "/usr/bin/env: No such file or directory" (exit 127, observed on
  # device). Ship it here: coreutils env from the seeded closure's
  # target package set (config.environment.usrBinEnv), recreated by the
  # installer via SYMLINKS.txt like every other guest symlink.
  ln --symbolic ${config.environment.usrBinEnv} $out/usr/bin/env

  cp ${config.environment.files.login} $out/bin/login
  cp ${config.environment.files.loginInner} $out/usr/lib/login-inner

  ${bash}/bin/bash ${../modules/environment/etc/setup-etc.sh} $out/etc ${config.build.activationPackage}/etc

  cp --dereference --recursive $out/etc/static $out/etc/.static.tmp
  rm $out/etc/static
  mv $out/etc/.static.tmp $out/etc/static

  # === FORK (vscodroid.nixos): seeded profile ============================
  # Copy the realised target closure into the bootstrap store.
  for i in $(< ${seededClosure}/store-paths); do
    if [ ! -e "$out$i" ]; then
      cp --archive "$i" "$out$i"
    fi
  done
  chmod --recursive u+w $out/nix/store

  # Register the seeded closure in the copied nix DB.
  #
  # Feed closureInfo's registration file to --load-db VERBATIM. Do not
  # filter or re-emit it: dump-db records are path/hash/size/deriver/
  # refcount/refs lines terminated by a blank line, and the deriver field
  # is empty for closureInfo records, so every record contains an
  # internal blank line. Any blank-line grouping therefore splits
  # records at the deriver, and a trailing blank line makes --load-db
  # read an empty path/hash at EOF (run 52143588931: hash wrong length).
  # Overlaps with paths already registered from the static tarball are
  # harmless: opLoadDB registers with reregister=true, exactly like
  # nix-directory.nix loading closureInfo registration upstream.
  #
  # Load the seeded store DB with the tarball Nix on native builds; use the
  # static host Nix only for cross builds. The proot root is $out.
  USER=${config.user.userName} ${proot}/bin/proot \
    ${if system == nativeSystem then "" else "-b ${pkgsStatic.nix}:/static-nix"} \
    -b /proc:/proc \
    -r $out \
    -w / \
    ${if system == nativeSystem then "${initialPackageInfo.nix}/bin/nix-store" else "/static-nix/bin/nix-store"} --load-db < ${seededClosure}/registration

  # Assemble the seeded profile: a plain symlink farm (NOT a nix profile
  # generation; no manifest). First package wins on conflict, mirroring
  # buildEnv priority behaviour. Each entry links to the absolute
  # /nix/store target, which resolves in the guest (/nix bind).
  mkdir --parents $out/seeded-profile/etc/profile.d
  for pkg in ${seededTop}; do
    find "$pkg" \( -type f -o -type l \) | while read -r src; do
      rel=''${src#$pkg/}
      dest="$out/seeded-profile/$rel"
      if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        mkdir --parents "$(dirname "$dest")"
        ln --symbolic "$src" "$dest"
      fi
    done
  done

  # Seeded session-init (pkgs.writeText in pkgs/default.nix).
  install -D -m 0644 ${seededSessionInit} \
    $out/seeded-profile/etc/profile.d/nix-on-droid-session-init.sh

  # FORK: ship no UNINTIALISED marker (see FORK-NOTES.md). The marker was
  # materialised by setup-etc.sh + dereference above as a real file under
  # etc/static and a symlink under etc/. etc/static is copied from the
  # read-only activation package, so make its directory writable first
  # (run 52173577358: rm Permission denied on the 0555 directory).
  chmod u+w $out/etc/static
  rm --force $out/etc/static/UNINTIALISED $out/etc/UNINTIALISED
  # === END FORK ==========================================================

  find $out -executable -type f | sed s@^$out/@@ > $out/EXECUTABLES.txt

  find $out -type l | while read -r LINK; do
    LNK=''${LINK#$out/}
    TGT=$(readlink "$LINK")
    echo "$TGT←$LNK" >> $out/SYMLINKS.txt
    rm "$LINK"
  done
''
