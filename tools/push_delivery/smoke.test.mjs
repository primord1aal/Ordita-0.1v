import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { checkSetup } from './check_setup.mjs';
import { endpoint, projectRef } from './invoke.mjs';
import { smoke } from './smoke.mjs';

const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
const bearer = (role = 'anon', ref = projectRef) =>
  `${encode({ alg: 'HS256' })}.${encode({ role, ref, iss: 'supabase', exp: Math.floor(Date.now() / 1000) + 3600 })}.fixture`;
const key = 'synthetic-invocation-key-0123456789';
const env = { ORBITA_PUSH_WORKER_BEARER: bearer(), ORBITA_PUSH_WORKER_KEY: key };
const empty = { provider_accepted: 0, retry: 0, discarded: 0, unconfirmed: 0 };

test('denial probe omits the key even when configured and requires the worker-specific response', async () => {
  let calls = 0;
  assert.match(await smoke('--deny-only', env, async (url, options) => {
    calls++;
    assert.equal(url, endpoint);
    assert.equal(options.method, 'POST');
    assert.equal(options.redirect, 'error');
    assert.equal(options.headers.Authorization, `Bearer ${env.ORBITA_PUSH_WORKER_BEARER}`);
    assert.equal(options.headers['x-orbita-worker-key'], undefined);
    return Response.json({ error: 'forbidden' }, { status: 403 });
  }), /^HTTP 403/);
  assert.equal(calls, 1);
  await assert.rejects(smoke('--deny-only', env, async () => Response.json({}, { status: 403 })), /did not match/);
  await assert.rejects(smoke('--deny-only', env, async () => new Response(null, { status: 401 })), /received HTTP 401/);
});

test('empty-queue mode calls once and requires all four counters to be zero', async () => {
  let calls = 0;
  assert.equal(await smoke('--empty-queue', env, async (url, options) => {
    calls++;
    assert.equal(url, endpoint);
    assert.equal(options.headers['x-orbita-worker-key'], key);
    return Response.json(empty);
  }), `HTTP 200 ${JSON.stringify(empty)}`);
  assert.equal(calls, 1);
  await assert.rejects(smoke('--empty-queue', env, async () => Response.json({ ...empty, discarded: 1 })), /nonzero/);
});

test('scope, purpose and token type are checked before network access', async () => {
  const offline = async () => assert.fail('unexpected request');
  await assert.rejects(smoke(undefined, env, offline), /Specify/);
  await assert.rejects(smoke('--deny-only', { ...env, ORBITA_PUSH_WORKER_BEARER: bearer('service_role') }, offline), /legacy anon/);
  await assert.rejects(smoke('--empty-queue', { ...env, ORBITA_PUSH_WORKER_BEARER: bearer('anon', 'another-project') }, offline), /legacy anon/);
});

test('setup check compares metadata privately and returns only booleans', async () => {
  const expected = 'fixture-project-42';
  const setupEnv = { ORBITA_SUPABASE_SECRETS_READ_TOKEN: 'sbp_fixture', ORBITA_EXPECTED_RUSTORE_PROJECT_ID: expected };
  const digest = createHash('sha256').update(expected).digest('hex');
  const variables = [
    { name: 'ORBITA_RUSTORE_PUSH_PROJECT_ID', value: digest },
    { name: 'ORBITA_RUSTORE_PUSH_SERVICE_TOKEN', value: 'fixture-service-token' },
    { name: 'ORBITA_PUSH_WORKER_KEY', value: key },
  ];
  const matched = await checkSetup(setupEnv, async (url, options) => {
    assert.equal(url, `https://api.supabase.com/v1/projects/${projectRef}/secrets`);
    assert.equal(options.method, undefined);
    assert.equal(options.redirect, 'error');
    return Response.json(variables);
  });
  assert.deepEqual(matched, {
    presence: { ORBITA_RUSTORE_PUSH_PROJECT_ID: true, ORBITA_RUSTORE_PUSH_SERVICE_TOKEN: true, ORBITA_PUSH_WORKER_KEY: true },
    project_id_matches: true,
  });
  const mismatch = await checkSetup({ ...setupEnv, ORBITA_EXPECTED_RUSTORE_PROJECT_ID: 'different' },
    async () => Response.json(variables.slice(0, 2)));
  assert.equal(mismatch.project_id_matches, false);
  assert.equal(mismatch.presence.ORBITA_PUSH_WORKER_KEY, false);
});
