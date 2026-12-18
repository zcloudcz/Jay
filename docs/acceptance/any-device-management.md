# Správa z každého propojeného zařízení (Jay 1.5.0, 1.6.0) - přejímka

Statusy: PASS / FAIL / BLOCKED / NOT_RUN. PASS jen pro skutečně provedený scénář.
Spec: `docs/superpowers/specs/2026-12-17-any-device-management.md`. Větev `feat/companion-admin`.

**Jay 1.6.0: C2 je zapnuté.** Klíč identity dostane každé ověřené propojené zařízení, takže přístup
k botům (delegace) jde udělit i odebrat z kteréhokoli z nich. 1.5.0 vyšla bez C2 (delegace jen na P).
Scénáře, které C2 potřebují, mají status NOT_RUN: nikdo je zatím ručně neprošel. Scénáře AD-32 až AD-39
jsou nové pro 1.6.0. 1.6.0 nemá žádnou migraci databáze.
Dvě migrace databáze (`AddQueuedMessageBoundIdentity`, `MoveCompanionGroupRowsToIdentity`): před nasazením je nutná záloha DB.

Zařízení: P = telefon (primární), W = web propojený s P, D = počítač propojený s P později,
A, B = další lidé, AW = web propojený s A, BOT = bot, jehož vlastníkem je P.

## Automatické ověření (Linux, 2026-12-17)

| Oblast | Co je ověřeno | Kde |
|---|---|---|
| Server, prostory | Web vlastníka projde všemi správními endpointy; web běžného člena dostane 403 `not_allowed`; řádky členství jsou identita, podpis klíče nese zařízení | `SpaceEndpointsTests`, `SpaceRekeyTests`, `SpaceInvitesTests`, `SpaceMembersTests`, `SpaceChannelsTests`, `SpaceBlobsTests` |
| Server, skupiny | Web admina přidává, odebírá, mění role, bot talk a téma (`updatedBy` = identita); web založí skupinu pro identitu; řádek skupiny, který měl companion z doby před propojením, přejde při propojení (a migrací) na identitu a práva dává jen řádek identity | `GroupEndpointsTests`, `GroupTopicsAndRolesTests`, `GroupBotTalkAndMuteEndpointsTests` |
| Protokol | Kodek `identity-key` a `identity-key-request`, druhý slot klíče v `KeyManager` | `calltype_protocol/test/messaging/identity_key_test.dart` |
| Core | Zachovaný kód C2 (zapnutý jen v testu): komu se klíč pošle, kdy se nepošle nic (odebrané zařízení, neověřený seznam, starý server), co companion přijme. Jak aplikace vychází (C2 vypnuto): nikdo klíč nepošle ani nepřijme, kopie z testovací verze nepodepisuje a při startu se smaže i se značkami | `calltype_core/test/devices/identity_key_sync_test.dart` |
| Aplikace | Jak aplikace vychází (C2 vypnuto): web po propojení dostane jen klíče prostorů, klíč identity ne, a neohlašuje, že ho umí přijmout; delegace je na webu jen ke čtení a nic nepodepíše ani s kopií z testovací verze; pozvánku z telefonu web ukáže bez odkazu a vytvoří si vlastní. Zachovaný kód C2 (zapnutý jen v testu): web dostane klíč při propojení; tablet propojený, když telefon nic nedělá, obslouží web; odebrání a nové propojení; delegace z webu. Bez ohledu na C2: prostor založený na webu vidí telefon; web spravuje členy kanálu; jména | `companion_link_sync_test.dart`, `space_flow_test.dart`, `bot_delegation_service_test.dart`, `group_info_controller_test.dart`, `bot_talk_test.dart` |
| Flutter UI | Správa podle role, jména členů, připojení přes pozvánku; upozornění při propojení a odebrání zařízení a hláška o čekání na klíč se s vypnutým C2 neukazují (testy to hlídají a s přepínačem se otočí) | `space_screens_test.dart`, `group_info_test.dart`, `bot_delegation_screen_test.dart`, `devices_screen_test.dart`, `link_ux_test.dart` |

## Ruční scénáře

