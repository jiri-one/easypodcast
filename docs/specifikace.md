# EasyPodcast: koncept specifikace

Koncept z 26. 11. 2026. Vychází ze zkušeností s goPodderem, AntennaPodem, Kasts
a Audiobookshelfem a z rešerše hotových řešení z 25. 11. Technické rozhraní pro vývoj popisuje
`docs/architecture.md`. Místa, o kterých je ještě potřeba rozhodnout, odkazují na otevřené otázky
na konci (O5, O7 až O12 a O15 až O21). Otázky O1 až O4, O6, O13 a O14 jsou rozhodnuté.

Úpravy z 26. 11.: podle prvních poznámek jednodušší synchronizace s jediným časem ze zařízení,
rozposlouchané díly odděleně od fronty a vyřazení dílu („už nechci poslouchat“). Po revizi
upřesněná pravidla synchronizace a fronty, délka dílu z přehrávače ve stavu dílu, hromadné
vyřazení podle stavu dílu a fronty, scénář 11 a rozhodnuté otázky O1 až O4 a O6.

Úpravy z 29. 12.: aplikace umí běžet i bez serveru, přejít na server a zpátky bez ztráty knihovny
a uložit ji do souboru (oddíl 4.5).

Úpravy z 1. 1. 2027: malá aplikace pro hodinky na poslech bez telefonu a výběr dílů pro ně v telefonu
nebo na počítači (oddíl 4.6).

## 1. Cíl

EasyPodcast je malý vlastní systém na poslech podcastů pro jednoho posluchače: server v Go na M1S
a klient ve Flutteru pro Android a Linux. Nahradil dřívější podcastové servery. Umí méně než ony,
ale co umí, funguje spolehlivě. Kdo poslouchá jen na jednom zařízení, server nepotřebuje: aplikace
umí běžet i sama (oddíl 4.5).

Hotovo je, když:

- poslech lze předávat mezi HiBreakem, Palmou, autem a PC bez ztráty pozice a bez skoků zpět;
- všechno se dobře čte a ovládá na e-inku;
- dva týdny každodenního poslechu proběhnou jen s EasyPodcastem.

## 2. Proč ne hotové řešení

- **goPodder s AntennaPodem a Kasts:** předávání rozbíjely chyby v aplikacích. AntennaPod #5444
  (načtený přehrávač si nechá starou pozici), #7080 (pozice −1 vrátí díl na začátek) a zahazování
  pozic pro díly, které telefon ještě nezná. Kasts označí díl za přehraný, když feed neuvádí
  délku. K listopadu 2026 není opravená žádná z těch chyb.
- **Audiobookshelf:** přehraje jen díly stažené na server a jeho autor odmítl přidat streamování.
- **Ostatní servery s vlastní aplikací** prošla rešerše z 25. 11. a žádný nevyhověl: rozhraní se
  na e-inku špatně čte, nebo se mezi zařízeními nepřenese přetočení zpět.

## 3. Zařízení a prostředí

| Zařízení | Systém | Použití |
|---|---|---|
| HiBreak | Android 14, e-ink, šířka asi 250 logických bodů | hlavní, každý den |
| Boox Palma | Android 11, e-ink, jen Wi-Fi | občas, stejné díly jako HiBreak |
| Boox Leaf2 | Android 11, e-ink, jen Wi-Fi | čtečka, od 27. 12. 2026 místo AntennaPodu |
| Hodinky Galaxy Watch8 | Wear OS, Bluetooth a Wi-Fi, bez LTE | občas, poslech do sluchátek bez telefonu |
| Auto | Android Auto z telefonu (O5) | procházení, přehrávání, skoky |
| Sluchátka | Galaxy Buds 2 | pauza, pokračování, „další“, „předchozí“ |
| PC | Manjaro, niri (Wayland), písmo z GTK (Liberation Sans 18, bez vyhlazování) | občas |
| Server | Odroid M1S (ARM64): rootless Podman a Quadlet, sdílený PostgreSQL, Caddy, Cloudflare Tunnel, stránka stavu, noční záloha | – |

Aplikace se do telefonů instalují mimo Google Play, takže Android Auto vyžaduje vývojářskou volbu
„Neznámé zdroje“.

Firmware Leaf2 nové aplikace na pozadí omezuje: přehrávači hned po odchodu z aplikace vezme
prioritu a po minutě mu zastaví službu. Pro EasyPodcast je proto zapnuté *Stay active in the
background* (karta Apps → podržet ikonu → Optimize → Others). Obyčejné nastavení baterie
v Androidu na to nestačí.

## 4. Co systém umí

Oddíly 4.1 až 4.4 popisují používání se serverem. Co se bez něj liší, říká oddíl 4.5.

### 4.1 Odběry a díly

- Nový podcast se přidá hledáním podle názvu v adresářích podcastů nebo vložením adresy
  feedu. Podcasty, které už jsou v odběrech, jsou ve výsledcích označené a klepnutí je rovnou
  otevře. U ostatních ukáže popis, odkaz na web, počet dílů a pět nejnovějších dílů (O14).
  Tlačítkem „Přidat podcast“ ho lze přidat a otevřít už během načítání těchto informací.
- Import a export OPML.
- Feedy čte server, aplikace jen tehdy, když běží bez něj. Server je stahuje každou hodinu,
  podmíněně přes `ETag` a `Last-Modified`, po chybách s delší prodlevou. Na stránce podcastu
  potažení seznamu dolů nebo ikona ⟳ obnoví jen tento podcast. Nové díly (potažením nebo ikonou ⟳) a
  záhlaví okna na Linuxu obnovují všechny odběry nebo se připojí k probíhajícímu obnovení všech.
  Záhlaví při obnovení všech ukazuje počet feedů, u kterých pokus o stažení skončil, a celkový
  počet. Ikona ⟳ se mezitím mění v kroužek, který se plní.
- Zrušení odběru jen zastaví stahování feedu. Díly i jejich stav zůstanou a nové přidání stejné
  adresy odběr obnoví.
