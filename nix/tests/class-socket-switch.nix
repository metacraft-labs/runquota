# A NixOS VM test: a switch that changes a class socket's mode applies it,
# whether or not the socket-activated daemon is running.
#
#   nix build .#checks.x86_64-linux.nixos-class-socket-switch
#
# switch-to-configuration never restarts a changed `.socket` unit, and it
# compares only units that are active, so an evaluation of the module cannot
# show what a switch does to an INACTIVE socket-activated service: only a
# real systemd can. Nothing here is mocked: the real module, the real
# daemon, the real switch-to-configuration, in a VM.
#
# The daemon checks every class socket it is handed against the host file
# and refuses to start on a mismatch, so "the daemon starts and stays up"
# after each switch is the observable consequence, beside the socket's mode.
{
  nixosTest,
  runquotadModule,
}:
nixosTest {
  name = "runquotad-class-socket-switch";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ runquotadModule ];
      services.runquotad = {
        enable = true;
        socketActivation = true;
        hostConfig.reservations.ci.socketMode = "0600";
      };
      specialisation.changed.configuration = {
        services.runquotad.hostConfig.reservations.ci.socketMode = lib.mkForce "0660";
      };
    };

  testScript = ''
    sock = "/run/runquota/class-ci.sock"

    def mode():
        return machine.succeed(f"stat -c %a {sock}").strip()

    def daemon_starts_and_stays_up():
        # Type=simple: `start` returns at once, and a daemon that refuses
        # its sockets exits and is restarted (Restart=on-failure), so look
        # again a little later and count the restarts.
        machine.succeed("systemctl start runquotad.service")
        machine.sleep(3)
        machine.succeed("systemctl is-active runquotad.service")
        restarts = machine.succeed("systemctl show -p NRestarts --value runquotad.service").strip()
        assert restarts == "0", f"runquotad restarted {restarts} times"

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("runquotad-class-ci.socket")
    assert mode() == "600", f"class socket mode at boot: {mode()}"

    with subtest("A: the service is inactive; the switch applies the new mode"):
        machine.fail("systemctl is-active runquotad.service")
        machine.succeed("/run/current-system/specialisation/changed/bin/switch-to-configuration test")
        assert mode() == "660", f"class socket mode after the switch, service inactive: {mode()}"
        daemon_starts_and_stays_up()

    with subtest("B: the service is active; the switch back applies the old mode"):
        machine.succeed("systemctl is-active runquotad.service")
        machine.succeed("/run/booted-system/bin/switch-to-configuration test")
        assert mode() == "600", f"class socket mode after the switch, service active: {mode()}"
        daemon_starts_and_stays_up()
  '';
}
