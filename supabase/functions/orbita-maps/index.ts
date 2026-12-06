import { type MapPayload, upstream } from './proxy.ts';

// The key is server-only. This is a separately approved deployment, not an APK define.
const project = 'https://fjqghohhohgvwlmefdmo.supabase.co';
const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const providerKey = Deno.env.get('GEOAPIFY_SERVER_KEY') ?? '';
const identities = new Map<string,{uid:string;expires:number}>();
const verifying = new Map<string,Promise<string | null>>();
type Payload = Uint8Array<ArrayBuffer>;
const tiles = new Map<string,{bytes:Payload; expires:number}>();
const pendingTiles = new Map<string,Promise<Payload | number>>();
let cachedTileBytes = 0;
const pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];
const pngHeader = [0, 0, 0, 13, 73, 72, 68, 82]; // Length and type of the IHDR chunk.
const cors = {
  'access-control-allow-origin': '*',
  'access-control-allow-headers': 'authorization, apikey',
  'access-control-allow-methods': 'GET, OPTIONS',
};

function validPayload(kind: MapPayload, bytes: Uint8Array): boolean {
  if (kind === 'tile') {
    const headerSize = pngSignature.length + pngHeader.length + 13 + 4;
    return bytes.length >= headerSize &&
      pngSignature.every((value, index) => bytes[index] === value) &&
      pngHeader.every((value, index) => bytes[pngSignature.length + index] === value) &&
      !new TextDecoder().decode(bytes).includes(providerKey);
  }
  try {
    const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    const payload = JSON.parse(text);
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) return false;
    // Check decoded JSON too, so a Unicode-escaped echo is also rejected.
    if (text.includes(providerKey) || JSON.stringify(payload).includes(providerKey)) return false;
    return kind === 'places'
      ? Array.isArray(payload.results)
      : payload.type === 'FeatureCollection' && Array.isArray(payload.features);
  } catch {
    return false;
  }
}

function response(status:number) {
  return new Response(JSON.stringify({error:status === 429 ? 'maps_limit' : 'maps_unavailable'}),
    {status,headers:{...cors,'content-type':'application/json','cache-control':'no-store'}});
}

async function recordFareRoute(uid: string, waypoints: string, bytes: Uint8Array) {
  const feature = JSON.parse(new TextDecoder().decode(bytes)).features[0];
  const geometry = feature?.geometry;
  const meters = feature?.properties?.distance;
  const lines = geometry?.type === 'LineString' ? [geometry.coordinates] :
    geometry?.type === 'MultiLineString' ? geometry.coordinates : null;
  if (typeof meters !== 'number' || !Number.isFinite(meters) || meters <= 0 || meters > 500000 ||
      !Array.isArray(lines) || !lines.length || lines.length > 64) return;
  let points = 0;
  for (const line of lines) {
    if (!Array.isArray(line) || line.length < 2 || (points += line.length) > 10000) return;
    for (const point of line) {
      if (!Array.isArray(point) || !Number.isFinite(point[0]) || !Number.isFinite(point[1]) ||
          Math.abs(point[0]) > 180 || Math.abs(point[1]) > 90) return;
    }
  }
  const recorded = await fetch(project + '/rest/v1/rpc/orbita_record_fare_route', {
    method: 'POST',
    headers: {apikey: serviceKey, Authorization: 'Bearer ' + serviceKey, 'Content-Type': 'application/json'},
    body: JSON.stringify({p_actor: uid, p_waypoints: waypoints.split(/[|,]/).map(Number),
      p_lines: lines, p_meters: meters}),
    redirect: 'error', signal: AbortSignal.timeout(3000),
  });
  await recorded.body?.cancel();
}

function failedDependency(error: unknown, status: 502 | 503): Response {
  return response(error instanceof DOMException && error.name === 'TimeoutError' ? 504 : status);
}

async function requestPayload(plan: ReturnType<typeof upstream>): Promise<Payload | number> {
  const url = new URL(plan.url);
  url.searchParams.set('apiKey',providerKey);
  const reply=await fetch(url,{redirect:'error',signal:AbortSignal.timeout(8000)});
  if (!reply.ok) {
    await reply.body?.cancel();
    return reply.status===429 ? 429 : reply.status===401 || reply.status===403 ? 503 : 502;
  }
  const reader=reply.body?.getReader(); if (!reader) return 502;
  let size=0; const chunks:Uint8Array[]=[];
  while (true) {
    const {done,value}=await reader.read(); if(done) break;
    size+=value.length; if(size>plan.bytes) { await reader.cancel(); return 502; }
    chunks.push(value);
  }
  const bytes=new Uint8Array(size); let offset=0;
  for(const chunk of chunks) { bytes.set(chunk,offset); offset+=chunk.length; }
  return validPayload(plan.payload,bytes) ? bytes : 502;
}

