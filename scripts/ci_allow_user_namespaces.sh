#!/usr/bin/env bash
#
# Give the suite the unprivileged user namespaces it needs, on a CI runner
# whose image restricts them. Run by the Linux legs of every job that runs the
# test suite (`ci.yml` jobs `test` and `test-release`, `ci-reprobuild.yml`),
# before the suite.
#
# WHY. `t_class_sockets`, `t_session_group_admission`,
# `t_foreign_namespace_client`, `t_stats_table_on_a_full_filesystem` and
# `t_nix_hook_holder_groups` create user namespaces with `unshare --user`:
# that is how
# they get a second kernel uid, real accounts or a private mount without root.
# Ubuntu 23.10 and later -- GitHub's hosted `ubuntu-24.04` and
# `ubuntu-24.04-arm`, which `reusable-choose-runner.yml` selects for this
# public repository -- ship `kernel.apparmor_restrict_unprivileged_userns=1`:
# the namespace is created, but an unconfined process has no capabilities in
# it, so writing its `uid_map` fails and every one of those tests fails for a
# reason that names nothing
# (https://ubuntu.com/blog/ubuntu-23-10-restricted-unprivileged-user-namespaces).
# The hosted image grants passwordless sudo and is discarded after the job, so
# lifting the restriction there changes nothing that outlives the job.
# Lifting it here, rather than moving these legs to runners without the
# restriction, is the operator's ruling of 2026-12-05 (`docs/ci.md`, "What the
# Linux Runners Must Provide").
#
# WHERE NOTHING IS DONE. A host without the switch (NixOS, the self-hosted
# fleet, any kernel without AppArmor's restriction) or with it already off is
# left alone, and this script needs no sudo there. A host that has the switch
# on and refuses to lift it fails the step here, naming the switch, instead of
# letting the suite fail later for a reason that does not.
#
# Afterwards the script proves the result the way the tests use it: an
# `unshare --user --map-root-user` that runs a command. The tests probe the
# same thing themselves (`tests/support/user_namespaces.nim`) and fail naming
# the prerequisite on a host that still refuses.
set -euo pipefail

switch=/proc/sys/kernel/apparmor_restrict_unprivileged_userns

if [[ -r $switch ]]; then
  value=$(<"$switch")
  echo "kernel.apparmor_restrict_unprivileged_userns=$value"
  if [[ $value != 0 ]]; then
    if ! sudo -n sysctl -w kernel.apparmor_restrict_unprivileged_userns=0; then
      echo "error: kernel.apparmor_restrict_unprivileged_userns=$value and it" \
        "cannot be lifted here (no passwordless sudo); the suite's" \
        "user-namespace tests cannot run on this runner" >&2
      exit 1
    fi
  fi
else
  echo "no kernel.apparmor_restrict_unprivileged_userns on this host; nothing to lift"
fi

# The probe needs an `unshare` outside the dev shell. A runner whose
# service PATH has none (a runner service's PATH is whatever its host
# configured, not the dev shell's) is not refused for that: the suite's tests
# use the dev shell's `unshare` and probe with it themselves.
if ! command -v unshare >/dev/null; then
  echo "no unshare on PATH outside the dev shell; the suite's tests probe" \
    "user namespaces themselves"
  exit 0
fi
if ! probe=$(unshare --user --map-root-user -- true 2>&1); then
  echo "error: unprivileged user namespaces are still not usable here:" \
    "$probe" >&2
  exit 1
fi
echo "unprivileged user namespaces: usable"
