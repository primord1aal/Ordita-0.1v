"""Rehearse or apply the approved Services SQL using the existing runner."""
from functools import partial

from tools.maps_migration.backup import BackupPlan, PreviewPhase
from tools.trips_migration.runner import cli

from . import state
from .atomic import body
from .policy import CLOUD, LOCK, PACKET

PLAN = BackupPlan({**CLOUD, **LOCK}, tuple(PACKET.versions()), tuple(PACKET.versions(True)), state.capture,
                  partial(state.validate, after=False), state.state_hash, state.protected_hash,
                  body, state.row_hashes, PreviewPhase.REHEARSE_SERVICES)

if __name__ == '__main__':
    raise SystemExit(cli(PACKET, PLAN, partial(state.validate, after=True)))
