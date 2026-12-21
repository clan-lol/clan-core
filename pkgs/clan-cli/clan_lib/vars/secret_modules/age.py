import logging
import os
import shutil
from collections.abc import Iterable, Sequence
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory
from typing import override

from clan_lib.cmd import Log, RunOpts
from clan_lib.cmd import run as cmd_run
from clan_lib.dirs import runtime_deps_flake, user_config_dir
from clan_lib.errors import ClanCmdError, ClanError
from clan_lib.flake import Flake
from clan_lib.git import commit_files
from clan_lib.nix import current_system, nix_command, nix_shell
from clan_lib.nix_selectors import (
    secrets_age_plugins,
    vars_age_secret_location,
    vars_settings_age,
    vars_settings_recipients,
)
from clan_lib.ssh.host import Host
from clan_lib.ssh.upload import upload
from clan_lib.vars._types import (
    GeneratorId,
    GeneratorStore,
    PerExport,
    PerMachine,
    Shared,
    StoreBase,
    StoreRequest,
)

log = logging.getLogger(__name__)


class SecretStore(StoreBase):
    """Age-based secret store with target-side decryption.

    Secrets are encrypted to machine public keys. Each machine has its own
    age keypair. The machine's private key is encrypted to user keys, so
    rotating users only requires re-encrypting machine keys, not every secret.

    For shared vars, secrets are encrypted to all machines' public keys.

    The store lives in `<flake>/secrets` and is committed to the flake
    repository by default. Setting `vars.settings.age.externalStore = true`
    in the clan config keeps the store (and its git history, if the
    directory is a git repository) outside the flake, e.g. for public flake
    repositories; each admin then points CLAN_AGE_STORE_DIR at their local
    copy of the store.
    """

    @property
    def is_secret_store(self) -> bool:
        return True

    def __init__(self, flake: Flake) -> None:
        super().__init__(flake)
        self._age_plugins: list[str] | None = None
        self._secrets_dir: Path | None = None
        self._external: bool | None = None
        # Decrypting a machine key may prompt the user, so only do it once
        self._machine_keys: dict[str, bytes] = {}

    @property
    def store_name(self) -> str:
        return "age"

    def _load_age_plugins(self) -> list[str]:
        """Load age plugins from flake config, cached for the store lifetime."""
        if self._age_plugins is None:
            result = self.flake.select(secrets_age_plugins())
            plugins = result["secrets"]["age"]["plugins"]
            if plugins == {}:
                plugins = []
            if not isinstance(plugins, list):
                msg = (
                    f"Expected a list of age plugins but {type(plugins)!r} was provided"
                )
                raise ClanError(msg)
            self._age_plugins = plugins
        return self._age_plugins

    def _age_cmd(self, age_args: list[str]) -> list[str]:
        """Build an age command wrapped with nix-shell for plugins."""
        plugins = self._load_age_plugins()
        nixpkgs_plugins = [p for p in plugins if "#" not in p]
        flake_refs = [p for p in plugins if "#" in p]

        cmd = nix_shell(["age", *nixpkgs_plugins], ["age", *age_args])

        if flake_refs and not os.environ.get("IN_NIX_SANDBOX"):
            cmd = [
                *nix_command(["shell", "--inputs-from", str(runtime_deps_flake())]),
                *flake_refs,
                "-c",
                *cmd,
            ]
        return cmd

    # ── Path helpers ──────────────────────────────────────────────────────

    def _external_store(self) -> bool:
        """Whether this clan opts into an external store via
        `vars.settings.age.externalStore`.
        """
        if self._external is None:
            result = self.flake.select(vars_settings_age())
            age_settings = result.get("age", {})
            self._external = isinstance(age_settings, dict) and bool(
                age_settings.get("externalStore")
            )
        return self._external

    def secrets_dir(self) -> Path:
        if self._secrets_dir is None:
            env_dir = os.environ.get("CLAN_AGE_STORE_DIR")
            if not self._external_store():
                if env_dir:
                    msg = (
                        "CLAN_AGE_STORE_DIR is set, but this clan does not use "
                        "an external age store. Enable it explicitly:\n"
                        "  vars.settings.age.externalStore = true;\n"
                        "or unset CLAN_AGE_STORE_DIR."
                    )
                    raise ClanError(msg)
                self._secrets_dir = self.clan_dir / "secrets"
                return self._secrets_dir
            if not env_dir:
                msg = (
                    "vars.settings.age.externalStore is enabled, but "
                    "CLAN_AGE_STORE_DIR is not set. Point it at your local "
                    "copy of the age store, e.g.\n"
                    "  export CLAN_AGE_STORE_DIR=~/clan-secrets"
                )
                raise ClanError(msg)
            store_dir = Path(env_dir).expanduser().resolve()
            if store_dir.is_relative_to(self.flake.path.resolve()):
                msg = (
                    f"CLAN_AGE_STORE_DIR ({store_dir}) is inside the flake "
                    f"repository ({self.flake.path}). This would publish "
                    "secrets with the flake; point it at a directory "
                    "outside the repository."
                )
                raise ClanError(msg)
            in_repo_store = self.clan_dir / "secrets"
            if in_repo_store.is_dir() and any(in_repo_store.iterdir()):
                msg = (
                    f"vars.settings.age.externalStore is enabled, but "
                    f"{in_repo_store} is not empty. Move the existing store "
                    f"first:\n"
                    f"  mv {in_repo_store} {store_dir}\n"
                    "  git rm -r --cached secrets && git commit"
                )
                raise ClanError(msg)
            self._secrets_dir = store_dir
        return self._secrets_dir

    @property
    def _is_external(self) -> bool:
        return self._external_store()

    def _commit_store_files(self, paths: list[Path], message: str) -> None:
        """Commit store files to the flake repo or, for an external store, to
        the store's own git repo (no-op if it is not one).
        """
        repo = self.secrets_dir() if self._is_external else self.flake.path
        commit_files(paths, repo, message)

    def _changed_files(
        self,
        paths: list[Path],
        message: str,
        commit_paths: list[Path] | None = None,
    ) -> list[Path]:
        """Route store paths that callers would commit into the flake repo.

        Internal store: return them unchanged for the caller to commit.
        External store: commit into the external store instead and return [],
        so the flake repo never sees store paths. `commit_paths` narrows what
        gets committed (e.g. deleted files without their removed parent dirs,
        which git cannot stage).
        """
        if not self._is_external:
            return paths
        commit_files(
            commit_paths if commit_paths is not None else paths,
            self.secrets_dir(),
            message,
        )
        return []

    def machine_key_dir(self, machine: str) -> Path:
        """Directory storing a machine's age keypair."""
        return self.secrets_dir() / "age-keys" / "machines" / machine

    def machine_pubkey_file(self, machine: str) -> Path:
        return self.machine_key_dir(machine) / "pub"

    def machine_encrypted_key_file(self, machine: str) -> Path:
        """Machine private key, encrypted to user keys."""
        return self.machine_key_dir(machine) / "key.age"

    def secret_path(self, generator: GeneratorId, name: str) -> Path:
        """Get the path to an encrypted secret file."""
        rel_path = self.rel_dir(generator, name)
        return self.secrets_dir() / "clan-vars" / rel_path / f"{name}.age"

    # ── User identity (for decrypting machine keys) ───────────────────────

    def get_recipients(self, machine: str) -> list[str]:
        """Get age user recipients for a machine from flake-level Nix config.

        These are the user keys that encrypt/decrypt machine private keys.
        """
        recipients_result = self.flake.select(
            vars_settings_recipients(),
        )

        # The ?recipients MAYBE selector wraps the result: {"recipients": {...}}
        recipients_config = recipients_result.get("recipients", {})

        recipients: list[str] = []

        if isinstance(recipients_config, dict):
            host_recipients_dict = recipients_config.get("hosts", {})
            if (
                isinstance(host_recipients_dict, dict)
                and machine in host_recipients_dict
            ):
                host_recipients = host_recipients_dict[machine]
                if isinstance(host_recipients, list):
                    recipients.extend(host_recipients)

            # Fall back to default recipients if no host-specific ones are set
            if not recipients:
                default_recipients = recipients_config.get("default", [])
                if isinstance(default_recipients, list):
                    recipients.extend(default_recipients)

        if not recipients:
            msg = (
                f"No age recipients configured for machine '{machine}'. "
                f"Please set vars.settings.recipients.hosts.{machine} or "
                f"vars.settings.recipients.default in your clan.nix"
            )
            raise ClanError(msg)

        return recipients

    def _identity_search_paths(self) -> list[Path]:
        """Return well-known age identity file locations, checked in order."""
        return [
            Path("~/.config/age/identities").expanduser(),
            user_config_dir() / "sops" / "age" / "keys.txt",
            Path("~/.age/key.txt").expanduser(),
        ]

    def get_identity(self) -> tuple[str | None, list[Path]]:
        """Get age identities for decrypting machine keys.

        Resolution order:
        1. AGE_KEY env var (inline private key)
        2. AGE_KEYFILE env var (path to identity file)
        3. All existing well-known file locations (~/.config/age/identities, etc.)

        Returns a tuple of (key_content, key_file_paths).
        Either key_content is set (AGE_KEY) or key_file_paths is non-empty.
        """
        age_key = os.environ.get("AGE_KEY")
        age_keyfile = os.environ.get("AGE_KEYFILE")

        if age_key:
            return (age_key, [])
        if age_keyfile:
            key_path = Path(age_keyfile)
            if not key_path.exists():
                msg = f"AGE_KEYFILE points to non-existent file: {age_keyfile}"
                raise ClanError(msg)
            return (None, [key_path])

        # Collect all existing well-known identity files
        candidates = self._identity_search_paths()
        found: list[Path] = []
        for candidate in candidates:
            if candidate.exists():
                log.debug("Found age identity at %s", candidate)
                found.append(candidate)

        if not found:
            search_paths = ", ".join(str(p) for p in candidates)
            msg = (
                "No age identity found. Set one of:\n"
                "  - AGE_KEY env var (inline private key)\n"
                "  - AGE_KEYFILE env var (path to identity file)\n"
                f"  - Or place an identity file at: {search_paths}"
            )
            raise ClanError(msg)

        return (None, found)

    # ── Machine key management ────────────────────────────────────────────

    def ensure_machine_key(self, machine: str) -> None:
        """Generate machine age keypair if it doesn't exist.

        The public key is stored in plaintext.
        The private key is encrypted to the user recipients for this machine.
        """
        if self.machine_pubkey_file(machine).exists():
            return

        key_dir = self.machine_key_dir(machine)
        key_dir.mkdir(parents=True, exist_ok=True)

        # Generate keypair
        try:
            result = cmd_run(
                nix_shell(["age"], ["age-keygen"]),
                RunOpts(log=Log.NONE),
            )
        except ClanCmdError as e:
            msg = f"Failed to generate age keypair: {e.cmd.stderr}"
            raise ClanError(msg) from e

        # Parse output: age-keygen writes the private key to stdout,
        # with a comment line containing the public key
        private_key = result.stdout.encode()
        public_key = ""
        for line in result.stdout.splitlines():
            if line.startswith("# public key:"):
                public_key = line.split(":", 1)[1].strip()
                break

        if not public_key:
            msg = "Failed to parse public key from age-keygen output"
            raise ClanError(msg)

        # Store public key in plaintext
        pubkey_file = self.machine_pubkey_file(machine)
        pubkey_file.write_text(public_key)

        # Encrypt private key to user recipients
        encrypted_key_file = self.machine_encrypted_key_file(machine)
        recipients = self.get_recipients(machine)
        self._run_age_encrypt(
            private_key,
            recipients,
            encrypted_key_file,
        )
        self._write_recipients(encrypted_key_file, recipients)
        self._machine_keys[machine] = private_key

        # Commit machine key files
        self._commit_store_files(
            [
                pubkey_file,
                encrypted_key_file,
                self._recipients_file(encrypted_key_file),
            ],
            f"Add age machine key for '{machine}'",
        )

    def get_machine_pubkey(self, machine: str) -> str:
        """Read a machine's public key."""
        pubkey_file = self.machine_pubkey_file(machine)
        if not pubkey_file.exists():
            msg = (
                f"No machine key found for '{machine}'. "
                f"Run 'clan vars generate' to create one."
            )
            raise ClanError(msg)
        return pubkey_file.read_text().strip()

    def decrypt_machine_key(self, machine: str) -> bytes:
        """Decrypt a machine's private key using the user identity."""
        if machine in self._machine_keys:
            return self._machine_keys[machine]
        encrypted_key_file = self.machine_encrypted_key_file(machine)
        if not encrypted_key_file.exists():
            msg = f"No encrypted machine key found for '{machine}'."
            raise ClanError(msg)
        try:
            private_key = self._run_age_decrypt(encrypted_key_file)
        except ClanError as e:
            msg = (
                f"Cannot decrypt machine key for '{machine}'. "
                f"Your age identity is not among the recipients of "
                f"'{encrypted_key_file}'. "
                f"A user whose key is listed in the recipients must run "
                f"'clan vars fix {machine}' to re-encrypt the machine key "
                f"for the current set of recipients."
            )
            raise ClanError(msg) from e
        self._machine_keys[machine] = private_key
        return private_key

    def rekey_machine_key(self, machine: str) -> Path:
        """Re-encrypt machine private key to current user recipients.

        Used when user keys change. Returns the path to the re-encrypted key file.
        """
        # Decrypt with current user identity
        private_key = self.decrypt_machine_key(machine)

        # Re-encrypt to current user recipients
        recipients = self.get_recipients(machine)
        encrypted_key_file = self.machine_encrypted_key_file(machine)
        self._run_age_encrypt(private_key, recipients, encrypted_key_file)
        self._write_recipients(encrypted_key_file, recipients)

        log.info(f"Re-encrypted machine key for '{machine}'")
        return encrypted_key_file

    # ── Age encrypt/decrypt primitives ────────────────────────────────────

    @staticmethod
    def _recipients_file(age_file: Path) -> Path:
        """Return the path to the sidecar recipients file for an age file."""
        return age_file.with_suffix(".age.recipients")

    @staticmethod
    def _read_recipients(age_file: Path) -> list[str]:
        """Read the sorted recipient list from a sidecar file, or empty if missing."""
        recipients_file = SecretStore._recipients_file(age_file)
        if not recipients_file.exists():
            return []
        return sorted(recipients_file.read_text().strip().splitlines())

    @staticmethod
    def _write_recipients(age_file: Path, recipients: list[str]) -> Path:
        """Write sorted recipients to sidecar file. Returns the sidecar path."""
        recipients_file = SecretStore._recipients_file(age_file)
        recipients_file.write_text("\n".join(sorted(recipients)) + "\n")
        return recipients_file

    def _run_age_encrypt(
        self,
        value: bytes,
        recipients: list[str],
        output_file: Path,
    ) -> None:
        """Encrypt data with age to the specified recipients."""
        age_args = ["--armor"]
        for recipient in recipients:
            age_args.extend(["-r", recipient])
        age_args.extend(["-o", str(output_file)])

        try:
            cmd_run(
                self._age_cmd(age_args),
                RunOpts(input=value, log=Log.NONE, sensitive_input=True),
            )
        except ClanCmdError as e:
            msg = f"Failed to encrypt secret: {e.cmd.stderr}"
            raise ClanError(msg) from e

    def _run_age_decrypt(self, encrypted_file: Path) -> bytes:
        """Decrypt an age-encrypted file using identity from environment."""
        key_content, key_files = self.get_identity()

        # Age plugins like age-plugin-1p tie their authorization to the terminal
        try:
            if key_content:
                result = cmd_run(
                    self._age_cmd(["--decrypt", "-i", "-", str(encrypted_file)]),
                    RunOpts(
                        input=key_content.encode(),
                        log=Log.NONE,
                        sensitive_input=True,
                        needs_user_terminal=True,
                    ),
                )
            else:
                age_args = ["--decrypt"]
                for key_file in key_files:
                    age_args += ["-i", str(key_file)]
                age_args.append(str(encrypted_file))
                result = cmd_run(
                    self._age_cmd(age_args),
                    RunOpts(log=Log.NONE, needs_user_terminal=True),
                )
        except ClanCmdError as e:
            msg = f"Failed to decrypt {encrypted_file}: {e.cmd.stderr}"
            raise ClanError(msg) from e

        return result.stdout_raw

    def _run_age_decrypt_with_key(self, encrypted_file: Path, key_data: bytes) -> bytes:
        """Decrypt an age-encrypted file using a specific key (e.g. machine key)."""
        with NamedTemporaryFile(prefix="age-key-", suffix=".txt", delete=True) as tmp:
            tmp.write(key_data)
            tmp.flush()
            try:
                result = cmd_run(
                    self._age_cmd(["--decrypt", "-i", tmp.name, str(encrypted_file)]),
                    RunOpts(log=Log.NONE),
                )
            except ClanCmdError as e:
                msg = f"Failed to decrypt {encrypted_file}: {e.cmd.stderr}"
                raise ClanError(msg) from e
        return result.stdout_raw

    # ── StoreBase implementation ──────────────────────────────────────────

    def _set(
        self, generator: GeneratorId, name: str, value: bytes, policy: StoreRequest
    ) -> list[Path]:
        """Encrypt and store a secret to the appropriate machine key(s)."""
        recipients: list[str] = []

        if policy.deploy:
            for m in policy.deploy:
                self.ensure_machine_key(m)
            recipients = [self.get_machine_pubkey(m) for m in policy.deploy]
        elif policy.machines:
            for machine in policy.machines:
                recipients += self.get_recipients(machine)
            # Multiple machines may resolve to the same admin keys
            recipients = sorted(set(recipients))
        else:
            # No machines at all:
            # try vars.settings.recipients.default
            recipients_result = self.flake.select(vars_settings_recipients())
            recipients_config = recipients_result.get("recipients", {})
            default = recipients_config.get("default", [])
            if not default:
                msg = (
                    f"Cannot encrypt '{name}': no deploy targets, no admin keys, "
                    f"and no default recipients configured. "
                    f"Set vars.settings.recipients.default in your clan.nix"
                )
                raise ClanError(msg)
            recipients = default

        secret_file = self.secret_path(generator, name)
        secret_file.parent.mkdir(parents=True, exist_ok=True)

        self._run_age_encrypt(value, recipients, secret_file)

        # Write sidecar recipients file for secrets whose recipients can change:
        # - Shared secrets (machine list can change)
        # - Non-deployed secrets (encrypted to user/admin recipients that can change)
        # Otherwise remove a sidecar left over from before (e.g. the var was
        # deploy = false), as get() would trust its stale recipients.
        changed = [secret_file]
        recipients_file = self._recipients_file(secret_file)
        if isinstance(generator.placement, Shared) or not policy.deploy:
            changed.append(self._write_recipients(secret_file, recipients))
        elif recipients_file.exists():
            recipients_file.unlink()
            changed.append(recipients_file)
        return self._changed_files(changed, f"vars: update {generator.name}/{name}")

    def get(
        self,
        generator: GeneratorId,
        name: str,
    ) -> bytes:
        """Decrypt and return a secret.

        Secrets are encrypted either to machine keys (deploy=true), decrypted
        via user identity → machine key → secret, or to user/admin recipients
        (deploy=false), decrypted directly with the user identity. Decrypting a
        machine key may prompt the user, so the sidecar recipients decide which
        machine keys are tried first; the others are only a fallback for a
        missing or stale sidecar.
        """
        secret_file = self.secret_path(generator, name)

        if self._secret_cache is not None and secret_file in self._secret_cache:
            return self._secret_cache[secret_file]

        if not secret_file.exists():
            msg = f"Secret file not found: {secret_file}"
            raise ClanError(msg)

        match generator.placement:
            case PerMachine(machine=machine):
                candidates = [machine]
            case Shared():
                # The secret may not be encrypted to all machines yet (e.g.
                # before fix() re-encrypts it). Try machine keys that are
                # already decrypted first.
                machines_dir = self.secrets_dir() / "age-keys" / "machines"
                candidates = (
                    sorted(
                        (d.name for d in machines_dir.iterdir() if d.is_dir()),
                        key=lambda m: (m not in self._machine_keys, m),
                    )
                    if machines_dir.exists()
                    else []
                )
            case PerExport(_):
                msg = "PerExport vars are not implemented yet"
                raise ClanError(msg)

        # Only try the machine keys the sidecar lists, and the rest if the
        # sidecar is missing or stale.
        recipients = set(self._read_recipients(secret_file))
        listed = [m for m in candidates if self._may_be_recipient(m, recipients)]
        unlisted = [m for m in candidates if m not in listed]

        value = self._decrypt_with_machine_keys(secret_file, listed)
        if value is None:
            try:
                value = self._run_age_decrypt(secret_file)
            except ClanError as e:
                value = self._decrypt_with_machine_keys(secret_file, unlisted)
                if value is None:
                    msg = f"Cannot decrypt secret {generator.name}/{name}: neither machine key nor user identity could decrypt it"
                    raise ClanError(msg) from e

        if self._secret_cache is not None:
            self._secret_cache[secret_file] = value

        return value

    def _may_be_recipient(self, machine: str, recipients: set[str]) -> bool:
        """Whether the machine's key is in recipients, or no sidecar was found."""
        if not recipients:
            return True
        pubkey_file = self.machine_pubkey_file(machine)
        return pubkey_file.exists() and pubkey_file.read_text().strip() in recipients

    def _decrypt_with_machine_keys(
        self, secret_file: Path, machines: list[str]
    ) -> bytes | None:
        for machine in machines:
            try:
                machine_key = self.decrypt_machine_key(machine)
                return self._run_age_decrypt_with_key(secret_file, machine_key)
            except ClanError:
                continue
        return None

    def exists(self, generator: GeneratorId, name: str) -> bool:
        """Check if a secret exists."""
        return self.secret_path(generator, name).exists()

    def delete(self, generator: GeneratorId, name: str) -> Iterable[Path]:
        """Delete a secret."""
        secret_file = self.secret_path(generator, name)
        deleted_secrets = [
            f for f in (secret_file, self._recipients_file(secret_file)) if f.exists()
        ]
        deleted_files = list(deleted_secrets)
        for f in deleted_secrets:
            f.unlink()
        if deleted_secrets:
            # Clean up empty parent directories
            parent = secret_file.parent
            while parent != self.secrets_dir() and parent.exists():
                if not any(parent.iterdir()):
                    parent.rmdir()
                    deleted_files.append(parent)
                    parent = parent.parent
                else:
                    break
        return self._changed_files(
            deleted_files,
            f"vars: delete {generator.name}/{name}",
            commit_paths=deleted_secrets,
        )

    def delete_store(self, machine: str) -> Iterable[Path]:
        """Delete all secrets and machine key for a machine."""
        deleted_files: list[Path] = []
        deleted_secrets: list[Path] = []

        # Delete secrets
        machine_dir = self.secrets_dir() / "clan-vars" / "per-machine" / machine
        if machine_dir.exists():
            machine_files = [f for f in machine_dir.rglob("*") if f.is_file()]
            deleted_files.extend(machine_files)
            deleted_secrets.extend(machine_files)
            shutil.rmtree(machine_dir)
            deleted_files.append(machine_dir)

        # Delete machine key
        key_dir = self.machine_key_dir(machine)
        self._machine_keys.pop(machine, None)
        if key_dir.exists():
            key_files = [f for f in key_dir.rglob("*") if f.is_file()]
            deleted_files.extend(key_files)
            deleted_secrets.extend(key_files)
            shutil.rmtree(key_dir)
            deleted_files.append(key_dir)

        return self._changed_files(
            deleted_files,
            f"vars: delete secrets for machine '{machine}'",
            commit_paths=deleted_secrets,
        )

    # ── Upload / deployment ───────────────────────────────────────────────
    #
    # Encrypted .age files are included in the nix store as part of the
    # system closure (referenced directly from the flake directory).
    # Only the machine private key needs to be uploaded out-of-band,
    # since it must not be in the world-readable nix store.
    # With an external store (vars.settings.age.externalStore) the encrypted
    # files are not in the flake, so they are uploaded out-of-band as well.

    @override
    def populate_dir(
        self,
        generators: Sequence[GeneratorStore],
        machine: str,
        output_dir: Path,
        phases: list[str],
    ) -> None:
        """Prepare the machine private key and activation secrets for deployment.

        The decrypted machine private key is uploaded for on-target decryption
        of users/services secrets. Activation secrets are decrypted here and
        uploaded as plaintext (same approach as sops backend).
        """
        self.ensure_machine_key(machine)

        # Write decrypted machine private key
        machine_key = self.decrypt_machine_key(machine)
        key_file = output_dir / "key.txt"
        key_file.touch(mode=0o600)
        key_file.write_bytes(machine_key)

        # Decrypt and upload activation and partitioning secrets as plaintext.
        # Activation secrets go under activation/{gen}/{file}.
        # Partitioning secrets go directly under {gen}/{file} (no phase prefix),
        # matching the sops backend layout expected by the install code.
        plaintext_phases = []
        if "activation" in phases:
            plaintext_phases.append("activation")
        if "partitioning" in phases:
            plaintext_phases.append("partitioning")

        for phase in plaintext_phases:
            for generator in generators:
                for file in generator.files:
                    if file.needed_for == phase and file.secret and file.deploy:
                        secret_file = self.secret_path(generator.key, file.name)
                        if not secret_file.exists():
                            continue
                        plaintext = self._run_age_decrypt_with_key(
                            secret_file, machine_key
                        )
                        if phase == "activation":
                            target_path = (
                                output_dir
                                / "activation"
                                / generator.key.rel_dir()
                                / file.name
                            )
                        else:
                            target_path = (
                                output_dir / generator.key.rel_dir() / file.name
                            )
                        target_path.parent.mkdir(parents=True, exist_ok=True)
                        target_path.touch(mode=0o600)
                        target_path.write_bytes(plaintext)
                        target_path.chmod(file.mode)

        # For an external store (vars.settings.age.externalStore) the encrypted
        # secrets are not part of the flake and thus not in the system closure.
        # Upload them next to the machine key; the module decrypts them from
        # `<secretLocation>/vars/...` at activation. The layout must match
        # age-runtime-path.nix (pinned by the age-paths eval test).
        if self._is_external:
            for generator in generators:
                for file in generator.files:
                    if (
                        file.needed_for in ("services", "users")
                        and file.needed_for in phases
                        and file.secret
                        and file.deploy
                    ):
                        secret_file = self.secret_path(generator.key, file.name)
                        if not secret_file.exists():
                            continue
                        target_path = (
                            output_dir
                            / "vars"
                            / self.rel_dir(generator.key, file.name)
                            / f"{file.name}.age"
                        )
                        target_path.parent.mkdir(parents=True, exist_ok=True)
                        target_path.write_bytes(secret_file.read_bytes())

    @override
    def get_upload_directory(self, machine: str) -> str:
        """Get the target directory for machine key upload."""
        return self.flake.select(vars_age_secret_location(current_system(), [machine]))[
            machine
        ]["age"]["secretLocation"]

    @override
    def upload(
        self,
        generators: Sequence[GeneratorStore],
        machine: str,
        host: Host,
        phases: list[str],
    ) -> None:
        """Upload the populate_dir payload to secretLocation on the target.

        Internal store: the machine key and plaintext activation secrets;
        encrypted secrets are part of the system closure. External store:
        additionally the encrypted secrets themselves.
        """
        with TemporaryDirectory(prefix="age-upload-") as _tempdir:
            upload_dir = Path(_tempdir).resolve()
            self.populate_dir(generators, machine, upload_dir, phases)
            upload(host, upload_dir, Path(self.get_upload_directory(machine)))

    # ── Health check and fix ──────────────────────────────────────────────

    @override
    def health_check(
        self,
        machine: str,
        generators: Sequence[GeneratorStore],
        file_name: str | None = None,
    ) -> str | None:
        """Check if secrets are properly configured for the age backend.

        Checks:
        - User recipients are configured
        - User identity is available
        - Machine key exists
        - For shared secrets: all machines' pubkeys are recipients
        """
        # Check if recipients are configured
        try:
            self.get_recipients(machine)
        except ClanError as e:
            return str(e)

        # Check if identity is available
        try:
            self.get_identity()
        except ClanError as e:
            return str(e)

        # Machine key is auto-created by ensure_machine_key() during generation,
        # so a missing key is not a health check failure — it just means
        # generation hasn't run yet.
        return None

    @override
    def fix(
        self,
        machine: str,
        generators: Sequence[GeneratorStore],
        file_name: str | None = None,
    ) -> None:
        """Fix secrets by re-encrypting as needed.

        - Re-encrypts machine private key to current user recipients
        - Re-encrypts shared secrets to all current machines' pubkeys
        - Re-encrypts non-deployed secrets (per-machine or shared) to current
          user/admin recipients
        - Deployed per-machine secrets are never re-encrypted (machine key
          doesn't change)
        """
        # Re-key the machine key if user recipients changed
        if self.machine_pubkey_file(machine).exists():
            encrypted_key_file = self.machine_encrypted_key_file(machine)
            wanted = sorted(self.get_recipients(machine))
            current = self._read_recipients(encrypted_key_file)
            if current != wanted:
                self.rekey_machine_key(machine)
                self._commit_store_files(
                    [encrypted_key_file, self._recipients_file(encrypted_key_file)],
                    f"Re-encrypt machine key for '{machine}'",
                )

        for generator in generators:
            is_shared = isinstance(generator.key.placement, Shared)
            for file in generator.files:
                if file_name and file.name != file_name:
                    continue
                if not file.secret:
                    continue
                if not self.exists(generator.key, file.name):
                    continue

                # Deployed per-machine secrets don't need re-encryption:
                # they're encrypted to the machine pubkey which is stable.
                if not is_shared and file.deploy:
                    continue

                secret_file = self.secret_path(generator.key, file.name)
                if file.deploy:
                    # Shared + deployed: encrypt to all machines' pubkeys
                    recipients = [
                        self.get_machine_pubkey(m) for m in generator.machines
                    ]
                else:
                    # Not deployed (shared or per-machine): encrypt to
                    # user/admin recipients only.
                    if is_shared:
                        machine_for_recipients = generator.machines[0]
                    elif isinstance(generator.key.placement, PerMachine):
                        machine_for_recipients = generator.key.placement.machine
                    else:
                        continue
                    recipients = self.get_recipients(machine_for_recipients)

                current = self._read_recipients(secret_file)
                if current == sorted(recipients):
                    continue

                value = self.get(generator.key, file.name)
                self._run_age_encrypt(value, recipients, secret_file)
                self._write_recipients(secret_file, recipients)
                log.info(
                    f"Re-encrypted secret {generator.name}/{file.name} "
                    f"for {len(recipients)} recipients"
                )
                self._commit_store_files(
                    [secret_file, self._recipients_file(secret_file)],
                    f"Re-encrypt secret {generator.name}/{file.name} for {len(recipients)} recipients",
                )
