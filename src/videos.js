// The video pipeline. Each video walks five steps:
//   0 idea (typed on the page) -> 1 script (Claude Code on the PC) -> 2 improvement (ChatGPT, called from the PC)
//   -> 3 storyboard (Claude Code on the PC, builds the shorts-pipeline project) -> 4 render (make_short.py on the PC).
// Steps 1 and 2 stop and wait for a yes or a no from the page. Step 3 goes straight on to the render.
// Status of the current step: queue (waits for the PC), work (the PC is on it), ask (waits for a yes),
// done (the video is finished), fail (something broke; the page offers a retry), cancel (removed while working).
// The page talks to /api/videos (session cookie); the receiver on the PC talks to /api/agent (AGENT_TOKEN).
// Renders run one at a time: the server hands out a render only when no other video is rendering.

const json = (body, status = 200) => Response.json(body, { status, headers: { 'Cache-Control': 'no-store' } });
const nowIso = () => new Date().toISOString();
const clip = (v, n) => (v == null ? null : String(v).slice(0, n));
const AGENT_ONLINE_MS = 45e3;
const LOST_MS = 120e3;   // a job the PC stopped reporting on for this long is treated as lost (PC restarted)
const KIND = { 1: 'script', 2: 'gpt', 3: 'storyboard', 4: 'render' };
const MAX_ACTIVE = 8;

let ready = false;
async function ensure(db) {
  if (ready) return;
  await db.prepare(`CREATE TABLE IF NOT EXISTS videos (
    id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, idea TEXT NOT NULL,
    step INTEGER NOT NULL, status TEXT NOT NULL, progress REAL NOT NULL DEFAULT 0, act TEXT,
    script TEXT, script_en TEXT, fix TEXT, project TEXT, result TEXT, note TEXT,
    hidden INTEGER NOT NULL DEFAULT 0, created TEXT NOT NULL, updated TEXT NOT NULL)`).run();
  await db.prepare('CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL, updated TEXT NOT NULL)').run();
  ready = true;
}

const view = v => ({
  id: v.id, title: v.title, idea: v.idea, step: v.step, status: v.status, progress: v.progress, act: v.act,
  script: v.script, scriptEn: v.script_en, fix: v.fix, project: v.project, result: v.result, note: v.note,
  created: v.created, updated: v.updated,
});

// A short title from the idea: its first line, cut at a word.
function titleOf(idea) {
  const line = idea.split('\n')[0].trim();
  if (line.length <= 60) return line;
  const cut = line.slice(0, 60);
  return cut.slice(0, Math.max(30, cut.lastIndexOf(' '))) + '…';
}

// A folder name for the shorts-pipeline project: latin letters, digits and dashes.
const TRANSLIT = { а: 'a', б: 'b', в: 'v', г: 'g', д: 'd', е: 'e', ё: 'e', ж: 'zh', з: 'z', и: 'i', й: 'y', к: 'k', л: 'l', м: 'm', н: 'n', о: 'o', п: 'p', р: 'r', с: 's', т: 't', у: 'u', ф: 'f', х: 'h', ц: 'ts', ч: 'ch', ш: 'sh', щ: 'sch', ъ: '', ы: 'y', ь: '', э: 'e', ю: 'yu', я: 'ya' };
export function projectName(id, title) {
  const slug = String(title).toLowerCase().split('').map(c => TRANSLIT[c] ?? c).join('')
    .replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').split('-').slice(0, 4).join('-');
  return `v${id}-${slug || 'video'}`;
}

/* ---------------- what each step asks for ---------------- */

const RULES = `Правила канала (обязательны):
- Формат: вертикальный 3D-ролик 60–80 секунд, «ты сам это изобрёл».
- Строгая линейная история по порядку, без прыжков назад и пропусков эпох. Пример для самолётов: братья Райт → Первая мировая → между войнами → Вторая мировая → холодная война → 90-е → сегодня. Войны меняли технику сильнее всего, им по несколько шагов.
- Главное в ролике: гипнотический плавный морфинг одной версии в следующую. Один объект в кадре, детали съезжают, делятся, сливаются, вырастают; фон эпохи меняется под ним. Картинка меняется каждые 2–3 секунды, статичных кадров нет.
- Каждая строка: что нового в этом поколении и какая видимая проблема толкает к следующему.
- Голос только «ты», никогда третье лицо. Модели не называть вслух, годы на экране можно.
- Конец: развязка и вопрос зрителю «что дальше?» для комментариев.
- Каждый факт проверен. Каждая версия на экране это реальная машина, которая существовала, в правильном году. Причина каждого шага это настоящая историческая причина. Ничего не выдумывать.`;