- Seznam podcastů je řazený podle počtu přehraných dílů, po přepnutí abecedně.
- Detail podcastu ukazuje díly od nejnovějšího a u každého stav: nový, nepřehraný,
  rozposlouchaný se zbývajícím časem, přehraný, vyřazený, stažený. Díl, který není přehraný ani
  vyřazený a má pozici pod 10 s, je „nový“, jen když vyšel v posledních 30 dnech, stejně
  jako v Nových dílech. Starší díly a díly bez data jsou „nepřehrané“. Popis dílu je prostý text
  s klikacími odkazy. Detail dílu z minulých let ukazuje datum i s rokem. V detailu podcastu
  i ve výsledcích hledání mají díly z minulých let nad sebou nadpis s rokem.
- Hledat jde v jednom podcastu nebo přes nabídku „Hledat“ ve všech odběrech. Hledání ve všech
  odběrech ukáže podcasty podle názvu a až 100 dílů s hledanými slovy v názvu, od nejnovějšího.
  Názvy fungují i bez připojení. Až 100 dílů nalezených v popisu doplní server pod nadpis
  „Nalezeno v popisu dílu“, takže je časté slovo v názvech nevytlačí. V obou hledáních volby
  „Vše“ (výchozí), „Přehrané“ a „Nepřehrané“ filtrují díly před omezením počtu výsledků. Mezi
  nepřehrané patří i rozposlouchané a vyřazené díly. V jednom podcastu funguje filtr i bez zadaného
  textu. Když popisy prohledat nejde, hledání to řekne. Prázdné hledání ve všech odběrech vysvětlí,
  co prohledává, a odkaz „Hledat nové podcasty“ předá zadaný text hledání nových podcastů.
- **Rozposlouchané:** díly, které nejsou přehrané ani vyřazené a mají pozici aspoň 10 s,
  naposledy poslouchané nahoře. Samostatný seznam, nezávislý na frontě. Když posluchač omylem
  spustí díl a hned ho zastaví, do seznamu se nedostane. Všechna zařízení to odvozují stejně,
  jen ze stavu dílu.
- **Fronta:** ručně seřazené díly, které se mají poslouchat. Přehrané a vyřazené díly v ní nejsou
  vidět a nepřehrávají se.
- **Vyřadit díl** („už nechci poslouchat“, název akce: O21): díl zmizí z rozposlouchaných, z fronty
  i z nových dílů a pozice se vynuluje. Každé zařízení smaže stažený soubor dílu, jakmile se
  o vyřazení dozví. Mezi přehrané se nepočítá, takže neovlivní ani řazení podcastů podle počtu
  přehraných dílů. V detailu podcastu zůstane označený jako vyřazený (O21). Když se díl pustí
  znovu, vyřazení se zruší a díl začne hrát od začátku. Vyřadit lze i dosud nepuštěný díl,
  přehraný ne.
- Hromadná akce „vyřadit tento a starší díly“ v detailu podcastu vyřadí vybraný díl a všechny
  starší díly, ale jen ty se stavem „nový“ nebo „nepřehraný“: rozposlouchaných, přehraných
  a dílů ve frontě se nedotkne. Díly neoznačí jako přehrané, takže neovlivní počty přehraných
  dílů.
- Ruční akce „označit jako přehrané“ (třeba po poslechu jinde) a „označit jako nepřehrané“
  (od začátku, zruší i vyřazení).
- Nové díly napříč odběry (O7). Seznam obsahuje nové díly z posledních 30 dnů, které jsou stále
  ve feedu. Ve výchozím stavu se zobrazují díly ze všech odběrů a volbou „Zobrazovat v Nových
  dílech“ na stránce „O podcastu“ lze jednotlivý podcast ze seznamu skrýt.
  Volba je uložená na serveru u odběru, takže platí na všech zařízeních, a stejně jako odběr se
  mění jen online.
- Podržením podcastu v seznamu (na PC kliknutím pravým tlačítkem) se zobrazí stejné volby
  „Zrušit odběr“ a „Zobrazovat v Nových dílech“ jako na stránce „O podcastu“.

### 4.2 Přehrávání

- Díly se přehrávají přímo z adresy vydavatele, server je nestahuje ani nepřeposílá. Povolené jsou
  i adresy `http://`, protože některé feedy https nemají.
- Stažení do telefonu pro poslech bez sítě (O12). Stažený soubor zůstane, když vydavatel změní jen
  část adresy za otazníkem nebo mřížkou, třeba přístupový klíč placeného feedu. Jiná změna adresy
  ho smaže.
- Ovládání: přehrát a pauza, skok zpět a vpřed (O9). Rychlé stisky tlačítek pro skok se sčítají,
  i když přehrávač ještě načítá zvuk po předchozím skoku. Rychlost a časovač spánku (O8) jsou
  ve výchozím stavu skryté; ukáže je jeden přepínač v Nastavení.
- Oznámení a zamykací obrazovka s ovládáním (posuvník: O10).
- Sluchátka a Bluetooth: pauza, pokračování, „další“ a „předchozí“ (O9).
- Android Auto: Rozposlouchané (v autě se vejde jen „Rozehrané“), Fronta, Stažené a Podcasty s díly,
  skoky zpět a vpřed. Seznamy ukazují obálky, které už telefon má uložené (Rozposlouchané, Fronta a
  Stažené obálku podcastu, podcast u dílu jeho vlastní obrázek, a když ho telefon nemá, obálku
  podcastu), a u rozehraných dílů průběh; podcasty jsou mřížka obálek. Podcast v autě ukazuje na
  rozdíl od telefonu jen díly, které nejsou přehrané ani vyřazené: nejvýš 100 nejnovějších pod
  nadpisem „Nepřehrané“. Dokud je telefon připojený k autu, tlačítko Stop chybí v autě i v oznámení
  telefonu, protože v autě vypadá jako prázdný čtverec a ukončí celé přehrávání. Funguje i se
  zavřenou aplikací.
- Díl se označí jako přehraný, až když přehrávač ohlásí jeho skutečný konec (O13), a začne hrát
  další díl z fronty. Pauza těsně před koncem díl nechá rozposlouchaný, takže závěr se nikdy
  neusekne. Automatické pokračování je zapnuté a v nastavení ho lze vypnout. Spánek „do konce
  dílu“ zastaví přehrávání dřív, než začne další díl.
