# Jay Chat: move the public web to jaychat.app

Status: implemented on `feat/jaychat-domain`, not deployed. Owner decisions 2026-12-08.

## Decisions

| Topic | Decision |
|---|---|
| Store name | "Jay Chat" (the home screen icon label stays "Jay") |
| Presentation site | `https://jaychat.app` and `www.` (GitHub Pages of zcloudcz/Jay, source `site/`, custom domain from `site/CNAME`) |
| Web app | `https://app.jaychat.app` = existing SWA `calltype-beta-web` incl. `/legal`, `/help`, `/bots`, `/admin` |
| API | `https://api.jaychat.app` = same App Service as `https://calltype-beta-zahy.azurewebsites.net`; BOTH keep working |
| Old host | `jay.zcloud.cz` stays as an alias for now, will be switched off soon, so no reference to it may remain in user-facing or functional code |
| Contact | `info@zcloud.cz` unchanged |
| Site languages | Two static pages, Czech at `/`, English at `/en/`, `hreflang` links and a visible language switch. Reason: works without JavaScript, no cookie or storage for the choice, each language is indexable and shareable. |
| Apple app id | ASC id `6820712543` (docs/acceptance/ios-testflight.md), link `https://apps.apple.com/app/id6820712543`; it 404s until the review passes |

## Inventory (jay.zcloud.cz, before the change)

- App code: `legalBaseUrl` (legal_links.dart), `botScriptsBaseUrl` (new_bot_command.dart), `channelRuleUrl` (core channel_dtos.dart), `Rules.url` (jay_admin models.dart), comment in router.dart.
- Static pages in `src/client/calltype/web/`: legal/*, help/bots-*.html (also the `--api` examples with the azurewebsites host).
- Bots/infra: `infra/bots/jay-new-bot.sh|ps1` (default API), `infra/bots/README.md`, `llm_bridge/README.md`, `llm-bridge-release.yml` comment.
- Docs: README, CLAUDE.md, docs/store/listing.md, jay_admin README/pubspec, ModerationEndpoints comment, acceptance/ops docs (historic records are left alone).
- `www/` (older concept site): link in `index.html` and `verify.mjs`.
- Tests asserting those URLs.

## API base URL readers (`CALLTYPE_API_BASE_URL`, GitHub repository variable set by the parent)

`deploy.yml` (client builds, jay_admin build, `apiBaseUrl` in the generated config, smoke test `/health`, `/health/ready`), `ios-testflight.yml`, `android-play.yml`, `windows-release.yml` (each validates it and passes `--dart-define=API_BASE_URL`), `ci.yml` (sanity build uses an `.invalid` host), `jay_admin/lib/config.dart`. The app reads `API_BASE_URL` in `lib/main.dart` and `new_bot_command.dart`. No code default points at azurewebsites other than the bot scripts (changed here).

## Host-specific configuration review

| Item | Result | Needs a store release? |
|---|---|---|
| iOS associated domains / Android app links | None configured. Android filters only the custom schemes `calltype://channel` and `calltype://bot`; invites are `ct://`. Unchanged. | no |
| Web manifest `start_url: "."`, push service worker scope `/push/` | Relative, host independent | no |
| Web push subscriptions | Bound to the origin of the page. Users of `jay.zcloud.cz` must resubscribe on `app.jaychat.app` (new origin, also new local storage, so the web identity does not move: say so) | web only |
| Server CORS `Cors:AllowedOrigins` (App Service setting) | MUST contain `https://app.jaychat.app` in addition to `https://jay.zcloud.cz` (parent, Azure setting). No server code change. | no |
| Clients built with the new API URL | The next TestFlight, Play and Windows builds pick up `https://api.jaychat.app` from the variable. Installed apps keep the azurewebsites URL, which keeps working. | store release only to move installed apps; not required |
| In-app legal links, channel rule links, bot command URLs | Change in this branch (compile-time constants) | yes, for installed apps; old URLs keep working while the alias lives |
| Store listing URLs (privacy, support, delete account) | Update in the consoles to `app.jaychat.app` before `jay.zcloud.cz` is switched off | console edit |

## Plan

1. This spec.
2. `site/` presentation site (static, cs + en, no build), checker `site/check.py`.
3. Workflow `.github/workflows/landing-deploy.yml`.
4. Reference move (list above), tests updated.
5. Verify (`~/.hermes/cache/scratch/jaychat-domain-code/verify.sh`).

## Acceptance

- `grep -rn jay.zcloud.cz` finds only historic docs, security docs and this spec.
- Bot scripts default to `https://api.jaychat.app`; `--api` with the old host still works; scripts are fetchable from either web host.
- Site checker: all internal links, anchors and images resolve, WebP total below 2.5 MB, no em dash, no external requests.
- App analyze clean, app and core tests green, web build ok, `infra/bots/test-scripts.sh` green, `actionlint` clean.
- Deploy steps for the parent: secret `AZURE_STATIC_WEB_APPS_API_TOKEN_LANDING`, variable `CALLTYPE_API_BASE_URL=https://api.jaychat.app`, custom domains and CORS in Azure, DNS at WEDOS.
