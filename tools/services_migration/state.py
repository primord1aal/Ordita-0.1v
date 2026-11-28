"""Capture the full SQL scope and preserve the live data from completed releases."""
import json

from tools.orders_migration.catalog import (catalog_sql, client_safe_sql, dependency_sql, history_sql,
                                            reference as orders_reference, row_hash_sql)
from tools.orders_migration.host_rls import metadata_sql, validate as validate_host_rls
from tools.trips_migration import state as trips
from tools.trips_migration.policy import require

from .policy import LOCK, SCHEMAS, history


def digest_of(expression):
    return f"encode(sha256(convert_to(({expression})::text,'UTF8')),'hex')"


def application_digest_sql():
    return 'select ' + digest_of(trips.application_sql(SCHEMAS))


def rows_sql():
    hashes = [
        "'orbita_trip_location_private.latest'," + digest_of(
            'select coalesce(jsonb_agg(to_jsonb(t) order by t.order_id),\'[]\') from orbita_trip_location_private.latest t'),
        "'orbita_trip_people_private.vehicles'," + digest_of(
            'select coalesce(jsonb_agg(to_jsonb(t) order by t.driver_id),\'[]\') from orbita_trip_people_private.vehicles t'),
    ]
    return f"select ({row_hash_sql()}) || jsonb_build_object({','.join(hashes)})"


def preserved_sql():
    return 'select ' + digest_of(f"""select jsonb_build_array(
        ({trips.preserved_sql()}), ({rows_sql()}), ({trips.scope_sql()})->'schemas')""")


def document_sql():
    return f"""select jsonb_build_object('catalog',({catalog_sql(extra_schemas=SCHEMAS)}),
      'protected_catalog',({catalog_sql(True)}),'rows',({rows_sql()}),'history',({history_sql()}),
      'client_safe',({client_safe_sql()}),'dependency_ok',({dependency_sql()}),'host_rls',({metadata_sql()}),
      'preserved_sha256',({preserved_sql()}),'application_sha256',({application_digest_sql()}))"""


def digest_sql():
    return 'select ' + digest_of(document_sql())


def query(db, sql):
    return db.query(trips.FINGERPRINT_SETTINGS_SQL + sql + ';')


def capture(db):
    return json.loads(query(db, document_sql()))


def row_hashes(db):
    return json.loads(query(db, rows_sql()))


def state_hash(db):
    return query(db, digest_sql())


def protected_hash(db):
    return query(db, preserved_sql())


def validate(doc, after):
    validate_host_rls(doc.get('host_rls'), orders_reference('host_rls'))
    phase = 'after' if after else 'before'
    require(doc['history'] == history(after), 'Migration history differs from the permitted phase.')
    require(doc['application_sha256'] == LOCK[phase + '_catalog_sha256'], 'Application catalogue differs.')
    require(doc['protected_catalog'] == orders_reference('auth'), 'Protected Auth catalogue differs.')
    require(doc['client_safe'] is True and doc['dependency_ok'] is True, 'Unsafe SQL clients or missing session contract.')
    trips.validate_history_table(doc)
