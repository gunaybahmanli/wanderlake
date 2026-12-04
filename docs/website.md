# Website

The Next.js site: pages, data flow, rendering, tests and deploys. Back to the [README](../README.md).

## Website

The website (https://wanderlake.vercel.app) is a Next.js app (App Router, TypeScript, plain CSS) in [`web/`](../web/), deployed on Vercel. The Vercel project and its environment variables are managed by OpenTofu in `infra/tofu`.

| Page | What it shows |
|---|---|
| `/` | Short intro and "Good to visit this month": cities ranked by their share of pleasant days in the current month |
| `/explore` | A card per city (country and flag, today's weather, best months, currency) with filters for region, travel month and currency; filters live in the URL query (`/explore?region=Asia&month=5`), so links can be shared, and the form works without JavaScript |
| `/cities/<id>` | Facts (country, region, population, time zone, languages, currency, elevation and its source), today's weather, the 7-day forecast, the best months, a climate chart, a currency converter, and UK travel advice (alert badge, summary, last update, link to GOV.UK) |
| `/about` | How the pipeline works, data sources and licences, and when the data was last updated (`api.last_updated`, also in the footer) |

Plus `sitemap.xml`, `robots.txt` and per-page titles and descriptions.

- **Currency converter** (client component): from AZN to the city's currency by default (AZN to USD for Baku), with a swap button, every available currency, and a validated amount. It shows the result, the rate, the date of the rate and its source (ECB; CBAR for AZN pairs, direct where CBAR publishes the other currency). The server page passes the latest rows of `fct_exchange_rate` (the conversion matrix of the newest date) to the browser as plain numbers: no API call or key in the browser.
- **City photos:** city cards (home, explore) and the city page header show the city's photo from `api.city_images`. `next/image` reserves the space and picks the right size, but the browser loads Wikimedia's own thumbnails (330, 500, 960 or 1280 px wide) directly through a custom loader that accepts only `upload.wikimedia.org/wikipedia/commons/` URLs: the server-side optimiser fetched as `node` and Wikimedia answered with 429 ([ADR-0011](adr/0011-city-images-from-wikimedia-commons-via-wikidata.md)). Copies in our own storage with full optimisation are planned for phase 2, when galleries arrive. Credits are always shown: author, licence (linked) and "via Wikimedia Commons" (linked to the file page). Without a photo, the neutral placeholder is shown.
- **Climate chart:** a hand-built SVG rendered on the server (no chart library, no JavaScript): average high and low temperature per month as lines and rainy days as bars, with the best months highlighted. A compact layout replaces the wide one on small screens, and the same numbers are available as a table ("Show the data as a table"). Colours meet 3:1 contrast in the light and dark themes.

**Data flow:** gold tables (prod lakehouse) -> nightly [prod pipeline](pipelines.md#production-pipeline-github-actions) publish -> Supabase schema `api` (read-only REST API, [ADR-0010](adr/0010-serve-site-from-supabase-rest-with-read-only-rls.md)) -> Next.js on Vercel. The data layer in [`web/lib/data/`](../web/lib/data/) reads Supabase **on the server only** (`server-only`; `SUPABASE_URL` and `SUPABASE_ANON_KEY`, not `NEXT_PUBLIC_*`), so the key never reaches browsers.

- **Rendering:** every page is prerendered at build time, including the 10 city pages, and the data behind them is refreshed in the background at most once an hour (incremental static regeneration through `"use cache"` and the `cacheLife` profile `data` in `next.config.ts`). A visit never waits for Supabase; a page is at most about an hour behind a publish.
- **When Supabase is down:** cached pages keep serving their last good version (up to 7 days); a page with nothing cached shows "Data temporarily unavailable" instead of failing; a build without data fails on purpose, so Vercel keeps the previous deployment.
- **Fixture mode:** `DATA_SOURCE=fixture` uses a small built-in sample (3 cities, [`web/lib/data/fixtures.ts`](../web/lib/data/fixtures.ts)) instead of Supabase. CI builds and tests this way, without secrets.
- **Tests:** Vitest unit tests for the data helpers, the conversion math (including AZN pairs and inverse consistency) and the chart scales; Playwright end-to-end tests ([`web/e2e/`](../web/e2e/)) for the home page, the explore filters, the converter, the climate chart and the 404 page, run by the CI job "Web e2e" against a fixture build (Chromium only, browsers cached).

Run it locally (Node.js 26; the local data stack is not needed, keep it stopped):

```bash
make web-install   # npm ci in web/
make web-env       # write web/.env.local (Supabase URL and anon key) from the root .env
make web-dev       # http://localhost:3000, real data
make web-lint      # ESLint
make web-test      # unit tests (Vitest): data helpers and fixtures
make web-e2e       # optional: end-to-end tests (Playwright, Chromium) on a fixture build, in the official Playwright image
make web-build     # production build (real data; DATA_SOURCE=fixture to build without Supabase)
```

How deploys work:

- **Push or merge to `main`:** production deployment at https://wanderlake.vercel.app.
- **Pull requests and other branches:** a preview deployment; the Vercel bot posts the link on the PR. Previews require a Vercel login (Standard Protection), production is public.
- **Environment variables:** `SUPABASE_URL` and `SUPABASE_ANON_KEY` for production and preview come from OpenTofu (`vercel_project_environment_variable`). The key is write-only there: it is sent to Vercel but never stored in OpenTofu state. After rotating it, bump `supabase_anon_key_version` and run `make tofu-plan` / `make tofu-apply`.
- **Only when `web/` changes:** an ignored build step skips Vercel builds for commits that do not touch `web/`.
- The footer shows the deployed commit (`VERCEL_GIT_COMMIT_SHA`), or `local` outside Vercel.
