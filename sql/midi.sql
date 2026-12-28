CREATE TABLE IF NOT EXISTS midi_notes (
    song text NOT NULL,
    start_ms bigint NOT NULL,
    duration_ms bigint NOT NULL,
    note smallint NOT NULL,
    velocity smallint NOT NULL,
    channel smallint NOT NULL,
    track smallint NOT NULL
);
CREATE INDEX IF NOT EXISTS midi_schedule ON midi_notes(song, start_ms);

CREATE TABLE IF NOT EXISTS midi_frequencies (
    song text NOT NULL,
    start_ms bigint NOT NULL,
    duration_ms bigint NOT NULL,
    frequency_hz double precision NOT NULL CHECK (frequency_hz > 0),
    velocity smallint NOT NULL,
    channel smallint NOT NULL,
    track smallint NOT NULL
);
CREATE INDEX IF NOT EXISTS frequency_schedule ON midi_frequencies(song, start_ms);
ALTER TABLE midi_notes ADD COLUMN IF NOT EXISTS program smallint NOT NULL DEFAULT 0;
ALTER TABLE midi_frequencies ADD COLUMN IF NOT EXISTS program smallint NOT NULL DEFAULT 0;
ALTER TABLE midi_frequencies ADD COLUMN IF NOT EXISTS drum_key smallint;

CREATE TABLE IF NOT EXISTS instrument_waveforms (
    family int PRIMARY KEY,
    name text NOT NULL,
    h2 float8 NOT NULL, h3 float8 NOT NULL, h4 float8 NOT NULL,
    attack_ms float8 NOT NULL CHECK (attack_ms>0),
    decay float8 NOT NULL CHECK (decay>=0)
);
-- GM groups of eight programs; amplitudes relative to the fundamental.
INSERT INTO instrument_waveforms VALUES
 (0,'Piano',.55,.25,.12,3,2),
 (1,'Mallet',.08,.05,.55,2,5),
 (2,'Organ',.75,.15,.4,7,0),
 (3,'Guitar',.4,.32,.18,3,3),
 (4,'Bass',.65,.35,.2,4,1),
 (5,'Strings',.45,.32,.22,25,.15),
 (6,'Ensemble',.3,.22,.12,30,.1),
 (7,'Brass',.7,.5,.35,12,.2),
 (8,'Reed',.08,.65,.04,9,.2),
 (9,'Pipe',.12,.04,.01,14,.15),
 (10,'Lead',.05,.52,.03,4,.6),
 (11,'Pad',.25,.18,.09,40,.1),
 (12,'FX',.2,.1,.7,10,.5),
 (13,'Ethnic',.52,.42,.18,3,2.5),
 (14,'Percussive',.15,.4,.5,2,8),
 (15,'Effects',.1,.55,.65,5,1)
ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS pcm_blocks (
    song text NOT NULL,
    start_ms bigint NOT NULL,
    pcm bytea NOT NULL,
    PRIMARY KEY(song,start_ms)
);

