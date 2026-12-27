{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.customNixOSModules.ginx;
  sources = import ../npins;
  ginx = import "${sources.nixbook}//customPkgs/ginx.nix" { inherit pkgs; };
  osupdate = pkgs.writeShellScriptBin "osupdate" ''
    set -euo pipefail
    echo last applied revisions: $(${pkgs.jq}/bin/jq .rev /etc/nixos/version)
    echo applying revision: "$(${pkgs.git}/bin/git ls-remote ${cfg.repositoryUrl} refs/heads/${cfg.repositoryBranch} | awk '{print $1}')"...

    echo Running ginx...
    # Fresh Nix cache, no automatic GC: see applyScript.
    export NIX_CONFIG="min-free = 0"
    XDG_CACHE_HOME="$(mktemp -d)"
    export XDG_CACHE_HOME
    trap 'rm -rf "$XDG_CACHE_HOME"' EXIT
    ${ginx}/bin/ginx --source ${cfg.repositoryUrl} -b ${cfg.repositoryBranch} --now -- ${pkgs.colmena}/bin/colmena apply-local --sudo
  '';
  # Run by ginx in its checkout of the repo when a new revision lands. After
  # the per-host delay, the evaluation + switch runs in a transient unit (own
  # cgroup): throttled before it can push etcd/kubelet out of memory, low
  # CPU/IO priority (MemoryMax is a backstop well above a normal evaluation),
  # and a switch that restarts ginx.service can no longer kill itself.
  # Each run gets an empty Nix cache (RuntimeDirectory, removed afterwards):
  # pinned sources used only during evaluation (nixbook, nixpkgs-k8s-*) are
  # not GC roots, and after the nightly GC, Lix's fetcher cache still pointed
  # at the deleted path ("path '...-source' is not valid", every evaluation
  # failed on kazuma on 2026-10-03). With no cache it just fetches them again.
  # min-free = 0 turns Nix's automatic GC off for the run: with less than
  # 10 GiB free (base.nix) it started during the evaluation and deleted those
  # same sources, so darkness and megumin could not update on 2026-12-27.
  applyScript = pkgs.writeShellScript "ginx-apply" ''
    set -euo pipefail
    sleep ${toString cfg.applyDelay}
    exec ${config.systemd.package}/bin/systemd-run --wait --collect --pipe --quiet \
      --unit=ginx-apply --working-directory="$PWD" \
      --setenv=PATH="$PATH" --setenv=HOME=/root \
      -p RuntimeDirectory=ginx-apply --setenv=XDG_CACHE_HOME=/run/ginx-apply \
      --setenv=NIX_CONFIG="min-free = 0" \
      -p MemoryHigh=2G -p MemoryMax=4G -p CPUWeight=20 -p IOWeight=20 \
      -- colmena apply-local
  '';
in
{
  options.customNixOSModules.ginx = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Ginx is a cli tool that watch a remote repository and run an arbitrary command on changes/updates.
      '';
    };
    repositoryUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/didactiklabs/nixOS-server";
      description = "The repository ginx watches and applies.";
    };
    repositoryBranch = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "The branch of the repository to follow.";
    };
    applyDelay = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = ''
        Seconds to wait after a new revision is detected before evaluating and
        applying it. Give hosts of the same cluster different values so they
        never evaluate/switch at the same time (an evaluation needs a few GB of
        RAM; three control planes doing it at once starved etcd on 2026-10-02).
      '';
    };
  };
  config = {
    # Also on hosts that don't follow the repository on their own (isaac).
    environment.systemPackages = [
      osupdate
    ]
    ++ lib.optionals cfg.enable [
      pkgs.colmena
      ginx
    ];

    systemd = lib.mkIf cfg.enable {
      services = {
        # Builds/substitutions of a deploy run in nix-daemon: same treatment.
        nix-daemon.serviceConfig = {
          MemoryHigh = "2G";
          MemoryMax = "4G";
          CPUWeight = 20;
          IOWeight = 20;
        };
        ginx = {
          enable = true;
          path = [
            pkgs.colmena
          ];
          wantedBy = [ "multi-user.target" ];
          # A switch must never restart the service it runs from. Applies now
          # run in their own unit (applyScript), so this only matters for the
          # deploy that changes this unit: changes here take effect at the next
          # ginx restart (or reboot).
          restartIfChanged = false;
          stopIfChanged = false;
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          # Never give up restarting it: a host with a dead ginx stops updating.
          startLimitIntervalSec = 0;
          serviceConfig = {
            # ginx retries failed applies and network errors itself. The state
            # file keeps the last revision applied successfully, so one that
            # failed or landed while the host was down is applied at the next
            # start. Without it a restart took the newest revision as applied.
            ExecStart = "${ginx}/bin/ginx --source ${cfg.repositoryUrl} -b ${cfg.repositoryBranch} -n 60 --state-file /var/lib/ginx/applied -- ${applyScript}";
            StateDirectory = "ginx";
            Restart = "always";
            RestartSec = 30;
          };
        };
      };
    };
  };
}
