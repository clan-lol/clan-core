:::admonition[Experimental]{type=danger}
This service is experimental and will change in the future.

:::
---

This service provides distributed DNS zone propagation for clan networks. It
collects `endpoints` exports from all services, generates CNAME zone entries,
and distributes them via data-mesher. Each machine runs unbound to resolve
clan-internal hostnames.

In practice, this means a service which provides some endpoint (e.g. a web UI)
at `https://myservice.<clan domain>` is reachable from any machine in your clan
with this service enabled. This allows easily hosting clan-internal services.

Machine hostnames (`<machine>.<clan domain>`) resolve to the machine's mesh
addresses, so `clan ssh <machine>` and any other `<machine>.<domain>` consumer
works over the mesh without manual `/etc/hosts` maintenance.

It is recommended to combine this service with the [pki
service](/docs/services/official/pki), to
have your internal services be secured with SSL.

This service requires the following dependencies to work:

- [**data-mesher**](/docs/services/official/data-mesher): Must be configured and running on all machines
- **endpoints exports**: Other services must export [`endpoints.hosts`](/docs/reference/options/clan_service/#exports) for DNS
  entries to be generated
- **peer exports** (optional): Mesh services must export
  [`peer.hosts`](/docs/reference/options/clan_service/#exports) with their IP
  addresses for machine A/AAAA records to be published

## Usage

```nix
inventory.instances = {
  dm-dns = {
    module.name = "dm-dns";
    roles.default.tags = [ "all" ];
  };
};
```

## Architecture

Two artifacts reach every node, both through data-mesher's signed file
mechanism, and both land in `/var/lib/data-mesher/files/home/dns/`:

1. **CNAME zone (`dns/cnames`)** — one aggregated file, signed by the
   `dm-dns-signing-key` and pushed by a machine in the `push` role. It maps
   every `endpoints.hosts` entry to its machine hostname:

    ```text
    local-data: "myservice.<clan domain>. CNAME <machine>.<clan domain>."
    ```

    Endpoint names are plain strings in exports, so they can be assembled
    clan-wide at Nix eval time without reading any generated vars.

2. **Per-machine A/AAAA fragments (`dns/<public key>`)** — each machine
   publishes *its own* records under the signed `dns` namespace
   ([data-mesher ADR 0008](https://git.clan.lol/clan/data-mesher/src/branch/master/decisions/0008-signed-namespaces.md)),
   signed with the node identity key that data-mesher already issues:

    ```text
    local-data: "<machine>.<clan domain>. A <ipv4>"
    local-data: "<machine>.<clan domain>. AAAA <ipv6>"
    ```

    The `dm-dns-publish` service does this on boot and a timer refreshes the
    records every 6 hours with a 24 hour TTL, so a machine that goes offline
    stops resolving instead of leaving a stale address behind.

    Machine addresses come from `peer.hosts` of the mesh services on that
    machine (not from the `internet` service, which announces how to reach it
    from outside). Var references are read through the public value store, so a
    var that is not generated yet is skipped instead of breaking evaluation.
    Publishing per-machine fragments means one IP change never regenerates or
    re-pushes a clan-wide file, and needs no per-file key registration in
    data-mesher: any node with a network certificate may publish under `dns/`.

unbound never loads data-mesher's files directly. Any machine in the network
can publish under `dns/`, so `dm-dns-zone` rebuilds the zone from them in
`/var/lib/dm-dns/` whenever they change and then reloads unbound:

- from `dns/cnames`, only CNAME records inside the clan domain
- from `dns/<public key>`, only A/AAAA records with valid addresses for the
  machine whose identity key that is (looked up in the public
  `data-mesher-node-identity` vars)
- everything else is dropped and logged

Receivers learn which identity key belongs to which machine when they are
built. A machine that joins the clan, or whose `data-mesher-node-identity` vars
are regenerated (for example when its certificate expires), only resolves on
machines deployed after that; until then they drop its records as coming from
an unknown signer.

Each node runs unbound on port 5353, which answers the clan domain itself
(unknown names are NXDOMAIN). A systemd-resolved DNS delegate routes only the
clan domain to it; all other lookups use the regular uplink DNS servers.

## Signing and Pushing Zone Files

The service generates a signing key pair (`dm-dns-signing-key`) and a zone file
(`dm-dns`) via clan vars generators. To distribute the zone file via
data-mesher, you need a script that signs and pushes the zone file using the
private signing key.

Since the method for accessing the private signing key depends on your secrets
backend (e.g. `passage`, `sops`, `agenix`), the push script is **not** included
in this service. Instead, add your own script via `extraModules` in the
inventory:

```nix
inventory.instances.dm-dns = {
  module.name = "dm-dns";
  roles.default.tags = [ "all" ];
  roles.default.extraModules = [
    ({ config, pkgs, ... }: {
      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "dm-send-dns";
          runtimeInputs = [ config.services.data-mesher.package ];
          text = ''
            data-mesher file update \
              "${config.clan.core.vars.generators.dm-dns.files."zone.conf".path}" \
              --url http://localhost:7331 \
              --key "$(passage show clan-vars/shared/dm-dns-signing-key/signing.key)" \
              --name "dns/cnames"
          '';
        })
      ];
    })
  ];
};
```

The example above uses `passage` as the secrets backend. Replace the `passage
show ...` call with the appropriate command for your secrets backend.
