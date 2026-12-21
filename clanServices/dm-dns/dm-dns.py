"""Publish and validate the clan DNS records distributed via data-mesher.

unbound loads the generated zone as configuration, so every record that
arrives through data-mesher is parsed and rebuilt here, never copied.
"""

import argparse
import base64
import ipaddress
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

LABEL = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
CNAME_LINE = re.compile(r'^local-data:\s*"(\S+)\s+CNAME\s+(\S+)"$')
ADDRESS_LINE = re.compile(r'^local-data:\s*"(\S+)\s+(A|AAAA)\s+(\S+)"$')


def address_record(value: str) -> tuple[str, str] | None:
    """Return (record type, canonical address), or None if not an IP."""
    try:
        ip = ipaddress.ip_address(value.strip())
    except ValueError:
        return None
    # unbound rejects zone ids (fe80::1%eth0) and stops loading the zone.
    if getattr(ip, "scope_id", None):
        return None
    return ("A" if isinstance(ip, ipaddress.IPv4Address) else "AAAA", str(ip))


def in_domain(name: str, domain: str) -> bool:
    """True for a lowercase FQDN with a trailing dot below `domain`."""
    name = name.lower()
    suffix = f".{domain}."
    if not name.endswith(suffix):
        return False
    labels = name[: -len(suffix)].split(".")
    return all(LABEL.match(label) for label in labels)


def key_id(pem: str) -> str:
    """Signed-namespace path component (data-mesher ADR 0008).

    The unpadded base64url encoding of the raw 32 byte ed25519 key, which
    is the tail of the SPKI DER inside the PEM.
    """
    body = "".join(line for line in pem.splitlines() if "-----" not in line)
    raw = base64.b64decode(body)[-32:]
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def write_atomic(path: Path, content: str) -> None:
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    with os.fdopen(fd, "w") as f:
        f.write(content)
    Path(tmp).chmod(0o644)
    Path(tmp).replace(path)


def cmd_key_id(args: argparse.Namespace) -> None:
    print(key_id(Path(args.pem).read_text()))


def cmd_publish(args: argparse.Namespace) -> None:
    identities = json.loads(Path(args.identities).read_text())
    fqdn = f"{args.machine}.{args.domain}."
    records = set()
    for value in json.loads(Path(args.addresses).read_text()):
        record = address_record(value)
        if record is None:
            print(f"dm-dns: skipping non-IP address {value!r}", file=sys.stderr)
            continue
        records.add(f'local-data: "{fqdn} {record[0]} {record[1]}"')
    if not records:
        # Stay green so the timer does not spin, but publish nothing.
        print(f"dm-dns: no addresses to publish for {fqdn}", file=sys.stderr)
        return
    name = f"dns/{key_id(identities[args.machine])}"
    with tempfile.NamedTemporaryFile("w", suffix=".conf") as fragment:
        fragment.write("\n".join(sorted(records)) + "\n")
        fragment.flush()
        subprocess.run(
            [
                "data-mesher",
                "file",
                "update",
                fragment.name,
                "--url",
                "http://127.0.0.1:7331",
                "--network-id",
                args.network_id,
                "--key",
                args.key,
                "--cert",
                args.cert,
                "--name",
                name,
                "--expires-in",
                args.ttl,
            ],
            check=True,
        )
    print(f"dm-dns: published {fqdn} as {name}")


def cname_lines(text: str, domain: str, source: str) -> list[str]:
    out = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("local-zone:"):
            continue
        m = CNAME_LINE.match(line)
        if m and in_domain(m[1], domain) and in_domain(m[2], domain):
            out.append(f'local-data: "{m[1].lower()} CNAME {m[2].lower()}"')
        else:
            print(f"dm-dns: {source}: rejected {line!r}", file=sys.stderr)
    return out


def address_lines(text: str, fqdn: str, source: str) -> list[str]:
    """Accept only A/AAAA records for the machine that signed the file."""
    out = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = ADDRESS_LINE.match(line)
        record = address_record(m[3]) if m else None
        if m and m[1].lower() == fqdn and record and record[0] == m[2]:
            out.append(f'local-data: "{fqdn} {record[0]} {record[1]}"')
        else:
            print(f"dm-dns: {source}: rejected {line!r}", file=sys.stderr)
    return out


def cmd_sync(args: argparse.Namespace) -> None:
    identities = json.loads(Path(args.identities).read_text())
    machine_of = {key_id(pem): machine for machine, pem in identities.items()}
    files_dir = Path(args.files_dir)
    lines = []
    files = sorted(files_dir.iterdir()) if files_dir.is_dir() else []
    for path in files:
        if not path.is_file():
            continue
        text = path.read_text(errors="replace")
        if path.name == "cnames":
            lines += cname_lines(text, args.domain, path.name)
        elif path.name in machine_of:
            fqdn = f"{machine_of[path.name]}.{args.domain}."
            lines += address_lines(text, fqdn, path.name)
        else:
            print(f"dm-dns: ignoring {path.name}: unknown signer", file=sys.stderr)
    write_atomic(Path(args.out), "".join(f"{line}\n" for line in lines))


def main() -> None:
    parser = argparse.ArgumentParser(prog="dm-dns")
    sub = parser.add_subparsers(required=True)

    p = sub.add_parser("key-id", help="print the dns/ path of an identity")
    p.add_argument("pem")
    p.set_defaults(func=cmd_key_id)

    p = sub.add_parser("publish", help="publish this machine's addresses")
    p.add_argument("--machine", required=True)
    p.add_argument("--domain", required=True)
    p.add_argument("--identities", required=True)
    p.add_argument("--addresses", required=True)
    p.add_argument("--network-id", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--cert", required=True)
    p.add_argument("--ttl", required=True)
    p.set_defaults(func=cmd_publish)

    p = sub.add_parser("sync", help="build the unbound zone from received files")
    p.add_argument("--domain", required=True)
    p.add_argument("--identities", required=True)
    p.add_argument("--files-dir", required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_sync)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
