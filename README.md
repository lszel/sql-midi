# I turned PostgreSQL into a MIDI synthesizer

English | [Magyar](README.hu.md)

![PostgreSQL plays MIDI?! No plugins. Just SQL. A blue elephant turns database rows into a glowing waveform.](assets/headline.png)

**What happens when you ask a database to play a song instead of storing one?**

PostgreSQL 17 reads the MIDI file, picks instruments, shifts the pitch of recorded samples, mixes overlapping notes and builds a playable WAV. All the audio processing runs in **SQL and PL/pgSQL**, without a custom extension or external synthesizer. PowerShell starts Docker Compose and hands the finished audio to Windows.

On the development machine, PostgreSQL rendered **154.51 seconds of music in 40.84 seconds**. The result was byte-for-byte identical to the sequential reference.

## Hear it in one command

Start Docker Desktop in **Linux container** mode. Open Windows PowerShell in the project directory and run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\play-midi.ps1
```

The default track is **Depeche Mode — Never Let Me Down Again**. To try a short orchestral example instead:

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\play-midi.ps1 .\examples\spring-score.mid -LimitMs 15000
```

On first launch, Compose starts the stock `postgres:17` image, verifies the [database archive](database/SHA256SUMS) and restores **1,418 FluidR3 GM samples**. No local PostgreSQL installation, manual password setup or separate SF2 download is needed. The first run may need internet access to pull the Docker image.

**Playback starts after rendering**, not while the query runs. Full renders are cached in the Docker volume. Previews do not replace the full song.

| Option | What it does |
| --- | --- |
| `-LimitMs 15000` | Play the first 15 seconds. On a cache miss, render only that portion. |
| `-ForceRender` | Ignore the cache after changing the synthesizer. |
| `-SkipImport` | Play existing PCM blocks, including manual database edits. |

For your own music, put a `.mid` or `.midi` file under `examples` and pass its path in quotes. Stop the container with `docker compose down`; the database volume is retained.

## What actually runs inside PostgreSQL?

```text
MIDI bytes -> notes and tempo map -> frequencies -> SoundFont samples
                                                       |
Windows audio <- WAV <- 200 ms PCM blocks <- mix <- pitch + envelopes
```

Try it directly in the database after the first launch:

```powershell
docker compose exec db psql -U postgres -d midi
```

```sql
CALL import_midi('/midi/examples/greensleeves.mid');

SELECT start_ms, duration_ms, note, velocity, channel
FROM midi_notes
WHERE song = '/midi/examples/greensleeves.mid'
ORDER BY start_ms, track, note
LIMIT 10;

SELECT count(*) AS blocks, sum(length(pcm)) / 96000.0 AS seconds
FROM pcm_blocks
WHERE song = '/midi/examples/greensleeves.mid';
```

The [MIDI parser](sql/midi.sql) handles Standard MIDI Files 0 and 1 with PPQ timing, including tempo changes. The [SoundFont renderer](sql/soundfont.sql) selects samples by program, note and velocity, handles channel 10 drums, and reuses interpolated waveforms and envelope curves. It mixes into **48 kHz, 16-bit mono PCM**. Sustain pedals and pitch bends are not implemented.

## Where did the time go?

Full renders of the same Popcorn arrangement, excluding playback and cache hits:

| Implementation | Wall time |
| --- | ---: |
| Sequential, 100 ms blocks | 257.69 s |
| Reuse interpolated samples and envelopes | 162.66 s |
| Parallel mixing | 77.87 s |
| Parallel sample preparation and mixing | 53.66 s |
| 200 ms blocks, 12 workers | **40.84 s** |

That is **6.3× faster** than the sequential version on the test machine. Actual worker availability, CPU and storage matter. To reproduce the comparison, first render `examples\popcorn-4.mid` in full, then run:

```powershell
docker compose exec -T db psql -U postgres -d midi -f /midi/benchmarks/profile.sql
```

The [profiler](benchmarks/profile.sql) reports actual parallel workers and compares the complete WAV against the cache before rolling back. See [technical notes](docs/technical-notes.txt) for development access, restoration and additional benchmarks.

## Data, privacy and licensing

This is a local demo, not a production service. Compose binds PostgreSQL to `127.0.0.1:5433` and mounts this directory read-only. Keep unrelated private files outside it. The optional [developer setup](scripts/setup-db.ps1) stores credentials in the Windows user profile, not here.

The [FluidR3 license](soundfonts/FluidR3-LICENSE.txt) accompanies the processed sound bank. The [Mutopia source list](examples/SOURCES.txt) documents the public-domain and Creative Commons editions. Those licenses **do not cover** the Depeche Mode or Popcorn arrangements. Check redistribution rights separately before publishing those files or their rendered audio.