- Délka dílu se bere z přehrávače, ne z feedu. Feedy ji často neuvádějí nebo uvádějí špatně,
  třeba kvůli dynamicky vkládaným reklamám. Zařízení posílá změřenou délku se stavem dílu, takže
  zbývající čas ukážou i ostatní zařízení.

### 4.3 PC

- Stejná aplikace pro Linux: přehrávání, rozposlouchané, fronta, podcasty s díly, označení
  přehraných a vyřazení. Stahování pro poslech bez sítě tu není potřeba, takže odpadá
  i obrazovka Stažené. Vybrat díl do hodinek (oddíl 4.6) jde i tady.
- Písmo a velikost podle GTK, mediální klávesy přes MPRIS.
- Okno široké aspoň 42 em (u písma Liberation Sans 18 asi 1150 px) má nahoře lištu se seznamy
  Rozposlouchané, Fronta, Nové díly a Podcasty, časem načtení feedů, obnovením všech podcastů,
  hledáním a nabídkou (přidání podcastu, nastavení, stav feedů, OPML, klávesové zkratky,
  ukončení). Pod ní je seznam a vedle detail vybraného dílu s obalem a akcemi pod sebou ve
  stejně širokých tlačítkách. Bez výběru detail ukáže otevřený podcast, jinak podcast pod
  kurzorem v Podcastech, jinak díl v přehrávači, jinak hlavní klávesy. Dole je lišta přehrávače
  s časovou osou na jednom řádku. Užší okno (třeba na Paperliku) má rozvržení telefonu.
- Kliknutím na obrázek v detailu dílu, v širokém okně i v detailu podcastu, se obrázek zvětší
  na celé okno, nejvýš však na své vlastní rozlišení; zavře se dalším kliknutím nebo Esc.
  Obrázek menší než jeho místo v detailu zvětšit nejde, protože by se jen zmenšil. Telefon
  ukazuje obrázek v detailu přes celou šířku, takže ho nezvětšuje.
- Okno nemá systémový titulek: horní lišta aplikace v obou rozvrženích nese tlačítka
  minimalizovat, maximalizovat a zavřít. Za její volné místo nebo nadpis stránky jde okno
  přetáhnout, dvojklik ho maximalizuje a okraje okna mění jeho velikost. Zavření funguje jako
  Ctrl+Q: přehrávání se pozastaví a pozice se odešle, než se aplikace ukončí.
- Klávesy v obou rozvrženích: mezerník přehrává a pozastavuje, šipky vlevo a vpravo skáčou,
  nahoru a dolů vybírají v seznamu, Enter otevře vybranou položku a otevřený díl přehraje, Esc
  vrací zpět, Ctrl+Page Up a Ctrl+Page Down přepnou na předchozí nebo další seznam, Alt+1 až
  Alt+4 přímo na jeden z nich, Q přidá do fronty nebo z ní odebere, M označí díl jako přehraný
  nebo nepřehraný, Delete ho vyřadí, Alt+šipky ho posouvají ve frontě, Shift+F10 nebo klávesa
  Menu otevře akce dílu, Ctrl+F hledání, F5 nebo Ctrl+R obnoví všechny podcasty, Ctrl+N přidá
  podcast, Ctrl+, otevře nastavení, F10 nabídku širokého okna, F1 nebo Ctrl+? přehled kláves a
  Ctrl+Q aplikaci ukončí. Při psaní do pole fungují jen Esc, F1, F5, F10, zkratky s Ctrl a Alt+1
  až Alt+4; šipka dolů z hledání přejde do výsledků. Popisky tlačítek ukazují jejich klávesy.
- Aplikace po spuštění zůstane přihlášená.
- Webová verze: O16.

### 4.4 MCP pro vlastní agenty

Lokální MCP server na Linuxu používá přihlášení desktopové aplikace a komunikuje přes standardní
vstup a výstup. Agent může hledat podcasty a díly, spravovat odběry, měnit adresu feedu podcastu,
označovat díly a upravovat frontu. Změny posílá přes API serveru. Soukromý deník umožňuje vrátit
zaznamenanou změnu, pokud se její hodnoty mezitím nezměnily. Názvy a popisy z feedů jsou
nedůvěryhodný obsah.

### 4.5 Bez serveru

- Při prvním spuštění si posluchač vybere „Používat bez serveru“, nebo „Připojit k serveru“. Aplikace
  má vždy jen jednu knihovnu a volbu jde později změnit v Nastavení. Prázdná knihovna se otevře na
  seznamu podcastů, kde jde hned přidat první.
- Bez serveru dělá aplikace jeho práci sama: stahuje feedy, páruje díly, hledá v popisech
  i v adresářích podcastů a zmenšuje obrázky dílů. Běží v ní stejný kód v Go jako na serveru
  (oddíl 8), takže feed dopadne v obou režimech stejně. Navíc přečte i feed z místní sítě a na Linuxu
  použije proxy nastavenou v systému. Odběry, stav dílů a fronta jsou jen v zařízení a nikam se
  neposílají. Všechno ostatní funguje jako se serverem.
- Feedy se obnovují při spuštění aplikace, při návratu do popředí a po návratu sítě, vždy jen ty,
  které jsou na řadě: hodinu po posledním úspěchu. Dokud je aplikace v popředí nebo hraje, hlídá to
  každých 15 minut. Seznamy se po automatickém obnovení překreslí jednou, až na konci. Ruční
  obnovení funguje jako se serverem. Se zavřenou aplikací se nic nestahuje.
- Chybějící spojení není chyba feedu a pokus se brzy zopakuje. Jen chyba samotného feedu prodlevu
  prodlužuje, nejvýš na 24 hodin.
- Podcasty se hledají v Apple Podcasts pro zemi nastavenou v zařízení. Youradio Talk přijde na řadu
  jen tehdy, když má zařízení nastavenou češtinu nebo Česko.
- Náhled obrázku dílu dělá zařízení z obrázku od vydavatele. Při volbě „Stahovat jen přes Wi-Fi“ ho
  mimo Wi-Fi nestahuje a ukáže obálku podcastu.
