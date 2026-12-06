import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { projectRef } from './invoke.mjs';

const names = ['ORBITA_RUSTORE_PUSH_PROJECT_ID', 'ORBITA_RUSTORE_PUSH_SERVICE_TOKEN', 'ORBITA_PUSH_WORKER_KEY'];

export async function checkSetup(env, request = fetch) {
  const { ORBITA_SUPABASE_SECRETS_READ_TOKEN: token, ORBITA_EXPECTED_RUSTORE_PROJECT_ID: expected } = env;
  if (!/^sbp_[\w-]+$/u.test(token ?? '') || !/^[A-Za-z0-9_-]{1,120}$/u.test(expected ?? '')) {
    throw new Error('A read-only Supabase PAT and the RuStore Project ID copied from GitHub are required.');
  }
  let reply;
  try {
    reply = await request(`https://api.supabase.com/v1/projects/${projectRef}/secrets`, {
      headers: { Authorization: `Bearer ${token}` }, redirect: 'error', signal: AbortSignal.timeout(10_000),
    });
  } catch {
    throw new Error('Supabase Management API transport failed.');
  }
  if (!reply.ok) {
    void reply.body?.cancel().catch(() => {});
    throw new Error(`Supabase Management API returned HTTP ${reply.status}.`);
  }
  const secrets = await reply.json().catch(() => null);
  if (!Array.isArray(secrets)) throw new Error('Invalid secrets metadata response.');
  const byName = new Map(secrets.map(secret => [secret?.name, secret?.value]));
  const presence = Object.fromEntries(names.map(name => [name, byName.has(name)]));
  const listedId = byName.get(names[0]);
  const digest = createHash('sha256').update(expected).digest('hex');
  return { presence, project_id_matches: listedId === expected || listedId === digest || listedId === `sha256:${digest}` };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const result = await checkSetup(process.env);
    console.log(JSON.stringify(result));
    if (!result.project_id_matches || Object.values(result.presence).includes(false)) process.exitCode = 1;
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
