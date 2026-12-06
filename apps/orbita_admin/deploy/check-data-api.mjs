import { createAdminApi, validPublishableKey } from '../dist/api.mjs';

const project = 'https://fjqghohhohgvwlmefdmo.supabase.co';
const publicKey = process.env.SUPABASE_TEST_PUBLISHABLE_KEY;
const mode = process.argv[2];
const origin = mode === 'anonymous-loopback' ? 'http://localhost:8770' : 'https://admin-test.example.net';
const fixtureDriver = '00000000-0000-4000-8000-000000000000';

class CheckError extends Error {}

async function fetchRpc(name, { body, profile, preflight = false }) {
  const headers = { Origin: origin };
  if (preflight) {
    headers['Access-Control-Request-Method'] = 'POST';
    headers['Access-Control-Request-Headers'] = 'apikey, authorization, content-profile, content-type';
  } else {
    Object.assign(headers, { apikey: publicKey, 'Content-Type': 'application/json' });
    if (profile) headers['Content-Profile'] = profile;
  }
  return fetch(project + '/rest/v1/rpc/' + name, {
    method: preflight ? 'OPTIONS' : 'POST', headers, redirect: 'error', cache: 'no-store',
    body: preflight ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(8_000),
  });
}

async function checkAnonymous() {
  const profile = 'orbita_admin_api';
  const options = await fetchRpc('snapshot', { profile, preflight: true });
  const allowed = options.headers.get('Access-Control-Allow-Origin');
  const allowedHeaders = (options.headers.get('Access-Control-Allow-Headers') ?? '')
    .toLowerCase().split(',').map(header => header.trim());
  await options.body?.cancel();
  if (!options.ok || (allowed !== '*' && allowed !== origin) ||
      !['authorization', 'apikey', 'content-profile', 'content-type'].every(header => allowedHeaders.includes(header))) {
    throw new CheckError(`Browser CORS preflight failed (HTTP ${options.status}).`);
  }
  console.log(`Browser CORS preflight: HTTP ${options.status}`);

  const probes = [
    ['snapshot', {}, profile],
    ['operations', {}, profile],
    ['read_vehicle', { p_driver: fixtureDriver }, profile],
    ['save_vehicle', { p_driver: null, p_expected: null, p_vehicle: null, p_phone: null }, profile],
    ['save_tariffs', { p_revision: -1, p_zones: null, p_outside_kopecks_per_km: null, p_directions: null }, profile],
    ['create_guest_order', { p_request_id: null, p_phone: null, p_pickup: null, p_destination: null }, profile],
    ['orbita_record_fare_route', { p_actor: null, p_waypoints: null, p_lines: null, p_meters: null }],
  ];
  for (const [name, body, schema] of probes) {
    const reply = await fetchRpc(name, { body, profile: schema });
    if (reply.status !== 401) {
      await reply.body?.cancel();
      throw new CheckError(`${name}: expected HTTP 401, received HTTP ${reply.status}.`);
    }
    const result = await reply.json();
    if (result?.code !== '42501') throw new CheckError(`${name}: expected database permission denial.`);
    console.log(`${name}: HTTP 401, permission denied`);
  }
}

async function checkAdmin() {
  const { ORBITA_TEST_ADMIN_EMAIL: email, ORBITA_TEST_ADMIN_PASSWORD: password } = process.env;
  if (!email || !password) throw new CheckError('Test administrator credentials are required.');
  const api = createAdminApi(publicKey);
  const token = await api.signIn(email, password);
  try {
    const snapshot = await api.snapshot(token);
    const { drivers, phone_orders_enabled: phoneOrdersEnabled } = await api.operations(token);
    if (snapshot.admin_mvp_enabled !== true || !Array.isArray(snapshot.tariffs?.directions) || !phoneOrdersEnabled) {
      throw new CheckError('Admin MVP snapshot or phone-order operations are missing.');
    }
    console.log('Administrator: login, active orders, queue, history, tariffs and phone-order operations passed.');
    if (!drivers.length) throw new CheckError('Vehicle verification requires a test driver in the list.');
    await api.readVehicle(token, drivers[0].driver_id);
    console.log('Administrator: vehicle read passed.');
  } finally {
    await api.signOut(token);
  }
}

try {
  if (!validPublishableKey(publicKey)) throw new CheckError('Test publishable key is missing or invalid.');
  if (mode === 'anonymous' || mode === 'anonymous-loopback') await checkAnonymous();
  else if (mode === 'admin') await checkAdmin();
  else throw new CheckError('Specify anonymous, anonymous-loopback or admin.');
} catch (error) {
  if (error instanceof CheckError) console.error(error.message);
  else if (Number.isInteger(error?.status)) console.error(`Data API check failed (HTTP ${error.status}).`);
  else console.error('Data API transport or response validation failed.');
  process.exitCode = 1;
}