- **Přechod na server** („Připojit k serveru“): aplikace po přihlášení předá serveru všechny podcasty
  i s díly, které z feedů mezitím zmizely, a potom stavy dílů a frontu. Se vším, co už server má, se to
  spojí podle stejných pravidel jako při čtení feedu; ze dvou stavů jednoho dílu a ze dvou front platí
  novější. Dokud není předané všechno, nic se v zařízení nemění, takže přenos jde zrušit i zopakovat.
  Stažené díly zůstanou. S vypnutým přepínačem „Přenést knihovnu na server“ naopak knihovnu
  v zařízení po potvrzení nahradí ta ze serveru.
- **Odpojení od serveru** („Odpojit a používat bez serveru“): aplikace pokračuje s tím, co má,
  i uprostřed poslechu. Funguje to i bez spojení, třeba když server navždy skončil. Na serveru se nic
  nesmaže. Po odhlášení ze serveru jde pokračovat stejně, volbou „Používat bez serveru“.
- **Záloha** (jen bez serveru): „Uložit zálohu“ zapíše celou knihovnu do jednoho souboru a „Obnovit ze
  zálohy“ jí nahradí obsah aplikace, třeba v novém telefonu. Stažené díly v ní nejsou. Poškozený nebo
  cizí soubor aplikace odmítne a knihovna zůstane, jak byla.
- MCP server (oddíl 4.4) ani aplikace v hodinkách (oddíl 4.6) bez serveru nefungují.

### 4.6 Hodinky

Když posluchač nemá telefon u sebe, hraje mu do sluchátek malá aplikace v hodinkách. S telefonem
v kapse ji nepotřebuje: pauzu i skoky v telefonu umí systémové ovládání hodinek. Hodinky jsou
u serveru další zařízení a telefon jim přehrávání nezprostředkuje.

- **Přihlášení**: v telefonu Nastavení → Server → „Přihlásit hodinky“. Telefon si pro ně vyžádá vlastní
  token a předá jim ho. Na hodinkách se nic nepíše.
- **Výběr odjinud**: na počítači i v telefonu má díl akci „Stáhnout do hodinek“. Hodinky si ho stáhnou
  samy přes Wi-Fi a nic se na nich nedělá: do půl hodiny, na ruce jen když je telefon na Wi-Fi, a po
  výběru v telefonu, který je u nich, hned. U dílu je vidět „čeká na hodinky“, potom „v hodinkách“,
  a všechny takové díly ukazuje v nabídce seznam „Hodinky“. Vybraných dílů může být víc, jsou navíc ke
  třem z dalšího bodu a hrají před nimi, v pořadí výběru. Výběr končí, když se díl doposlouchá nebo
  vyřadí, nebo akcí „Odebrat z hodinek“. Díl, který si hodinky stáhly samy, v nich podrží akce
  „Nechat v hodinkách“.
- **Stahování**: na nabíječce si hodinky přes Wi-Fi samy stáhnou tři díly: naposledy rozposlouchaný
  a další podle fronty. Přehrané a vyřazené díly smažou hned, ostatní přebytečné až po stažení těch
  nových, aby bylo pořád co poslouchat. Aspoň 256 MB nechají volných.
- **Seznam**: stažené díly se zbývajícím časem a velikostí, vybrané a k nim nejvýš tři další. První je
  ten, který na hodinkách hrál naposledy, a po novém výběru vybraný. Když něco chybí, je tam napsané,
  na co se čeká.
- **Přehrávač**: název, pauza, −15 a +30 s, zbývající čas a průběh po obvodu displeje. Posouvat se po
  obvodu nedá, aby pozici nezměnil náhodný dotyk. Po dohrání pokračuje další vybraný díl, potom díl
  z fronty, který v hodinkách je.
- **Dlaždice Pokračovat** i tlačítko na sluchátkách pustí první díl ze seznamu.
- **Zvuk** jde jen do sluchátek nebo reproduktoru připojeného k hodinkám. Bez nich se otevře systémový
  výběr výstupu.
- **Pozice** se řídí oddílem 6. Bez sítě si je hodinky pamatují a pošlou později, i když je aplikace
  zavřená.

Podcasty se na hodinkách nepřidávají ani nehledají, nové díly se netřídí, fronta se neupravuje a popisy
dílů tam nejsou.

## 5. Co systém dělat nebude

- video a YouTube, přepisy, funkce AI přímo v aplikaci. Vlastní agenti posluchače mohou
  spravovat knihovnu přes MCP server (§4.4);
- doporučování a objevování, komentáře, hodnocení, sdílení;
- štítky, inbox, chytré playlisty, statistiky kromě počtu přehraných dílů;
- upozornění na nové díly;
- stahování, převod a přeposílání dílů na serveru;
- více uživatelů (O17);
- synchronizace mezi zařízeními bez serveru a obnovování feedů na pozadí bez serveru;
- iOS, Windows a macOS;
- gPodder API (O18);
- rozšíření Podcasting 2.0 (kapitoly: O8).

## 6. Synchronizace

Co nejjednodušší pravidla. Každé míří na konkrétní selhání z listopadu. Platí, když aplikace
používá server; bez něj není co synchronizovat.

1. **Stav dílu** drží server: pozici, stav (žádný, přehráno nebo vyřazeno), délku změřenou
   přehrávačem a čas změny podle hodin zařízení. Klíčem je ID dílu, které přidělil server. Seznam
   dílů vede server; aplikace díly nepáruje podle vlastního čtení feedu. Když aplikace dostane stav
   nebo místo ve frontě pro díl, který ještě nemá, uloží si je a díl si stáhne ze serveru; nikdy je
   nezahodí. AntennaPod takové pozice zahazoval.
2. **Zařízení posílá stav dílu** při každé jeho změně: při každé pauze včetně automatické (vytažení
   sluchátek, hovor, převzetí zvuku jinou aplikací), při skoku a posunu, na konci dílu, při vyřazení
   a ručním označení a během přehrávání pravidelně (O19) i jednou navíc při dosažení prahu 10 s
   pro Rozposlouchané. Stav nese čas, kdy změna na zařízení nastala, a tento čas se nemění, ani
   když se stav odešle později. Co nelze odeslat (zařízení je bez sítě, server neodpovídá nebo hlásí
   chybu), si zařízení pamatuje, u každého dílu jen poslední stav, a zkouší to znovu: s rostoucí
   prodlevou, dokud proces aplikace běží, i na pozadí, a navíc při každém spuštění aplikace, návratu
   do popředí, přechodu na pozadí a zavření. AntennaPod na Palmě 22. 11. odeslal večerní pozici až
   ráno.