function scriptPrompt(v) {
  return `Задача с дашборда видео-конвейера. Текущая папка: yt-video-transcripts.
Сначала прочитай _REFERENCE/BIBLE.md и _REFERENCE/STYLE_BIBLE.md. Они главные.
Напиши сценарий ролика по идее ниже.

${RULES}

ЯЗЫК: весь сценарий сразу пиши на английском, как носитель языка. Озвучка английская. Не пиши по-русски и не переводи с русского: думай и сочиняй сразу по-английски.
Файлы не создавай и не меняй. Ответ: только сценарий на английском, без вступлений и пояснений:
1) line "Title: ...";
2) numbered voice-over lines (what is spoken), 150–210 words in total;
3) era list: year, the real machine (exact name), what is on screen, how it morphs into the next one.

Идея (может быть на русском): ${v.idea}
${v.fix && v.script ? `\nПрошлая версия сценария (только для справки, если она на русском, не переводи её, пиши заново по-английски):\n${v.script}\n\nЧто поменять (это важнее всего): ${v.fix}` : ''}`;
}

// ChatGPT step: a fact-check and a tight edit of the English draft, per the channel's bible (real versions only, checked facts).
const GPT_SYSTEM = `You are the fact-checker and editor of a YouTube Shorts channel that makes 60-80 second vertical 3D "you just invented it" videos about how machines evolved.
You get a topic and a finished English draft script. Your job is to check it and fix it, not to rewrite it or make it longer.

The channel's rules (its "bible"):
- Every fact must be true and checkable. No invented events, numbers, problems or "firsts". If you are not sure a fact is true, cut it or replace it with one you are sure of.
- Every version of the machine shown on screen must be a real machine that once existed, in the right year, in strict chronological order, with no eras skipped. No made-up or "typical" composite versions.
- The problem that pushes each step must be the real historical reason for that change.
- Narration in "you", never third person; no model names in the voice-over (years may appear on screen). Hook in the first 3 seconds. Ends with a "what comes next?" question.
- 150-210 narrated words. Plain, short, spoken English. No purple prose, no filler, no extra adjectives.

How to edit:
- Keep the author's lines where they are correct and clear. Change a line only to fix a fact, a wrong or missing version, the order, or a weak hook or ending.
- Never add new scenes for colour. The narration may grow by at most 20% over the draft's word count, and only where it helps; staying the same length or shorter is fine.

Return Markdown only, in this order:
# <Title>
## Narration script
The numbered voice-over lines, final text.
## Versions on screen
Table: Line | Year | Real machine (exact name) | What visibly changes from the previous version | Source (a well-known reference: museum, book, encyclopedia page title)
## Fact check
One line per change you made: "Line N: <what was wrong> -> <what is now true>". If nothing was wrong, write "No factual changes."`;

function gptJob(v) {
  const user = `Topic: ${v.idea}

Draft script:
${v.script || '(none)'}
${v.fix && v.script_en ? `\nYour previous English version:\n${v.script_en}\n\nWhat to change (most important): ${v.fix}` : ''}`;
  return { system: GPT_SYSTEM, user };
}

