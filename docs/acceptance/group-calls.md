# Skupinové hovory (hlas + video ve skupinách a kanálech) - ruční akceptace

Kontrakt: `docs/superpowers/specs/2026-11-08-group-calls.md` (v2, verze 1.7.0). Větev `feat/group-calls-v2`
(nenasazeno). Žádný scénář níže zatím nebyl spuštěn na skutečných zařízeních: všechny jsou **NOT_RUN**. Automatické
testy (serverové `GroupCallHubTests`, aplikační `group_call_manager_test`, `group_call_screen_test`) ověřují
signalizaci a UI s falešným WebRTC; skutečný přenos zvuku a obrazu, TURN, zvuk na webu a iOS ověřují jen tyto scénáře.

Předpoklady: beta s 1.7.0 (server + aplikace), 3-4 telefony (ideálně 2x Android, 1-2x iPhone z TestFlightu), každý
s vlastní identitou, jedna běžná (ne firemní) skupina se všemi, jeden prostor s otevřeným a soukromým kanálem,
notifikace povolené. U telefonu A a B propojený web (Chrome), volitelně desktop (Windows, macOS) a jeden bot.

| # | Scénář | Kroky | Očekávaný výsledek | Stav |
|---|---|---|---|---|
| GC1 | Hlasový hovor 3 telefony, všichni online | A: skupina -> ikona telefonu. B a C mají aplikaci v popředí. | B a C vidí obrazovku příchozího skupinového hovoru (název skupiny, "A volá", Připojit / Odmítnout). B i C připojí: všichni se slyší navzájem (každý každého), dlaždice ukazují jména, stav přejde z "Připojování" na jméno. | NOT_RUN |
| GC2 | Videohovor 4 telefony | A spustí video. B, C, D připojí. | Mřížka 2x2, každý vidí 3 cizí obrazy + svůj. Vypnutí kamery u B: ostatní vidí u B avatar/černý obraz, B vidí svou dlaždici bez videa. Ztlumení mikrofonu u C: C přestanou ostatní slyšet. Zaznamenat zahřívání a baterii po 10 min. | NOT_RUN |
| GC3 | Limit účastníků | Videohovor se 4 účastníky, pátý člen klepne na Připojit (banner v chatu). | Hláška "Hovor je plný", hovor ostatním běží dál. Hlasový hovor: 7. člen dostane totéž. | NOT_RUN |
| GC4 | Mix online / offline | D má aplikaci zavřenou (iPhone zamčený, Android na pozadí bez aplikace). A spustí hovor. | D dostane obecnou notifikaci "Příchozí hovor" (bez jména, bez skupiny). Klepnutí otevře chat skupiny s bannerem "Probíhá skupinový hovor" a tlačítkem Připojit; připojení funguje. Telefon D nezvoní přes CallKit / celoobrazovkově (v1 záměrně, viz spec sekce 4). | NOT_RUN |
| GC5 | Ztlumená skupina | C ztlumí skupinu (režim "vše"). A spustí hovor. | C nezvoní a nedostane push, ale v otevřeném chatu vidí banner a může se připojit. | NOT_RUN |
| GC6 | Vynucený TURN relay | Na všech telefonech Nastavení -> Diagnostika -> vynutit relay. Hovor A, B, C. | Spojení se naváže a média tečou (relay přes Cloudflare TURN). Zaznamenat kvalitu a zpoždění. Pozn.: tlačítko "Trasa" je jen v 1:1 obrazovce; pro skupinu ověřit relay v Cloudflare dashboardu (provoz během hovoru). | NOT_RUN |
| GC7 | Odchod a návrat | Hovor A, B, C. B klepne Odejít, po 30 s v chatu klepne na Připojit. | Po odchodu B zmizí jeho dlaždice u A a C do 2 s, A a C se slyší dál. Po návratu B se znovu propojí se všemi (B nabídne spojení A i C). | NOT_RUN |
| GC8 | Výpadek sítě | Hovor A, B, C. U B zapnout režim letadlo na 10 s, pak vypnout. Opakovat s 40 s. | 10 s: B zůstane v hovoru (grace 20 s), po obnovení SignalR se znovu připojí; média se případně obnoví. 40 s: B ze seznamu zmizí, po obnovení spojení dostane "Hovor už skončil" nebo se automaticky znovu připojí, pokud hovor běží; zaznamenat, co nastalo. | NOT_RUN |
| GC9 | Odebrání člena během hovoru | Hovor A (admin), B, C. A odebere B ze skupiny (detail skupiny). | B okamžitě uvidí "Byli jste odebráni ze skupiny", jeho média skončí. A a C pokračují, dlaždice B zmizí. B se nemůže znovu připojit (banner zmizí). | NOT_RUN |
| GC10 | Poslední odchází | Hovor A, B. Oba odejdou. | Banner v chatu u všech členů zmizí. Opětovné Připojit ze starého stavu hlásí "Hovor už skončil". | NOT_RUN |
| GC11 | Nikdo se nepřipojí | A spustí hovor, nikdo nereaguje 60 s. | Po 60 s A vidí "Nikdo se k hovoru nepřipojil", hovor končí, ostatním zmizí banner a zvonění (zvonění samo končí po 45 s). | NOT_RUN |
| GC12 | 1:1 během skupinového hovoru | A, B ve skupinovém hovoru. D zavolá A 1:1. | D dostane "obsazeno" (hovor skončí), A není vyrušen. A z chatu se D zkusí zavolat 1:1: hláška "Nejdřív ukončete probíhající hovor". | NOT_RUN |
| GC13 | Bot a propojené zařízení | Skupina obsahuje bota; A má propojený web. A spustí hovor z WEBU. | Bot nikdy nezvoní (server mu nic nepošle). Web A má tlačítka hovoru i banner. Telefon A nezvoní a ukazuje banner "v hovoru na jiném zařízení" bez tlačítka Připojit. | NOT_RUN |
| GC14 | Firemní skupina | Firemní konverzace se 3+ lidmi. | Žádná tlačítka skupinového hovoru; firemní 1:1 (dva lidé + auditor) volá jako dřív přes `BusinessCallSignal`. | NOT_RUN |
| GC15 | Stará verze aplikace | Jeden telefon s verzí 1.6.0 ve skupině, A spustí hovor. | Stará aplikace nespadne, nezvoní a nedostane push (nemá schopnost `gcall1`), o hovoru neví. Zaznamenat: ostatní v hovoru ji nevidí a neslyší. | NOT_RUN |
| GC16 | Zamčená aplikace (PIN) | B má zapnutý zámek aplikace a aplikaci v popředí zamčenou. A spustí hovor. | Obrazovka hovoru se neotevře přes zámek; po odemčení (do 45 s) se otevře příchozí hovor. | NOT_RUN |
| GC17 | Otevřený kanál prostoru | A spustí hlasový hovor v otevřeném kanálu (3 členové prostoru). B se připojí z kanálu, C z notifikace. | Zvoní členům prostoru, všichni se slyší, název kanálu v obrazovce hovoru, návrat z hovoru vede zpět do kanálu. | NOT_RUN |
| GC18 | Soukromý kanál | Soukromý kanál s B a C; vlastník prostoru A v něm není. B spustí hovor. | A nezvoní, nevidí banner a nemůže se připojit. C zvoní a připojí se. | NOT_RUN |
| GC19 | Archivovaný kanál | Běží hovor v kanálu, správce kanál archivuje. | Hovor všem skončí, tlačítka hovoru a banner zmizí (kanál je jen ke čtení). | NOT_RUN |
| GC20 | Odchod z prostoru během hovoru | Hovor v otevřeném kanálu A, B, C. C opustí prostor (nebo ho správce odebere). | C hovor okamžitě skončí ("už nejste členem"), A a B pokračují, dlaždice C zmizí. | NOT_RUN |
| GC21 | Velký kanál | Otevřený kanál s více než 12 dalšími členy. A spustí hovor. | Nikomu nezvoní a nikdo nedostane push; všichni vidí banner a mohou se připojit. A vidí informaci, že se nezvonilo. | NOT_RUN |
| GC22 | Telefon i web zvoní | B má telefon a web v popředí. A spustí hovor. B přijme na webu. | Zvoní obě zařízení B; po přijetí na webu telefon B do 2 s přestane zvonit a ukazuje "v hovoru na jiném zařízení". Opakovat obráceně. | NOT_RUN |
| GC23 | Druhé zařízení téže osoby | B je v hovoru na telefonu a zkusí se připojit z webu. | Web hlásí, že B už je v hovoru na jiném zařízení; hovor běží dál. | NOT_RUN |
| GC24 | Přechod na druhé zařízení | B je v hovoru na telefonu, zapne režim letadlo a do 20 s se připojí z webu. | Web B převezme místo, ostatní se s ním spojí znovu; telefon B po obnovení sítě v hovoru není. | NOT_RUN |
| GC25 | Zvuk hlasového hovoru na webu a desktopu | Hlasový hovor telefon + web (Chrome, Safari) + desktop (Windows, macOS). | Na webu i desktopu je slyšet všechny účastníky oběma směry; ztlumení a odchod uvolní mikrofon (indikátor prohlížeče zhasne). | NOT_RUN |
| GC26 | Nasazení serveru během hovoru | Během hovoru restartovat server (deploy). | Hovor všem skončí hláškou "Hovor už skončil"; po znovupřipojení nikomu nezůstane banner. | NOT_RUN |
| GC27 | Blokovaný uživatel | C zablokoval A. A spustí hovor ve společné skupině. | C nezvoní a nedostane push, banner vidí. Připojí-li se, A a C se navzájem neslyší, ostatní slyší oba. | NOT_RUN |
| GC28 | 1:1 hovor a propojené zařízení (omezení 1.7.0) | D zavolá A 1:1; A má telefon i web. | Zvoní jen telefon A; web A nemá tlačítka 1:1 hovoru. Záměrné omezení verze 1.7.0 (spec sekce 9). | NOT_RUN |
| GC29 | Telefon v běžícím videohovoru | Běží videohovor A, B. C v chatu stiskne tlačítko hlasového hovoru (sluchátko). | C se připojí s VYPNUTOU kamerou (ostatní vidí avatar), mikrofon běží; systém se ptá jen na mikrofon. Po zapnutí kamery u C (teprve teď dotaz na kameru) ho ostatní vidí. Totéž na počítači BEZ kamery nebo se zakázanou kamerou: C se připojí hlasem, přepínač kamery zůstane vypnutý. | NOT_RUN |
| GC30 | Ztlumení před povolením mikrofonu | B přijme hovor a ještě při dotazu systému na mikrofon/kameru stiskne ztlumit a vypnout kameru, pak povolí. | Ostatní B neslyší ani nevidí, dokud B ztlumení a kameru sám nezruší. | NOT_RUN |
| GC31 | Odebrání a vrácení během hovoru | Běží hovor A, B. Správce odebere C ze skupiny a hned ho přidá zpět. Totéž s novým členem D. | C i D uvidí banner běžícího hovoru bez čekání a mohou se připojit. | NOT_RUN |
| GC32 | Notifikace hovoru v tichém kanálu | Kanál prostoru, ve kterém ještě nikdo nepsal. B má aplikaci zavřenou, A spustí hovor, B klepne na notifikaci. | Otevře se kanál s bannerem a tlačítkem Připojit (ne hláška, že konverzace není dostupná). | NOT_RUN |

