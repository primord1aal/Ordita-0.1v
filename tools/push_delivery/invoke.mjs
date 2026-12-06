import { pathToFileURL } from 'node:url';

export const projectRef = 'fjqghohhohgvwlmefdmo';
export const endpoint = `https://${projectRef}.supabase.co/functions/v1/orbita-driver-push`;
const counters = ['provider_accepted', 'retry', 'discarded', 'unconfirmed'];

export async function readWorkerJson(response) {
  if (!response.body) throw new Error('INVALID_WORKER_RESPONSE');
  const stream = response.body.getReader();
  const decoder = new TextDecoder('utf-8', { fatal: true });
  let text = '';
  let size = 0;
  try {
    while (true) {
      const { value, done } = await stream.read();
      if (done) break;
      size += value.byteLength;
      if (size > 1024) throw new Error('oversized response');
      text += decoder.decode(value, { stream: true });
    }
    return JSON.parse(text + decoder.decode());
  } catch {
    throw new Error('INVALID_WORKER_RESPONSE');
  } finally {
    void stream.cancel().catch(() => {});
    stream.releaseLock();
  }
}

export async function invokeWorker(env, request = fetch) {
  const bearer = env.ORBITA_PUSH_WORKER_BEARER ?? '';
  const workerKey = env.ORBITA_PUSH_WORKER_KEY ?? '';
  if (bearer.length > 4096 || !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/u.test(bearer) ||
      !/^[!-~]{32,4096}$/u.test(workerKey)) {
    throw new Error('INVALID_WORKER_CONFIGURATION');
  }
  let response;
  try {
    response = await request(endpoint, {
      method: 'POST',
      redirect: 'error',
      signal: AbortSignal.timeout(7_000),
      headers: { Authorization: `Bearer ${bearer}`, 'x-orbita-worker-key': workerKey, 'content-type': 'application/json' },
      body: '{}',
    });
  } catch {
    throw new Error('WORKER_TRANSPORT_FAILED');
  }
  if (response.status !== 200) {
    void response.body?.cancel().catch(() => {});
    throw new Error(response.status === 401 || response.status === 403 ? 'WORKER_ACCESS_DENIED' : 'WORKER_REQUEST_FAILED');
  }
  const counts = await readWorkerJson(response);
  if (counts === null || typeof counts !== 'object' || Object.keys(counts).length !== counters.length ||
      !counters.every(key => Number.isInteger(counts[key]) && counts[key] >= 0 && counts[key] <= 8) ||
      counters.reduce((sum, key) => sum + counts[key], 0) > 8 || counts.unconfirmed !== 0) {
    throw new Error('INVALID_WORKER_RESPONSE');
  }
  return counts;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const counts = await invokeWorker(process.env);
    process.stdout.write(`${JSON.stringify(counts)}\n`);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}
