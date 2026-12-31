"""The help architecture for lamboot-inspect: --help, help, help SUBCOMMAND,
--version and --dump-registry, all drawn from one registry (registry.py).

Each check is the one the lamboot-tools audit runs on every tool: a summary,
syntax, an example that parses, a valid maturity, offline and privilege
markers, see-also names that exist, and a registry that names every flag the
parser takes and no flag it doesn't.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import shlex
import sys

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from lamboot_inspect import cli, registry  # noqa: E402

SUBCOMMANDS = ["trust-log", "boot-log", "summary", "diagnose", "history", "diff", "attest", "verify", "dump", "show"]
COMMON_FLAGS = {"--json", "--no-color", "--quiet", "--verbose", "--esp", "--help"}
OTHER_TOOLS = {"lamboot-toolkit", "lamboot-doctor", "lamboot-diagnose", "lamboot-esp", "lamboot-repair",
               "lamboot-backup", "lamboot-migrate", "lamboot-nvram", "lamboot-pve-setup"}


def out(capsys, *argv):
    rc = cli.main(list(argv))
    return rc, capsys.readouterr()


def dump(capsys):
    rc, o = out(capsys, "--dump-registry")
    assert rc == 0
    return json.loads(o.out)


def test_help_and_the_flags_list_every_subcommand(capsys):
    for form in (["help"], ["--help"], ["-h"]):
        rc, o = out(capsys, *form)
        assert rc == 0, form
        for name in SUBCOMMANDS:
            assert f"  {name} " in o.out, (form, name)
        assert "Exit codes:" in o.out


@pytest.mark.parametrize("name", SUBCOMMANDS)
def test_help_for_each_subcommand_has_every_section(capsys, name):
    rc, o = out(capsys, "help", name)
    assert rc == 0
    for section in ("SYNTAX:", "ARGUMENTS:", "EXAMPLES:", "OFFLINE:", "PRIVILEGE:", "Maturity:"):
        assert section in o.out, section
    sc = registry.find(name)
    assert sc.syntax in o.out
    # The subcommand's own --help is the same page.
    rc2, o2 = out(capsys, name, "--help")
    assert rc2 == 0 and o2.out == o.out


def test_help_for_an_unknown_name_is_an_error_that_says_how_to_list(capsys):
    rc, o = out(capsys, "help", "nosuch")
    assert rc == 1
    assert "unknown subcommand: nosuch" in o.err and "help" in o.err


def test_version_flag(capsys):
    with pytest.raises(SystemExit) as e:
        cli.main(["--version"])
    assert e.value.code == 0
    assert capsys.readouterr().out.startswith("lamboot-inspect ")


def test_dump_registry_is_json_with_every_field_and_valid_values(capsys):
    d = dump(capsys)
    assert d["tool"] == "lamboot-inspect" and d["schema_version"] == "v1"
    assert [s["name"] for s in d["subcommands"]] == SUBCOMMANDS or set(s["name"] for s in d["subcommands"]) == set(SUBCOMMANDS)
    names = {s["name"] for s in d["subcommands"]}
    for s in d["subcommands"]:
        for key in ("name", "aliases", "category", "summary", "syntax", "args", "examples", "notes",
                    "offline_capable", "requires_root", "see_also", "doc_url", "maturity"):
            assert key in s, (s["name"], key)
        assert s["summary"] and s["syntax"] and s["examples"], s["name"]
        assert s["maturity"] in ("stable", "beta", "experimental"), s["name"]
        assert isinstance(s["offline_capable"], bool) and isinstance(s["requires_root"], bool)
        for name in s["see_also"]:
            assert name in names or name in OTHER_TOOLS, (s["name"], name)


def test_the_registry_text_names_no_private_path_or_internal_id(capsys):
    text = json.dumps(dump(capsys))
    for bad in ("~/lamboot-dev", "/home/", "lamboot-dev checkout", "SDS-", "SPEC-"):
        assert bad not in text, bad


def test_dump_registry_records_keeps_the_line_format(capsys):
    rc, o = out(capsys, "--dump-registry=records")
    assert rc == 0
    assert o.out.startswith("TOOL_NAME=lamboot-inspect")
    body = o.out.split("---REGISTRY-BEGIN---", 1)[1].split("---REGISTRY-END---", 1)[0]
    records = [line for line in body.splitlines() if line.strip()]
    assert len(records) == len(SUBCOMMANDS)
    assert all(line.count("\x1f") == 12 for line in records)


def _parsers():
    parser = cli.build_parser()
    sub = next(a for a in parser._actions if isinstance(a, argparse._SubParsersAction))
    return sub.choices


def _long_flags(parser):
    return {o for a in parser._actions for o in a.option_strings if o.startswith("--")}


@pytest.mark.parametrize("name", SUBCOMMANDS)
def test_the_registry_names_every_flag_the_parser_takes_and_no_other(name):
    sc = registry.find(name)
    text = " ".join([sc.syntax] + [a.split(":", 1)[0] for a in sc.args])
    shown = set(re.findall(r"(?<![\w-])(--[A-Za-z][A-Za-z0-9-]*)", text)) - COMMON_FLAGS
    accepted = _long_flags(_parsers()[name]) - COMMON_FLAGS
    assert shown == accepted, (name, shown ^ accepted)


@pytest.mark.parametrize("name", SUBCOMMANDS)
def test_every_example_parses_against_its_own_subcommand(name):
    sc = registry.find(name)
    for ex in sc.examples:
        argv = shlex.split(ex)
        if argv[0] == "sudo":
            argv = argv[1:]
        assert argv[0] == "lamboot-inspect" and argv[1] == name, ex
        _parsers()[name].parse_args(argv[2:])


def test_maturity_offline_and_privilege_are_chosen_not_defaulted():
    # No subcommand claims an offline form (the tool takes --esp, not --offline),
    # and none is left at a draft or an unreviewed default.
    for sc in registry.REGISTRY:
        assert sc.maturity in registry.MATURITY, sc.name
        assert sc.offline_capable is False, sc.name
    assert registry.find("verify").requires_root is False
    assert registry.find("summary").requires_root_when
