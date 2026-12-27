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

  cp ${config.environment.files.login} $out/bin/login
  cp ${config.environment.files.loginInner} $out/usr/lib/login-inner

  ${bash}/bin/bash ${../modules/environment/etc/setup-etc.sh} $out/etc ${config.build.activationPackage}/etc

  cp --dereference --recursive $out/etc/static $out/etc/.static.tmp
  rm $out/etc/static
  mv $out/etc/.static.tmp $out/etc/static

  # === FORK (vscodroid.nixos): seeded profile ============================
  # Snapshot the static-tarball store paths first, so DB registration of
  # the seeded closure can skip paths the tarball already registered.
  find $out/nix/store -maxdepth 1 -mindepth 1 -printf '/nix/store/%f\n' | sort > preexisting-store-paths

  # Copy the realised target closure into the bootstrap store.
  for i in $(< ${seededClosure}/store-paths); do
    if [ ! -e "$out$i" ]; then
      cp --archive "$i" "$out$i"
    fi
  done
  chmod --recursive u+w $out/nix/store

  # Register the seeded closure in the copied nix DB. Registration is
  # filtered to paths not already present in the static tarball store.
  # Registration file format is `nix-store --dump-db` text: one block per
  # path (first line = store path), blocks separated by a blank line.
  ${python3}/bin/python3 - preexisting-store-paths ${seededClosure}/registration filtered-registration <<'PYEOF'
  import sys
  skip = set(open(sys.argv[1]).read().splitlines())
  blocks = open(sys.argv[2]).read().split("\n\n")
  out = []
  for block in blocks:
      lines = block.strip("\n").splitlines()
      if not lines:
          continue
      if lines[0].strip() in skip:
          continue
      out.append(block)
  open(sys.argv[3], "w").write("\n\n".join(out) + "\n\n")
  PYEOF

  # Load the seeded store DB with the tarball Nix on native builds; use the
  # static host Nix only for cross builds. The proot root is $out.
  USER=${config.user.userName} ${proot}/bin/proot \
    ${if system == nativeSystem then "" else "-b ${pkgsStatic.nix}:/static-nix"} \
    -b /proc:/proc \
    -r $out \
    -w / \
    ${if system == nativeSystem then "${initialPackageInfo.nix}/bin/nix-store" else "/static-nix/bin/nix-store"} --load-db < filtered-registration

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
  # etc/static and a symlink under etc/.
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
