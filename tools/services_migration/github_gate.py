"""Require the same independent GitHub admission as for Trips."""
from tools.trips_migration.github_gate import cli

from .policy import PACKET

if __name__ == '__main__':
    raise SystemExit(cli(PACKET))
