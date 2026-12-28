# MIDI-szintetizátort építettem PostgreSQL-ben

[English](README.md) | Magyar

![A PostgreSQL MIDI-t játszik: egy kék elefánt az adatbázis soraiból hanghullámot formál.](assets/headline.png)

**Mi történik, ha az adatbázist nem a zene tárolására, hanem a megszólaltatására használjuk?**

A PostgreSQL 17 beolvassa a MIDI-fájlt, kiválasztja a hangszereket, módosítja a hangminták hangmagasságát, összekeveri a szólamokat, majd elkészíti a WAV-fájlt. A hangfeldolgozás teljes egészében **SQL-ben és PL/pgSQL-ben** történik, saját bővítmény és külső szintetizátor nélkül. A PowerShell elindítja a rendszert, és átadja a kész hangot a Windowsnak.

A tesztgépen **154,51 másodpercnyi zene 40,84 másodperc alatt** készült el. A párhuzamos változat bájtról bájtra ugyanazt a hangot állította elő, mint a soros változat.

## Hallgasd meg egyetlen paranccsal

Indítsd el a Docker Desktopot Linux-konténeres módban. A projekt könyvtárában nyiss egy Windows PowerShell-ablakot, és futtasd:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\play-midi.ps1
```

Alapértelmezés szerint a **Depeche Mode – Never Let Me Down Again** indul. Ha először csak egy rövid részletet hallgatnál meg, próbáld ki Vivaldi *Tavasz* című művének első 15 másodpercét:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\play-midi.ps1 .\examples\spring-score.mid -LimitMs 15000
```

Az első indításkor a Docker Compose elindítja a gyári `postgres:17` konténert. Üres adatbáziskötet esetén az inicializáló szkript ellenőrzi a [mentés darabjait](database/SHA256SUMS), majd visszaállítja a FluidR3 GM hangbank **1418 hangmintáját**. Nem kell helyi PostgreSQL-kliens, kézi jelszóbeállítás vagy külön SF2-fájl. A Docker-kép első letöltéséhez internetkapcsolat szükséges lehet.

**A lejátszás a hang előállítása után kezdődik.** A teljes zeneszámokat a rendszer a Docker-köteten tárolja, így az újrahallgatásukhoz nem kell ismét kiszámítani őket. A rövid előnézet nem írja felül a teljes számot.

| Kapcsoló | Mire használható? |
| --- | --- |
| `-LimitMs 15000` | Az első 15 másodpercet játssza le. Ha nincs mentett változat, csak ezt a részletet számítja ki. |
| `-ForceRender` | Figyelmen kívül hagyja a gyorsítótárat. Hangszermódosítás után érdemes használni. |
| `-SkipImport` | A tárolt PCM-blokkokat játssza le, az adatbázisban végzett kézi módosításokkal együtt. |

Saját zenéhez másolj egy `.mid` vagy `.midi` fájlt az [examples](examples/) könyvtárba, majd add meg az útvonalát idézőjelek között. A `docker compose down` leállítja a rendszert, de megőrzi az adatbáziskötetet.

## Mi történik az adatbázisban?

```text
MIDI → hangjegyek és tempóváltások → frekvenciák → SoundFont-minták
                                                          ↓
Windows ← WAV ← 200 ms-os PCM-blokkok ← keverés ← hangolás és burkológörbék
```

Az első indítás után közvetlenül is kipróbálhatod a feldolgozást. Nyisd meg az SQL-konzolt:

```powershell
docker compose exec db psql -U postgres -d midi
```

Importáld a *Greensleeves* dallamát, nézd meg az első tíz hangjegyet, majd kérdezd le az elkészült hang hosszát:

```sql
CALL import_midi('/midi/examples/greensleeves.mid');

SELECT start_ms, duration_ms, note, velocity, channel
FROM midi_notes
WHERE song = '/midi/examples/greensleeves.mid'
ORDER BY start_ms, track, note
LIMIT 10;

SELECT count(*) AS blokkok, sum(length(pcm)) / 96000.0 AS masodperc
FROM pcm_blocks
WHERE song = '/midi/examples/greensleeves.mid';
```

A [MIDI-feldolgozó](sql/midi.sql) a 0-s és 1-es formátumú, PPQ-időzítésű MIDI-fájlokat kezeli, a tempóváltásokkal együtt. A [SoundFont-motor](sql/soundfont.sql) a hangszerprogram, a hangmagasság és a leütés erőssége alapján választ hangmintát. A 10-es csatornát dobkészletként kezeli.

Az azonos hangolású mintákat és burkológörbéket a rendszer újra felhasználja. A kimenet **48 kHz-es, 16 bites monó PCM**. A kitartópedál és a hangmagasság-hajlítás egyelőre nem támogatott.

## Hogyan lett 4 percből 41 másodperc?

Ugyanazt a Popcorn-feldolgozást minden mérésnél teljesen újraszámítottuk. Az időkbe a lejátszás nem számít bele.

| Változat | Futásidő |
| --- | ---: |
| Soros feldolgozás, 100 ms-os blokkok | 257,69 mp |
| Interpolált minták és burkológörbék újrafelhasználása | 162,66 mp |
| Párhuzamos hangkeverés | 77,87 mp |
| Párhuzamos előkészítés és keverés | 53,66 mp |
| 200 ms-os blokkok, 12 párhuzamos dolgozó | **40,84 mp** |

Ez a tesztgépen **6,3-szoros gyorsulást** jelentett. Az eredmény a processzortól, a háttértártól és az elérhető PostgreSQL-dolgozók számától függ.

A mérés megismétléséhez először készítsd el a teljes Popcorn-változatot, majd futtasd a mérést:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\play-midi.ps1 .\examples\popcorn-4.mid
docker compose exec -T db psql -U postgres -d midi -f /midi/benchmarks/profile.sql
```

A [mérőszkript](benchmarks/profile.sql) megmutatja a ténylegesen elindult dolgozók számát, összehasonlítja a teljes WAV-ot a mentett változattal, majd visszagörgeti a tranzakciót. A fejlesztői kapcsolatról, a visszaállításról és a további mérésekről az [angol technikai jegyzetekben](docs/technical-notes.txt) olvashatsz.

## Adatvédelem és licencek

Ez helyi demó, nem éles kiszolgáló. A PostgreSQL a gazdagépen csak a `127.0.0.1:5433` címen érhető el. A konténer a projekt teljes könyvtárát olvashatja, ezért személyes fájlokat ne tárolj benne. Az opcionális [fejlesztői beállítás](scripts/setup-db.ps1) a Windows-felhasználói profilba menti a hitelesítési adatokat.

A feldolgozott hangbankhoz tartozik a [FluidR3 licence](soundfonts/FluidR3-LICENSE.txt). A [Mutopia-forrásjegyzék](examples/SOURCES.txt) felsorolja a közkincsnek minősülő és a Creative Commons-licencű kiadásokat. Ezek a licencek **nem vonatkoznak** a Depeche Mode és a Popcorn feldolgozásaira. A MIDI-fájlok vagy a belőlük készült hangfelvételek közzététele előtt külön ellenőrizd a továbbterjesztési jogokat.
