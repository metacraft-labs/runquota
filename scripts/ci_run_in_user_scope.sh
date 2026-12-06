#!/usr/bin/env bash
#
# Run a command (the test suite) in a delegated scope of the runner user's own
# systemd manager, so that the suite's cgroup tests run on a CI runner instead
# of skipping. Used by the Linux legs of the `ci.yml` jobs that run the suite
# (`test`, `test-release`): `bash scripts/ci_run_in_user_scope.sh <command>...`.
#
# WHY. RunQuota places process trees below the user's own systemd-delegated
# subtree, `user@<uid>.service`, and so do the cgroup tests
# (`tests/support/cgroup_test_root.nim`, `delegatedTestRoot`): they take their
# root from the cgroup the test process is in, never from a variable. GitHub's
# hosted Linux runners start every step in
# `/system.slice/hosted-compute-agent.service`, outside any user subtree, so
# all of those tests skipped there ("this process ... is not inside
# user@1001.service, the subtree systemd delegates to the user"). Systemd
# delegates `user@<uid>.service` to its user
# (https://systemd.io/CGROUP_DELEGATION/), so running the suite in a scope of
# that user's manager gives the tests the subtree they need. A step cannot
# move the steps after it, which is why this wraps the suite's own command
# instead of being a step of its own.
#
# HOW. `loginctl enable-linger` (with the hosted image's passwordless sudo)
# starts the runner user's manager, which the runner, having no login
# session, does not have. The image is discarded after the job, so nothing
# outlives it. The command then runs under `systemd-run --user --scope -p
# Delegate=yes`, with this environment and exit status. Lifting this on the
# hosted runners is the promotions manager's decision of 2026-12-06,
# consistent with the operator's ruling of 2026-12-05 on the user-namespace
# step (`docs/ci.md`, "What the Linux Runners Must Provide").
#
# WHERE NOTHING IS DONE. Off Linux, or where the process is already inside
# its user's `user@<uid>.service` (a self-hosted runner under a user manager),
# the command runs as it is. On a runner without passwordless sudo it also
# runs as it is, and says so: the cgroup tests then skip, each naming why.
# Where sudo works but the manager, its bus or the cpu and memory controllers
# do not appear, the step fails here, naming what is missing, instead of
# letting the tests skip for a reason that does not.
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "usage: ci_run_in_user_scope.sh <command> [args...]" >&2
  exit 2
fi

if [[ $(uname -s) != Linux ]]; then
  exec "$@"
fi

uid=$(id -u)
user=$(id -un)
if grep -q "/user@${uid}\.service/" /proc/self/cgroup; then
  echo "already inside user@${uid}.service; running the command as it is"
  exec "$@"
fi

if ! sudo -n true 2>/dev/null; then
  echo "notice: no passwordless sudo on this runner, so no user manager can" \
    "be started; running the command as it is (the cgroup tests will skip," \
    "each naming why)"
  exec "$@"
fi

sudo -n loginctl enable-linger "$user"
export XDG_RUNTIME_DIR="/run/user/${uid}"
bus="${XDG_RUNTIME_DIR}/bus"
for _ in $(seq 1 100); do
  [[ -S $bus ]] && break
  sleep 0.1
done
if [[ ! -S $bus ]]; then
  echo "error: lingering is on for ${user}, but its systemd manager's bus" \
    "(${bus}) did not appear within 10 s" >&2
  exit 1
fi
export DBUS_SESSION_BUS_ADDRESS="unix:path=${bus}"

subtree="/sys/fs/cgroup/user.slice/user-${uid}.slice/user@${uid}.service"
controllers=$(cat "${subtree}/cgroup.controllers" 2>/dev/null || true)
for controller in cpu memory; do
  if [[ " ${controllers} " != *" ${controller} "* ]]; then
    echo "error: the ${controller} controller is not delegated to" \
      "${subtree} (it has: ${controllers:-nothing}); the cgroup tests" \
      "need cpu and memory" >&2
    exit 1
  fi
done
echo "user@${uid}.service controllers: ${controllers}"

exec systemd-run --user --scope --quiet --collect -p Delegate=yes -- "$@"
