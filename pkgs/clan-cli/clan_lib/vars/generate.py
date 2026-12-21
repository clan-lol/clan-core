import importlib
import logging
from collections.abc import Callable
from dataclasses import dataclass
from typing import TYPE_CHECKING

from clan_lib.api import API
from clan_lib.api.directory import get_clan_dir
from clan_lib.errors import ClanError
from clan_lib.flake.flake import Flake
from clan_lib.machines.machines import Machine
from clan_lib.nix import current_system
from clan_lib.nix_selectors import (
    secrets_age_plugins,
    vars_sops_default_groups,
)
from clan_lib.persist.inventory_store import InventoryStore
from clan_lib.persist.migrations import run_inventory_migrations
from clan_lib.vars import graph
from clan_lib.vars._types import GeneratorId, PerExport
from clan_lib.vars.generator import (
    ExportsFinalScript,
    Generator,
    get_machine_generators,
    get_machine_selectors,
)
from clan_lib.vars.migrations import run_migrations
from clan_lib.vars.prompt import ask
from clan_lib.vars.secret_modules import age
from clan_lib.vars.var import Var

if TYPE_CHECKING:
    from pathlib import Path


log = logging.getLogger(__name__)

debug_condition = False


@dataclass
class GeneratorPromptIdentifier:
    generator_name: str
    prompt_name: str


@dataclass
class GeneratorPromptValue:
    generator_name: str
    prompt_name: str
    value: str | None


@API.register
def get_generator_prompt_previous_values(
    machine: Machine,
    prompt_identifiers: list[GeneratorPromptIdentifier],
) -> list[GeneratorPromptValue]:
    """Get previous values for specific prompts.

    Args:
        machine: The machine to get previous values for
        prompt_identifiers: List of (generator_name, prompt_name) to fetch

    Returns:
        Previous values for the requested prompts.

    """
    generators = get_machine_generators([machine.name], machine.flake)
    results = []

    for identifier in prompt_identifiers:
        gen = next((g for g in generators if g.name == identifier.generator_name), None)
        if gen is None:
            msg = f"Generator '{identifier.generator_name}' not found for machine '{machine.name}'"
            raise ClanError(msg)

        prompt = next(
            (p for p in gen.prompts if p.name == identifier.prompt_name), None
        )
        if prompt is None:
            msg = f"Prompt '{identifier.prompt_name}' not found in generator '{identifier.generator_name}'"
            raise ClanError(msg)

        if not prompt.persist:
            # Non-persisted prompts have no previous value
            results.append(
                GeneratorPromptValue(
                    generator_name=identifier.generator_name,
                    prompt_name=identifier.prompt_name,
                    value=None,
                )
            )
            continue

        prev_value = gen.get_previous_value(prompt)
        results.append(
            GeneratorPromptValue(
                generator_name=identifier.generator_name,
                prompt_name=identifier.prompt_name,
                value=prev_value,
            )
        )

    return results


def get_generators_precache_selectors(machine_names: list[str]) -> list[str]:
    """Get all selectors needed for get_generators and run_generators.

    This function returns all selectors that should be precached before calling
    get_generators or run_generators. It includes inventory selectors, generator
    metadata, and execution-time selectors (finalScript, sops config).

    Args:
        machine_names: The names of machines to get selectors for.

    Returns:
        List of selectors to precache.

    """
    return InventoryStore.default_selectors() + get_machine_selectors(machine_names)


@API.register
def get_generators(
    machines: list[Machine],
    full_closure: bool,
    generator_names: list[str] | None = None,
) -> list[Generator]:
    """Get generators for a machine, with optional closure computation.

    Args:
        machines: The machines to get generators for.
        full_closure: If True, include all dependency generators. If False, only include missing ones.
        generator_names: Names of specific generators to get, or None for all generators.

    Returns:
        List of generators based on the specified selection and closure mode.

    """
    if not machines:
        msg = "At least one machine must be provided"
        raise ClanError(msg)
    flake = machines[0].flake
    all_machines = flake.list_machines().keys()
    flake.precache(get_generators_precache_selectors(list(all_machines)))
    requested_machines = [machine.name for machine in machines]

    # Cache decrypted secrets to avoid repeated decryption for shared generators
    secret_cache: dict[Path, bytes] = {}
    # Each machine has its own store, but decrypting a machine key may prompt
    # the user, so share the decrypted age machine keys between them
    machine_keys: dict[str, bytes] = {}

    all_generators = get_machine_generators(
        all_machines,
        flake,
    )
    machines_generators = get_machine_generators(
        requested_machines,
        flake,
    )

    # Inject shared caches into all secret stores
    for gen in all_generators + machines_generators:
        store = gen._secret_store  # noqa: SLF001
        if store is None:
            continue
        store._secret_cache = secret_cache  # noqa: SLF001
        if isinstance(store, age.SecretStore):
            store._machine_keys = machine_keys  # noqa: SLF001

    requested_generators = {
        generator.key: generator for generator in machines_generators
    }

    # Select root generators
    roots: list[GeneratorId]
    if not generator_names:
        roots = list(requested_generators.keys())
    else:
        name_set = set(generator_names)
        roots = [key for key in requested_generators if key.name in name_set]

        # Abort if any generator is not found
        found_names = {key.name for key in roots}
        missing = name_set - found_names
        if missing:
            msg = f"Generator(s) {', '.join(sorted(missing))!r} not found in machines {requested_machines}"
            raise ClanError(msg)

    # Compute closure based on mode
    closure_func = (
        graph.requested_closure if full_closure else graph.all_missing_closure
    )
    return closure_func(
        roots, {generator.key: generator for generator in all_generators}
    )