CREATE OR REPLACE PROCEDURE render_synthetic_pcm(path text)
LANGUAGE plpgsql SET jit = off AS $$
DECLARE
    total bigint;
    block_start bigint := 0;
    frames int;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext(path));
    SELECT max(start_ms+duration_ms) INTO total FROM midi_frequencies WHERE song=path;
    IF total IS NULL THEN RAISE EXCEPTION 'No frequencies for %',path; END IF;
    DELETE FROM pcm_blocks WHERE song=path;
    WHILE block_start < total LOOP
        frames := least(250,total-block_start)*48;
        INSERT INTO pcm_blocks
        WITH voices AS MATERIALIZED (
            SELECT (start_ms-block_start)*48 AS onset, duration_ms*48 AS len,
                   2*pi()*frequency_hz/48000 AS step, velocity*32 AS gain, drum_key,
                   h2,h3,h4,attack_ms,decay
            FROM midi_frequencies JOIN instrument_waveforms ON family=program/8
            WHERE song=path AND start_ms < block_start+250 AND start_ms+duration_ms > block_start
        ), mixed AS (
            SELECT i, sum(gain * least(1.0::float8,t*1000/coalesce(
                        CASE WHEN drum_key IS NOT NULL THEN 2 END,attack_ms),
                        (onset+len-1-i)/960.0::float8) *
                   CASE WHEN drum_key IN (35,36) THEN
                       1.6*exp(-16*t)*sin(2*pi()*(52*t+3*(1-exp(-45*t))))
                   WHEN drum_key IN (41,43,45,47,48,50) THEN
                       exp(-14*t)*sin(phase+2*(1-exp(-40*t)))
                   WHEN drum_key IS NOT NULL THEN
                       exp(-22*t)*(hashint8(i-onset)/2147483648.0::float8 *
                         CASE WHEN drum_key IN (38,40) THEN 1.1 ELSE .45 END +
                         CASE WHEN drum_key IN (38,40) THEN .55*sin(2*pi()*185*t) ELSE 0 END)
                   ELSE exp(-decay*t)*(sin(phase)
                       + CASE WHEN step*2<pi() THEN h2*sin(2*phase) ELSE 0 END
                       + CASE WHEN step*3<pi() THEN h3*sin(3*phase) ELSE 0 END
                       + CASE WHEN step*4<pi() THEN h4*sin(4*phase) ELSE 0 END)
                   END) AS amp
            FROM voices CROSS JOIN LATERAL generate_series(greatest(0,onset),
                least(frames-1,onset+len-1)) i
            CROSS JOIN LATERAL (SELECT (i-onset)/48000.0::float8 AS t,step*(i-onset) AS phase) clock
            GROUP BY i
        ), samples AS (
            SELECT i, (30000*tanh(coalesce(amp,0)/30000))::int AS s
            FROM generate_series(0,frames-1) i LEFT JOIN mixed USING(i)
        )
        -- Swap the signed sample's bytes for little-endian PCM.
        SELECT path,block_start,string_agg(int2send(
            ((((s & 255) << 8 | ((s >> 8) & 255)) # 32768) - 32768)::smallint),
            ''::bytea ORDER BY i)
        FROM samples;
        block_start := block_start+250;
    END LOOP;
END $$;

\ir soundfont.sql

CREATE OR REPLACE FUNCTION le32(n int) RETURNS bytea LANGUAGE sql IMMUTABLE AS $$
    SELECT decode(string_agg(lpad(to_hex((n >> shift) & 255),2,'0'),'' ORDER BY shift),'hex')
    FROM generate_series(0,24,8) shift
$$;

CREATE OR REPLACE FUNCTION midi_wav(path text, limit_ms int DEFAULT 0)
RETURNS bytea LANGUAGE sql STABLE AS $$
    WITH audio AS (
        SELECT string_agg(CASE WHEN limit_ms > 0 THEN
            substring(pcm,1,least(length(pcm),(limit_ms-start_ms)*96)::int)
            ELSE pcm END,''::bytea ORDER BY start_ms) AS data
        FROM pcm_blocks WHERE song=path AND (limit_ms=0 OR start_ms<limit_ms)
    )
    SELECT 'RIFF'::bytea || le32(length(data)+36) || 'WAVEfmt '::bytea ||
           le32(16) || decode('01000100','hex') || le32(48000) || le32(96000) ||
           decode('02001000','hex') || 'data'::bytea || le32(length(data)) || data
    FROM audio
$$;

CREATE OR REPLACE PROCEDURE generate_frequencies(path text)
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext(path));
    DELETE FROM midi_frequencies WHERE song = path;
    INSERT INTO midi_frequencies
        (song, start_ms, duration_ms, frequency_hz, velocity, channel, track, program, drum_key)
    SELECT song, start_ms, CASE WHEN channel=10 THEN greatest(duration_ms,120) ELSE duration_ms END,
           440.0 * power(2::double precision, (note - 69) / 12::double precision),
           velocity, channel, track, program, CASE WHEN channel=10 THEN note END
    FROM midi_notes WHERE song = path;
    IF NOT FOUND THEN RAISE EXCEPTION 'No MIDI notes for %', path; END IF;
    CALL render_pcm(path);
END $$;

CREATE OR REPLACE FUNCTION midi_uint(b bytea, pos int, len int)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE n bigint := 0;
BEGIN
    FOR i IN 0..len-1 LOOP
        n := n*256 + get_byte(b,pos+i);
    END LOOP;
    RETURN n;
END $$;

CREATE OR REPLACE FUNCTION midi_vlq(b bytea, INOUT pos int, OUT val int)
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE octet int;
BEGIN
    val := 0;
    FOR i IN 1..4 LOOP
        octet := get_byte(b,pos);
        pos := pos+1;
        val := val*128 + (octet & 127);
        IF octet < 128 THEN RETURN; END IF;
    END LOOP;
    RAISE EXCEPTION 'Invalid MIDI variable length at %', pos;
END $$;

CREATE OR REPLACE PROCEDURE import_midi(path text)
LANGUAGE plpgsql AS $$
DECLARE
    b bytea;
    p int := 14;
    ppq int;
    tracks int;
    stop_at int;
    tick bigint;
    n int;
    status int;
    running int;
    kind int;
    a int;
    v int;
    ch int;
    ended boolean;
BEGIN
    IF path !~* '^/midi/([^/]+/)*[^/]+\.midi?$' OR path LIKE '%/../%' THEN
        RAISE EXCEPTION 'Expected a MIDI path under /midi';
    END IF;
    b := pg_read_binary_file(path);
    tracks := midi_uint(b,10,2);
    ppq := midi_uint(b,12,2);
    IF substring(b,1,4) <> 'MThd'::bytea OR midi_uint(b,4,4) <> 6
       OR midi_uint(b,8,2) > 1 OR tracks NOT BETWEEN 1 AND 32767
       OR ppq NOT BETWEEN 1 AND 32767 THEN
        RAISE EXCEPTION 'Expected MIDI format 0 or 1 with PPQ timing';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext(path));
    CREATE TEMP TABLE midi_tempo(t bigint PRIMARY KEY, us int CHECK(us>0)) ON COMMIT DROP;
    INSERT INTO midi_tempo VALUES (0,500000);
    CREATE TEMP TABLE midi_raw(id serial, tr int, c int, key int, vel int, t bigint, finish bigint, pos int) ON COMMIT DROP;
    CREATE TEMP TABLE midi_program(c int, t bigint, pos int, patch int) ON COMMIT DROP;
    CREATE INDEX ON midi_raw(tr,c,key,id) WHERE finish IS NULL;
    FOR trk IN 1..tracks LOOP
        IF substring(b,p+1,4) <> 'MTrk'::bytea THEN RAISE EXCEPTION 'Missing track %', trk; END IF;
        p := p+8;
        stop_at := p + midi_uint(b,p-4,4);
        IF stop_at > length(b) THEN RAISE EXCEPTION 'Truncated track %', trk; END IF;
        tick := 0;
        running := NULL;
        ended := false;
        WHILE p < stop_at LOOP
            SELECT q.pos,q.val INTO p,n FROM midi_vlq(b,p) q;
            tick := tick+n;
            status := get_byte(b,p);
            IF status < 128 THEN
                status := running;
                IF status IS NULL THEN RAISE EXCEPTION 'Missing status at %',p; END IF;
            ELSE
                p := p+1;
                running := CASE WHEN status < 240 THEN status END;
            END IF;
            IF status IN (255,240,247) THEN
                kind := -1;
                IF status = 255 THEN
                    kind := get_byte(b,p);
                    p := p+1;
                END IF;
                SELECT q.pos,q.val INTO p,n FROM midi_vlq(b,p) q;
                IF kind = 81 THEN
                    IF n <> 3 THEN RAISE EXCEPTION 'Invalid tempo'; END IF;
                    INSERT INTO midi_tempo VALUES(tick,midi_uint(b,p,3))
                    ON CONFLICT(t) DO UPDATE SET us=excluded.us;
                ELSIF kind = 47 THEN
                    IF n <> 0 OR p <> stop_at THEN RAISE EXCEPTION 'Invalid end of track'; END IF;
                    ended := true;
                END IF;
                p := p+n;
            ELSIF status < 240 THEN
                kind := status >> 4;
                ch := (status & 15)+1;
                a := get_byte(b,p);
                p := p+1;
                v := 0;
                IF kind NOT IN (12,13) THEN
                    v := get_byte(b,p);
                    p := p+1;
                END IF;
                IF a > 127 OR v > 127 THEN RAISE EXCEPTION 'Invalid data at %',p; END IF;
                IF kind = 12 THEN
                    INSERT INTO midi_program VALUES(ch,tick,p,a);
                ELSIF kind = 9 AND v > 0 THEN
                    INSERT INTO midi_raw(tr,c,key,vel,t,pos) VALUES(trk,ch,a,v,tick,p);
                ELSIF kind IN (8,9) THEN
                    UPDATE midi_raw SET finish=tick WHERE id=(
                        SELECT id FROM midi_raw WHERE tr=trk AND c=ch AND key=a
                        AND finish IS NULL ORDER BY id LIMIT 1);
                END IF;
            ELSE
                RAISE EXCEPTION 'Unsupported status %',status;
            END IF;
        END LOOP;
        IF NOT ended OR p <> stop_at THEN RAISE EXCEPTION 'Incomplete track %',trk; END IF;
        UPDATE midi_raw SET finish=tick WHERE tr=trk AND finish IS NULL;
    END LOOP;
    DELETE FROM midi_notes WHERE song=path;
    -- Integrate tempo once on the shared timeline, including changes inside notes.
    WITH points AS (
        SELECT t FROM midi_tempo UNION SELECT t FROM midi_raw UNION SELECT finish FROM midi_raw
    ), segments AS (
        SELECT t, lead(t) OVER (ORDER BY t)-t AS delta,
               count(us) OVER (ORDER BY t) AS grp, us
        FROM points LEFT JOIN midi_tempo USING(t)
    ), spans AS (
        SELECT t, delta::numeric * max(us) OVER (PARTITION BY grp) AS span FROM segments
    ), times AS (
        SELECT t, round(coalesce(sum(span) OVER (ORDER BY t ROWS BETWEEN UNBOUNDED PRECEDING
            AND 1 PRECEDING),0)/(1000*ppq))::bigint AS ms FROM spans
    )
    INSERT INTO midi_notes
    SELECT path,s.ms,greatest(1,e.ms-s.ms),r.key,r.vel,r.c,r.tr,
           coalesce((SELECT mp.patch FROM midi_program mp WHERE mp.c=r.c
                     AND (mp.t,mp.pos)<=(r.t,r.pos) ORDER BY mp.t DESC,mp.pos DESC LIMIT 1),0)
    FROM midi_raw r JOIN times s ON s.t=r.t JOIN times e ON e.t=r.finish;
    IF NOT FOUND THEN RAISE EXCEPTION 'No notes found'; END IF;
    CALL generate_frequencies(path);
    IF coalesce(nullif(current_setting('midi.preview_ms',true),'')::int,0)=0 THEN
        INSERT INTO rendered_sources VALUES(path,b);
    END IF;
    DROP TABLE midi_raw,midi_tempo,midi_program;
END $$;
