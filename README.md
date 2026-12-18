# Видео-конвейер

Личная панель для 3D-шортсов. Каждое видео идёт строкой из пяти шагов:

1. **Идея**: пишешь тему на сайте.
2. **Сценарий**: Claude Code на ПК пишет черновик по `_REFERENCE/BIBLE.md`. Ты жмёшь «Да» или «Нет» с правкой.
3. **Улучшение**: ChatGPT делает финальный английский сценарий (как prompt-max). Снова «Да» или «Нет».
4. **Раскадровка**: Claude Code на ПК делает проект в `shorts-pipeline/projects/v<N>-<тема>` и проверяет кадры (`--sheet`).
5. **Рендер**: `py make_short.py projects/<проект>` на ПК. Рендер идёт строго по одному видео.

Большой «+» внизу добавляет ещё одно видео. Видео идут параллельно, рендер ждёт очереди.

## Части

- `public/` страница (дизайн: Hallmark, тема Midnight) и вход.
- `src/worker.js` вход по паролю, `src/auth.js` cookie и токен приёмщика, `src/videos.js` видео, шаги, очередь, API для приёмщика.
- `receiver/` приёмщик для Windows: забирает шаги и запускает их на ПК. `gpt.py` вызывает ChatGPT.

Хостинг: Cloudflare Worker + D1. Код дашборда взят из `mocrenco/mocrenco-dashboard` (вход, база, протокол приёмщика).

## Запуск

1. Сайт: https://video.sohlea.de (старый дашборд остаётся на sohlea.de). Cloudflare: Workers & Pages, Create, Import a repository, выбрать этот репозиторий. Деплой идёт сам при push в `main`.
2. Worker, Settings, Variables and Secrets: секрет `DASH_PASSWORD` (пароль входа).
3. На ПК: скопировать папку `receiver` куда угодно, в `settings.json` вписать адрес сайта в `url`, запустить `install.cmd`. Он создаст токен и скопирует его в буфер: вставить в Cloudflare секретом `AGENT_TOKEN`, затем запустить `install.cmd` ещё раз.

Ключ ChatGPT нужен только на ПК: переменная `OPENAI_API_KEY`, та же, что у prompt-max. Модель берётся из первой строки `gen.py` prompt-max, или из `gptModel` в `settings.json`.

## settings.json приёмщика

- `videoRoot`: папка `yt-video-transcripts` (в ней `_REFERENCE` и `shorts-pipeline`).
- `model`: модель Claude Code для всех шагов и их помощников (Opus 5.5). `scriptArgs`, `storyboardArgs`: свои флаги для шага (effort medium и high).
- `maxParallel`: сколько шагов сразу (рендер всё равно один).
- `renderJobs`: сколько процессов Blender в одном рендере. Меньше = легче для ПК. По умолчанию 2.
- `gpuLimit`: порог GPU, который показывает сайт.
- `maxMinutes`, `renderMaxMinutes`: после этого шаг останавливается.

## Локальная проверка

`.dev.vars`: `DASH_PASSWORD=...`, `AGENT_TOKEN=...`, `LOCAL_DEV=1`. Затем `npx wrangler dev --port 8799`. После проверки удалить `.dev.vars` и `.wrangler`.