def _ensure_healthy(
    machine: "Machine",
    generators: list[Generator] | None = None,
) -> None:
    """Run health checks on the provided generators.
    Fails if any of the generators' health checks fail.
    """
    if generators is None:
        generators = get_machine_generators([machine.name], machine.flake)

    public_health_check_msg = machine.public_vars_store.health_check(
        machine.name,
        generators,
    )
    secret_health_check_msg = machine.secret_vars_store.health_check(
        machine.name,
        generators,
    )

    if public_health_check_msg or secret_health_check_msg:
        msg = f"Health check failed for machine {machine.name}:\n"
        if public_health_check_msg:
            msg += f"Public vars store: {public_health_check_msg}\n"
        if secret_health_check_msg:
            msg += f"Secret vars store: {secret_health_check_msg}"
        raise ClanError(msg)


PromptFunc = Callable[[Generator], dict[str, str]]
"""Type for a function that collects prompt values for a generator.

The function receives a Generator and should return a dictionary mapping
prompt names to their values. This allows for custom prompt collection
strategies (e.g., interactive CLI, GUI, or programmatic).
"""


def _default_prompt_func(auto_accept_prompts: bool) -> PromptFunc:
    """Create a prompt function that optionally auto-accepts previous values.

    Args:
        auto_accept_prompts: If True, use previous values without asking when available.

    Returns:
        A prompt function suitable for run_generators.

    """

    def prompt_func(g: Generator) -> dict[str, str]:
        prompt_values: dict[str, str] = {}
        for prompt in g.prompts:
            previous_value = g.get_previous_value(prompt)
            # Auto-accept if enabled and previous value exists
            if auto_accept_prompts and previous_value is not None:
                prompt_values[prompt.name] = previous_value
            else:
                # Ask interactively
                var_id = f"{g.name}/{prompt.name}"
                prompt_values[prompt.name] = ask(
                    var_id,
                    prompt.prompt_type,
                    prompt.description if prompt.description != prompt.name else None,
                    g.machines,
                    previous_value=previous_value,
                )
        return prompt_values

    return prompt_func


