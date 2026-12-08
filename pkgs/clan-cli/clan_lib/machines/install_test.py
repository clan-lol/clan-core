from typing import Any
from unittest.mock import MagicMock, patch

import pytest
from clan_cli.tests.fixtures_flakes import ClanFlake, create_test_machine_config

from clan_lib.flake import Flake
from clan_lib.machines.install import InstallOptions, run_machine_install
from clan_lib.machines.machines import Machine
from clan_lib.ssh.remote import Remote

ALL_PHASES = {"kexec", "disko", "install", "reboot"}


def nixos_anywhere_phases(cmd: list[Any]) -> set[str]:
    """Return the phases nixos-anywhere runs for cmd.

    nixos-anywhere reads its arguments in order. `--phases` and `--no-reboot`
    each replace the whole phase set, so the last one wins.
    """
    phases = ALL_PHASES
    for i, arg in enumerate(cmd):
        if arg == "--phases":
            phases = set(cmd[i + 1].split(","))
        elif arg == "--no-reboot":
            phases = ALL_PHASES - {"reboot"}
    return phases


@pytest.mark.broken_on_darwin
@pytest.mark.with_core
@pytest.mark.parametrize(
    ("phases", "no_reboot", "expected"),
    [
        pytest.param(None, False, ALL_PHASES, id="default"),
        pytest.param("disko,install", False, {"disko", "install"}, id="explicit"),
        pytest.param("disko, install", False, {"disko", "install"}, id="spaces"),
        pytest.param(None, True, ALL_PHASES - {"reboot"}, id="no-reboot"),
    ],
)
def test_install_runs_nixos_anywhere_once(
    monkeypatch: pytest.MonkeyPatch,
    flake: ClanFlake,
    phases: str | None,
    no_reboot: bool,
    expected: set[str],
) -> None:
    flake.machines["test_machine"] = create_test_machine_config()
    flake.refresh()
    monkeypatch.chdir(flake.path)
    machine = Machine(name="test_machine", flake=Flake(str(flake.path)))

    calls: list[list[Any]] = []

    def mock_run(cmd: list[Any], *_args: object, **_kwargs: object) -> MagicMock:
        calls.append(cmd)
        result = MagicMock()
        result.returncode = 0
        return result

    with patch("clan_lib.machines.install.run", side_effect=mock_run):
        run_machine_install(
            InstallOptions(
                machine=machine,
                phases=phases,
                no_reboot=no_reboot,
                persist_state=False,
            ),
            Remote(address="root@test.example.com"),
        )

    assert len(calls) == 1
    assert nixos_anywhere_phases(calls[0]) == expected
