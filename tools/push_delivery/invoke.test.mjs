import { strict as assert } from 'node:assert';
import { test } from 'node:test';
import { invokeWorker } from './invoke.mjs';

const env = {
  ORBITA_PUSH_WORKER_BEARER: 'synthetic.header.signature',
  ORBITA_PUSH_WORKER_KEY: 'synthetic-key-for-an-isolated-test',
};
const counts = { provider_accepted: 1, retry: 0, discarded: 0, unconfirmed: 0 };

test('one POST is bound to the test endpoint and refuses redirects', async () => {
  let calls = 0;
  const result = await invokeWorker(env, async (url, options) => {
    calls++;
    assert.equal(url, 'https://fjqghohhohgvwlmefdmo.supabase.co/functions/v1/orbita-driver-push');
    assert.equal(options.method, 'POST');
    assert.equal(options.redirect, 'error');
    assert.ok(options.signal instanceof AbortSignal);
    assert.equal(options.headers.Authorization, `Bearer ${env.ORBITA_PUSH_WORKER_BEARER}`);
    assert.equal(options.headers['x-orbita-worker-key'], env.ORBITA_PUSH_WORKER_KEY);
    return Response.json(counts);
  });
  assert.equal(calls, 1);
  assert.deepEqual(result, counts);
});

test('invalid configuration stops before network I/O', async () => {
  let calls = 0;
  const request = async () => { calls++; };
  await assert.rejects(invokeWorker({}, request), { message: 'INVALID_WORKER_CONFIGURATION' });
  await assert.rejects(invokeWorker({ ...env, ORBITA_PUSH_WORKER_KEY: env.ORBITA_PUSH_WORKER_KEY + '\n' }, request),
    { message: 'INVALID_WORKER_CONFIGURATION' });
  assert.equal(calls, 0);
});

test('transport, authorization and invalid responses expose only fixed errors', async () => {
  const privateDetail = 'synthetic private response detail';
  await assert.rejects(invokeWorker(env, async () => { throw new Error(privateDetail); }),
    { message: 'WORKER_TRANSPORT_FAILED' });
  await assert.rejects(invokeWorker(env, async () => new Response(privateDetail, { status: 403 })),
    { message: 'WORKER_ACCESS_DENIED' });
  for (const response of [new Response(privateDetail.repeat(100)), Response.json({ ...counts, unconfirmed: 1 })]) {
    await assert.rejects(invokeWorker(env, async () => response), { message: 'INVALID_WORKER_RESPONSE' });
  }
});
