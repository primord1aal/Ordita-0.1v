"""Apply the verified post-Trips package with one guarded transaction."""
import json

from tools.maps_migration.atomic import literal
from tools.orders_migration.catalog import client_safe_sql, dependency_sql, history_sql
from tools.orders_migration.locks import lock_sql
from tools.trips_migration.policy import HEX64, SCHEMAS, require
from tools.trips_migration.state import FINGERPRINT_SETTINGS_SQL

from .policy import LOCK, history, sources
from .state import application_digest_sql, digest_sql, preserved_sql


def body(root, expected):
    packet = sources(root)
    require(HEX64.fullmatch(expected), 'Expected source fingerprint required.')
    delimiter = b'$orbita_services_packet$'
    require(delimiter not in packet, 'Packet delimiter collision.')
    before = lock_sql(extra_schemas=SCHEMAS) + FINGERPRINT_SETTINGS_SQL + f"""
DO $pre$ BEGIN IF ({digest_sql()}) IS DISTINCT FROM {literal(expected)}
  OR ({history_sql()}) IS DISTINCT FROM {literal(json.dumps(history()))}::jsonb
  THEN RAISE EXCEPTION 'SERVICES_BASELINE_CHANGED'; END IF; END $pre$;
SELECT set_config('orbita.services_preserved',({preserved_sql()}),true);
"""
    record = (b"\nINSERT INTO supabase_migrations.schema_migrations(version,statements,name) VALUES ('"
              + LOCK['version'].encode() + b"',ARRAY[" + delimiter + packet + delimiter
              + b"],'" + LOCK['name'].encode() + b"');\n")
    after = f"""
DO $post$ BEGIN IF ({preserved_sql()}) IS DISTINCT FROM current_setting('orbita.services_preserved')
  OR ({history_sql()}) IS DISTINCT FROM {literal(json.dumps(history(True)))}::jsonb
  OR ({application_digest_sql()}) IS DISTINCT FROM {literal(LOCK['after_catalog_sha256'])}
  OR NOT ({client_safe_sql()}) OR NOT ({dependency_sql()})
  OR EXISTS (SELECT 1 FROM orbita_admin_private.driver_restrictions)
  OR EXISTS (SELECT 1 FROM orbita_admin_private.operation_audit)
  OR EXISTS (SELECT 1 FROM orbita_push_private.devices)
  OR EXISTS (SELECT 1 FROM orbita_mobile_private.driver_offer_push)
  THEN RAISE EXCEPTION 'SERVICES_POSTFLIGHT_FAILED'; END IF; END $post$;
"""
    return before.encode() + packet + record + after.encode()
