"""All three exact sources and one history record commit or roll back together."""
import json

from tools.maps_migration.atomic import literal
from tools.maps_migration.state import FINGERPRINT_SETTINGS_SQL
from tools.orders_migration.catalog import client_safe_sql, dependency_sql, history_sql
from tools.orders_migration.locks import lock_sql

from .policy import LOCK, HEX64, history, require, sources
from .state import application_sql, digest_sql, preserved_sql, reference


def body(root, expected):
    packet = sources(root)
    require(HEX64.fullmatch(expected), 'Expected source fingerprint required.')
    delimiter = b'$orbita_fixed_trips_packet$'
    require(delimiter not in packet, 'Packet delimiter collision.')
    baseline = literal(json.dumps(history()))
    application = literal(json.dumps(reference('after')))
    recorded = literal(json.dumps(history(True)))
    before = lock_sql() + FINGERPRINT_SETTINGS_SQL + f"""
DO $pre$ BEGIN IF ({digest_sql()}) <> {literal(expected)}
  OR ({history_sql()}) IS DISTINCT FROM {baseline}::jsonb
  THEN RAISE EXCEPTION 'TRIPS_BASELINE_CHANGED'; END IF; END $pre$;
SELECT set_config('orbita.trips_preserved',({preserved_sql()}),true);
"""
    record = (b"\nINSERT INTO supabase_migrations.schema_migrations(version,statements,name) VALUES ('"
              + LOCK['version'].encode() + b"',ARRAY[" + delimiter + packet + delimiter
              + b"],'" + LOCK['name'].encode() + b"');\n")
    after = f"""
DO $post$ BEGIN IF ({preserved_sql()}) IS DISTINCT FROM current_setting('orbita.trips_preserved')
  OR ({history_sql()}) IS DISTINCT FROM {recorded}::jsonb
  OR ({application_sql()}) IS DISTINCT FROM {application}::jsonb
  OR NOT ({client_safe_sql()}) OR NOT ({dependency_sql()})
  OR EXISTS (SELECT 1 FROM orbita_trip_location_private.latest)
  OR EXISTS (SELECT 1 FROM orbita_trip_people_private.vehicles)
  THEN RAISE EXCEPTION 'TRIPS_POSTFLIGHT_FAILED'; END IF; END $post$;
"""
    return before.encode() + packet + record + after.encode()
