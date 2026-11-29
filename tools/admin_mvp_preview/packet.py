"""Guard the accepted dispatcher SQL and its verified Preview."""
import hashlib
import json
from pathlib import Path

from tools.maps_migration.atomic import literal
from tools.maps_migration.backup import BackupPlan, PreviewPhase
from tools.maps_migration.github_gate import github
from tools.orders_migration.admission import GuardError
from tools.orders_migration.catalog import (
    catalog_sql, client_safe_sql, dependency_sql, history_sql, quoted, reference as orders_reference,
)
from tools.orders_migration.host_rls import metadata_sql, validate as validate_host_rls
from tools.orders_migration.locks import lock_sql
from tools.services_migration import policy as services
from tools.services_migration.state import application_digest_sql, digest_of, query
from tools.trips_migration.policy import HEX40, HEX64, PacketAdmission, checked_sources, require
from tools.trips_migration.state import FINGERPRINT_SETTINGS_SQL


LOCK = json.loads(Path(__file__).with_name('lock.json').read_text())
CLOUD = {
    **services.CLOUD, 'workflow': LOCK['workflow'],
    'schemas': [*services.CLOUD['schemas'], 'orbita_admin_api', 'orbita_admin_private', 'orbita_push_private'],
}
OPERATIONS = {
    '20261128212520': 'orbita_dispatch_cron_activation',
    '20261128212652': 'orbita_admin_api_exposure',
}
NEW_RELATIONS = ('driver_contacts', 'guest_contacts', 'tariffs', 'fare_routes')
HISTORY_COLUMNS = [('version', 'text'), ('statements', 'text[]'), ('name', 'text')]
MANAGED_HISTORY_COLUMNS = [('created_by', 'text'), ('idempotency_key', 'text'), ('rollback', 'text[]')]
ACCEPTED_PREVIEW = LOCK['accepted_preview']
REJECTED_APPLY = LOCK['rejected_apply']


def catalogue_objects(catalogue):
    """Fingerprint repository-owned object definitions without reporting source SQL."""
    scope = ('public', 'orbita_mobile_private', *services.SCHEMAS)
    objects = {}
    for section, entries in catalogue.items():
        for entry in entries:
            if entry[0] not in (services.SCHEMAS if section == 'schemas' else scope):
                continue
            if section == 'functions' and entry[:3] == ['public', 'rls_auto_enable', '']:
                continue
            key_parts = entry[:{'schemas': 1, 'relations': 2, 'functions': 3}[section]]
            key = section + ':' + '.'.join(key_parts)
            objects[key] = hashlib.sha256(json.dumps(entry, ensure_ascii=False, separators=(',', ':')).encode()).hexdigest()
    return objects


def versions(after=False):
    result = sorted([item['version'] for item in services.history(True)] + list(OPERATIONS))
    return [*result, LOCK['version']] if after else result


def sources(root):
    services.sources(root)
    return checked_sources(root, LOCK)


def verify_packet(root):
    sources(root)
    require(HEX64.fullmatch(LOCK['after_catalog_sha256']), 'Pinned dispatcher catalogue required.')
    require(LOCK['before_objects'] and all(HEX64.fullmatch(value) for value in LOCK['before_objects'].values()),
            'Pinned object checksums required.')
    require(ACCEPTED_PREVIEW['run_id'].isascii() and ACCEPTED_PREVIEW['run_id'].isdigit()
            and HEX40.fullmatch(ACCEPTED_PREVIEW['source_sha'])
            and HEX64.fullmatch(ACCEPTED_PREVIEW['backup_sha256']), 'Pinned Preview provenance required.')


