# Přejímka 1.9.0: zvonění hovorů, diagnostický log, nahlášení chyby

Statusy: PASS / FAIL / BLOCKED / NOT_RUN. PASS jen pro skutečně provedený scénář.
Spec: `docs/superpowers/specs/2026-12-21-call-ring-fix-and-bug-report.md`. Větev `fix/call-ring`.

## Automatické testy (spuštěno na větvi)

| Oblast | Soubor | Stav |
|--------|--------|------|
| Fáze hovoru, lokální selhání, ICE | `test/core/network/webrtc_call_phases_test.dart` | PASS |
| Systémové zvonění, mrtvý socket, pozdní nabídka | `test/features/calls/call_ring_coordinator_test.dart` | PASS |
| Hub na pozadí | `test/core/network/hub_lifecycle_test.dart` | PASS |
| Notifikace při zvonění | `test/app/notification_routes_test.dart` | PASS |
| Diagnostický log | `test/core/diag/diag_test.dart` | PASS |
| Nahlášení chyby (logika) | `test/features/bug_report/bug_report_test.dart` | PASS |
| Server: 60 s, FCM ttl | `PendingCallStoreTests`, `PushPayloadsTests`, `GatewayEndpointTests` | PASS |
| Zavěšení na pozadí drží hub, dokud neodejde hangup / leave | `test/features/calls/active_call_test.dart` | PASS |
| Výstup zvuku, echo metriky, slova protistrany v logu | `test/core/network/call_audio_test.dart` | PASS |
| Model zařízení | `test/core/diag/device_model_test.dart` | PASS |
| Jména členů živě | `test/shared/live_member_names_test.dart`, `test/features/spaces/space_flow_test.dart` | PASS |
| Vytvoření kanálu: jeden požadavek | `calltype_core/test/spaces/space_service_test.dart` | PASS |
| Příjem hlášení od cizího uživatele (bot) | `bots/calltype_bot/test/report_intake_test.dart` | PASS |
| Server: odmítnutí přes HTTP bez hubu | `CallRingingTests` (Decline_over_http) | PASS |
| Odmítnutí na systémové obrazovce bez běžící aplikace (Dart) | `test/features/calls/background_ring_decline_test.dart` | PASS |
| Bluetooth oprávnění, iOS sluchátko, diagnostika skupinového hovoru | `test/core/network/call_audio_test.dart` | PASS |
| Android Kotlin (`MainActivity.kt`: oprávnění Bluetooth) | v tomto kole nepřeloženo (bez buildů) | NOT_RUN |
| iOS Swift (`AppDelegate.swift`) | nelze přeložit na Linuxu | NOT_RUN |
| Obrazovka "Nahlásit chybu", výzva k oprávnění | UI balík | NOT_RUN |

## Ruční scénáře na telefonech

A = Android, I = iPhone, W = web otevřený jako propojené zařízení volaného. U každého běhu zapsat verze obou
aplikací, stav volaného (popředí / jiná aplikace / zamčený / aplikace zavřená) a po hovoru poslat z obou telefonů
"Nahlásit chybu".

