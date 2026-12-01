# Eval-only guard on the deployed rpi5 config, for what neither kind of VM test can see.
#
# The upstream flakes' own checks (lib.checksFor) run on upstream's minimal machine, so they
# never see hosts/rpi5. This repo's VM tests do boot hosts/rpi5, but every test node switches
# exactly these things off to be testable at all: the receiver's clock gate
# (testNodeClockGateOff), the collector's encrypted API key (testNodeCollectorApiKey) and the
# tunnel (testNodeMpTunnelOff). So nothing at runtime would notice the deployed config losing
# any of them. Here the deployed config is read as the Pi gets it.
#
#   * THE CLOCK GATE is on, fail-closed, retried, and given the time its own bound needs. The
#     failure it prevents is silent: rows stamped near the epoch on a Pi that has not reached a
#     time source yet, indistinguishable from good ones afterwards.
#
#   * THE COLLECTOR loads its key as an ENCRYPTED credential. LoadCredential= at the same file
#     would hand it the ciphertext, which the receiver rejects, so every batch spools and nothing
#     says why. It is also ordered before the time daemons, so a clock step lands while it runs
#     and can be corrected for. And it forwards into the tunnel rather than to the receiver.
#
#   * WHAT IS TESTED IS WHAT IS DEPLOYED. The upstream checks are built with the Pi's nixpkgs
#     (upstreamChecksFor pkgsRpi in flake.nix). That only means something if the Pi deploys
#     those same derivations. An overlay, or a module default that picked another package set,
#     would make the checks test something the Pi never runs, with every check still green.
#
# Fails with `throw` during evaluation, like thingspeak-deployed.
{ pkgs, host, tested }:

let
  lib = pkgs.lib;
  cfg = host.config;

  unitText = name: cfg.systemd.units.${name}.text or null;
  linesOf = name: map lib.trim (lib.splitString "\n" (if unitText name == null then "" else unitText name));
  linesWith = name: prefix: lib.filter (lib.hasPrefix prefix) (linesOf name);
  drv = p: builtins.unsafeDiscardStringContext p.drvPath;

  receiver = "monitoring-platform.service";
  collector = "mp-collector.service";
  gate = cfg.services.monitoring-platform.clockGate;
  receiverService = cfg.systemd.services.monitoring-platform;
  gateBound = gate.maxPolls * gate.pollIntervalSecs;
  receiverSocket = cfg.services.monitoring-platform.socketPath;
  tunnelSocket = cfg.common.mpTunnel.client.socketPath;
  keyFile = cfg.services.mp-collector.apiKeyFile;

  # --- the clock gate -------------------------------------------------------------------

  gateErrors =
    let
      pre = linesWith receiver "ExecStartPre=";
    in
    lib.optional (!gate.enable)
      "the receiver's clock gate is off (services.monitoring-platform.clockGate.enable)"
    ++ lib.optional (gate.enable && pre == [ ])
      "${receiver} has no ExecStartPre=, so the gate is not wired into the unit"
    # `-` would make systemd ignore the gate's exit status: the service would start on a bad clock.
    ++ lib.optional (lib.any (lib.hasPrefix "ExecStartPre=-") pre)
      "${receiver} runs its gate with a `-` prefix, which ignores its failure: ${toString pre}"
    ++ lib.optional (!lib.elem "Restart=on-failure" (linesOf receiver))
      "${receiver} is not Restart=on-failure, so a gate that gives up is never retried"
    # In [Unit]; in [Service] systemd drops it as an unknown key and the rate limiter stays on,
    # turning a Pi that boots without network into a permanently failed receiver.
    ++ lib.optional (!lib.elem "StartLimitIntervalSec=0" (linesOf receiver))
      "${receiver} has no StartLimitIntervalSec=0, so repeated gate failures trip the start limit and stop the retries"
    # systemd kills the start once TimeoutStartSec passes, so the gate must be done before that.
    ++ lib.optional (gate.enable && !(receiverService.serviceConfig.TimeoutStartSec > gateBound))
      "${receiver} TimeoutStartSec=${toString receiverService.serviceConfig.TimeoutStartSec} does not exceed the gate's own bound of ${toString gateBound}s, so systemd kills a gate that is still allowed to wait";

  # --- the collector --------------------------------------------------------------------

  collectorErrors =
    let
      exec = lib.concatStringsSep " " (linesWith collector "ExecStart=");
      before = lib.concatMap (l: lib.splitString " " (lib.removePrefix "Before=" l)) (linesWith collector "Before=");
    in
    lib.optional (unitText collector == null) "there is no ${collector}"
    ++ lib.optional (!lib.elem "LoadCredentialEncrypted=mp-api-key:${toString keyFile}" (linesOf collector))
      "${collector} does not load mp-api-key with LoadCredentialEncrypted= from ${toString keyFile}"
    ++ lib.optional (linesWith collector "LoadCredential=mp-api-key:" != [ ])
      "${collector} loads mp-api-key with plain LoadCredential=, which hands it the ciphertext"
    ++ lib.optional (!lib.elem "chronyd.service" before)
      "${collector} is not ordered Before=chronyd.service (Before= is ${toString before}), so a step chrony makes at boot can land before the collector runs to see it"
    ++ lib.optional (!lib.hasInfix "--forward-to ${tunnelSocket}" exec)
      "${collector} does not forward to the tunnel socket ${tunnelSocket}: ${exec}"
    ++ lib.optional (lib.hasInfix receiverSocket exec)
      "${collector} names the receiver's own socket ${receiverSocket}, bypassing the tunnel";

  # --- tested == deployed ---------------------------------------------------------------

  sameErrors =
    let
      same = what: deployed: checked:
        lib.optional (drv deployed != drv checked)
          "${what}: the Pi deploys ${drv deployed}, but the checks built and tested ${drv checked}";
    in
    same "monitoring-platform (receiver)" cfg.services.monitoring-platform.package tested.monitoring-platform.package
    ++ same "monitoring-platform (collector)" cfg.services.mp-collector.package tested.monitoring-platform.package
    ++ same "pw-mgr backend" cfg.services.pw-mgr.package tested.pw-mgr.e2ee-store-backend
    ++ same "media-store backend" cfg.services.media-store.package tested.media-store.e2ee-store-backend;

  errors = gateErrors ++ collectorErrors ++ sameErrors;
in
if errors != [ ] then
  throw ''
    The deployed rpi5 config does not match what its tests assume.

      ${lib.concatStringsSep "\n  " errors}

    Every VM-test node switches the gate, the encrypted key and the tunnel off to be testable,
    and the upstream checks run on upstream's own machine, so this file is the only thing that
    reads them as the Pi gets them. See its header for why each one matters.
  ''
else
  pkgs.runCommand "upstream-deployed-check" { } ''
    echo "rpi5: clock gate, collector credential/ordering/forwarding, and tested==deployed packages verified" > $out
  ''