class AdminMvpAdmission(PacketAdmission):
    def versions(self, after=False):
        return versions(after)

    def validate_source(self, c, root, outside=None):
        require(c.get('operation') in ('preview', 'apply'), 'Unsupported dispatcher operation.')
        super().validate_source(c, root, outside)
        if c['operation'] == 'apply':
            require(c.get('preview_run_id') == ACCEPTED_PREVIEW['run_id']
                    and c.get('backup_sha256') == ACCEPTED_PREVIEW['backup_sha256'],
                    'Apply requires the specifically accepted Preview and snapshot.')

    def validate_proof(self, receipt, c):
        require(c.get('preview_run_id') == ACCEPTED_PREVIEW['run_id']
                and c.get('backup_sha256') == ACCEPTED_PREVIEW['backup_sha256'],
                'Apply proof differs from the accepted Preview.')
        super().validate_proof(receipt, dict(c, sha=ACCEPTED_PREVIEW['source_sha']))

    def validate_preview(self, run, receipt, c):
        # The Apply executor lives on a new approved SHA. Bind the earlier receipt
        # to its original SHA without weakening the current checkout or approval.
        super().validate_preview(run, receipt, dict(c, sha=ACCEPTED_PREVIEW['source_sha']))

    def no_prior_apply(self, runs, current):
        rejected_id = REJECTED_APPLY['run_id']
        super().no_prior_apply([run for run in runs if str(run['id']) != rejected_id], current)
        if int(current) <= int(rejected_id):
            return

        base = f'repos/{self.cloud["repository"]}/actions/runs/{rejected_id}'
        rejected = github(base)
        require(str(rejected.get('id')) == rejected_id
                and rejected.get('run_attempt') == 1 and rejected.get('event') == 'workflow_dispatch'
                and rejected.get('status') == 'completed' and rejected.get('conclusion') == 'failure'
                and rejected.get('head_sha') == REJECTED_APPLY['source_sha']
                and rejected.get('head_branch') == self.cloud['branch']
                and rejected.get('path') == '.github/workflows/' + self.cloud['workflow']
                and rejected.get('display_title') == self.title + 'apply @ ' + REJECTED_APPLY['source_sha'],
                'Previous Apply outcome requires read-only investigation.')

        jobs = github(base + '/attempts/1/jobs')
        guarded = [job for job in jobs['jobs'] if job['name'] == 'guarded']
        require(len(guarded) == 1 and str(guarded[0]['id']) == REJECTED_APPLY['job_id']
                and guarded[0]['status'] == 'completed' and guarded[0]['conclusion'] == 'failure',
                'Previous Apply guarded job differs.')
        steps = {step['name']: step['conclusion'] for step in guarded[0]['steps']}
        require(steps.get('Независимая проверка допуска до использования секретов') == 'failure'
                and steps.get('Закреплённый образ PostgreSQL') == 'skipped'
                and steps.get('Одобренная операция и проверка результата') == 'skipped'
                and steps.get('Сводка проверки после Apply') == 'skipped'
                and github(base + '/artifacts')['total_count'] == 0,
                'Previous Apply might have reached the database; no new Apply allowed.')


PACKET = AdminMvpAdmission(LOCK, CLOUD, 'Орбита Admin MVP: ', 'admin-mvp', services.history, verify_packet)


def rows_sql():
    # Keep the accepted price column out of the legacy row comparison.
    # Include all pre-existing scoped rows/sequences, including queued Push and audit.
    row_xml = f"""query_to_xml(format(case
        when c.relkind='S' then 'select jsonb_build_array(last_value,is_called) from %I.%I'
        when n.nspname='public' and c.relname='orbita_orders' then
          'select coalesce(jsonb_agg(to_jsonb(t)-''fare_kopecks'' order by t.id),''[]'') from %I.%I t'
        when n.nspname='supabase_migrations' then
          'select coalesce(jsonb_agg(to_jsonb(t) order by t.version),''[]'') from %I.%I t
           where t.version <> ''{LOCK["version"]}'''
        else 'select coalesce(jsonb_agg(to_jsonb(t) order by to_jsonb(t)::text collate "C"),''[]'') from %I.%I t'
        end,n.nspname,c.relname),true,false,'')"""
    return f"""select coalesce(jsonb_object_agg(n.nspname||'.'||c.relname,
      {digest_of(row_xml)}), '{{}}')
      from pg_class c join pg_namespace n on n.oid=c.relnamespace
      where n.nspname in ({quoted(CLOUD['schemas'])})
      and c.relkind in ('r','p','S')
      and (n.nspname <> 'supabase_migrations' or c.relname='schema_migrations')
      and not (n.nspname='orbita_admin_private' and c.relname in ({quoted(NEW_RELATIONS)}))"""