function storyboardPrompt(v) {
  return `Задача с дашборда видео-конвейера. Текущая папка: yt-video-transcripts.
Сделай раскадровку и 3D-проект ролика в shorts-pipeline по утверждённому сценарию ниже. Рендер целиком НЕ запускай: его запустит дашборд после тебя.

Сначала прочитай _REFERENCE/BIBLE.md, _REFERENCE/STYLE_BIBLE.md и shorts-pipeline/README.md. Посмотри готовый проект shorts-pipeline/projects/planes_fighters как образец.
Проект: shorts-pipeline/projects/${v.project}. Если папки нет, скопируй projects/starter и удали в копии build/ и output/. Если папка есть, продолжай в ней.
Нужно: storyboard.md, script.json (голос en-US-AndrewNeural), parts/*.sculta, scenes.py.
Требования к картинке:
- Названия машин НИГДЕ не пиши: ни в кадре, ни в подписях, ни на табличках. На экране можно только год (и, если нужно, место или событие, например «Western Front»). Машину зритель узнаёт по форме.
- Больше деталей, никакого грубого low-poly: фаски на всех рёбрах брони (bevel), ряды заклёпок и болтов, сварные швы, люки с петлями, смотровые щели, траки гусениц отдельными звеньями, ведущие звёздочки с зубьями, катки с ободами, фары, инструмент и ящики на бортах, антенны, тросы. Броня из нескольких панелей, а не один ящик. Используй и дополняй детали в parts/*.sculta.
- Make visuals look better.
- Стилизация, не фотореализм. Плавные переходы с easing. Действие меняется каждые 2–3 секунды, статичных кадров и голых кубов нет. Фон каждой эпохи показывает её войну. Звуковые эффекты тише голоса.
- При проверке по sheet.jpg отдельно проверь: нет ли в кадре названий машин и нет ли «голых» коробок без деталей.
Проверка (дешёвая): запусти «py make_short.py projects/${v.project} --sheet» и открой ТОЛЬКО build/sheet.jpg (одна картинка со всеми шотами). Отдельные кадры и видео не открывай и полный рендер не запускай. Исправь явные ошибки и перепроверь только исправленные шоты: «--sheet --only s3,s7». Не больше двух кругов проверки; после второго круга остановись и перечисли в итоге, что осталось.

План, если есть инструмент списка задач (TodoWrite или TaskCreate): запиши шаги и отмечай выполненные, по нему дашборд показывает процент. Если инструмента нет, ничего об этом не пиши.
В конце итог на русском до 5 строк. Первой строкой ровно «СТАТУС: выполнено» или «СТАТУС: не выполнено».

Утверждённый сценарий:
${v.script_en || v.script}${v.fix ? `\n\nЭто переделка: папка проекта уже есть, исправь её, а не начинай с нуля. Что поменять (это важнее всего): ${v.fix}` : ''}`;
}

