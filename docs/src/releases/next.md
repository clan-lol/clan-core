# Next (unreleased)

<!-- Release notes for the next, not-yet-scheduled stable release.
     Rename this file to the version (e.g. 26-11.md) once the release is cut. -->

## Breaking Changes

### `users`: `prompt` now defaults to `false`

The `users` service now generates a random password instead of prompting for
one. Already generated passwords are unaffected. Set
`roles.default.settings.prompt = true` to keep being prompted when adding new
machines.

### Removed `clan state` subcommand

The `clan state` subcommand has been removed. It only supported listing the
`clan.core.state` folders of a machine. The `clan.core.state` NixOS options
remain unchanged, as backups still rely on them.

### `clan machines generations` up-to-date check removed

`clan machines generations` no longer reports whether a machine is up to date.
That check was based on the telegraf metrics collection, which required the old
monitoring module that no longer exists. The remaining generations listing is
unaffected.

### Removed leftover VM modules

Following the earlier removal of the `vms` subcommand, the remaining dead VM
support code has been dropped, including the `waypipe` NixOS module and the
`system.clan.vm.create` output in `clanCore`.

### New clans use the age vars backend

The `default` clan template used by `clan init` is simpler and selects the
[age backend](/docs/guides/vars/age/age-backend) for secrets
(`vars.settings.secretStore = "age"`). `clan init` writes the public key of
your selected or newly generated age key into
`vars.settings.recipients.default`, instead of creating a sops user under
`sops/users/`. Templates that keep the sops backend (e.g. `minimal`) still get
a sops user. The template also enables the experimental `p2p-ssh-iroh`
service on all machines, so `clan ssh` and `clan machines update` reach
installed machines without configuring an IP address. The unused
`modules/gnome.nix` example was dropped from the template. Existing clans are
unaffected.

### `monitoring`: Alloy config split into multiple files

The generated Alloy config `/etc/alloy/config.alloy` has been split into
`metrics-collector.alloy`, `logs-collector.alloy`, and `writers.alloy`. Alloy
loads all `.alloy` files in `/etc/alloy` as one config, so a custom
`environment.etc."alloy/config.alloy"` no longer replaces the generated config.
It is loaded alongside the new files, and any component names it shares with
them conflict. To replace part of the generated config, override the
corresponding file instead.

### Removed `boot.initrd.systemd.enable` to match nixpkgs

NixOS 26.11 removed the scripted initrd, and the option
`boot.initrd.systemd.enable` no longer exists: setting it now fails evaluation.
Remove any usage of the option from your configuration. The installer ISO now
only supports the systemd initrd.

## Fixes

### Disk templates: rollback could delete `@home` and `@persist`

The rollback script in `btrfs-single-disk-subvolumes-impermanance-rollback`
deleted every subvolume on the disk when `root.old.d` itself, or a plain
directory in it, was older than 30 days. Machines that already use this
template have their own copy of the script, so apply the same change to
`machines/<name>/disko.nix`.

### yggdrasil: multicast peer discovery now actually on by default

The empty `multicastInterfaces` default silently disabled multicast peer
discovery. It is now enabled on all interfaces by default, with direct
local links preferred over overlay interfaces and static peers. Set
`settings.multicastInterfaces = [ ]` to opt out.

## Changes

### p2p-ssh-iroh is no longer experimental

The `p2p-ssh-iroh` service is now considered stable. Its experimental
warnings have been removed from the service and networking docs.

### `monitoring`: configurable Prometheus collectors

The monitoring client role has a new `settings.prometheus.collectors` option
that sets the collectors of the Alloy `prometheus.exporter.unix` component. It
defaults to the previously hardcoded `cpu`, `filesystem`, `meminfo`, and
`systemd` collectors.
