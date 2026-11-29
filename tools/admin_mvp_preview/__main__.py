"""Verify, admit or run the single read-only Dispatcher Preview operation."""
from pathlib import Path
import sys

from tools.trips_migration.github_gate import cli as admission_cli
from tools.trips_migration.runner import cli as preview_cli

from .packet import PACKET, PLAN, verify_packet


def main():
    if sys.argv[1:] == ['verify']:
        verify_packet(Path(__file__).resolve().parents[2])
        return 0
    if sys.argv[1:] == ['preview']:
        return preview_cli(PACKET, PLAN)
    return admission_cli(PACKET)


if __name__ == '__main__':
    raise SystemExit(main())
