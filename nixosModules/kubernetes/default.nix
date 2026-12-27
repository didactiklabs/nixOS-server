{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.customNixOSModules;
  k8sPackages = pkgs.getKubernetesPackages { inherit config; }; # Call the function from the overlay

  kubeadm-bin = k8sPackages.kubernetes_kubeadm;
  kubelet-bin = k8sPackages.kubernetes_kubelet;
  kubeadm-upgrade = pkgs.writeShellScriptBin "kubeadm-upgrade" ''
    set -euo pipefail
    if [ -f "/etc/kubernetes/admin.conf" ] && [ "$(${pkgs.kubectl}/bin/kubectl --kubeconfig=/etc/kubernetes/admin.conf get nodes | grep control-plane)" ]; then
      KUBE_APISERVER_VERSION=$(${pkgs.kubectl}/bin/kubectl --kubeconfig=/etc/kubernetes/admin.conf version -o json | ${pkgs.jq}/bin/jq -r '.serverVersion.gitVersion')
      if [ "$KUBE_APISERVER_VERSION" != "v${cfg.kubernetes.version.kubeadm}" ]; then
        ${kubeadm-bin}/bin/kubeadm upgrade apply v${cfg.kubernetes.version.kubeadm} -y
        echo upgrade control-plane done.
        exit 0
      fi
    elif [ -f "/etc/kubernetes/kubelet.conf" ] && [ "$(${pkgs.kubectl}/bin/kubectl --kubeconfig=/etc/kubernetes/kubelet.conf cluster-info | grep running)" ]; then
      KUBE_APISERVER_VERSION=$(${pkgs.kubectl}/bin/kubectl --kubeconfig=/etc/kubernetes/kubelet.conf version -o json | ${pkgs.jq}/bin/jq -r '.serverVersion.gitVersion')
      if [ "$KUBE_APISERVER_VERSION" != "v${cfg.kubernetes.version.kubeadm}" ]; then
        ${kubeadm-bin}/bin/kubeadm upgrade node
        echo upgrade worker done.
        exit 0
      fi
    fi
    echo no upgrade required.
  '';
in
{
  options.customNixOSModules.kubernetes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        whether to enable kubernetes binaries globally or not
      '';
    };
    version = {
      kubeadm = lib.mkOption {
        type = lib.types.str;
        default = "vx.x.x";
        description = ''
          kubeadm version
        '';
      };
      kubelet = lib.mkOption {
        type = lib.types.str;
        default = "vx.x.x";
        description = ''
          kubelet version
        '';
      };
    };
    reserved = {
      system = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {
          cpu = "250m";
          memory = "1Gi";
        };
        description = ''
          kubelet systemReserved: kept out of node allocatable for the OS
          (sshd, journald, ginx/nix-daemon deploys).
        '';
      };
      kube = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {
          cpu = "250m";
          memory = "512Mi";
        };
        description = "kubelet kubeReserved (kubelet, containerd).";
      };
      evictionHard = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        # Every signal is listed: a partial evictionHard sets the others to 0.
        default = {
          "memory.available" = "500Mi";
          "nodefs.available" = "10%";
          "nodefs.inodesFree" = "5%";
          "imagefs.available" = "15%";
          "imagefs.inodesFree" = "5%";
        };
        description = ''
          kubelet evictionHard: evict pods before the node thrashes (default
          memory threshold is only 100Mi).
        '';
      };
    };
  };
  config = lib.mkIf cfg.kubernetes.enable {
    boot.kernel.sysctl = {
      # values from kubernetes official image-builder
      "net.ipv4.tcp_syncookies" = false;
      "vm.swappiness" = 60;
      "net.bridge.bridge-nf-call-iptables" = 1;
      "net.bridge.bridge-nf-call-ip6tables" = 1;
      "net.ipv4.ip_forward" = 1;
      "net.ipv6.conf.all.forwarding" = 1;
      "net.ipv4.tcp_congestion_control" = "bbr";
      "kernel.panic" = 10;
      "fs.inotify.max_user_instances" = 8192;
      "fs.inotify.max_user_watches" = 524288;
    };
    system = {
      activationScripts = {
        # we need to prepare a cni dir where kubernetes CNI pods can drop their own binaries
        prepareCniDir.text = ''
          mkdir -p /opt/cni/bin
          for cnibin in ${pkgs.cni-plugins}/bin/*; do
            ln -sf ''${cnibin} /opt/cni/bin/$(basename ''${cnibin})
          done
        '';
        # CSI expects "some" binaries to be included in "real" FHS path
        copyCSIbins.text = ''
          mkdir -p /usr/bin
          cp ${pkgs.kubectl}/bin/kubectl /usr/bin/kubectl
          cp ${pkgs.util-linux}/bin/blkid /usr/bin/blkid
          cp ${pkgs.util-linux}/bin/blockdev /usr/bin/blockdev
          cp ${pkgs.coreutils}/bin/cat /usr/bin/cat
          cp ${pkgs.cryptsetup}/bin/cryptsetup /usr/bin/cryptsetup
          cp ${pkgs.coreutils}/bin/dd /usr/bin/dd
          cp ${pkgs.coreutils}/bin/df /usr/bin/df
          cp ${pkgs.procps}/bin/free /usr/bin/free
          cp ${pkgs.e2fsprogs}/bin/fsck.ext3 /usr/bin/fsck.ext3
          cp ${pkgs.e2fsprogs}/bin/fsck.ext4 /usr/bin/fsck.ext4
          cp ${pkgs.openiscsi}/bin/iscsiadm /usr/bin/iscsiadm
          cp ${pkgs.util-linux}/bin/losetup /usr/bin/losetup
          cp ${pkgs.coreutils}/bin/ls /usr/bin/ls
          cp ${pkgs.lsscsi}/bin/lsscsi /usr/bin/lsscsi
          cp ${pkgs.coreutils}/bin/mkdir /usr/bin/mkdir
          cp ${pkgs.e2fsprogs}/bin/mkfs.ext3 /usr/bin/mkfs.ext3
          cp ${pkgs.e2fsprogs}/bin/mkfs.ext4 /usr/bin/mkfs.ext4
          cp ${pkgs.util-linux}/bin/mount /usr/bin/mount
          cp ${pkgs.multipath-tools}/bin/multipath /usr/bin/multipath
          cp ${pkgs.multipath-tools}/bin/multipathd /usr/bin/multipathd
          cp ${pkgs.procps}/bin/pgrep /usr/bin/pgrep
          cp ${pkgs.e2fsprogs}/bin/resize2fs /usr/bin/resize2fs
          cp ${pkgs.util-linux}/bin/umount /usr/bin/umount
          cp ${pkgs.kmod}/bin/lsmod /usr/bin/lsmod
        '';
      };
    };
    environment = {
      systemPackages = [
        kubeadm-bin
        kubelet-bin
      ];
      etc = {
        # Node memory headroom: on 2026-10-02 a control plane with no
        # reservation thrashed instead of evicting, its etcd stalled and the
        # node went NotReady. Shrinks allocatable by ~1.75Gi on defaults.
        "kubernetes/kubelet/config.d/99-config.conf".text = builtins.toJSON {
          kind = "KubeletConfiguration";
          apiVersion = "kubelet.config.k8s.io/v1beta1";
          systemReserved = cfg.kubernetes.reserved.system;
          kubeReserved = cfg.kubernetes.reserved.kube;
          inherit (cfg.kubernetes.reserved) evictionHard;
          # Remove images no pod has used for a week instead of keeping every
          # old version until the disk is 85% full (bealv workers: ~33 GB).
          imageMaximumGCAge = "168h";
          # Start removing unused images at 70% (default 85%, the same point as
          # the imagefs eviction below): a week of upgrades left the mgmt hosts
          # at 75%, without room for a NixOS update (~3 GB) before eviction.
          imageGCHighThresholdPercent = 70;
          imageGCLowThresholdPercent = 60;
          # Pull images in parallel: with serialized pulls a fresh node waited
          # 5-10 min for its ~60 images although each took 2-30 s (bealv,
          # 2026-10-03). Overrides kubeadm's config.yaml on every node.
          serializeImagePulls = false;
          maxParallelImagePulls = 5;
          registryPullQPS = 10;
          registryBurst = 20;
        };
      };
    };
    # kubelet systemd unit is heavily inspired by official image-builder unit
    systemd = {
      services = {
        # Containers inherit containerd's limits, and the NixOS unit keeps the
        # default soft limit of 1024 open files: on RPCU a reconnect storm after
        # a node outage used them up and crash-looped every Ceph mon
        # (hephaestus, 2026-07-03). Upstream's unit ships "infinity".
        containerd.serviceConfig.LimitNOFILE = 1048576;
        cloud-final = {
          path = [
            "${kubeadm-bin}"
            "${kubelet-bin}"
            pkgs.cri-tools
            pkgs.ethtool
            pkgs.conntrack-tools
            pkgs.iptables
            pkgs.iproute2
            pkgs.socat
          ];
          after = [ "containerd.service" ];
          wants = [ "containerd.service" ];
        };
        kubeadm-upgrade = {
          enable = true;
          path = [
            "${kubeadm-bin}"
            "${kubelet-bin}"
            pkgs.jq
          ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.bash}/bin/bash -c '${kubeadm-upgrade}/bin/kubeadm-upgrade'";
            Restart = "on-failure";
          };
        };
        kubelet = {
          enable = true;
          description = "kubelet: The Kubernetes Node Agent";
          documentation = [ "https://kubernetes.io/docs/home/" ];
          path = [
            "/opt/cni/bin"
            pkgs.util-linux
            pkgs.file
            pkgs.iproute2
            pkgs.iptables
            pkgs.socat
            pkgs.ethtool
            pkgs.conntrack-tools
            pkgs.multipath-tools
            pkgs.openiscsi
            pkgs.lsscsi
          ];
          # apply reservation changes from config.d on switch
          restartTriggers = [
            config.environment.etc."kubernetes/kubelet/config.d/99-config.conf".source
          ];
          serviceConfig = {
            Restart = "always";
            RestartSec = 10;
            Environment = [
              ''KUBELET_KUBECONFIG_ARGS="--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf"''
              ''KUBELET_CONFIG_ARGS="--config=/var/lib/kubelet/config.yaml --config-dir=/etc/kubernetes/kubelet/config.d"''
            ];
            EnvironmentFile = [
              "-/var/lib/kubelet/kubeadm-flags.env"
              "-/etc/sysconfig/kubelet"
            ];
            ExecStart = [
              "${kubelet-bin}/bin/kubelet $KUBELET_KUBECONFIG_ARGS $KUBELET_CONFIG_ARGS $KUBELET_KUBEADM_ARGS $KUBELET_EXTRA_ARGS"
            ];
          };
          wantedBy = [ "multi-user.target" ];
        };
      };
      timers.kubeadm-upgrade-timer = {
        enable = true;
        description = "Timer to run myService every 5 minutes";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnUnitActiveSec = "5min";
          Persistent = true;
          Unit = "kubeadm-upgrade.service";
        };
      };

      # we need cacert to be a real file to be mounted in kube's pods using hostPath volumes
      tmpfiles.rules = [
        "d /etc/sysconfig 0755 root root -"
        "d /etc/kubernetes 0755 root root -"
        "d /etc/kubernetes/manifests 0755 root root -"
        "d /run/kubeadm 0755 root root -"
        "d /run/cluster-api 0755 root root -"
      ];
    };
    virtualisation.containerd = {
      enable = true;
      settings = {
        version = 2;
        plugins = {
          "io.containerd.grpc.v1.cri" = {
            cni.bin_dir = "/opt/cni/bin";
          };
          "io.containerd.grpc.v1.cri" = {
            device_ownership_from_security_context = true;
          };
          "io.containerd.grpc.v1.cri".containerd.runtimes.runc = {
            runtime_type = "io.containerd.runc.v2";
          };
          "io.containerd.grpc.v1.cri".containerd.runtimes.runc.options = {
            SystemdCgroup = true;
          };
          "io.containerd.cri.v1.images".registry = {
            config_path = "/etc/containerd/certs.d";
          };
          "io.containerd.grpc.v1.cri".registry = {
            config_path = "/etc/containerd/certs.d";
          };
        };
      };
    };
  };
}
