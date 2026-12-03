# A NixOS VM test: the host-wide `runquotad` is reachable after a REBOOT, with
# its account, its group and its rendezvous directory all in place.
#
#   nix build .#checks.x86_64-linux.nixos-reboot-reachable
#
# WHY A REBOOT, and not only a first boot. `/run` is a tmpfs: the rendezvous
# directory `/run/runquota` is gone at every boot and has to be created again,
# with the daemon's owner and the admission group, before the daemon binds
# its socket in it. A host that got the directory some other way -- by hand,
# from the daemon's own refusal -- works until its first reboot and then
# refuses every client. Only a real systemd booting twice shows whether the
# module recreates it; evaluating the module cannot.
#
# Two machines, because the two ways the module starts the daemon create the
# directory differently: `plain` (started at boot, `RuntimeDirectory=` plus the
# tmpfiles rule) and `activated` (socket activation: the tmpfiles rule, then
# systemd's socket unit binds the endpoint in it).
#
# Nothing is mocked: the real module, the real daemon and the real `runquota`
# client, run as a member of the admission group.
{
  nixosTest,
  runquotadModule,
}:
let
  # A member of the admission group, as an operator would be: the
  # rendezvous is 0750 and the socket 0660 for the group `runquota`.
  common =
    { config, ... }:
    {
      imports = [ runquotadModule ];
      services.runquotad.enable = true;
      users.users.member = {
        isNormalUser = true;
        extraGroups = [ config.services.runquotad.group ];
      };
      environment.systemPackages = [ config.services.runquotad.package ];
    };
in
nixosTest {
  name = "runquotad-reboot-reachable";

  nodes.plain = common;
  nodes.activated = {
    imports = [ common ];
    services.runquotad.socketActivation = true;
  };

  testScript = ''
    def reachable(machine, when):
        # The account, the group and the directory, together: the directory
        # is owned by the daemon's account, in the admission group, 0750.
        machine.succeed("getent passwd runquota")
        machine.succeed("getent group runquota")
        have = machine.succeed("stat -c '%U %G %a' /run/runquota").strip()
        assert have == "runquota runquota 750", f"{machine.name} {when}: /run/runquota is {have!r}"
        # A client in the group reaches the daemon at the fixed endpoint (it
        # starts a socket-activated one). `status` exits 0 only with an answer.
        machine.wait_until_succeeds("su member -c 'runquota status'", timeout=60)

    start_all()
    for machine in [plain, activated]:
        machine.wait_for_unit("multi-user.target")

    with subtest("first boot"):
        for machine in [plain, activated]:
            reachable(machine, "at first boot")

    with subtest("after a reboot"):
        for machine in [plain, activated]:
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("multi-user.target")
            reachable(machine, "after a reboot")
  '';
}