| # | Scénář | Status |
|---|---|---|
| AD-1 | Na W založit prostor, přidat A, vytvořit kanál; P ho vidí se jménem, A v něm čte | NOT_RUN |
| AD-2 | Na W vytvořit pozvánku, B se připojí odkazem; pozvánka je na P v seznamu. P ukáže stejný odkaz a jde ho z P sdílet | NOT_RUN |
| AD-3 | Na W odebrat A z prostoru: klíč se otočí, B i P čtou dál, A ne | NOT_RUN |
| AD-4 | Na W založit běžnou skupinu s A; po první zprávě je skupina na P; na P i W jde přidat B a změnit téma | NOT_RUN |
| AD-5 | AW (web běžného člena) nevidí v prostoru ani skupině správní akce a server je odmítne | NOT_RUN |
| AD-6 | Propojit D, když je P na pozadí a W běží: D do minuty vidí prostory se jmény | NOT_RUN |
| AD-7 | Na W udělit A přístup k BOT (delegace) a pak ho odebrat; BOT hlásí "použito", A se k botovi dostane a pak ne | NOT_RUN |
| AD-8 | W propojený se starým P (1.4.x): prostory spravuje, delegace je jen ke čtení | NOT_RUN |
| AD-9 | Odebrat W na P: W se vyprázdní; po novém propojení zase spravuje (i deleguje) | NOT_RUN |
| AD-10 | Starý W (1.4.x) proti novému serveru: ukazuje hlášku, nic se nerozbije | NOT_RUN |
| AD-11 | Seznam členů prostoru, kanálu a skupiny: bot s profilovým jménem se ukáže jménem; kontakt s mou přezdívkou přezdívkou; bez obojího kódem CT-... | NOT_RUN |
| AD-13 | Propojit D a hned potom na P odebrat A z prostoru, když D ještě nemá klíče: D rotaci nezačne, P nebo W ji dokončí; B čte dál | NOT_RUN |
| AD-14 | Na W nechat otevřenou obrazovku přístupu k BOT hned po propojení (jen ke čtení); po doručení klíče z P jde bez zavření upravovat | NOT_RUN |
| AD-12 | Na W rozdělat změnu delegace pro BOT, když je BOT vypnutý; mezitím na P odebrat A; po zapnutí BOT ukáže W stav z P a další změna na W přístup A nevrátí | NOT_RUN |
| AD-15 | B má W propojený; A na P odebere člena C z prostoru (rotace klíče): B čte dál na P i na BW | NOT_RUN |
| AD-16 | B odebere BW ze svých zařízení, když je BW vypnutý; A hned potom odebere C z prostoru; BW po zapnutí nedostane nový klíč (nové názvy a nástěnku nepřečte), B na P čte dál | NOT_RUN |
| AD-17 | Prostor se 100 členy a 10 kanály: odebrání člena doběhne (rotace klíče se dokončí) do minuty, bez chyby "příliš mnoho požadavků" | NOT_RUN |
| AD-18 | A (běžný člen skupiny) odejde ze skupiny z W: odejde jen A, nikdo jiný | NOT_RUN |
| AD-19 | W je offline a zkusí změnit přístup k BOT: nejde to (hláška, že se nepodařilo ověřit propojení), nic se neuloží k odeslání; mezitím P odebere přístup A; po připojení W ukáže stav z P a další změna na W přístup A nevrátí | NOT_RUN |
| AD-20 | A vytvoří soukromý kanál s B, C a botem a při tom vypadne spojení; po obnovení spojení (bez dalšího zásahu) čtou kanál B, C i bot | NOT_RUN |
| AD-21 | Propojit D ve chvíli, kdy P nemá spojení se serverem zpráv; P i D zůstanou zapnuté: do pár minut jde na D upravit přístup k BOT (bez restartu) | NOT_RUN |
| AD-22 | P odebere W ze seznamu zařízení a hned potom změní přístup k BOT: odebraný W už nový stav přístupů nedostane (ani po opětovném připojení), P ho vidí | NOT_RUN |
| AD-23 | Zařízení, které je jediným adminem běžné skupiny, propojit jako další zařízení bota: propojení selže, skupina má admina dál; po jmenování dalšího admina propojení projde | NOT_RUN |
| AD-24 | T (samostatné zařízení) je ve skupině s B a B ho má v kontaktech; T se vyprázdní a propojí jako další zařízení A: B napíše do skupiny a zpráva dojde na všechna zařízení A; B nemusí nic dělat | NOT_RUN |
| AD-25 | Hned po propojení D na chvíli vypadne server (nebo vrátí "příliš mnoho požadavků"); P i D zůstanou zapnuté: do pár minut jde na D upravit přístup k BOT | NOT_RUN |
| AD-26 | Na P vytvořit pozvánku do prostoru, pak P vypnout; na W odebrat člena (klíč se otočí): odkaz z P dál funguje, nový člen se jím připojí | NOT_RUN |
| AD-27 | Na W založit skupinu a nic do ní nenapsat: P ji má v seznamu chatů se jménem a jde v ní spravovat členy | NOT_RUN |
| AD-28 | T (samostatné zařízení) je ve skupině s B; A a B jsou zaměstnanci organizace s povinnou firemní komunikací: propojení T jako dalšího zařízení A selže, skupina se nezmění; po odchodu T ze skupiny propojení projde | NOT_RUN |
| AD-29 | T (samostatné zařízení) je ve skupině "Výlet", do které nikdo nepíše; T se vyprázdní a propojí jako další zařízení A: skupina "Výlet" je v seznamu chatů na T i na P se jménem, bez jediné zprávy | NOT_RUN |
| AD-30 | T je ve skupině a zvolí "odpojit a propojit"; propojení se nedokončí a na T se zvolí "začít tady": skupina je na T zpět v seznamu (bez zpráv), jde z ní odejít nebo jmenovat admina | NOT_RUN |
| AD-31 | P odebere W a hned ho znovu propojí (W má pomalé spojení): do pár minut jde na W upravit přístup k BOT, bez restartu a bez dalšího propojení | NOT_RUN |
| AD-32 | W je vypnuté, P ho odebere; W se zapne bez připojení k internetu a zkusí upravit přístup k BOT: nejde to (hláška), nic se neodešle; po připojení se W vyprázdní | NOT_RUN |
| AD-33 | BOT má dvě zařízení a jedno z nich odebere; na P změnit přístup k BOT: odebrané zařízení změnu nedostane, stav na P je "použito" | NOT_RUN |
| AD-34 | P kdysi měl propojené W, odebral ho; P zvolí "odpojit a propojit" s telefonem B: P je propojené zařízení B, vidí jeho prostory a může upravit přístup k botům | NOT_RUN |
| AD-35 | P je vypnutý; na W založit prostor; na W "smazat toto zařízení"; P zapnout: prostor je na P se jménem a jde v něm psát | NOT_RUN |
| AD-36 | P je vypnutý; na W založit prostor; W smazat, když je W bez spojení se serverem zpráv: aplikace řekne, že klíče prostorů nejsou předané, a nabídne zkusit znovu nebo smazat přesto | NOT_RUN |
| AD-37 | P je vypnutý; na W založit prostor (D je zapnuté); P zapnout a hned na něm odebrat W ze seznamu zařízení: prostor je na P čitelný se jménem a jde v něm psát | NOT_RUN |
| AD-38 | Na W "smazat toto zařízení" a při odeslání vypnout síť (odpověď serveru nedojde); W znovu spustit: přístup k BOT na W nejde upravit (zařízení už klíč identity nemá); smazání jde zopakovat a doběhne | NOT_RUN |
| AD-39 | W je vypnuté; na P "smazat účet" (celá identita i s W); W zapnout s připojením: W se nepřihlásí a kopie klíče identity na W je smazaná (přístup k BOT z W nejde upravit ani po obnovení spojení) | NOT_RUN |
| AD-40 | P má 1.6.0, W starší verzi a oba jsou připojené déle než 10 minut; W aktualizovat na 1.6.0 a spustit (P se nedotknout): do minuty jde na W upravit přístup k BOT | NOT_RUN |

Známé limity 1.5.0 (nejsou chybou přejímky): firemní konverzace jdou z companionu jen číst; odkaz
pozvánky jde znovu zobrazit a po otočení klíče obnovit jen na zařízení, které ji vytvořilo; přístup
k botům (delegace) se uděluje a odebírá jen na P, propojené zařízení ho jen čte; klíč identity nejde vyměnit.

Známé limity 1.6.0: propojené zařízení upraví přístup k botům jen s připojením (ověřuje si, že je pořád
propojené); odebrané zařízení, které si klíč identity ponechalo, ho dál má (po krádeži je nutné u každého
bota obnovit vlastníka); klíč prostoru, který smazané zařízení poslalo ostatním zařízením téhož člověka,
čeká na serveru nejdéle 30 dní.

Platí až s C2 (1.6.0): ukradené propojené zařízení může delegovat a odebráním ze seznamu se mu klíč
nevezme (po krádeži je nutný reset vlastníka u každého bota).
