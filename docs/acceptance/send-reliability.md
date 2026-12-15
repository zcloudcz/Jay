# Spolehlivé odesílání a připojení - přejímka

Statusy: PASS / FAIL / BLOCKED / NOT_RUN. PASS jen pro skutečně provedený scénář.
Spec: `docs/superpowers/specs/2026-12-15-send-reliability.md`. Větev `fix/send-reliability`, aplikace 1.3.0.

Zařízení: P = telefon (primární, iOS nebo Android), W = web propojený s P, A = další člověk. Prostor S s výchozím kanálem #general, kde je P sám (případně s botem v prostoru).

## Automatické ověření

| Co | Stav |
| --- | --- |
| Server: `FanoutHubTests` (30 testů, 3 nové) | PASS |
| Core: `signalr_reconnect_test` + `signalr_client_test` (31 testů, 12 nových) | PASS |
| App: `channel_send_test`, `auto_resend_test`, `send_failure_line_test`, `reconnect_triggers_test`, `signalr_client_reconnect_test`, `test/l10n` | PASS |
| Sestavení iOS, Android, Windows, web | NOT_RUN |

## Ruční scénáře

| # | Scénář | Očekávání | Stav |
| --- | --- | --- | --- |
| K1 | P je v #general sám, bez W. Napsat zprávu | Zpráva je "Odesláno", žádné "Neodesláno" | NOT_RUN |
| K2 | P je v #general sám, W propojený. Napsat zprávu z P | "Odesláno" na P, zpráva se objeví na W | NOT_RUN |
| K3 | Totéž z W | "Odesláno" na W, zpráva se objeví na P | NOT_RUN |
| K4 | V prostoru je bot (není v kanálu). Napsat do #general | "Odesláno" | NOT_RUN |
| K5 | Zpráva z 1.2.0, která zůstala "Neodesláno", po aktualizaci ťuknout "zkusit znovu" | Odešle se | NOT_RUN |
| K6 | Přidat A do prostoru, napsat do #general | A zprávu dostane, vše jako dřív | NOT_RUN |
| P1 | P: zapnout režim Letadlo na 2 minuty, vypnout | Proužek offline zmizí sám do pár sekund, bez ťuknutí | NOT_RUN |
| P2 | P: přepnout Wi-Fi na mobilní data při otevřené aplikaci | Spojení se obnoví samo do pár sekund | NOT_RUN |
| P3 | P: aplikaci dát na 10 minut do pozadí (zamknout telefon), vrátit se | Do 5 s připojeno, zprávy poslané mezitím dorazí | NOT_RUN |
| P4 | W: odpojit síť počítače na 2 minuty, připojit | Připojí se samo | NOT_RUN |
| P5 | W: záložku nechat hodinu na pozadí, vrátit se | Hned po zobrazení připojeno | NOT_RUN |
| P6 | Windows: uspat počítač, probudit | Připojí se samo | NOT_RUN |
| P7 | Spustit aplikaci bez sítě, pak síť zapnout | Připojí se samo (dřív: až po ťuknutí) | NOT_RUN |
| P8 | Tlačítko "Připojit znovu" v seznamu chatů při offline | Zkusí hned; funguje jako doplněk | NOT_RUN |
| O1 | P offline, napsat zprávu A | Bublina "Odesílání", ne "Neodesláno"; po připojení se odešle sama | NOT_RUN |
| O2 | P offline, napsat zprávu, aplikaci ukončit, zapnout síť, spustit | Zpráva se odešle sama po startu | NOT_RUN |
| O3 | O1 v chatu, který pak zavřu | Odešle se i tak | NOT_RUN |
| O4 | A odebere P ze skupiny, P napíše do skupiny | "Neodesláno" s řádkem "už nejste členem této konverzace"; automaticky se neopakuje | NOT_RUN |
| O5 | Napsat do archivovaného kanálu (druhé zařízení ještě neví o archivaci) | "Neodesláno" s textem o archivovaném kanálu | NOT_RUN |
| O6 | A zprávu z O1 dostane právě jednou | Jedna bublina | NOT_RUN |