def preserved_sql():
    return 'select ' + digest_of(f"select jsonb_build_array(({rows_sql()}),({catalog_sql(True)}))")


def document_sql():
    return f"""select jsonb_build_object('catalog',({catalog_sql(extra_schemas=services.SCHEMAS)}),
      'protected_catalog',({catalog_sql(True)}),'rows',({rows_sql()}),'history',({history_sql()}),
      'client_safe',({client_safe_sql()}),'dependency_ok',({dependency_sql()}),'host_rls',({metadata_sql()}),
      'preserved_sha256',({preserved_sql()}),'application_sha256',({application_digest_sql()}))"""


def capture(db):
    return json.loads(query(db, document_sql()))


def row_hashes(db):
    return json.loads(query(db, rows_sql()))


def digest_sql():
    return 'select ' + digest_of(document_sql())


def state_hash(db):
    return query(db, digest_sql())


def protected_hash(db):
    return query(db, preserved_sql())


def history_table_failures(doc):
    tables = [row for row in doc['catalog']['relations'] if row[0] == 'supabase_migrations']
    if len(tables) != 1 or tables[0][1] != 'schema_migrations':
        return ['MIGRATION_TABLE_RELATIONS']
    table = tables[0]
    columns = table[7]
    shape = [(column[0], column[1]) for column in columns]
    checks = {
        'MIGRATION_TABLE_OWNER_OR_KIND': table[2:4] == ['r', 'postgres'],
        'MIGRATION_TABLE_COLUMNS': shape in (HISTORY_COLUMNS, HISTORY_COLUMNS + MANAGED_HISTORY_COLUMNS)
        and all(column[2] is False for column in columns[3:]),
        'MIGRATION_TABLE_PRIMARY_KEY': 'PRIMARY KEY (version)' in (table[8] or []),
        'MIGRATION_TABLE_CLIENT_ACL': not any(
            acl[0] in ('PUBLIC', 'anon', 'authenticated', 'service_role') for acl in table[4]),
    }
    return [code for code, passed in checks.items() if not passed]


def baseline_failures(doc, *, after=False):
    failures = []
    records = doc['history']
    if [record['version'] for record in records] != versions(after):
        failures.append('MIGRATION_VERSIONS')
    expected = {r['version']: r for r in services.history(True)}
    if after:
        expected[LOCK['version']] = migration_record()
    observed = {r['version']: r for r in records}
    for version, pinned in expected.items():
        if observed.get(version) != pinned:
            failures.append(f'MIGRATION_CHECKSUM_{version}')
    for record in records:
        if record['version'] in OPERATIONS:
            if record['name'] != OPERATIONS[record['version']]:
                failures.append(f'OPERATION_NAME_{record["version"]}')
            if not (isinstance(record['entries'], int) and record['entries'] > 0
                    and HEX64.fullmatch(record['sha256'] or '')):
                failures.append(f'OPERATION_STATEMENTS_{record["version"]}')
    expected_catalog = LOCK['after_catalog_sha256'] if after else services.LOCK['after_catalog_sha256']
    if doc['application_sha256'] != expected_catalog:
        failures.append('APPLICATION_CATALOGUE')
    if doc['protected_catalog'] != orders_reference('auth'):
        failures.append('AUTH_CATALOGUE')
    if doc['client_safe'] is not True:
        failures.append('CLIENT_ROLES')
    if doc['dependency_ok'] is not True:
        failures.append('AUTH_DEPENDENCIES')
    try:
        validate_host_rls(doc['host_rls'], orders_reference('host_rls'))
    except GuardError:
        failures.append('HOST_RLS')
    failures.extend(history_table_failures(doc))
    return failures


def migration_record():
    return dict(version=LOCK['version'], name=LOCK['name'], entries=1, sha256=LOCK['sha256'])


def validate_after(doc):
    failures = baseline_failures(doc, after=True)
    if failures:
        print('::error title=Dispatcher post-commit checks failed::' + ', '.join(failures), flush=True)
        raise GuardError('Dispatcher post-commit checks failed.')


