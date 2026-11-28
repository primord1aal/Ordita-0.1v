"""Read-only verification of GitHub admission, signed-off run and artifacts."""
import hashlib
import json
import os
from pathlib import Path
import sys

from tools.maps_migration.github_gate import artifact, context, github
from tools.maps_migration.policy import validate_connection
from tools.migration_preflight import SettingsError, report_settings_failure

from .policy import ENV_ONLY, TRIPS, require, validate_environment


def entry(packet):
    root, c = context()
    outside = {key: os.environ.get('OUTSIDE_' + key, '') for key in ENV_ONLY}
    packet.validate_source(c, root, outside)
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        output.write('admitted=true\n')


def gate(packet):
    cloud = packet.cloud
    root, c = context()
    packet.validate_request(c, root)
    validate_connection(os.environ['ORBITA_DATABASE_URL'], cloud['project_ref'])
    base = f'repos/{cloud["repository"]}'
    environment = base + '/environments/' + cloud['environment']
    validate_environment(github(environment), github(environment + '/deployment-branch-policies'),
                         github(base + '/actions/runs/' + c['run_id'] + '/approvals'))
    proof = None
    if c['operation'] == 'apply':
        pages = github(base + '/actions/workflows/' + cloud['workflow'] + '/runs?per_page=100', True)
        packet.no_prior_apply([run for page in pages for run in page['workflow_runs']], c['run_id'])
        preview_id = c['preview_run_id']
        preview = base + '/actions/runs/' + preview_id
        run = github(preview)
        items = github(preview + '/artifacts')['artifacts']
        proof = json.loads(artifact(preview_id, items, f'ORBITA-{packet.slug}-preview-' + preview_id, 'preview.json', 65536))
        packet.validate_preview(run, proof, c)
        backup = artifact(preview_id, items, f'ORBITA-{packet.slug}-backup-' + preview_id, 'snapshot.tar.gpg', 64*1024*1024)
        require(hashlib.sha256(backup).hexdigest() == c['backup_sha256'], 'Encrypted backup digest mismatch.')
    path = Path(os.environ['RUNNER_TEMP'])/f'orbita-{packet.slug}-gate.json'
    with open(path, 'x', opener=lambda name, flags: os.open(name, flags, 0o600)) as output:
        json.dump({'context': c, 'preview': proof}, output)
    print('Independent migration admission verified; no DB connection yet.')


def cli(packet=TRIPS):
    try:
        require(sys.argv[1:] in (['entry'], ['gate']), 'Explicit gate command required.')
        entry(packet) if sys.argv[1] == 'entry' else gate(packet)
        return 0
    except SettingsError as error:
        report_settings_failure(error)
    except Exception:
        print(f'{packet.slug.upper()}_ADMISSION_REJECTED; no DB secrets or raw errors emitted.')
    return 1


if __name__ == '__main__':
    raise SystemExit(cli())