async function tilePayload(plan: ReturnType<typeof upstream>): Promise<Payload | number> {
  // Only fully validated, public map tiles are cached. Every request has
  // already passed identity and the independent user/global budget checks.
  const key = plan.url.pathname;
  const cached = tiles.get(key);
  if (cached && cached.expires > Date.now()) return cached.bytes;
  if (cached) { tiles.delete(key); cachedTileBytes -= cached.bytes.length; }
  const running = pendingTiles.get(key);
  if (running) return running;
  if (pendingTiles.size >= 32) return 503;
  const request = requestPayload(plan);
  pendingTiles.set(key,request);
  try {
    const result = await request;
    if (typeof result === 'number') return result;
    tiles.set(key,{bytes:result,expires:Date.now()+60_000});
    cachedTileBytes += result.length;
    while (tiles.size > 96 || cachedTileBytes > 8 * 1024 * 1024) {
      const oldest = tiles.keys().next().value!;
      cachedTileBytes -= tiles.get(oldest)!.bytes.length;
      tiles.delete(oldest);
    }
    return result;
  } finally { pendingTiles.delete(key); }
}

async function identity(token:string):Promise<string | null> {
  const known = identities.get(token);
  if (known && known.expires > Date.now()) return known.uid;
  const pending = verifying.get(token); if (pending) return pending;
  const task = (async () => {
    const auth = await fetch(project+'/auth/v1/user',{
      headers:{apikey:serviceKey,Authorization:token},
      redirect:'error',
      signal:AbortSignal.timeout(5000),
    });
    if (auth.status >= 400 && auth.status < 500 && auth.status !== 429) return null;
    if (!auth.ok) throw Error('auth unavailable');
    const user = await auth.json();
    if (typeof user?.id !== 'string' || !user.id) throw Error('invalid auth response');
    // Only expiry of an already server-verified token is used, never decoded roles.
    let expiry: number;
    try {
      const segment=token.slice(7).split('.')[1].replace(/-/g,'+').replace(/_/g,'/');
      expiry=JSON.parse(atob(segment)).exp * 1000;
    } catch {
      return null;
    }
    if (!Number.isFinite(expiry) || expiry <= Date.now()) return null;
    if (identities.size >= 128) identities.clear();
    identities.set(token,{uid:user.id,expires:Math.min(expiry,Date.now()+5000)});
    return user.id;
  })();
  verifying.set(token,task);
  try { return await task; } finally { verifying.delete(token); }
}
Deno.serve(async request => {
  if (request.method === 'OPTIONS' && new URL(request.url).searchParams.get('path') === '/v1/routing') {
    return new Response(null, {status: 204, headers: cors});
  }
  if (request.method !== 'GET') return response(405);
  if (!serviceKey || !providerKey) return response(503);
  const token = request.headers.get('Authorization') ?? '';
  if (!token.startsWith('Bearer ') || token.length > 8192) return response(401);
  let plan: ReturnType<typeof upstream>;
  try { plan=upstream(new URL(request.url)); } catch { return response(400); }
  let uid:string | null;
  try { uid=await identity(token); } catch (error) { return failedDependency(error, 503); }
  if (uid === null) return response(401);
  const waypoints = plan.url.searchParams.get('waypoints');
  try {
    const quota=await fetch(project+'/rest/v1/rpc/orbita_map_budget_v2',{
      method:'POST',headers:{apikey:serviceKey,Authorization:'Bearer '+serviceKey,'Content-Type':'application/json'},
      body:JSON.stringify({p_user:uid,p_units:plan.units,p_kind:plan.payload,
        p_waypoints:waypoints === null ? null : waypoints.split(/[|,]/).map(Number)}),
      redirect:'error',signal:AbortSignal.timeout(5000)});
    if (!quota.ok) return response(503);
    const allowed = await quota.json();
    if (allowed === false) return response(429);
    if (allowed !== true) return response(503);
  } catch (error) {
    return failedDependency(error, 503);
  }
  try {
    const bytes = await (plan.payload === 'tile' ? tilePayload(plan) : requestPayload(plan));
    if (typeof bytes === 'number') return response(bytes);
    if (waypoints !== null) {
      // Preserve route previews while the tariff migration is pending or its store is unavailable.
      // Order creation independently requires fresh server-side evidence when the rate is enabled.
      await recordFareRoute(uid, waypoints, bytes).catch(() => {});
    }
    const type = plan.payload === 'tile' ? 'image/png' : 'application/json';
    return new Response(bytes,{headers:{...(plan.payload === 'route' ? cors : {}),
      'content-type':type,'cache-control':plan.payload === 'route' ? 'no-store' : 'private,max-age=60',
      'x-content-type-options':'nosniff'}});
  } catch (error) { return failedDependency(error, 502); }
});
