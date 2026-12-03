import assert from 'node:assert/strict';

const project = 'https://fjqghohhohgvwlmefdmo.supabase.co';
const publishable = process.env.SUPABASE_TEST_PUBLISHABLE_KEY ?? '';
const origin = 'https://admin-test.example.net';
const routing = { path: '/v1/routing', waypoints: '55.0,82.43|55.01,82.44' };
const tile = { path: '/v1/tile/osm-carto/1/1/0.png' };
const address = { path: '/v1/geocode/autocomplete', text: 'Чик, Комсомольская' };
const reverse = { path: '/v1/geocode/reverse', lat: '55.0', lon: '82.43' };

function call(path, options = {}) {
  return fetch(project + path, {
    ...options, signal: AbortSignal.timeout(25_000), redirect: 'error', cache: 'no-store',
  });
}

function maps(query, options) {
  return call('/functions/v1/orbita-maps?' + new URLSearchParams(query), options);
}

class CheckError extends Error {}

function verifyContract(condition, step) {
  if (!condition) throw new CheckError(`${step}: invalid response contract`);
}

function isCoordinatePair(longitude, latitude) {
  return Number.isFinite(longitude) && Math.abs(longitude) <= 180 &&
    Number.isFinite(latitude) && Math.abs(latitude) <= 90;
}

async function checkAddress(query, headers, step) {
  const response = await expectStatus(await maps(query, { headers }), 200, step);
  const { results } = await response.json();
  verifyContract(Array.isArray(results) && results.some(place =>
    typeof place?.formatted === 'string' && place.formatted.trim() !== '' &&
    isCoordinatePair(place.lon, place.lat) &&
    Math.abs(place.lon - Number(reverse.lon)) < 0.1 && Math.abs(place.lat - Number(reverse.lat)) < 0.1
  ), step);
}

async function expectStatus(response, expected, step) {
  if (response.status === expected) return response;
  await response.body?.cancel();
  throw new CheckError(`${step}: HTTP ${response.status}, expected ${expected}`);
}

async function checkPublic() {
  const preflight = await expectStatus(await maps(routing, {
    method: 'OPTIONS',
    headers: { Origin: origin, 'Access-Control-Request-Method': 'GET',
      'Access-Control-Request-Headers': 'apikey, authorization' },
  }), 204, 'Routing CORS preflight');
  assert.equal(preflight.headers.get('Access-Control-Allow-Origin'), '*');
  for (const [name, value] of [
    ['Access-Control-Allow-Headers', 'authorization'], ['Access-Control-Allow-Headers', 'apikey'],
    ['Access-Control-Allow-Methods', 'get'],
  ]) {
    assert.ok(preflight.headers.get(name)?.toLowerCase().split(',').some(part => part.trim() === value));
  }
  const anon = await expectStatus(await maps(tile, { headers: { apikey: publishable } }), 401, 'Tile without JWT');
  await anon.body?.cancel();
  const invalid = await expectStatus(await maps(routing, {
    headers: { apikey: publishable, Authorization: 'Bearer invalid' },
  }), 401, 'Route with invalid JWT');
  await invalid.body?.cancel();
  console.log('Routing CORS: HTTP 204. Missing and invalid JWT: HTTP 401.');
}

async function checkAuthenticated() {
  const { ORBITA_MAPS_TEST_EMAIL: email, ORBITA_MAPS_TEST_PASSWORD: password } = process.env;
  if (!email || !password) throw new CheckError('Test account required in the private execution environment.');
  const session = await expectStatus(await call('/auth/v1/token?grant_type=password', {
    method: 'POST', headers: { apikey: publishable, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password }),
  }), 200, 'Test sign-in');
  const { access_token: token } = await session.json();
  assert.ok(/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(token));
  const headers = { apikey: publishable, Authorization: 'Bearer ' + token };
  try {
    const image = await expectStatus(await maps(tile, { headers }), 200, 'Tile');
    const bytes = new Uint8Array(await image.arrayBuffer());
    const pngHeader = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82];
    verifyContract(image.headers.get('content-type') === 'image/png' && bytes.length >= 33 &&
      pngHeader.every((value, index) => bytes[index] === value), 'Tile');
    await checkAddress(reverse, headers, 'Reverse geocoding');
    await checkAddress(address, headers, 'Address search');
    const route = await expectStatus(await maps(routing, { headers: { ...headers, Origin: origin } }), 200, 'Route');
    const result = await route.json();
    const feature = result.features?.[0];
    const geometry = feature?.geometry;
    const lines = geometry?.type === 'LineString' ? [geometry.coordinates] :
      geometry?.type === 'MultiLineString' ? geometry.coordinates : null;
    const distance = feature?.properties?.distance;
    verifyContract(route.headers.get('Access-Control-Allow-Origin') === '*' &&
      result.type === 'FeatureCollection' && feature?.type === 'Feature' &&
      Array.isArray(lines) && lines.length > 0 && lines.every(line =>
        Array.isArray(line) && line.length >= 2 && line.every(point =>
          Array.isArray(point) && isCoordinatePair(point[0], point[1]))
      ) && Number.isFinite(distance) && distance >= 500 && distance <= 50_000, 'Route');
    const invalid = await expectStatus(await maps({ ...routing, waypoints: '91,82.43|55.01,82.44' }, { headers }),
      400, 'Invalid coordinates');
    verifyContract((await invalid.json())?.error === 'maps_unavailable', 'Invalid coordinates');
    console.log(`Signed-in test account: PNG tile, reverse geocoding, address search, GeoJSON route (${Math.round(distance)} m), and HTTP 400 passed.`);
  } finally {
    await expectStatus(await call('/auth/v1/logout?scope=local', { method: 'POST', headers }), 204, 'Test sign-out');
  }
}

try {
  if (!/^sb_publishable_[A-Za-z0-9_-]{16,240}$/.test(publishable)) throw new CheckError('Missing test publishable key.');
  await checkPublic();
  if (process.argv[2] === '--authenticated') await checkAuthenticated();
} catch (error) {
  console.error(error instanceof CheckError ? error.message : 'Maps check failed: transport or response contract.');
  process.exitCode = 1;
}
