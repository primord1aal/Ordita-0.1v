"""Verify, admit or execute the approved dispatcher operation."""
from pathlib import Path
import sys

from tools.trips_migration.github_gate import cli as admission_cli
from tools.trips_migration.runner import cli as run_cli

from .packet import PACKET, PLAN, validate_after, validate_preservation, verify_packet


def main():
    if sys.argv[1:] == ['verify']:
        verify_packet(Path(__file__).resolve().parents[2])
        return 0
    if sys.argv[1:] == ['execute']:
        return run_cli(PACKET, PLAN, validate_after, validate_preserved=validate_preservation)
    return admission_cli(PACKET)


if __name__ == '__main__':
    raise SystemExit(main())
