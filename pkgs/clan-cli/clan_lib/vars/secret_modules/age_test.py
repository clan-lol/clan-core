import json
from pathlib import Path

import pytest

from clan_lib.errors import ClanError
from clan_lib.vars._types import GeneratorId, PerMachine, Shared, StoreRequest

from . import age

USER = "ssh-ed25519 user"


def pubkey(machine: str) -> str:
    return f"age1{machine}"


# Instead of running age, "encrypted" files are JSON with their recipients.
def write_encrypted(path: Path, recipients: list[str], value: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"recipients": recipients, "value": value}))


def decrypt(path: Path, recipient: str) -> bytes:
    data = json.loads(path.read_text())
    if recipient not in data["recipients"]:
        msg = f"{recipient} cannot decrypt {path}"
        raise ClanError(msg)
    return data["value"].encode()


@pytest.fixture
def user_decrypts() -> list[str]:
    return []


@pytest.fixture
def store(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, user_decrypts: list[str]
) -> age.SecretStore:
    # Skip __init__, which evaluates the flake
    store = age.SecretStore.__new__(age.SecretStore)
    store._secret_cache = None
    store._age_plugins = []
    store._secrets_dir = tmp_path
    store._external = False
    store._machine_keys = {}
    for machine in ["gaia", "phi", "sigma"]:
        store.machine_key_dir(machine).mkdir(parents=True)
        store.machine_pubkey_file(machine).write_text(pubkey(machine))
        write_encrypted(store.machine_encrypted_key_file(machine), [USER], machine)

    def run_age_decrypt(path: Path) -> bytes:
        user_decrypts.append(str(path.relative_to(tmp_path)))
        return decrypt(path, USER)

    def run_age_decrypt_with_key(path: Path, machine_key: bytes) -> bytes:
        return decrypt(path, pubkey(machine_key.decode()))

    def run_age_encrypt(value: bytes, recipients: list[str], output_file: Path) -> None:
        write_encrypted(output_file, recipients, value.decode())

    monkeypatch.setattr(store, "_run_age_decrypt", run_age_decrypt)
    monkeypatch.setattr(store, "_run_age_decrypt_with_key", run_age_decrypt_with_key)
    monkeypatch.setattr(store, "_run_age_encrypt", run_age_encrypt)
    return store


def add_secret(
    store: age.SecretStore,
    generator: GeneratorId,
    recipients: list[str],
    sidecar: list[str] | None,
) -> None:
    secret_file = store.secret_path(generator, "value")
    write_encrypted(secret_file, recipients, "secret")
    if sidecar is not None:
        store._write_recipients(secret_file, sidecar)


def test_user_secret_skips_machine_key(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="password", placement=PerMachine("gaia"))
    add_secret(store, generator, [USER], sidecar=[USER])

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["clan-vars/per-machine/gaia/password/value/value.age"]


def test_machine_secret_uses_machine_key(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="hash", placement=PerMachine("gaia"))
    # _set() writes no sidecar for deployed per-machine secrets
    add_secret(store, generator, [pubkey("gaia")], sidecar=None)

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["age-keys/machines/gaia/key.age"]


def test_shared_secret_only_decrypts_listed_machine_keys(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="wifi", placement=Shared())
    add_secret(store, generator, [pubkey("sigma")], sidecar=[pubkey("sigma")])

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["age-keys/machines/sigma/key.age"]


def test_shared_user_secret_skips_machine_keys(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="ca", placement=Shared())
    add_secret(store, generator, [USER], sidecar=[USER])

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["clan-vars/shared/ca/value/value.age"]


def test_shared_secret_prefers_decrypted_machine_key(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    store.decrypt_machine_key("sigma")
    generator = GeneratorId(name="wifi", placement=Shared())
    recipients = [pubkey("gaia"), pubkey("sigma")]
    add_secret(store, generator, recipients, sidecar=recipients)

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["age-keys/machines/sigma/key.age"]


def test_without_sidecar_tries_machine_key_first(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="password", placement=PerMachine("gaia"))
    add_secret(store, generator, [USER], sidecar=None)

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == [
        "age-keys/machines/gaia/key.age",
        "clan-vars/per-machine/gaia/password/value/value.age",
    ]


def test_stale_sidecar_falls_back_to_unlisted_machine_key(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generator = GeneratorId(name="hash", placement=PerMachine("gaia"))
    add_secret(store, generator, [pubkey("gaia")], sidecar=[USER])

    assert store.get(generator, "value") == b"secret"
    assert user_decrypts == [
        "clan-vars/per-machine/gaia/hash/value/value.age",
        "age-keys/machines/gaia/key.age",
    ]


def test_undecryptable_secret_raises(store: age.SecretStore) -> None:
    generator = GeneratorId(name="other", placement=PerMachine("gaia"))
    add_secret(store, generator, ["age1other"], sidecar=["age1other"])

    with pytest.raises(ClanError, match="neither machine key nor user identity"):
        store.get(generator, "value")


def test_machine_key_is_decrypted_once(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    generators = [
        GeneratorId(name=name, placement=PerMachine("gaia"))
        for name in ["hash", "id_ed25519", "env"]
    ]
    for generator in generators:
        add_secret(store, generator, [pubkey("gaia")], sidecar=None)

    for generator in generators:
        assert store.get(generator, "value") == b"secret"
    assert user_decrypts == ["age-keys/machines/gaia/key.age"]


def test_failed_machine_key_decryption_is_not_cached(store: age.SecretStore) -> None:
    key_file = store.machine_encrypted_key_file("gaia")
    write_encrypted(key_file, ["age1other"], "gaia")
    with pytest.raises(ClanError, match="Cannot decrypt machine key"):
        store.decrypt_machine_key("gaia")

    write_encrypted(key_file, [USER], "gaia")
    assert store.decrypt_machine_key("gaia") == b"gaia"


def test_set_deployed_removes_stale_sidecar(
    store: age.SecretStore, user_decrypts: list[str]
) -> None:
    # Previously deploy = false, so encrypted to the user with a sidecar
    generator = GeneratorId(name="hash", placement=PerMachine("gaia"))
    add_secret(store, generator, [USER], sidecar=[USER])
    secret_file = store.secret_path(generator, "value")
    recipients_file = store._recipients_file(secret_file)

    request = StoreRequest(placement=generator.placement, deploy=["gaia"], machines=[])
    changed = store._set(generator, "value", b"new", request)

    assert not recipients_file.exists()
    assert changed == [secret_file, recipients_file]
    assert store.get(generator, "value") == b"new"
    assert user_decrypts == ["age-keys/machines/gaia/key.age"]


def test_delete_removes_sidecar(store: age.SecretStore) -> None:
    generator = GeneratorId(name="wifi", placement=Shared())
    add_secret(store, generator, [pubkey("gaia")], sidecar=[pubkey("gaia")])
    secret_file = store.secret_path(generator, "value")
    recipients_file = store._recipients_file(secret_file)

    deleted = list(store.delete(generator, "value"))

    assert secret_file in deleted
    assert recipients_file in deleted
    assert not secret_file.parent.exists()