def validate_preservation(before, after, proof):
    preserved = before['preserved_sha256']
    require(HEX64.fullmatch(preserved) and preserved == after['preserved_sha256'],
            'Existing data differs in the post-commit read.')
    require(after['history'][:-1] == before['history'], 'Existing migration history differs.')
    return {
        'preservation_verified': True,
        'preserved_sha256': preserved,
        'preview_run_id': str(proof['run_id']),
        'preview_source_sha': proof['source_sha'],
        'backup_sha256': proof['backup']['encrypted_sha256'],
    }


def validate_before(doc):
    failures = baseline_failures(doc)
    if not failures:
        return
    print('::error title=Dispatcher baseline rejected::' + ', '.join(failures), flush=True)
    if 'APPLICATION_CATALOGUE' in failures:
        expected = LOCK['before_objects']
        actual = catalogue_objects(doc['catalog'])
        changed = [key for key, checksum in expected.items() if actual.get(key) != checksum]
        unexpected = len(actual.keys() - expected.keys())
        print(f'::notice title=Application catalogue differences::Unexpected objects: {unexpected}; '
              'changed or missing pinned objects: ' + (', '.join(changed) or 'none'), flush=True)
    raise GuardError('Dispatcher baseline rejected. See safe diagnostic codes.')


def body(root, expected):
    packet = sources(root)
    require(HEX64.fullmatch(expected), 'Expected source fingerprint required.')
    delimiter = b'$orbita_admin_mvp_packet$'
    require(delimiter not in packet, 'Packet delimiter collision.')
    before = lock_sql(extra_schemas=services.SCHEMAS) + FINGERPRINT_SETTINGS_SQL + f"""
DO $pre$ BEGIN IF ({digest_sql()}) IS DISTINCT FROM {literal(expected)}
  THEN RAISE EXCEPTION 'ADMIN_MVP_BASELINE_CHANGED'; END IF; END $pre$;
SELECT set_config('orbita.admin_mvp_preserved',({preserved_sql()}),true);
SELECT set_config('orbita.admin_mvp_history',({history_sql()})::text,true);
"""
    record = (b"\nINSERT INTO supabase_migrations.schema_migrations(version,statements,name) VALUES ('"
              + LOCK['version'].encode() + b"',ARRAY[" + delimiter + packet + delimiter
              + b"],'" + LOCK['name'].encode() + b"');\n")
    new_history = json.dumps([migration_record()])
    after = f"""
DO $post$ BEGIN IF ({preserved_sql()}) IS DISTINCT FROM current_setting('orbita.admin_mvp_preserved')
  OR ({history_sql()}) IS DISTINCT FROM
     (current_setting('orbita.admin_mvp_history')::jsonb || {literal(new_history)}::jsonb)
  OR ({application_digest_sql()}) IS DISTINCT FROM {literal(LOCK['after_catalog_sha256'])}
  OR NOT ({client_safe_sql()}) OR NOT ({dependency_sql()})
  OR EXISTS (SELECT 1 FROM public.orbita_orders WHERE fare_kopecks IS NOT NULL)
  OR EXISTS (SELECT 1 FROM orbita_admin_private.driver_contacts)
  OR EXISTS (SELECT 1 FROM orbita_admin_private.guest_contacts)
  OR EXISTS (SELECT 1 FROM orbita_admin_private.fare_routes)
  OR (SELECT to_jsonb(t) FROM orbita_admin_private.tariffs t) IS DISTINCT FROM
    '{{"singleton":true,"revision":0,"zones":[],"directions":[],"outside_kopecks_per_km":null}}'::jsonb
  THEN RAISE EXCEPTION 'ADMIN_MVP_POSTFLIGHT_FAILED'; END IF; END $post$;
"""
    return before.encode() + packet + record + after.encode()


PLAN = BackupPlan({**CLOUD, **LOCK}, tuple(versions()), tuple(versions(True)), capture, validate_before, state_hash,
                  protected_hash, body, row_hashes, PreviewPhase.REHEARSE_SERVICES)