@API.register
def run_generators(
    machines: list[Machine],
    generators: list[str] | None = None,
    full_closure: bool = False,
    prompt_values: dict[str, dict[str, str]] | PromptFunc | None = None,
    no_sandbox: bool = False,
    auto_accept_prompts: bool = True,
) -> None:
    """Run the specified generators for machines.

    Args:
        machines: The machines to run generators for.
        generators: Can be:
            - None: Run all generators (with closure based on full_closure parameter)
            - list[str]: Specific generator names to run (with closure based on full_closure parameter).
        full_closure: Whether to include all dependencies (True) or only missing ones (False).
        prompt_values: A dictionary mapping generator names to their prompt values,
            or a function that returns prompt values for a generator.
            If None, uses the default prompt function.
        no_sandbox: Whether to disable sandboxing when executing the generator.
        auto_accept_prompts: If True (default), reuse a prompt's previously
            stored value when one exists instead of asking again; prompts with
            no stored value are still asked. Set False (e.g. `--regenerate`) to
            re-ask even when a value exists. Only applies when prompt_values is
            None (using the default prompt function).

    Raises:
        ClanError: If the machine or generator is not found, or if there are issues with
        executing the generator.

    """
    if not machines:
        msg = "At least one machine must be provided"
        raise ClanError(msg)

    # Run pre-evaluation migrations
    flake = machines[0].flake
    clan_dir = get_clan_dir(flake)
    run_migrations(clan_dir)
    run_inventory_migrations(clan_dir)

    all_generators = get_generators(machines, full_closure=True)

    generators_to_run = get_generators(
        machines,
        full_closure=full_closure if not generators else True,
        generator_names=generators,
    )

    # Handle prompt values - can be None, callable, or dict
    # TODO: make this more lazy and ask for every generator on execution
    if prompt_values is None:
        # Use default prompt function with auto_accept_prompts setting
        prompt_func = _default_prompt_func(auto_accept_prompts)
        prompt_values = {
            generator.name: prompt_func(generator) for generator in generators_to_run
        }
    elif callable(prompt_values):
        prompt_values = {
            generator.name: prompt_values(generator) for generator in generators_to_run
        }

    # execute health check
    for machine in machines:
        _ensure_healthy(machine=machine)

    # get the flake via any machine (they are all the same)
    flake = machines[0].flake

    # preheat the select cache, to reduce repeated calls during execution
    selectors = [secrets_age_plugins()]
    for generator in generators_to_run:
        if generator._final_script_source is not None:  # noqa: SLF001
            selectors.append(
                generator._final_script_source.precache_selector(generator.name)  # noqa: SLF001
            )
        selectors.append(
            vars_sops_default_groups(current_system(), [generator.machines[0]])
        )
    flake.precache(selectors)

    # execute generators
    for generator in generators_to_run:
        if not generator.machines:
            msg = "This should never happen"
            raise ClanError(msg)

        generator.execute(
            prompt_values=prompt_values.get(generator.name, {}),
            no_sandbox=no_sandbox,
            closure=[],
        )

    # Re-encrypt shared secrets if recipients changed (e.g. machine added)
    for generator in [g for g in all_generators if g.share]:
        for file in generator.files:
            # Skip files that are either:
            # - Not encrypted
            # - Don't exist yet
            if not file.secret or not file.exists:
                continue

            for machine in [
                Machine(name=machine_name, flake=flake)
                for machine_name in generator.machines
            ]:
                machine.secret_vars_store.fix(
                    machine.name,
                    [generator],
                    file_name=file.name,
                )

    flake.invalidate_cache()


def get_flake_generators(
    flake: Flake,
) -> dict[GeneratorId, Generator]:
    system = current_system()
    raw_generators = flake.select(
        f"clanInternals.systems.{system}.exports.*.generators.*.{{share,dependencies,prompts,validationHash}}"
    )
    raw_files = flake.select(
        f"clanInternals.systems.{system}.exports.*.generators.*.files.*.{{secret,deploy,owner,group,mode,neededFor}}"
    )

    secret_module = flake.select("clanInternals.vars.settings.secretModule")
    module = importlib.import_module(secret_module)
    secret_store = module.SecretStore(flake=flake)

    public_module = flake.select("clanInternals.vars.settings.publicModule")
    module = importlib.import_module(public_module)
    public_store = module.VarsStore(flake=flake)

    generators: dict[GeneratorId, Generator] = {
        (key := GeneratorId(gen_name, PerExport(scope))): Generator(
            key=key,
            dependency_map={
                loc: GeneratorId(
                    name=gen_ref["generator"],
                    placement=PerExport(exports_key=gen_ref["exportKey"]),
                )
                for loc, gen_ref in gen["dependencies"].items()
            },
            files=[
                Var(
                    id=f"{gen_name}/{fname}",
                    name=fname,
                    machines=file["deploy"],
                    secret=file["secret"],
                    deploy=bool(file["deploy"]),
                    owner=file["owner"],
                    group=file["group"],
                    mode=(
                        file["mode"]
                        if isinstance(file["mode"], int)
                        else int(file["mode"], 8)
                    ),
                    needed_for=file["neededFor"],
                    _store=secret_store,
                )
                for fname, file in raw_files[scope][gen_name].items()
            ],
            _secret_store=secret_store,
            _public_store=public_store,
            _flake=flake,
            _final_script_source=ExportsFinalScript(scope=scope),
            prompts=[],
            validation_hash="abc",
        )
        for scope, scope_generators in raw_generators.items()
        for gen_name, gen in scope_generators.items()
    }
    return generators


def run_flake_generators(
    flake: Flake,
    # generators: list[str] | None = None,
    full_closure: bool = False,
    # prompt_values: dict[str, dict[str, str]] | PromptFunc | None = None,
    # no_sandbox: bool = False,
    # auto_accept_prompts: bool = False,
) -> None:
    generators = get_flake_generators(flake)
    closure_func = (
        graph.requested_closure if full_closure else graph.all_missing_closure
    )
    ordered_closure = closure_func(
        list(generators),
        generators,
    )
    for g in ordered_closure:
        g.execute(closure=list(generators.values()))
