{
  name = "disk-template-rollback";

  nodes.machine =
    { pkgs, ... }:
    let
      template = import ../../templates/disk/btrfs-single-disk-subvolumes-impermanance-rollback {
        config.disko.devices.disk.main.content.partitions.root.device = "/dev/vdb";
      };
    in
    {
      virtualisation.emptyDiskImages = [ 512 ];
      environment.systemPackages = [ pkgs.btrfs-progs ];

      # Runs the script from the template after boot, so that one machine can cover every case.
      systemd.services.rollback = {
        inherit (template.boot.initrd.systemd.services.rollback) script;
        serviceConfig.Type = "oneshot";
        path = [
          pkgs.btrfs-progs
          pkgs.util-linux
        ];
      };
    };

  testScript = ''
    def prepare(*commands):
        machine.execute("umount /mnt")
        machine.succeed(
            "mkfs.btrfs --force /dev/vdb",
            "mkdir --parents /mnt",
            "mount /dev/vdb /mnt",
            "btrfs subvolume create /mnt/@root",
            "btrfs subvolume create /mnt/@home",
            "mkdir /mnt/root.old.d",
            "touch /mnt/@root/previous /mnt/@home/keep",
            *commands,
        )

    def rollback():
        machine.succeed("umount /mnt", "systemctl start rollback", "mount /dev/vdb /mnt")
        machine.succeed("test -e /mnt/@home/keep", "test -d /mnt/@root")
        machine.fail("test -e /mnt/@root/previous")

    machine.wait_for_unit("multi-user.target")

    with subtest("the previous root is archived"):
        prepare()
        rollback()
        machine.succeed("test -e /mnt/root.old.d/*/previous")

    with subtest("roots older than 30 days are deleted"):
        prepare(
            "btrfs subvolume create /mnt/root.old.d/old",
            "btrfs subvolume create /mnt/root.old.d/old/nested",
            "touch --date '40 days ago' /mnt/root.old.d/old",
        )
        rollback()
        machine.fail("test -e /mnt/root.old.d/old")

    with subtest("nothing else is deleted when the previous boot was interrupted"):
        prepare(
            "btrfs subvolume delete /mnt/@root",
            "touch --date '40 days ago' /mnt/root.old.d",
        )
        rollback()

    with subtest("nothing else is deleted when root.old.d contains a plain directory"):
        prepare(
            "mkdir /mnt/root.old.d/plain",
            "touch --date '40 days ago' /mnt/root.old.d/plain",
        )
        rollback()
        machine.succeed("test -e /mnt/root.old.d/plain")

    with subtest("nothing else is deleted when root.old.d contains a symlink to a subvolume"):
        prepare(
            "ln -s ../@home /mnt/root.old.d/link",
            "touch --no-dereference --date '40 days ago' /mnt/root.old.d/link",
        )
        rollback()
        machine.succeed("test -L /mnt/root.old.d/link")

    with subtest("the previous root is kept after an uptime of more than 30 days"):
        prepare("touch --date '40 days ago' /mnt/@root")
        rollback()
        machine.succeed("test -e /mnt/root.old.d/*/previous")
  '';
}
