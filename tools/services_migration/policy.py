"""Pin the next five SQL proposals and require the completed Trips baseline."""
import json
from pathlib import Path

from tools.trips_migration import policy as trips

LOCK = json.loads(Path(__file__).with_name('lock.json').read_text())
SCHEMAS = (*trips.SCHEMAS, 'orbita_admin_api', 'orbita_admin_private', 'orbita_push_private')
CLOUD = {**trips.CLOUD, 'workflow': LOCK['workflow'], 'schemas': [*trips.CLOUD['schemas'], *trips.SCHEMAS]}


def sources(root):
    trips.sources(root)
    return trips.checked_sources(root, LOCK)


def history(after=False):
    entries = trips.history(True)
    if after:
        entries.append(dict(version=LOCK['version'], name=LOCK['name'], entries=1, sha256=LOCK['sha256']))
    return entries


def verify_packet(root):
    sources(root)
    for phase in ('before', 'after'):
        trips.require(trips.HEX64.fullmatch(LOCK[phase + '_catalog_sha256']), 'Pinned catalogue digest required.')


PACKET = trips.PacketAdmission(LOCK, CLOUD, 'Орбита Services: ', 'services', history, verify_packet)
