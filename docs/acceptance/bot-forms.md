# Formuláře botů (dotazníky a citlivé údaje) - přejímka

Statusy: PASS / FAIL / BLOCKED / NOT_RUN. PASS jen pro skutečně provedený scénář.
Spec: `docs/superpowers/specs/2026-12-08-bot-forms.md`. Větev `feat/bot-forms` (nevydáno). Server beze změny.

Zařízení: P = telefon majitele, W = webová instance téhož účtu (druhé zařízení), X = telefon jiného člověka,
A = Android, I = iPhone. Nové balíky botů (`llm-bridge-release.yml`) a nová appka jsou předpoklad.

## Automatické ověření

Viz `~/.hermes/cache/scratch/bot-forms/verify.sh` (protocol, core, app: gen-l10n, analyze, testy, web build; boti,
Docker obrazy). Čísla jsou ve výstupní zprávě úlohy. Uzavřeno: kodek, inbox (zahodit/použít), tok s
`FakeMultiDeviceServer` (citlivá odpověď jen botovi, dotazník i na druhé zařízení jako souhrn), widget testy karty a
obrazovky, vyloučení ze zálohy, bot: direktiva, soubor tajemství bez logu, `${secret:name}` v akcích, hermes mapování,
a2a (nepodporováno, zafixováno testem), archivář (hash bez hodnot).

## Ruční scénáře

| # | Scénář | Očekávání | Stav |
| --- | --- | --- | --- |
| F1 | Bot (llm_bridge) pošle 1:1 formulář se `secret` polem; P vyplní a odešle | Karta, pak řádek "Odesláno: <název>"; bot má `secrets.json`, model vidí jen "saved as secret:<name>" | NOT_RUN |
| F2 | Totéž, W je přihlášené jako druhé zařízení | W ukáže stejný souhrn bez hodnot, tlačítko Vyplnit zmizí; v hubu hodnota botovi jen jednou | NOT_RUN |
| F3 | Otevřít citlivý formulář na A, pořídit snímek obrazovky a otevřít přepínač aplikací | Snímek zablokován (FLAG_SECURE), náhled prázdný; po zavření formuláře zase funguje | NOT_RUN |
| F4 | Pole `secret`: pokusit se vložit z klávesnice, použít návrhy a automatické doplnění | Žádné návrhy, žádné ukládání do slovníku, heslo zakryté | NOT_RUN |
| F5 | Citlivý formulář odeslat, pak zálohovat, smazat a obnovit, hledat hodnotu | V záloze, historii, hledání, upozornění žádná hodnota; jen řádek souhrnu | NOT_RUN |
| F6 | Bot pošle dotazník (výběr, hodnocení, ano/ne, datum) do skupiny P + X + bot | Oba členové vyplní sami za sebe; X nevidí odpověď P; bot dostane obě s identitou odesílatele | NOT_RUN |
| F7 | Dotazník: P odešle, pak odešle jinou odpověď | Bot dostane aktualizaci (`isUpdate`), souhrn P se nahradí | NOT_RUN |
| F8 | Citlivý formulář ve skupině (modifikovaný bot) | Appka ukáže jen záložní text, odpovědět nejde | NOT_RUN |
| F9 | Člověk pošle zprávu s `form` objektem (upravený klient) | Karta se nezobrazí, jen záložní text | NOT_RUN |
| F10 | Formulář s uplynulým `expiresAt` | Karta "Vypršelo", bez tlačítek; bot dostane stav `expired` | NOT_RUN |
| F11 | Stará appka dostane formulář | Zobrazí "Bot žádá o vyplnění formuláře, aktualizujte aplikaci: <název>" | NOT_RUN |
| F12 | Odmítnout formulář | Bot dostane `declined`; souhrn "Odmítnuto" | NOT_RUN |
| F13 | llm_bridge akce s `${secret:name}` (Linux systemd, macOS launchd, Windows) | Akce dostane hodnotu jako argument/proměnnou, výstup a log ji neobsahují | NOT_RUN |
| F14 | hermes_bridge: Hermes napíše `[form: ...]`; P odpoví | Nesekretní pole jako text, sekretní jen jméno; `<store>.secrets` mód 0600 | NOT_RUN |
| F15 | jay_archiver ve skupině, kam bot napíše dotazník a P odpoví | Auditní záznam jen s metadaty, hash nad souhrnem bez hodnot | NOT_RUN |