3. **Server stav přijme, jen když je novější** než ten uložený. Rozhoduje čas změny ze zařízení,
   ne pořadí doručení, takže pozdě odeslaný poslech bez sítě nepřepíše novější poslech z jiného
   zařízení. Přetočení zpět je obyčejný novější stav a projde všude. Hodiny zařízení se
   seřizují ze sítě, víc není potřeba.
4. **Před spuštěním přehrávání** a před pokračováním nebo posunem dílu, který je déle než 30 s
   pozastavený, se zařízení zeptá serveru na stav dílu, počká na odpověď nejvýš 2 s a novější stav
   převezme (AntennaPod #5444). Platí to bez ohledu na to, odkud pokyn přišel: z aplikace, oznámení,
   zamykací obrazovky, sluchátek, Bluetooth nebo Android Auto. Když je díl mezitím jinde přehraný
   nebo vyřazený, automatické pokračování fronty ho přeskočí a ruční spuštění ho přehraje od
   začátku. Bez odpovědi do 2 s hraje zařízení z vlastní pozice (známé omezení).
5. **Zařízení, které právě hraje,** nepřevezme pozici hraného dílu od ostatních zařízení.
6. **Celý stav najednou:** zařízení si stáhne stav všech dílů a frontu při spuštění, po návratu do
   popředí, po odeslání změn, které čekaly bez sítě, a dokud je aplikace otevřená, každých
   15 minut. Ze seznamů dílů stáhne jen ty, které se změnily. Předtím vždy odešle, co čeká. Novější
   stavy dílů i frontu převezme i s časem ze serveru a zpátky je neposílá. Pro jednoho posluchače
   jsou to kilobajty, takže odpadá zjišťování „co se změnilo od minula“, na kterém gPodder servery
   ztrácely pozdní změny.
   **Živé změny** (přepínač v Nastavení, na každém zařízení zvlášť, ve výchozím stavu zapnutý):
   dokud je aplikace v popředí, čeká na serveru až 50 s na změnu stavu a po každé odpovědi se
   zeptá znovu. Změna z jiného zařízení se tak ukáže zhruba do sekundy. Posun pozice, který nemění
   složení ani pořadí seznamů, aplikace uloží hned, ale ukáže ho až minutu po posledním posunu
   nebo při nejbližším běžném stažení, aby se e-ink při poslechu na jiném zařízení nepřekresloval
   každých 30 s. Po návratu sítě na Androidu aplikace hned zopakuje nepovedené stažení stavu
   i čekání.
7. **Žádná magická čísla:** pozice je vždy ≥ 0, přehráno a vyřazeno jsou samostatné stavy a nic
   se neodvozuje z délky ve feedu (AntennaPod #7080, Kasts). Po konci dílu, vyřazení nebo ručním
   označení už přehrávač pozici toho dílu neposílá, dokud se díl znovu nespustí, takže tyto stavy
   nepřepíše žádná pozdější pozice.
8. **Fronta** se posílá celá, s časem změny ze zařízení, a platí novější verze. Mění ji jen ruční
   úprava (přidání, odebrání, přesun) a před ní si zařízení stáhne aktuální frontu ze serveru, pokud
   to stihne do 2 s. Konec dílu ani vyřazení frontu nemění: přehrané a vyřazené díly fronta jen
   skryje a z uložené fronty zmizí při příští ruční úpravě. Přidání přehraného nebo vyřazeného dílu
   do fronty zruší jeho stav přehraný nebo vyřazený a vynuluje pozici.
9. **Odběry** se mění jen online, přímo na serveru. Přidání podcastu totiž vyžaduje stažení
   feedu. Stejně se vybírají díly do hodinek, ty bez serveru nefungují.

## 7. Server

- Go, jedna binárka. Image pro arm64 se sestavuje v GitHub Actions a ukládá do ghcr.io; na M1S
  server běží jako kontejner v Quadletu.
- Vlastní databáze a role ve sdíleném PostgreSQL. Role vidí jen svou databázi. Databáze je
  v noční záloze od prvního dne.
- Feedy čte knihovna gofeed. Díl se páruje podle GUID, bez GUID podle adresy souboru. Když se
  změní jen adresa souboru, server ji přepíše. Díly, které z feedu zmizí, server nemaže. Čtení feedů,
  párování dílů, hledání v adresářích a náhledy jsou v balíku `server/feed`, který používá i aplikace
  bez serveru.
- U každého feedu je v aplikaci vidět čas posledního úspěšného stažení a poslední chyba.
- `/health` pro stránku stavu M1S.
- Adresa: `easypodcast.jiri.one` (O2). Přístup z domácí sítě: O20.

Datový model (náčrt):

| Tabulka | Obsah |
|---|---|
| `podcasts` | adresa feedu, název, odebírá se (ano, ne), `ETag`, `Last-Modified`, stav feedu |
| `episodes` | podcast, GUID, adresa souboru, název, datum, délka z feedu, popis, zmizel z feedu |
| `episode_state` | díl, pozice, stav (žádný, přehráno, vyřazeno), délka z přehrávače, čas změny ze zařízení |
| `queue` | díly v pořadí, čas změny ze zařízení |
| `watch_picks` | díly vybrané do hodinek v pořadí výběru |
| `devices` | název, otisk tokenu, poslední spojení, u hodinek díly, které v nich jsou |

API (náčrt, JSON):

| Volání | Účel |
|---|---|
| `POST /api/login` | jméno, heslo a název zařízení → token zařízení |
| `POST /api/logout` | zrušit token tohoto zařízení |
| `POST /api/devices` | token pro další zařízení téhož posluchače, třeba pro hodinky |
| `GET /api/state` | stav všech dílů, fronta a díly pro hodinky |
| `POST /api/state` | dávka stavů dílů, případně fronta |
| `GET /api/episodes/{id}/state` | rychlý dotaz před spuštěním (pravidlo 4) |
| `PUT` a `DELETE /api/episodes/{id}/watch` | vybrat díl do hodinek a výběr zrušit |
| `PUT /api/watch` | hodinky ohlásí, které díly v nich jsou |
| `GET /api/podcasts` | odběry a stav feedů |
| `GET /api/podcasts/preview` | informace o podcastu z jeho feedu, nic neukládá |
| `GET /api/podcasts/{id}/episodes` | díly podcastu, s `ETag` |
| `GET /api/episodes/{id}` | díl s popisem, až když se otevře |
| `GET /api/episodes/{id}/thumbnail` | malý náhled vlastního obrázku dílu pro seznam dílů podcastu |
| `POST /api/podcasts`, `DELETE /api/podcasts/{id}` | přidat a zrušit odběr (díly i stav zůstanou) |
| `PUT /api/podcasts/{id}/feed` | změnit adresu feedu (díly i stav zůstanou) |
| `POST /api/podcasts/import` | převzít podcast s díly z aplikace, která běžela bez serveru, a vrátit ID dílů |
| `POST /api/podcasts/{id}/refresh` | obnovit jeden odebíraný podcast a počkat na konec pokusu |
| `GET /api/directory` | hledání podcastů v adresářích, odebírané označené (O14) |
| `POST /api/refresh` | spustit ruční obnovení všech odběrů nebo se připojit k probíhajícímu, vrátit jeho stav |
| `GET /api/refresh` | stav ručního obnovení všech odběrů (`running`, `done`, `total`) |
| `GET` a `POST /api/opml` | export a import |
| `GET /health` | pro stránku stavu M1S |

## 8. Klient

- Flutter, jeden kód pro Android a Linux. Minimálně Android 11 kvůli Palmě (O5).
- Knihovny: just_audio s audio_service (oznámení, sluchátka, Android Auto), na Linuxu media_kit
  a MPRIS, sqflite (SQLite) pro místní data a neodeslané stavy, background_downloader pro
  stahování.
- Kód v Go z balíku `server/feed` je v aplikaci jako sdílená knihovna, kterou Dart volá přes FFI
  mimo vlákno rozhraní. Pro každou architekturu přidá asi 9 MB. Načte se až při prvním použití,
  takže se serverem neběží vůbec. Běžnému feedu stačí desítky MB paměti, feedu u povolené meze 64 MB
  stovky. Po skončení práce ji knihovna hned vrátí systému.
- Místní kopie odběrů, dílů a stavu. Bez sítě funguje všechno kromě nových dílů, změn odběrů,
  popisů dílů (ty jen se serverem) a přehrávání nestažených dílů.
- Když nic nehraje, aplikace na pozadí jen dokončuje rozběhnutá stahování a odesílání čekajících
  změn, to druhé jen dokud běží její proces (pravidlo 2).
- Oprávnění jen pro síť, oznámení a přehrávání na pozadí (aplikace PodFetch chce i mikrofon).
- Jazyk: čeština a angličtina (O4).

### 8.1 E-ink

- Jen černá a bílá, v tmavém režimu systému obráceně kromě obálek. Šedá nanejvýš pro vedlejší text,
  s kontrastem aspoň 7 : 1.
- Žádné animace, přechody obrazovek ani vlnky po dotyku.
- Nevybrané položky dolní lišty tmavé, ikony černé, karty a pole s obrysem místo stínu.
- Žádné barvy z obrázků ani barevné přechody. Obrázky: O11. Seznamy, které míchají podcasty, ukazují
  u dílu obálku podcastu, aby bylo hned vidět, odkud díl je. Seznam dílů jednoho podcastu ukazuje u
  každého dílu malý čtvercový náhled jeho vlastního obrázku z feedu (nejvýš 128 px, dělá ho server);
  díl bez vlastního obrázku nebo s obrázkem, který se nenačte, má obálku podcastu, a když vlastní
  obrázek nemá žádný díl podcastu nebo mají všechny díly stejný, zůstane seznam bez obrázků.
  Přehrávač a detail dílu ukazují celý vlastní obrázek dílu, jinak obálku podcastu; celý obrázek se
  stáhne až pro přehrávač, detail dílu nebo stažený díl.
- Velké dotykové plochy, text u ikon, kde ikona sama nestačí.
- Rozvržení už od šířky 250 logických bodů (HiBreak).
- Čas přehrávání se obnovuje jen občas (O15), aby se displej zbytečně nepřekresloval.

### 8.2 Obrazovky (návrh)

1. **Rozposlouchané:** naposledy poslouchané nahoře.
2. **Fronta.**
3. **Podcasty**, odtud detail podcastu s díly.
4. **Nové díly** (O7).
5. **Stažené** a s přihlášenými hodinkami **Hodinky**.
6. **Přehrávač** se otevře z malého přehrávače, který je vidět na všech ostatních obrazovkách.
7. **Nastavení:** server a přihlášení, skoky, přepínač rychlosti a časovače spánku (rychlost jen
   když je zapnutý), pokračování fronty, živé změny z ostatních zařízení, stahování, stav feedů. Bez
   serveru místo živých změn záloha.

Při prvním spuštění jim předchází volba, jestli aplikace poběží se serverem, nebo bez něj.

Dolní lišta: Rozposlouchané, Fronta, Podcasty a Stažené. Do šířky HiBreaku se vejdou čtyři
položky s krátkými popisky, pátá už těžko (O7).

### 8.3 Distribuce a licence

- APK podepsané vlastním klíčem a instalace přes adb. Později vlastní F-Droid repozitář, aby
  aktualizace hlídal Droid-ify.
- Veřejný repozitář `github.com/jiri-one/easypodcast`, licence GPL-3.0 jako u ostatních aplikací
  (O3).
- Převzatý kód: Anytime Podcast Player (BSD-3) a Pocket Podcasts (MIT), vždy s uvedením autora.

## 9. Bezpečnost a soukromí

- Jeden uživatel. Heslo se nastavuje příkazem na serveru a zadává ho člověk, nic se negeneruje.
- Aplikace pošle heslo jen při přihlášení, potom používá token zařízení. Tokeny lze vypsat
  a rušit jednotlivě příkazem na serveru, třeba po ztrátě telefonu. Odhlášení v aplikaci zruší
  token toho zařízení.
- Hodinky heslo neznají. Přihlášená aplikace v telefonu jim předá jejich vlastní token, který jde
  zrušit zvlášť. Každé přihlášené zařízení umí přidat další, proto se po ztrátě vyplatí podívat do
  výpisu zařízení, jestli v něm není neznámé.
- Omezený počet pokusů o přihlášení, žádná registrace.
- Hesla ani tokeny se nikdy nedostanou do logu.
- Na Linuxu aplikace při startu odebere ostatním uživatelům přístup ke složce s daty, kde je
  místní databáze i token. Když to systém nedovolí, aplikace běží dál.
- Žádná telemetrie. Navenek se server připojuje jen k adresám feedů, k obrázkům dílů, ze kterých dělá náhledy, a při hledání podcastu k adresářům Apple Podcasts a Youradio Talk (O14). Oba dostanou jen hledaný text, a to od serveru, ne od telefonu. Když adresář hledání přesměruje jinam, dostane text i cíl přesměrování. Youradio se server ptá, jen když Apple nic odpovídajícího nenajde. Náhledy obrázků ve výsledcích načítá aplikace přímo ze serverů Applu a Youradia (`i.actve.net`), stejně jako obrázky podcastů a celé obrázky dílů načítá od vydavatelů.
- Server čte i feed podcastu, o kterém si posluchač otevře informace ve výsledcích hledání.
  Bez serveru se k feedům, adresářům i obrázkům připojuje přímo zařízení, takže tyto služby vidí jeho
  adresu. Na rozdíl od serveru smí i na adresy v místní síti.
- Záloha knihovny není šifrovaná a jsou v ní i adresy soukromých feedů s přístupovými klíči. Aplikace
  na to před uložením upozorňuje.

## 10. Postup

| Etapa | Obsah | Hotovo, když |
|---|---|---|
| E0 | specifikace, název (O1), repozitář (O3), projekt v `~/dev` a v T3 | specifikace je schválená |
| E1 | server na `easypodcast.jiri.one`, převod odběrů a stavu, nasazení vedle starého serveru, záloha, hlídání | server drží stejné odběry a stav jako starý server |
| E2 | Android: přihlášení, rozposlouchané, podcasty, díly, vyřazení, streamování, stahování, oznámení, sluchátka, synchronizace | projdou scénáře 1, 3, 4 a 7 až 11 mezi HiBreakem a Palmou |
| E3 | Android: fronta, Android Auto | projdou scénáře 2 a 5 a dva týdny poslechu proběhnou jen s EasyPodcastem |
| E4 | Linux (případně web) | projde scénář 6 a díl dohraný v autě (scénář 2) je přehraný i na PC |
| E5 | smazat staré podcastové servery, doplnit README m1s-hosting (hotovo 27. 12. 2026) | nic starého neběží |
| E6 | aplikace bez serveru, přechody oběma směry a záloha | projdou scénáře 12 až 15 |

Živé změny, původně plánované po E5 přes SSE, fungují přes čekající `GET /api/state` (oddíl 6,
pravidlo 6).

## 11. Akceptační scénáře

| # | Scénář | Co má platit |
|---|---|---|
| 1 | pauza vytažením sluchátek nebo hovorem | server má pozici z okamžiku pauzy |
| 2 | dohrání dílu v autě | díl je přehraný i na Palmě, fronta pokračuje |
| 3 | přetočení zpět na HiBreaku | Palma pokračuje od přetočené pozice |
| 4 | Palma hraje bez sítě, potom pokračuje HiBreak, nakonec se Palma připojí | zůstane novější pozice z HiBreaku |
| 5 | Android Auto: procházení, skoky, start se zavřenou aplikací | ovládání funguje, pozice dorazí na server |
| 6 | PC po poslechu v telefonu | PC pokračuje od pozice z telefonu |
| 7 | systém ukončí aplikaci během přehrávání | ztratí se nejvýš poslech za jeden interval z O19 |
| 8 | pozice pro nový díl, který druhé zařízení ještě nemá | druhé zařízení dostane díl i pozici |
| 9 | díl vyřazený na HiBreaku | na Palmě zmizí z rozposlouchaných, smaže se stažený soubor a mezi přehrané se nepočítá |
| 10 | restart M1S během poslechu | žádný stav se neztratí |
| 11 | Palma hraje bez sítě, po pauze se připojí k Wi-Fi a aplikaci na ní nikdo neotevře, potom pokračuje HiBreak | pokud proces aplikace na Palmě ještě běží, HiBreak pokračuje od pozice z Palmy; jinak jen tehdy, když se aplikace na Palmě otevře dřív, než HiBreak začne hrát (oddíl 12) |
| 12 | nová instalace bez serveru: přidání podcastů, poslech, ukončení a nové spuštění | odběry, pozice i fronta zůstanou, nové díly se načtou samy a všechno ostatní funguje i bez sítě |
| 13 | přechod na server, který už část podcastů má | server i ostatní zařízení mají odběry, díly včetně zmizelých z feedu, novější ze dvou stavů a frontu; nic není dvakrát a stažené díly zůstanou |
| 14 | odpojení od serveru, který neodpovídá | knihovna i přehrávání pokračují a první obnovení feedů nic nezdvojí |
| 15 | obnovení ze zálohy v jiném zařízení | odběry, díly, stavy i fronta jsou stejné |
| 16 | hodinky přes noc na nabíječce | ráno je v nich co pouštět, i když je předtím nikdo neotevřel |
| 17 | hodina poslechu z hodinek bez telefonu a bez sítě, potom poslech v telefonu | poslech nevypadl a telefon pokračuje tam, kde hodinky skončily |
| 18 | díl vybraný na počítači, hodinky na ruce a telefon doma na Wi-Fi | do půl hodiny je díl v hodinkách, počítač to ukáže a tlačítko na sluchátkách ho pustí; na hodinky nikdo neťukl |

## 12. Známá omezení

- Dynamicky vkládané reklamy: stejný díl může mít na dvou zařízeních jinak dlouhé reklamy, takže
  stejný čas nemusí znamenat stejné místo. Týká se všech přehrávačů.
- Android Auto u aplikací mimo Google Play vyžaduje vývojářskou volbu.
- Pořadí stavů určují hodiny zařízení. Ty se seřizují ze sítě a jsou přesné na sekundy. Zařízení
  s ručně špatně nastaveným časem by pořadí pokazilo.
- Zařízení, které začne hrát bez spojení se serverem nebo bez jeho odpovědi do 2 s, hraje
  z pozice, kterou zná. Jeho poslech je novější, takže přepíše i pozici z jiného zařízení,
  která je v dílu dál.
- Neodeslaný stav se odešle, jen pokud proces aplikace ještě běží, nebo až při jejím dalším
  spuštění; odesílání tato verze nesvěřuje systémové úloze na pozadí (WorkManager). Po pauze zůstává
  oznámení přehrávače, takže proces obvykle běží dál. Když ho systém ukončí, dorazí změna až po
  dalším otevření aplikace. Jiné zařízení, které mezitím začne hrát, pokračuje ze starší pozice a
  jeho novější poslech pak platí (scénář 11).
- Když se fronta upraví na zařízení, které nemá její aktuální verzi (třeba na Palmě bez sítě),
  platí po připojení celá jen novější z obou verzí a úpravy v té druhé se ztratí.
- Hodinky se o změnách z ostatních zařízení dozvědí, až když se v nich aplikace otevře, před spuštěním
  nebo posunem pozastaveného dílu, při pravidelné kontrole nebo od telefonu, který je u nich.
  Nevybrané díly si stahují jen na nabíječce.
- Android omezuje práci na pozadí aplikaci, kterou nikdo neotevírá, až na tři kontroly za den. Hodinky
  na ruce pak najdou výběr z počítače pozdě. Pomůže výjimka z úspory baterie, kterou jde nastavit přes
  ladění (README).
- Bez serveru se nové díly načtou, jen když aplikace běží. Když vydavatel ve feedu drží jen pár
  posledních dílů a aplikace se dlouho neotevře, ty mezi tím se do knihovny nedostanou.
- Po odpojení od serveru chybí popis dílům, které už nejsou ve feedu a jejichž popis si aplikace dřív
  neuložila.

## 13. Otevřené otázky

- **O1 Název** (rozhodnuto): EasyPodcast, jedno jméno pro repozitář, službu, adresu i aplikaci.
- **O2 Adresa** (rozhodnuto): `easypodcast.jiri.one`.
- **O3 Repozitář a licence** (rozhodnuto): veřejný repozitář `github.com/jiri-one/easypodcast`
  s licencí GPL-3.0 jako ostatní aplikace.
- **O4 Jazyk rozhraní** (rozhodnuto): čeština a angličtina, jako EasyDict a EasyTimer.
- **O5 Zařízení:** Leaf2 (rozhodnuto): ano, má Android 11 jako Palma. Je telefon v autě HiBreak?
- **O6 Fronta** (rozhodnuto): používá se a po dohrání dílu se automaticky přehraje další díl z ní.
  Automatické pokračování je ve výchozím nastavení zapnuté.
- **O7 Nové díly:** samostatná obrazovka napříč odběry, nebo stačí detail podcastu?
- **O8 Přehrávání:** jedna rychlost pro všechny podcasty, nebo pro každý zvlášť? Časovač spánku?
  Přeskakování ticha? Kapitoly?
- **O9 Skoky:** návrh 15 s zpět a 30 s vpřed. Co mají dělat tlačítka „další“ a „předchozí“ na
  sluchátkách a v autě (návrh: skok vpřed a zpět)?
- **O10 Posuvník v oznámení a na zamykací obrazovce:** vypnout? Nechtěný dotyk na něm nejspíš
  10. 11. posunul díl o 4 minuty zpět.
- **O11 Obrázky podcastů:** malé a šedé, nebo vůbec žádné?
- **O12 Stahování do telefonu:** jen ručně, nebo automaticky (třeba díly ve frontě, jen na
  Wi-Fi)? Mazat stažené po dohrání?
- **O13 Přehráno (rozhodnuto):** až když přehrávač ohlásí skutečný konec. Původní návrh s 30 s
  před koncem usekával závěr dílu. Nové spuštění přehraného dílu zruší označení a díl hraje od
  začátku, po 10 s poslechu je tedy znovu mezi rozposlouchanými.
- **O14 Hledání podcastů** (rozhodnuto): v adresáři Apple Podcasts přes iTunes Search API, bez klíče a v českém obchodě (`country=CZ`), protože jen ten spolehlivě najde české podcasty. Hledá server, nejvýš 25 výsledků. Některé české rozhlasové pořady ale Apple nemá (třeba Kozub Pytcho z Evropy 2). Když žádný výsledek Applu nemá všechna hledaná slova v názvu či u autora (na pořadí, velikosti písmen a diakritice nezáleží), zeptá se server ještě Youradio Talk a jeho výsledky se všemi slovy zařadí před výsledky Applu. Ostatní výsledky Youradia vynechá, protože Youradio hledá podle kteréhokoli slova a odpovědi doplňuje částečnými shodami. Podle příznaku `archived` nefiltruje, ten mají i vysílané pořady rádií. API Youradia nemá dokumentaci ani podmínky a jeho `robots.txt` zakazuje procházení roboty, proto se ho server ptá jen při hledání zadaném posluchačem a jen v tomto případě. `EASYPODCAST_YOURADIO_URL=off` ho vypne. Vložení adresy feedu zůstává pro podcasty, které nemá ani jeden adresář. Podcast Index najde české podcasty jen zčásti, fyyd je nenajde vůbec a gpodder.net už neindexuje.
- **O15 Čas na e-inku:** jak často ho během přehrávání obnovovat?
- **O16 Web:** stačí aplikace pro Linux, nebo i verze do prohlížeče (ze stejného kódu)?
- **O17 Uživatelé:** opravdu jen jeden?
- **O18 gPodder API:** podporovat ho, aby se AntennaPod dal použít jako záložní klient? Návrh: ne.
- **O19 Interval:** jak často posílat pozici během přehrávání? Návrh: 30 s; častější odesílání
  je přesnější, ale spotřebuje víc baterie.
- **O20 Domácí síť:** vždy přes Cloudflare, nebo i přímo na M1S s vlastní CA, jako u Lissenu?
- **O21 Vyřazení:** jak se má akce jmenovat (Vyřadit, Nechci, Reset)? Mají vyřazené díly
  v detailu podcastu zůstat vidět, nebo zmizet úplně?
