import { hasSession, passwordMatches, agentMatches, sessionCookie, clearCookie } from './auth.js';
import { handleVideos, handleAgent } from './videos.js';

// Everything is private except the login page and the login endpoint.
const OPEN = new Set(['/login', '/login.html', '/tokens.css', '/base.css']);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    // The session cookie is Secure, so over plain http a correct password signs nobody in: always move to https.
    if (url.protocol === 'http:' && !env.LOCAL_DEV) {   // LOCAL_DEV=1 in .dev.vars for wrangler dev
      url.protocol = 'https:';
      return Response.redirect(url.toString(), 301);
    }
    // No password configured: stay closed rather than serve the dashboard to anyone.
    if (!env.DASH_PASSWORD) {
      return new Response('Пароль не задан. Добавьте секрет DASH_PASSWORD в настройках Worker в Cloudflare.', { status: 503, headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
    }
    // Public: says only what is configured; used to check a deploy without logging in.
    if (url.pathname === '/api/health') {
      return Response.json({ ok: true, storage: !!env.DB, agent: !!env.AGENT_TOKEN });
    }
    if (url.pathname === '/api/login' && request.method === 'POST') {
      const form = await request.formData().catch(() => null);
      const given = form ? String(form.get('password') || '') : '';
      // Phone keyboards add a space after a pasted or suggested word: accept the password with stray spaces around it.
      if (given && (await passwordMatches(given, env) || await passwordMatches(given.trim(), env))) {
        return new Response(null, { status: 303, headers: { Location: new URL('/', url).toString(), 'Set-Cookie': await sessionCookie(env) } });
      }
      await new Promise(r => setTimeout(r, 1000)); // slow down guessing
      return new Response(null, { status: 303, headers: { Location: new URL('/login?e=1', url).toString() } });
    }
    if (url.pathname === '/api/logout') {
      return new Response(null, { status: 303, headers: { Location: new URL('/login', url).toString(), 'Set-Cookie': clearCookie } });
    }
    // The receiver on the PC: its own secret, never the dashboard password.
    if (url.pathname.startsWith('/api/agent/')) {
      if (!env.AGENT_TOKEN) return Response.json({ error: 'agent_token_not_set' }, { status: 503 });
      if (!await agentMatches(request, env)) return Response.json({ error: 'unauthorized' }, { status: 401 });
      return handleAgent(request, env, url);
    }
    const authed = await hasSession(request, env);
    if (url.pathname.startsWith('/api/videos') && authed) return handleVideos(request, env, url);
    if (OPEN.has(url.pathname) || authed) {
      const res = await env.ASSETS.fetch(request);
      const out = new Response(res.body, res);
      out.headers.set('Cache-Control', 'no-store');
      out.headers.set('X-Robots-Tag', 'noindex');
      out.headers.set('Strict-Transport-Security', 'max-age=15552000');
      return out;
    }
    if (url.pathname.startsWith('/api/')) return new Response('{"error":"unauthorized"}', { status: 401, headers: { 'Content-Type': 'application/json' } });
    return Response.redirect(new URL('/login', url).toString(), 302);
  },
};
