# Zmínky jménem, členové kanálu, konverzace botů v kanálu - přejímka

Statusy: PASS / FAIL / BLOCKED / NOT_RUN. PASS jen pro skutečně provedený scénář.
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
| Widgety: `message_input_mentions_test`, `bot_talk_test`, `space_screens_test`, `space_join_ui_flow_test` a `test/l10n` (114 testů), `flutter analyze` bez nálezu, 19 jazyků bez chybějících překladů | PASS |
| Opravy po revizi 1 (cílený běh): app `mention_flow_test` + `mentions_test` + `message_input_mentions_test` (35 testů), `chat_controller_test` + `thread_flow_test` + `message_input_composer_test` (37 testů), `calltype_bot/test/mentions_test.dart` (10 testů), `hermes_bridge/test/steering_test.dart` (9 testů), `flutter analyze` a `dart analyze` botů bez nálezu | PASS |
| Živě po revizi 1: tentýž e2e test proti místnímu API; bot má v mezipaměti staré nastavení a změnu se dozví jen ze serverové zprávy `GroupChanged` (žádné ruční zahození mezipaměti) | PASS |
| Sestavení iOS, Android, Windows, web | NOT_RUN |

## Ruční scénáře

| # | Scénář | Očekávání | Stav |
| --- | --- | --- | --- |
| C1 | UI: M otevře detail #general, sekce Boti | Echo v kanálu není, nabídne se "Přidat bota" | NOT_RUN |
| C2 | UI: M přidá Echo do #general | Echo je v sekci Boti; zpráva "@Echo ahoj" dostane odpověď | NOT_RUN |
| C3 | UI: M v #board přidá B a Echo | Oba jsou v seznamu; B hned vidí název kanálu a může psát | NOT_RUN |
| C4 | UI: detail #general, sekce Lidé | Poznámka, že v kanálu jsou všichni z prostoru; žádné "Přidat lidi" | NOT_RUN |
| C5 | UI: tentýž detail na W (propojený web) | Seznam je vidět, akce chybí, je vidět upozornění "jen z telefonu" | NOT_RUN |
| C6 | UI: M odebere B z #board | B kanál ztratí; klíč kanálu se vymění | NOT_RUN |
| K1 | UI: v #general menu > Konverzace botů | Otevře se nastavení kanálu, Zpět vrátí do kanálu | NOT_RUN |
| K2 | M zapne "Odpovídat bez zmínky" a uloží; napíše do #general "kolik je hodin" bez @ | Echo odpoví (je členem kanálu, viz C2) | NOT_RUN |
| K3 | B (není správce kanálu) otevře totéž nastavení | Jen pro čtení | NOT_RUN |
| K4 | Druhý bot v kanálu napíše zprávu bez zmínky | Echo neodpoví (boti zmínku potřebují dál) | NOT_RUN |
| Z1 | UI: M má kontakt Echo přejmenovaný na "Robot". Napíše `@rob` | Řádek "Robot", pod ním "Echo · CT-..." | NOT_RUN |
| Z2 | M vybere Robot a odešle "ahoj @Robot" | Echo odpoví (zmínka jde přes id) | NOT_RUN |
| Z3 | UI: tutéž zprávu vidí B, který má Echo pod jménem z profilu | Štítek `@Echo`; M vidí `@Robot` | NOT_RUN |
| Z4 | UI: ťuknutí na štítek | Otevře se daný člen | NOT_RUN |
| Z5 | Tutéž zprávu vidí zařízení s 1.3.0 | Text "ahoj @Robot" bez štítku, nic se nerozbije | NOT_RUN |
| Z6 | Agent (Hermes, llm_bridge) odpoví v kanálu "@Martin hotovo" (profilové jméno M) | M dostane zmínku (oznámení, štítek) | NOT_RUN |
| Z7 | Agent dostane zprávu "ahoj @Robot" | V jeho vstupu stojí `@Echo (CT-...)` | NOT_RUN |
| Z8 | Dva členové se stejným profilovým jménem, agent napíše to jméno s @ | Nikdo není zmíněn, text odejde, jak je | NOT_RUN |
| Z9 | Úprava zprávy tak, že jméno zmizí | Štítek zmizí u všech | NOT_RUN |
| Z10 | Záloha a obnova, přenos historie na nové zařízení | Štítky u starých zpráv zůstanou | NOT_RUN |
| Z11 | M má člověka pojmenovaného "Echo" a v kanálu je i bot Echo. M vybere člověka a odešle "@Echo pojď sem" | Bot Echo neodpoví, štítek patří člověku | NOT_RUN |
| Z12 | Zpráva se zmínkou, u které odesílatel podvrhl cizí id (není člen ani kontakt) | Obyčejný text, nic se neotevírá | NOT_RUN |
| Z13 | M odešle "@Robot ahoj", přejmenuje kontakt na "Robik" a zprávu upraví na "@Robot ahoj, díky" | Zmínka zůstane, M vidí štítek `@Robik` | NOT_RUN |
| Z14 | M má otevřený kanál, v detailu kanálu přidá bota a vrátí se | Bot je hned v nabídce po `@` a v příkazech | NOT_RUN |
| Z15 | Agent běží (Hermes, nativní řízení), M pošle doplnění "@Robot zeptej se @Bobika" | Agent dostane `@Echo (CT-...)` a `@Robert (CT-...)` | NOT_RUN |
| Z16 | UI: M vybere `@Robot`, odejde z kanálu s rozepsanou zprávou, vrátí se a odešle | Echo odpoví (výběry se ukládají s rozepsanou zprávou; pokryto testy `mention_flow_test.dart` a `message_input_mentions_test.dart`, ručně nezkoušeno) | NOT_RUN |
| Z17 | UI: M vybere bota Echo, zmínku smaže, vybere člověka "Echo Smith" a odešle | Zmíněn je jen Echo Smith, bot Echo neodpoví | NOT_RUN |
| Z18 | V kanálu je člověk s profilovým jménem "Ops" a bot Ops. Agent jiného bota napíše "@Ops nasaď to" | Bot Ops nezačne odpovídat (jméno je dvojznačné); na `@CT-...` bota Ops odpoví | NOT_RUN |
| Z19 | Správce přidá člena do soukromého kanálu, jiný správce ho mezitím zase odebere | Odebraný člen nedostane klíč kanálu a kanál nečte | NOT_RUN |
| Z20 | UI: správce odebere bota z kanálu a hned otevře přidávání | Bot je znovu v nabídce a jde přidat | NOT_RUN |

## Co je třeba po vydání

- Boti běžící na starém `calltype_bot` (jay-bridge na zahy-dev, most Ops na Hostingeru, `~/.jay-bots/*`) píší zmínky dál jen jako text a agentům dál radí `@CT-` kódy, dokud se neaktualizují.
- Vlastník musí bota do kanálu jednou přidat (C2); být v prostoru nestačí.