Neověřeno nikde: iOS build (na Linuxu nejde zkompilovat, nativní kód se neměnil), zvuk na webu, chování audio session na iOS při
více peer spojeních, spotřeba baterie a CPU při 4 videích, provoz více instancí serveru (roster je v paměti jedné
instance).
| GC33 | První hovor v nové skupině | A založí skupinu s B a C a hned spustí hovor (nikdo nenapsal zprávu). B má aplikaci zavřenou a klepne na notifikaci, C má aplikaci otevřenou. | B se otevře skupina s bannerem a tlačítkem Připojit, C zvoní; oba se připojí a skupina je v seznamu chatů. | NOT_RUN |
| GC34 | Druhá karta prohlížeče | A je v hovoru na webu a otevře Jay ve druhé kartě téhož prohlížeče. | Hovor v první kartě běží dál. Druhá karta ukazuje, že A už v hovoru je, bez tlačítka Připojit. | NOT_RUN |
| GC35 | Výpadek při navazování | Hovor A, B. C se připojuje a v té chvíli mu na pár sekund vypadne síť. | Po návratu sítě se C do 10 až 15 s spojí se všemi (žádná dlaždice nezůstane natrvalo na "připojování"). | NOT_RUN |
| GC36 | Odchod při dotazu na mikrofon (web) | B přijme hovor na webu, prohlížeč se ptá na mikrofon, B dotaz nechá být a klepne Odejít. Pak A spustí nový hovor. | B znovu zvoní a vidí banner; po pozdním povolení starého dotazu nezůstane mikrofon ani kamera zapnutá. | NOT_RUN |
| GC37 | Blokování během hovoru | Běží hovor A, B, C. A během hovoru zablokuje B (na telefonu, i když je v hovoru na webu). | A do 2 s přestane B slyšet a vidět a B přestane slyšet a vidět A; oba zůstávají v hovoru a s C se slyší dál. B nevidí žádnou hlášku o blokování, jen dlaždici A "spojení selhalo". | NOT_RUN |
| GC38 | Druhá karta a nový účastník | A je v hovoru na webu a otevře Jay ve druhé kartě. Potom se připojí C. Pak správce odebere A ze skupiny. | C se s A (první karta) spojí, slyší se. Po odebrání hovor v první kartě skončí a indikátor mikrofonu prohlížeče zhasne. | NOT_RUN |
| GC39 | Hlasem do videohovoru vidí ostatní | Běží videohovor A, B se zapnutými kamerami. C se připojí sluchátkem (bez kamery). | C hned vidí video A i B, aniž by kdokoli cokoli přepínal. | NOT_RUN |
| GC40 | Nezodpovězený dotaz na mikrofon u zakladatele | A spustí hovor na webu a dotaz prohlížeče na mikrofon nechá bez odpovědi; nikdo se nepřipojí. | Po 60 s hovor skončí ("Nikdo se nepřipojil") a banner všem zmizí. | NOT_RUN |
| GC41 | Odchod z chatu během připojování | Na pomalé síti A klepne na tlačítko hovoru a hned odejde zpět do seznamu chatů. | Nezůstane hovor bez obrazovky: A v hovoru není (mikrofon neběží), případný prázdný hovor skončí. | NOT_RUN |