| # | Scénář | Očekávání | Stav |
|---|--------|-----------|------|
| M1 | A volá I, obě aplikace v popředí, hlas i video | zvoní do přijetí, odmítnutí nebo 60 s; po přijetí spojeno | NOT_RUN |
| M2 | I volá A, obě v popředí | totéž | NOT_RUN |
| M3 | A volá I, I má otevřený W | zvoní jen telefon (W nedostane nabídku), hovor W neukončí | NOT_RUN |
| M4 | I je v jiné aplikaci (Jay na pozadí déle než 1 min), A volá | CallKit zvoní, přijetí na zamčené obrazovce spojí hovor | NOT_RUN |
| M5 | A je v jiné aplikaci, I volá | celoobrazovkový hovor s vyzváněním, přijetí spojí | NOT_RUN |
| M6 | A: Jay odstraněn z přehledu aplikací, I volá | zvoní z push, přijetí spustí aplikaci a spojí | NOT_RUN |
| M7 | A zamčený, Android 14+, oprávnění "celá obrazovka" povoleno / zakázáno | povoleno: zvoní 60 s; zakázáno: zapsat, zda vyzvánění utichne po zhasnutí | NOT_RUN |
| M8 | I zamčený, Jay běžel a je na pozadí | CallKit zvoní 60 s | NOT_RUN |
| M9 | I odemčený, Jay ukončen (swipe), A volá | CallKit zvoní, přijetí spojí hovor (D12b, nativní část neověřena) | NOT_RUN |
| M9b | I: po aktualizaci na 1.9.0 Jay jednou otevřít na odemčeném telefonu, pak ukončit (swipe), zamknout, A volá | CallKit zvoní na zamčené obrazovce, přijetí spojí hovor (D12c: klíče čitelné po prvním odemčení; neověřeno) | NOT_RUN |
| M9c | I: po aktualizaci na 1.9.0 zkontrolovat, že Jay po otevření zná identitu, kontakty i historii (přesun položek klíčenky); totéž po restartu telefonu a odemčení | nic se neztratilo, žádná nová registrace | NOT_RUN |
| M9d | I: telefon restartován a ještě neodemčen, nebo 1.9.0 ještě nebyla na odemčeném telefonu spuštěna; Jay ukončen, A volá | ZNÁMÉ OMEZENÍ: notifikace "Příchozí hovor. Klepnutím otevřete Jay."; po odemčení a klepnutí do 60 s zvoní v aplikaci | NOT_RUN |
| M9e | I zamčený déle než 1 hodinu s Jay na pozadí (vypršelý token), A volá | CallKit zvoní, přijetí spojí hovor (token se obnoví i na zamčeném telefonu) | NOT_RUN |
| M9f | A: Jay odstraněn z přehledu, I volá, na A Odmítnout | volající skončí hovor do 2 s (odmítnutí jde přes HTTP z push izolátu; nativní část neověřena) | NOT_RUN |
| M10 | Volající čeká na dialog oprávnění k mikrofonu 30 s, pak povolí | volaný zvoní celých 60 s od odeslání nabídky | NOT_RUN |
| M11 | Volaný přijme v 55. sekundě | hovor se spojí, neskončí "bez odpovědi" | NOT_RUN |
| M12 | Volaný nezvedne | po 60 s konec na obou stranách, volající vidí "bez odpovědi", volaný zmeškaný hovor | NOT_RUN |
| M13 | Volaný klepne na notifikaci "Příchozí hovor" (aplikace na pozadí, bez systémového zvonění) | obrazovka hovoru s Přijmout je nahoře | NOT_RUN |
| M14 | Během hovoru jeden telefon ztratí síť | druhý do 45 s skončí, mikrofon se uvolní | NOT_RUN |
| M15 | Aplikace z obchodu 1.4.1 <-> 1.9.0, oba směry | hovor se spojí; starší strana končí zvonění po 45 s | NOT_RUN |
| M16 | 1.8.1 <-> 1.9.0, oba směry | totéž | NOT_RUN |
| M17 | Po každém ukončení | indikátor mikrofonu a kamery zhasne na obou telefonech | NOT_RUN |
| M18 | Zprávy na pozadí po změně hubu (A i I 5 min na pozadí, přijde zpráva) | notifikace přijde, po otevření je zpráva v chatu | NOT_RUN |
| M18b | A: odeslat velké video a hned přepnout do jiné aplikace | zpráva se odešle i na pozadí (nejpozději po návratu) | NOT_RUN |
| M19 | Skupinový hovor: zvonění, připojení, odchod | zvoní 60 s, ostatní pokračují | NOT_RUN |
| M20 | Nahlásit chybu z A, I, webu a desktopu | soubor `jay-report-*.json.gz` dorazí botovi CT-96NG-BRG4 v šifrovaném chatu; obsahuje jen kódy, časy a zkrácená id | NOT_RUN |
| M21 | Nahlásit chybu: Sdílet / stáhnout | soubor se uloží nebo otevře dialog sdílení | NOT_RUN |
| M22 | Log po 20 min bez aktivity | hlášení neobsahuje záznamy starší 15 min | NOT_RUN |
| M23 | I: Jay ukončen (swipe), telefon ODEMČENÝ, A volá | CallKit zvoní, přijetí spojí hovor; po otevření Jay hovor běží dál (D12b, neověřeno) | NOT_RUN |
| M24 | I: Jay ukončen, telefon ZAMČENÝ, A volá | ZNÁMÉ OMEZENÍ: notifikace, po odemčení a otevření zvoní v aplikaci | NOT_RUN |
| M25 | I i A: zavěsit ze zamčené obrazovky / z notifikace na pozadí | druhý telefon skončí hovor do 2 s, mikrofon zhasne | NOT_RUN |
| M26 | Hlasový hovor A i I | začne ve sluchátku; přepínač: reproduktor, sluchátko; s Bluetooth sluchátky začne v nich | NOT_RUN |
| M26b | I s Bluetooth sluchátky (např. AirPods): přepnout na reproduktor, na sluchátko telefonu a zpět na Bluetooth | sluchátka v přepínači zůstávají; volba Sluchátko opravdu hraje ze sluchátka telefonu; přepínač ukazuje skutečný výstup | NOT_RUN |
| M26c | A (Android 12+) s připojenými Bluetooth sluchátky, první hovor | před hovorem dotaz na oprávnění Zařízení v okolí; po povolení hovor začne ve sluchátkách a přepínač nabízí Bluetooth; po odmítnutí hovor běží na sluchátku / reproduktoru; bez sluchátek se dotaz nezobrazí | NOT_RUN |
| M27 | Videohovor A i I | začne na reproduktoru; Bluetooth má přednost | NOT_RUN |
| M28 | Skupinový hovor: přepínač výstupu | stejné chování jako 1:1 | NOT_RUN |
| M29 | Po hovoru Nahlásit chybu | hlášení obsahuje `audio_route`, `echo` (na Androidu i `erl`/`erle`, pokud je zařízení hlásí) a model telefonu, žádné jméno zařízení | NOT_RUN |
| M30 | Cizí uživatel (není vlastník bota) pošle Nahlásit chybu | soubor je v `REPORT_INTAKE_DIR` na hostu bota, bot neodpoví | NOT_RUN |
| M31 | Prostor: Nový kanál (otevřený i soukromý s členy) | kanál je v seznamu do 1 s; člen soukromého kanálu ho přečte do několika sekund | NOT_RUN |
| M32 | Web jako propojené zařízení: přezdívka kontaktu nastavená na telefonu | v seznamu členů prostoru se objeví bez znovuotevření; přejmenování na telefonu se projeví | NOT_RUN |

Blokující pro vydání do obchodů: M1, M2, M4, M5, M6, M8, M12, M17, M18. M9c je blokující pro iOS (přesun klíčenky). M9d je známé omezení (spec, sekce 6b a 7); M9f a M26c ověřují nativní části z kola 3 (spec 6c).
