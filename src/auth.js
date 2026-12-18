// One account, one password. The password lives only in the Cloudflare secret DASH_PASSWORD.
// A session is a signed cookie: "<expiry>.<hmac>", signed with the password itself,
// so changing the password signs everyone out.

const COOKIE = 'dash_s';
const DAYS = 30;
const enc = new TextEncoder();

async function sign(password, message) {
  const key = await crypto.subtle.importKey('raw', enc.encode(password), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign('HMAC', key, enc.encode(message));
  return [...new Uint8Array(sig)].map(b => b.toString(16).padStart(2, '0')).join('');
}

// Compare without leaking where the strings differ.
function sameString(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function passwordMatches(given, env) {
  const [a, b] = await Promise.all([sign('compare', given), sign('compare', env.DASH_PASSWORD)]);
  return sameString(a, b);
}

export async function sessionCookie(env) {
  const exp = Date.now() + DAYS * 864e5;
  const value = `${exp}.${await sign(env.DASH_PASSWORD, 'session:' + exp)}`;
  return `${COOKIE}=${value}; Path=/; Max-Age=${DAYS * 86400}; HttpOnly; Secure; SameSite=Lax`;
}

export const clearCookie = `${COOKIE}=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax`;

export async function hasSession(request, env) {
  const m = (request.headers.get('Cookie') || '').match(new RegExp('(?:^|;\\s*)' + COOKIE + '=(\\d+)\\.([0-9a-f]{64})'));
  if (!m || +m[1] < Date.now()) return false;
  return sameString(m[2], await sign(env.DASH_PASSWORD, 'session:' + m[1]));
}

// The receiver on Egor's PC is not a browser: it sends the secret AGENT_TOKEN as a bearer token.
export async function agentMatches(request, env) {
  const m = (request.headers.get('Authorization') || '').match(/^Bearer (.+)$/);
  if (!m || !env.AGENT_TOKEN) return false;
  const [a, b] = await Promise.all([sign('compare', m[1]), sign('compare', env.AGENT_TOKEN)]);
  return sameString(a, b);
}
