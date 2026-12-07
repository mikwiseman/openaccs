#!/usr/bin/env python3
"""Install the shared terminal entry point and Claude's skill without changing auth."""
from pathlib import Path
import argparse
import os


def link(target, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() and not destination.is_symlink():
        raise RuntimeError("Refusing to replace an existing file: " + str(destination))
    temporary = destination.with_name(destination.name + ".openaccs-install")
    if temporary.exists() or temporary.is_symlink():
        raise RuntimeError("Another installation may be active: " + str(temporary))
    temporary.symlink_to(target)
    os.replace(temporary, destination)


def install(home, package):
    entry = package / "scripts/agent_cli.py"
    entry.chmod(entry.stat().st_mode | 0o100)
    link(entry, home / ".local/bin/openaccs-agent")
    link(package / "skills/orchestrate", home / ".claude/skills/openaccs")
    return home / ".local/bin/openaccs-agent"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    print(install(Path.home(), Path(__file__).resolve().parents[1]))
