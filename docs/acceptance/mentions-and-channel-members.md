# Zmínky jménem, členové kanálu, konverzace botů v kanálu - přejímka

Statusy: PASS / FAIL / BLOCKED / NOT_RUN / NOT_BUILT. PASS jen pro skutečně provedený scénář.
NOT_BUILT = čeká na UI (widgety píše Codex, seznam v `ui-todo.md` pipeline).
Spec: `docs/superpowers/specs/2026-12-15-mentions-and-channel-members.md`. Větev `feat/mentions`, aplikace 1.4.0.

Osoby: M = vlastník prostoru S (telefon, primární), W = web propojený s M, B = další člověk v S, Echo = bot v S.
Kanály: #general (otevřený, výchozí), #board (soukromý, založil M).

## Automatické ověření

Počty jsou z cíleného běhu na této větvi (jen soubory, které větev přidává nebo mění).

| Co | Stav |
| --- | --- |
| Protokol: `calltype_protocol/test/messaging/mentions_test.dart` (15 testů) | PASS |
| Core: `calltype_core/test/spaces/space_service_test.dart` (47 testů) | PASS |
| App: `mention_flow_test`, `mentions_test`, `space_flow_test`, `integrated_story_test`, `test/l10n` (101 testů), `flutter analyze` bez nálezu | PASS |
| Boti: `calltype_bot/test/mentions_test.dart`, `group_topics_test.dart` (23 testů) | PASS |
| Mosty: `a2a_bridge` (75 testů), `llm_bridge` (337 testů), `hermes_bridge` `hermes_bridge_test` + `agent_messaging_test` (49 testů; v plném běhu jednou spadl časový test "slow turn", samostatně prošel) | PASS |
| Server: `SpaceChannelsTests` (17 testů, 2 nové testy: bot dostává zprávy kanálu a nastavení až po přidání do kanálu; správce soukromého kanálu přidá lidi i boty) | PASS |
| Živě proti místnímu API: `jay_agent/test/e2e/channel_bot_e2e_test.dart` (core klient + skutečný server + skutečný `calltype_bot`: R1, R2, R3 v jednom příběhu) | PASS |
| Widgety (našeptávač, štítek zmínky, členové kanálu, položka menu) | NOT_BUILT |
| Sestavení iOS, Android, Windows, web | NOT_RUN |

## Ruční scénáře

| # | Scénář | Očekávání | Stav |
| --- | --- | --- | --- |
| C1 | UI: M otevře detail #general, sekce Boti | Echo v kanálu není, nabídne se "Přidat bota" | NOT_BUILT |
| C2 | UI: M přidá Echo do #general | Echo je v sekci Boti; zpráva "@Echo ahoj" dostane odpověď | NOT_BUILT |
| C3 | UI: M v #board přidá B a Echo | Oba jsou v seznamu; B hned vidí název kanálu a může psát | NOT_BUILT |
| C4 | UI: detail #general, sekce Lidé | Poznámka, že v kanálu jsou všichni z prostoru; žádné "Přidat lidi" | NOT_BUILT |
| C5 | UI: tentýž detail na W (propojený web) | Seznam je vidět, akce chybí, je vidět upozornění "jen z telefonu" | NOT_BUILT |
| C6 | UI: M odebere B z #board | B kanál ztratí; klíč kanálu se vymění | NOT_BUILT |
| K1 | UI: v #general menu > Konverzace botů | Otevře se nastavení kanálu, Zpět vrátí do kanálu | NOT_BUILT |
| K2 | M zapne "Odpovídat bez zmínky" a uloží; napíše do #general "kolik je hodin" bez @ | Echo odpoví (je členem kanálu, viz C2) | NOT_BUILT |
| K3 | B (není správce kanálu) otevře totéž nastavení | Jen pro čtení | NOT_BUILT |
| K4 | Druhý bot v kanálu napíše zprávu bez zmínky | Echo neodpoví (boti zmínku potřebují dál) | NOT_RUN |
| Z1 | UI: M má kontakt Echo přejmenovaný na "Robot". Napíše `@rob` | Řádek "Robot", pod ním "Echo · CT-..." | NOT_BUILT |
| Z2 | M vybere Robot a odešle "ahoj @Robot" | Echo odpoví (zmínka jde přes id) | NOT_BUILT |
| Z3 | UI: tutéž zprávu vidí B, který má Echo pod jménem z profilu | Štítek `@Echo`; M vidí `@Robot` | NOT_BUILT |
| Z4 | UI: ťuknutí na štítek | Otevře se daný člen | NOT_BUILT |
| Z5 | Tutéž zprávu vidí zařízení s 1.3.0 | Text "ahoj @Robot" bez štítku, nic se nerozbije | NOT_RUN |
| Z6 | Agent (Hermes, llm_bridge) odpoví v kanálu "@Martin hotovo" (profilové jméno M) | M dostane zmínku (oznámení, štítek po dodání UI) | NOT_RUN |
| Z7 | Agent dostane zprávu "ahoj @Robot" | V jeho vstupu stojí `@Echo (CT-...)` | NOT_RUN |
| Z8 | Dva členové se stejným profilovým jménem, agent napíše to jméno s @ | Nikdo není zmíněn, text odejde, jak je | NOT_RUN |
| Z9 | Úprava zprávy tak, že jméno zmizí | Štítek zmizí u všech | NOT_BUILT |
| Z10 | Záloha a obnova, přenos historie na nové zařízení | Štítky u starých zpráv zůstanou | NOT_BUILT |

## Co je třeba po vydání

- Boti běžící na starém `calltype_bot` (jay-bridge na zahy-dev, most Ops na Hostingeru, `~/.jay-bots/*`) píší zmínky dál jen jako text a agentům dál radí `@CT-` kódy, dokud se neaktualizují.
- Vlastník musí bota do kanálu jednou přidat (C2); být v prostoru nestačí.
