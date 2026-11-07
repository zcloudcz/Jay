# Skupinové hovory (hlas + video v běžných skupinách) - ruční akceptace

Kontrakt: `docs/superpowers/specs/2026-11-08-group-calls.md`. Větev `feat/group-calls` (nemergováno, nenasazeno).
Žádný scénář níže zatím nebyl spuštěn na skutečných zařízeních: všechny jsou **NOT_RUN**. Automatické testy
(serverové integrační `GroupCallHubTests`, aplikační `group_call_manager_test`, `group_call_screen_test`) ověřují
signalizaci a UI s falešným WebRTC; skutečný přenos zvuku a obrazu, TURN a iOS ověřují jen tyto scénáře.

Předpoklady: beta s touto větví (server + aplikace), 3-4 telefony (ideálně 2x Android, 1-2x iPhone z TestFlightu),
každý s vlastní identitou (primární zařízení), jedna běžná (ne firemní) skupina se všemi, notifikace povolené.
Volitelně jeden bot ve skupině a jeden propojený companion (web) u telefonu A.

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
| GC13 | Bot a companion | Skupina obsahuje bota; A má propojený web (companion). | Bot nikdy nezvoní (server mu nic nepošle). Na companionu A nejsou tlačítka skupinového hovoru ani banner Připojit; telefon A funguje normálně. | NOT_RUN |
| GC14 | Firemní skupina | Firemní konverzace se 3+ lidmi. | Žádná tlačítka skupinového hovoru; firemní 1:1 (dva lidé + auditor) volá jako dřív přes `BusinessCallSignal`. | NOT_RUN |
| GC15 | Stará verze aplikace | Jeden telefon se starou betou (bez této větve) ve skupině, A spustí hovor. | Stará aplikace nespadne a nic neukazuje (nezná události `GroupCall`); pokud je offline, dostane obecný push "Příchozí hovor" a klepnutí otevře chat skupiny. | NOT_RUN |
| GC16 | Zamčená aplikace (PIN) | B má zapnutý zámek aplikace a aplikaci v popředí zamčenou. A spustí hovor. | Obrazovka hovoru se neotevře přes zámek; po odemčení (do 45 s) se otevře příchozí hovor. | NOT_RUN |

Neověřeno nikde: iOS build (na Linuxu nejde zkompilovat, nativní kód se neměnil), chování audio session na iOS při
více peer spojeních, spotřeba baterie a CPU při 4 videích, provoz více instancí serveru (roster je v paměti jedné
instance).
