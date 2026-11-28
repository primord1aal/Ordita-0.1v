"""Post-Maps baseline, exact application catalogue, and preserved data."""
import hashlib
import json
from pathlib import Path

from tools.maps_migration.state import FINGERPRINT_SETTINGS_SQL, existing_rows_hash_sql
from tools.orders_migration.catalog import (
    catalog_sql, client_safe_sql, dependency_sql, history_sql, protected_digest_sql as auth_digest_sql,
    reference as orders_reference, row_hash_sql, quoted,
)
from tools.orders_migration.host_rls import metadata_sql, validate as validate_host_rls

from .policy import CLOUD, LOCK, SCHEMAS, history, require

def scope_sql(schemas=SCHEMAS):
    return catalog_sql(extra_schemas=schemas)


def application_sql(schemas=SCHEMAS):
    app = ('public', 'orbita_mobile_private', *schemas)
    # Host event-trigger metadata is verified separately. The two existing
    # namespace ACLs are preserved from the live baseline, including provider grants.
    return f"""select jsonb_build_object(
      'schemas',(select coalesce(jsonb_agg(s order by (s->>0) collate "C"),'[]')
        from jsonb_array_elements(d->'schemas') s where s->>0 in ({quoted(schemas)})),
      'relations',(select coalesce(jsonb_agg(r order by (r->>0) collate "C",(r->>1) collate "C"),'[]')
        from jsonb_array_elements(d->'relations') r where r->>0 in ({quoted(app)})),
      'functions',(select coalesce(jsonb_agg(f order by (f->>0) collate "C",(f->>1) collate "C",(f->>2) collate "C"),'[]')
        from jsonb_array_elements(d->'functions') f where f->>0 in ({quoted(app)})
        and not (f->>0='public' and f->>1='rls_auto_enable' and f->>2='')))
      from ({scope_sql(schemas)}) as snapshot(d)"""


def map_rows_sql():
    return """select encode(sha256(convert_to(
      coalesce((select jsonb_agg(to_jsonb(t) order by t.bucket collate "C", t.period)
        from orbita_mobile_private.map_budget t),'[]')::text,'UTF8')),'hex')"""


def document_sql():
    return f"""select jsonb_build_object('catalog',({scope_sql()}),
      'protected_catalog',({catalog_sql(True)}),'rows',({row_hash_sql()}),
      'history',({history_sql()}),'client_safe',({client_safe_sql()}),
      'dependency_ok',({dependency_sql()}),'host_rls',({metadata_sql()}),
      'existing_rows_sha256',({existing_rows_hash_sql()}),'maps_rows_sha256',({map_rows_sql()}),
      'application',({application_sql()}))"""


def digest_sql():
    return f"select encode(sha256(convert_to(({document_sql()})::text,'UTF8')),'hex')"


def preserved_sql():
    return f"""select encode(sha256(convert_to(jsonb_build_object(
      'auth',({auth_digest_sql()}),'orders_dispatch',({existing_rows_hash_sql()}),
      'maps_budget',({map_rows_sql()}),
      'namespaces',(select coalesce(jsonb_agg(s order by (s->>0) collate "C"),'[]')
        from jsonb_array_elements(({scope_sql()})->'schemas') s where s->>0 in ({quoted(CLOUD['schemas'])})),
      'migration_table',(select jsonb_agg(r order by r->>1)
        from jsonb_array_elements(({scope_sql()})->'relations') r where r->>0='supabase_migrations'),
      'migration_functions',(select jsonb_agg(f order by f->>1,f->>2)
        from jsonb_array_elements(({scope_sql()})->'functions') f where f->>0='supabase_migrations')
      )::text,'UTF8')),'hex')"""


def capture(db):
    return json.loads(db.query(FINGERPRINT_SETTINGS_SQL + document_sql()+';'))


def state_hash(db):
    return db.query(FINGERPRINT_SETTINGS_SQL + digest_sql()+';')


def protected_hash(db):
    return db.query(FINGERPRINT_SETTINGS_SQL + preserved_sql()+';')


def reference(phase):
    require(phase in ('before', 'after'), 'Unsupported catalogue phase.')
    raw = Path(__file__).with_name(phase + '_reference.json').read_bytes()
    require(hashlib.sha256(raw).hexdigest() == LOCK[phase + '_catalog_sha256'], 'Pinned catalogue differs.')
    return json.loads(raw)


def validate_before(doc):
    validate_host_rls(doc.get('host_rls'), orders_reference('host_rls'))
    require(doc['history'] == history(), 'Auth, Orders, Dispatch and Maps history must match.')
    require(doc['protected_catalog'] == orders_reference('auth'), 'Protected Auth catalogue differs.')
    require(doc['application'] == reference('before'), 'Post-Maps catalogue differs.')
    require(doc['client_safe'] is True and doc['dependency_ok'] is True, 'Unsafe client roles or missing Auth contract.')
    validate_history_table(doc)


def validate_history_table(doc):
    table = [row for row in doc['catalog']['relations'] if row[0] == 'supabase_migrations']
    require(len(table) == 1 and table[0][1] == 'schema_migrations' and table[0][3] == 'postgres'
            and [[column[0], column[1]] for column in table[0][7]] == [
                ['version', 'text'], ['statements', 'text[]'], ['name', 'text']]
            and not any(acl[0] in ('PUBLIC', 'anon', 'authenticated', 'service_role') for acl in table[0][4]),
            'Migration history catalogue differs.')


def validate_after(doc):
    validate_host_rls(doc.get('host_rls'), orders_reference('host_rls'))
    require(doc['history'] == history(True) and doc['application'] == reference('after')
            and doc['protected_catalog'] == orders_reference('auth')
            and doc['client_safe'] is True and doc['dependency_ok'] is True, 'Post-apply catalogue differs.')
