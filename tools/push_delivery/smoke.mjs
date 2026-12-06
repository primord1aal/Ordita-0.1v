import { pathToFileURL } from 'node:url';
import { endpoint, invokeWorker, projectRef, readWorkerJson } from './invoke.mjs';

function legacyAnonBearer(env) {
  const bearer = env.ORBITA_PUSH_WORKER_BEARER ?? '';
  try {
    if (bearer.length > 4096 || !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/u.test(bearer)) {
      throw new Error();
    }
    const [header, payload] = bearer.split('.').map(segment => Buffer.from(segment, 'base64url').toString('utf8'));
    const { alg } = JSON.parse(header);
    const { role, ref, iss, exp } = JSON.parse(payload);
    if (alg !== 'HS256' || role !== 'anon' || ref !== projectRef || iss !== 'supabase' ||
        !Number.isSafeInteger(exp) || exp * 1000 <= Date.now()) {
      throw new Error();
    }
  } catch {
    throw new Error('Expected the enabled legacy anon JWT of orbita-mobile-test.');
  }
  // The Edge gateway verifies the actual signature. Local claims restrict this probe to the intended token type.
  return bearer;
}

export async function smoke(mode, env, request = fetch) {
  if (mode !== '--deny-only' && mode !== '--empty-queue') throw new Error('Specify --deny-only or --empty-queue.');
  const bearer = legacyAnonBearer(env);
  if (mode === '--empty-queue') {
    const counts = await invokeWorker(env, request);
    if (Object.values(counts).some(count => count !== 0)) throw new Error('HTTP 200, but at least one counter is nonzero.');
    return `HTTP 200 ${JSON.stringify(counts)}`;
  }

  let response;
  try {
    response = await request(endpoint, {
      method: 'POST', redirect: 'error', signal: AbortSignal.timeout(7_000),
      headers: { Authorization: `Bearer ${bearer}`, 'content-type': 'application/json' }, body: '{}',
    });
  } catch {
    throw new Error('Transport failed.');
  }
  if (response.status !== 403) {
    void response.body?.cancel().catch(() => {});
    throw new Error(`Expected HTTP 403, received HTTP ${response.status}.`);
  }
  if ((await readWorkerJson(response))?.error !== 'forbidden') throw new Error('HTTP 403 did not match the worker response.');
  return 'HTTP 403, worker rejected the request without its invocation key.';
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    console.log(await smoke(process.argv[2], process.env));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