// Channel memory: every earlier video from the dashboard goes into each Claude/ChatGPT job, so an idea like
// "continue the last tank video, start where the previous episode ended" points at a real video.
function lastVersion(md) {
  // Last data row of the "Versions on screen" table of the ChatGPT result: the machine and year the video ends on.
  const part = String(md || '').split(/^##\s*Versions on screen.*$/mi)[1];
  if (!part) return null;
  const rows = part.split(/^##\s/m)[0].split('\n').map(l => l.trim())
    .filter(l => l.startsWith('|') && !/^\|[\s:|-]+\|$/.test(l) && !/\|\s*Line\s*\|/i.test(l));
  return rows.length ? rows[rows.length - 1].replace(/\s*\|\s*/g, ' | ').replace(/^ \| | \| $/g, '').trim() : null;
}

async function channelContext(db, v) {
  const rows = (await db.prepare(`SELECT id, title, idea, step, status, project, script, script_en, result, created FROM videos WHERE id <> ? AND hidden = 0 ORDER BY id DESC LIMIT 12`).bind(v.id).all()).results;
  if (!rows.length) return '';
  const stage = r => r.step === 4 && r.status === 'done' ? 'ролик готов' : ['', 'сценарий', 'ChatGPT', 'раскадровка', 'рендер'][r.step] || '';
  const items = rows.map((r, i) => {
    const end = lastVersion(r.script_en);
    const lines = [`### Видео №${r.id} (${String(r.created || '').slice(0, 10)}, ${stage(r)}): ${r.title || ''}`,
      `Идея: ${clip(r.idea, 300)}`,
      `Проект: shorts-pipeline/projects/${r.project}${r.result ? `, готовый ролик: ${r.result}` : ''}`];
    if (end) lines.push(`Последняя версия в ролике: ${end}`);
    // Full final script for the three newest videos; older ones only by summary (their files are on disk).
    if (i < 3 && (r.script_en || r.script)) lines.push(`Финальный сценарий:\n${clip(r.script_en || r.script, 3500)}`);
    return lines.join('\n');
  });
  return `

КОНТЕКСТ КАНАЛА: прошлые видео с дашборда, новые сверху. «Прошлая серия», «последний ролик», «продолжение» и т.п. в идее значат самое новое подходящее по теме видео из этого списка.
Если это продолжение: продолжай историю с той машины и того года, где закончилась прошлая серия (первый кадр начинается с её последней сцены), не повторяй уже показанные версии, держи тот же стиль. Если есть доступ к файлам, загляни в storyboard.md и script.json того проекта.
Другие, более старые проекты (не с дашборда) лежат в shorts-pipeline/projects/ (например tank, planes_*).

${items.join('\n\n')}`;
}

async function jobFor(db, v, renderJobs) {
  const kind = KIND[v.step];
  const base = { id: v.id, kind, title: v.title, project: v.project };
  if (kind === 'render') return { ...base, jobs: renderJobs };
  const ctx = await channelContext(db, v).catch(() => '');
  if (kind === 'script') return { ...base, prompt: scriptPrompt(v) + ctx };
  if (kind === 'gpt') {
    const g = gptJob(v);
    return { ...base, system: g.system, user: g.user + (ctx ? `\n\nChannel context (earlier videos, newest first; text may be in Russian). If the topic is a sequel, the script must continue from where the previous video ended and not repeat its versions:${ctx}` : '') };
  }
  return { ...base, prompt: storyboardPrompt(v) + ctx };
}

/* ---------------- page side ---------------- */

async function agentState(db) {
  const row = await db.prepare(`SELECT v FROM kv WHERE k = 'agent'`).first();
  const a = row ? JSON.parse(row.v) : null;
  return a ? { host: a.host, seen: a.seen, gpu: a.gpu, gpuLimit: a.gpuLimit, online: Date.now() - new Date(a.seen) < AGENT_ONLINE_MS } : null;
}

export async function handleVideos(request, env, url) {
  if (!env.DB) return json({ error: 'storage_not_attached' }, 503);
  await ensure(env.DB);
  const db = env.DB, parts = url.pathname.split('/').filter(Boolean); // api, videos, :id?, :action?

  if (parts.length === 2 && request.method === 'GET') {
    const { results } = await db.prepare('SELECT * FROM videos WHERE hidden = 0 ORDER BY id').all();
    return json({ videos: results.map(view), agent: await agentState(db), tokenSet: !!env.AGENT_TOKEN });
  }
  if (request.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);
  if (!(request.headers.get('Content-Type') || '').includes('application/json')) return json({ error: 'json_required' }, 415);
  const body = await request.json().catch(() => null) || {}, now = nowIso();

  if (parts.length === 2) {
    const idea = String(body.idea || '').trim();
    if (!idea) return json({ error: 'empty' }, 400);
    if (idea.length > 4000) return json({ error: 'too_long' }, 413);
    const active = await db.prepare(`SELECT COUNT(*) AS n FROM videos WHERE hidden = 0 AND status IN ('queue','work','ask')`).first();
    if (active.n >= MAX_ACTIVE) return json({ error: 'limit', max: MAX_ACTIVE }, 409);
    const title = titleOf(idea);
    const row = await db.prepare(`INSERT INTO videos (title, idea, step, status, created, updated) VALUES (?, ?, 1, 'queue', ?, ?) RETURNING *`)
      .bind(title, idea, now, now).first();
    await db.prepare('UPDATE videos SET project = ? WHERE id = ?').bind(projectName(row.id, title), row.id).run();
    return json({ video: view({ ...row, project: projectName(row.id, title) }) }, 201);
  }

  const id = +parts[2], action = parts[3];
  if (!Number.isInteger(id)) return json({ error: 'bad_id' }, 400);
  const v = await db.prepare('SELECT * FROM videos WHERE id = ?').bind(id).first();
  if (!v) return json({ error: 'not_found' }, 404);
  let res;
  if (action === 'yes') {
    // A yes on the script sends it to ChatGPT; a yes on ChatGPT's version starts the storyboard.
    if (v.status !== 'ask' || ![1, 2].includes(v.step)) return json({ error: 'not_applicable' }, 409);
    res = await db.prepare(`UPDATE videos SET step = step + 1, status = 'queue', progress = 0, act = NULL, fix = NULL, note = NULL, updated = ? WHERE id = ? AND status = 'ask'`).bind(now, id).run();
  } else if (action === 'no') {
    // A no redoes the same step, with the note of what to change.
    if (v.status !== 'ask' || ![1, 2].includes(v.step)) return json({ error: 'not_applicable' }, 409);
    const fix = String(body.fix || '').trim();
    if (!fix) return json({ error: 'empty' }, 400);
    res = await db.prepare(`UPDATE videos SET status = 'queue', progress = 0, act = NULL, fix = ?, note = NULL, updated = ? WHERE id = ? AND status = 'ask'`).bind(clip(fix, 2000), now, id).run();
  } else if (action === 'retry') {
    if (v.status !== 'fail') return json({ error: 'not_applicable' }, 409);
    res = await db.prepare(`UPDATE videos SET status = 'queue', progress = 0, act = NULL, note = NULL, updated = ? WHERE id = ? AND status = 'fail'`).bind(now, id).run();
  } else if (action === 'restoryboard') {
    // Back from the render to the storyboard, e.g. after new rules or to fix what the contact sheet shows.
    if (v.step !== 4 || v.status === 'work') return json({ error: 'not_applicable' }, 409);
    res = await db.prepare(`UPDATE videos SET step = 3, status = 'queue', progress = 0, act = NULL, fix = ?, note = NULL, result = NULL, updated = ? WHERE id = ? AND step = 4 AND status <> 'work'`)
      .bind(clip(String(body.fix || '').trim(), 2000) || null, now, id).run();
  } else if (action === 'stop') {
    // Stops the current step; the receiver kills the job on its next poll. "Повторить" starts it again.
    res = await db.prepare(`UPDATE videos SET status = 'fail', note = 'Остановлено тобой. Нажми «Повторить», чтобы начать шаг заново.', updated = ? WHERE id = ? AND status IN ('queue','work')`).bind(now, id).run();
  } else if (action === 'hide') {
    // Removing a video that the PC works on stops that work first; the receiver sees "cancel" on its next poll.
    res = await db.prepare(`UPDATE videos SET hidden = 1, status = CASE WHEN status IN ('queue','work') THEN 'cancel' ELSE status END, updated = ? WHERE id = ?`).bind(now, id).run();
  } else return json({ error: 'unknown_action' }, 404);
  return res.meta.changes ? json({ ok: true }) : json({ error: 'not_applicable' }, 409);
}

/* ---------------- receiver side ---------------- */

export async function handleAgent(request, env, url) {
  if (!env.DB) return json({ error: 'storage_not_attached' }, 503);
  if (request.method !== 'POST') return json({ error: 'method_not_allowed' }, 405);
  await ensure(env.DB);
  const db = env.DB, body = await request.json().catch(() => null) || {}, now = nowIso();
  const path = url.pathname.slice('/api/agent/'.length);

  // Heartbeat + the next job + what to stop, every few seconds.
  // body: {host, running: [video ids], capacity, gpu, gpuLimit, renderJobs}
  if (path === 'poll') {
    const running = Array.isArray(body.running) ? body.running.filter(Number.isInteger) : [];
    const gpu = Number.isFinite(body.gpu) ? Math.max(0, Math.min(100, Math.round(body.gpu))) : null;
    const gpuLimit = Number.isFinite(body.gpuLimit) ? Math.round(body.gpuLimit) : null;
    await db.prepare(`INSERT INTO kv (k, v, updated) VALUES ('agent', ?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v, updated = excluded.updated`)
      .bind(JSON.stringify({ host: clip(body.host, 60), seen: now, gpu, gpuLimit, running: running.length }), now).run();

    // Work the server thinks the PC has, but the PC does not report: the PC restarted or the receiver died.
    const held = (await db.prepare(`SELECT id FROM videos WHERE status = 'work' AND updated < ?`).bind(new Date(Date.now() - LOST_MS).toISOString()).all()).results;
    for (const r of held) if (!running.includes(r.id)) {
      await db.prepare(`UPDATE videos SET status = 'fail', note = 'ПК перестал отвечать (перезагрузка?). Нажми «Повторить».', updated = ? WHERE id = ? AND status = 'work'`).bind(now, r.id).run();
    }

    let job = null;
    if (Number.isInteger(body.capacity) && body.capacity > 0) {
      // Oldest waiting video first. A render waits while another video renders.
      const rendering = await db.prepare(`SELECT id FROM videos WHERE step = 4 AND status = 'work'`).first();
      const next = await db.prepare(`SELECT * FROM videos WHERE status = 'queue' AND hidden = 0 ${rendering || body.renderBusy ? 'AND step <> 4' : ''} ORDER BY updated LIMIT 1`).first();
      if (next) {
        const r = await db.prepare(`UPDATE videos SET status = 'work', progress = 0, act = NULL, note = NULL, updated = ? WHERE id = ? AND status = 'queue' RETURNING *`).bind(now, next.id).first();
        if (r) job = await jobFor(db, r, Number.isInteger(body.renderJobs) ? body.renderJobs : 2);
      }
    }
    const cancel = running.length
      ? (await db.prepare(`SELECT id FROM videos WHERE (status <> 'work' OR hidden = 1) AND id IN (${running.map(() => '?').join(',')})`).bind(...running).all()).results.map(r => r.id)
      : [];
    return json({ job, cancel });
  }

  // Progress or result of one job: POST /api/agent/videos/:id {kind, status: work|done|fail, progress?, act?, result?, note?}
  const m = path.match(/^videos\/(\d+)$/);
  if (!m) return json({ error: 'not_found' }, 404);
  const id = +m[1], v = await db.prepare('SELECT * FROM videos WHERE id = ?').bind(id).first();
  if (!v) return json({ error: 'not_found' }, 404);
  if (v.status !== 'work' || (body.kind && body.kind !== KIND[v.step])) return json({ ok: false, status: v.status }); // stopped or moved on meanwhile
  const progress = Number.isFinite(body.progress) ? Math.max(0, Math.min(100, body.progress)) : v.progress;

  if (body.status === 'work') {
    await db.prepare('UPDATE videos SET progress = ?, act = COALESCE(?, act), updated = ? WHERE id = ?')
      .bind(progress, clip(body.act, 200), now, id).run();
  } else if (body.status === 'fail') {
    await db.prepare(`UPDATE videos SET status = 'fail', note = ?, result = COALESCE(?, result), updated = ? WHERE id = ?`)
      .bind(clip(body.note, 300) || 'Шаг не выполнен', clip(body.result, 4000), now, id).run();
  } else if (body.status === 'done') {
    const text = String(body.result || '').trim();
    if (v.step === 1) {
      if (!text) return json({ error: 'empty_result' }, 400);
      const name = text.match(/^\s*(?:\*\*)?(?:Title|Название)(?:\*\*)?:\s*(?:\*\*)?(.+?)(?:\*\*)?\s*$/m);
      await db.prepare(`UPDATE videos SET status = 'ask', progress = 100, act = NULL, script = ?, title = COALESCE(?, title), updated = ? WHERE id = ?`)
        .bind(clip(text, 20000), name ? clip(name[1].trim(), 120) : null, now, id).run();
    } else if (v.step === 2) {
      if (!text) return json({ error: 'empty_result' }, 400);
      await db.prepare(`UPDATE videos SET status = 'ask', progress = 100, act = NULL, script_en = ?, updated = ? WHERE id = ?`).bind(clip(text, 40000), now, id).run();
    } else if (v.step === 3) {
      // Claude Code says in its first line whether the storyboard is really done.
      if (text.includes('СТАТУС: не выполнено')) {
        await db.prepare(`UPDATE videos SET status = 'fail', note = 'Claude Code не закончил раскадровку', result = ?, updated = ? WHERE id = ?`).bind(clip(text, 4000), now, id).run();
      } else {
        await db.prepare(`UPDATE videos SET step = 4, status = 'queue', progress = 0, act = NULL, fix = NULL, result = ?, updated = ? WHERE id = ?`).bind(clip(text.replace('СТАТУС: выполнено', '').trim(), 4000), now, id).run();
      }
    } else {
      await db.prepare(`UPDATE videos SET status = 'done', progress = 100, act = NULL, result = ?, note = ?, updated = ? WHERE id = ?`)
        .bind(clip(text, 1000), clip(body.note, 300), now, id).run();
    }
  } else return json({ error: 'bad_status' }, 400);
  return json({ ok: true });
}
