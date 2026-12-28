CREATE TABLE IF NOT EXISTS rendered_sources(song text PRIMARY KEY, source bytea NOT NULL);
CREATE TABLE IF NOT EXISTS sf_records (
    kind text, idx int, raw bytea NOT NULL, PRIMARY KEY(kind,idx)
);
CREATE TABLE IF NOT EXISTS sf_samples (
    id int PRIMARY KEY, name text, rate int, root int, correction int,
    loop_start int, loop_end int, link int, sample_type int, pcm bytea NOT NULL
);
ALTER TABLE sf_samples ALTER COLUMN pcm SET STORAGE EXTERNAL;
CREATE TABLE IF NOT EXISTS sf_zones (
    kind text, owner_id int, bag int, target int, gen jsonb, PRIMARY KEY(kind,bag)
);
CREATE INDEX IF NOT EXISTS sf_owner ON sf_zones(kind,owner_id);

CREATE OR REPLACE FUNCTION sf_u(b bytea,p int) RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT get_byte(b,p)+256*get_byte(b,p+1)
$$;
CREATE OR REPLACE FUNCTION sf_d(b bytea,p int) RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT sf_u(b,p)+65536*sf_u(b,p+2)
$$;
CREATE OR REPLACE FUNCTION sf_name(b bytea) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT convert_from(substring(b,1,coalesce(nullif(position('\x00'::bytea IN substring(b,1,20)),0),21)-1),'LATIN1')
$$;
CREATE OR REPLACE VIEW sf_presets AS
    SELECT idx AS id,sf_name(raw) AS name,sf_u(raw,20) AS program,sf_u(raw,22) AS bank
    FROM sf_records WHERE kind='phdr' AND idx < (SELECT max(idx) FROM sf_records WHERE kind='phdr');
CREATE OR REPLACE VIEW sf_instruments AS
    SELECT idx AS id,sf_name(raw) AS name FROM sf_records WHERE kind='inst'
    AND idx < (SELECT max(idx) FROM sf_records WHERE kind='inst');

CREATE OR REPLACE PROCEDURE import_soundfont()
LANGUAGE plpgsql AS $$
DECLARE
    file_path constant text := '/midi/soundfonts/FluidR3_GM.sf2';
    h bytea := pg_read_binary_file(file_path,0,12);
    pos int := 12;
    stop_at int := sf_d(h,4)+8;
    tag text;
    n int;
    width int;
    base int;
    sample_bytes int;
BEGIN
    IF substring(h,1,4)<>'RIFF'::bytea OR substring(h,9,4)<>'sfbk'::bytea
        OR stop_at<>(pg_stat_file(file_path)).size THEN RAISE EXCEPTION 'Invalid SF2'; END IF;
    TRUNCATE sf_records,sf_samples,sf_zones,rendered_sources;
    WHILE pos<stop_at LOOP
        h := pg_read_binary_file(file_path,pos,8);
        tag := convert_from(substring(h,1,4),'LATIN1');
        n := sf_d(h,4);
        pos := pos+8;
        IF n<0 OR pos::bigint+n>stop_at THEN RAISE EXCEPTION 'Invalid chunk %',tag; END IF;
        IF tag='LIST' THEN
            pos := pos+4;
            CONTINUE;
        ELSIF tag='smpl' THEN
            base := pos;
            sample_bytes := n;
        ELSE
            width := CASE tag WHEN 'phdr' THEN 38 WHEN 'inst' THEN 22 WHEN 'shdr' THEN 46
                WHEN 'pbag' THEN 4 WHEN 'ibag' THEN 4 WHEN 'igen' THEN 4 WHEN 'pgen' THEN 4
                WHEN 'imod' THEN 10 WHEN 'pmod' THEN 10 END;
            IF width IS NOT NULL THEN
                IF n%width<>0 THEN RAISE EXCEPTION 'Invalid % size',tag; END IF;
                h := pg_read_binary_file(file_path,pos,n);
                INSERT INTO sf_records SELECT tag,i,substring(h,i*width+1,width)
                FROM generate_series(0,n/width-1) i;
            END IF;
        END IF;
        pos := pos+n+n%2;
    END LOOP;
    IF base IS NULL THEN RAISE EXCEPTION 'Missing sample data'; END IF;
    INSERT INTO sf_samples
    SELECT idx,sf_name(raw),sf_d(raw,36),get_byte(raw,40),(get_byte(raw,41)#128)-128,
           sf_d(raw,28)-s,sf_d(raw,32)-s,sf_u(raw,42),sf_u(raw,44),
           pg_read_binary_file(file_path,base+2*s,2*(e-s))
    FROM sf_records
    CROSS JOIN LATERAL (SELECT sf_d(raw,20) s,sf_d(raw,24) e) points
    WHERE kind='shdr' AND idx<(SELECT max(idx) FROM sf_records WHERE kind='shdr')
      AND s>=0 AND e>s AND e<=sample_bytes/2;

    -- Adjacent headers delimit bags; adjacent bags delimit generator lists.
    INSERT INTO sf_zones
    WITH headers AS (
        SELECT CASE kind WHEN 'phdr' THEN 'p' ELSE 'i' END k,idx,
               sf_u(raw,CASE kind WHEN 'phdr' THEN 24 ELSE 20 END) first_bag
        FROM sf_records WHERE kind IN ('phdr','inst')
    ), ranges AS (
        SELECT *,lead(first_bag) OVER (PARTITION BY k ORDER BY idx) last_bag FROM headers
    ), bags AS (
        SELECT left(kind,1) k,idx bag,sf_u(raw,0) lo,
               lead(sf_u(raw,0)) OVER (PARTITION BY kind ORDER BY idx) hi
        FROM sf_records WHERE kind IN ('pbag','ibag')
    ), generators AS (
        SELECT b.k,b.bag,coalesce(jsonb_object_agg(sf_u(raw,0)::text,
            (sf_u(raw,2)#32768)-32768) FILTER (WHERE raw IS NOT NULL),'{}') g
        FROM bags b LEFT JOIN sf_records r ON r.kind=b.k||'gen' AND r.idx>=lo AND r.idx<hi
        GROUP BY b.k,b.bag
    ), zones AS (
        SELECT k,idx,bag,g,(g->>CASE k WHEN 'p' THEN '41' ELSE '53' END)::int dest
        FROM ranges JOIN generators USING(k) WHERE bag>=first_bag AND bag<last_bag
    )
    SELECT z.k,z.idx,z.bag,z.dest,coalesce(gl.g,'{}')||z.g
    FROM zones z LEFT JOIN zones gl ON gl.k=z.k AND gl.idx=z.idx AND gl.dest IS NULL
    WHERE z.dest IS NOT NULL;
    IF (SELECT count(DISTINCT program) FROM sf_presets WHERE bank=0)<128
       OR NOT EXISTS (SELECT FROM sf_presets WHERE bank=128 AND program=0)
       OR EXISTS (SELECT FROM sf_zones z LEFT JOIN sf_samples s ON s.id=z.target
                  WHERE z.kind='i' AND s.id IS NULL) THEN
        RAISE EXCEPTION 'Incomplete GM bank';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION sf_match(g jsonb,k int,v int) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT k BETWEEN (coalesce((g->>'43')::int,32512)&255) AND (coalesce((g->>'43')::int,32512)>>8)
       AND v BETWEEN (coalesce((g->>'44')::int,32512)&255) AND (coalesce((g->>'44')::int,32512)>>8)
$$;
CREATE OR REPLACE FUNCTION sf_param(p jsonb,g jsonb,op int,initial int DEFAULT 0)
RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce((p->>op::text)::int,0)+coalesce((g->>op::text)::int,initial)
$$;

CREATE OR REPLACE VIEW sf_voices AS
WITH notes AS (
    SELECT f.*,coalesce(drum_key,round(69+12*ln(frequency_hz/440)/ln(2))::int) AS key,
           CASE WHEN channel=10 THEN 128 ELSE 0 END AS bank
    FROM midi_frequencies f
), layers AS (
    SELECT n.*,z.gen p,i.gen g,i.target AS sample_id
    FROM notes n
    JOIN sf_presets preset ON preset.bank=n.bank AND preset.program=CASE
        WHEN n.bank=128 AND NOT EXISTS (SELECT FROM sf_presets d WHERE d.bank=128 AND d.program=n.program)
        THEN 0 ELSE n.program END
    JOIN sf_zones z ON z.kind='p' AND z.owner_id=preset.id AND sf_match(z.gen,n.key,n.velocity)
    JOIN sf_zones i ON i.kind='i' AND i.owner_id=z.target AND sf_match(i.gen,n.key,n.velocity)
)
SELECT song,track,channel,start_ms,duration_ms,frequency_hz,velocity,sample_id,
    rate/48000.0::float8 * power(2::float8,(
        (key-coalesce(nullif((g->>'58')::int,-1),root))*sf_param(p,g,56,100)
        + 100*sf_param(p,g,51)+sf_param(p,g,52)+correction
        + 1200*ln(frequency_hz/440)/ln(2)-100*(key-69))/1200.0) AS stride,
    (velocity/127.0::float8)^2 * power(10::float8,-sf_param(p,g,48)/200.0) AS gain,
    sf_param(p,g,54)&3 AS mode,
    loop_start+sf_param(p,g,2)+32768*sf_param(p,g,45) AS ls,
    loop_end+sf_param(p,g,3)+32768*sf_param(p,g,50) AS le,
    sf_param(p,g,0)+32768*sf_param(p,g,4) AS first_sample,
    length(pcm)/2+sf_param(p,g,1)+32768*sf_param(p,g,12) AS last_sample,
    greatest(48,round(48000*power(2::float8,sf_param(p,g,34,-12000)/1200.0)))::int AS attack,
    round(48000*power(2::float8,sf_param(p,g,35,-12000)/1200.0))::int AS hold,
    greatest(1,round(48000*power(2::float8,sf_param(p,g,36,-12000)/1200.0)))::int AS decay,
    power(10::float8,-sf_param(p,g,37)/200.0) AS sustain,
    greatest(240,round(48000*power(2::float8,sf_param(p,g,38,-12000)/1200.0)))::int AS tail
FROM layers JOIN sf_samples ON id=sample_id;

-- Signed little-endian PCM16. Positions and loop ends are zero-based;
-- stop_sample and loop_end are exclusive. A gate in mode 3 stops wrapping.
CREATE OR REPLACE FUNCTION pcm_interpolate(
    pcm bytea, stride float8, first_frame int, last_frame int,
    first_sample int, stop_sample int, loop_start int DEFAULT 0,
    loop_end int DEFAULT 0, mode int DEFAULT 0, gate bigint DEFAULT 0
) RETURNS float8[] LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $$
DECLARE
    buf bytea := pcm || ''::bytea;
    looping boolean := mode IN (1,3) AND loop_start>=0 AND loop_end>loop_start AND loop_end<=stop_sample;
    result float8[];
    x float8;
    wrap float8;
    idx int;
    nxt int;
    a int;
    b int;
BEGIN
    IF NOT (stride>0 AND stride<'Infinity'::float8) OR first_frame<0 OR last_frame<first_frame
       OR first_sample<0 OR stop_sample<=first_sample OR stop_sample>length(buf)/2
       OR length(buf)%2<>0 OR gate<0 THEN
        RAISE EXCEPTION 'Invalid PCM16 range or playback rate';
    END IF;
    result := array_fill(0::float8,ARRAY[last_frame-first_frame+1]);
    FOR t IN first_frame..last_frame LOOP
        x := first_sample+t*stride;
        IF looping AND x>=loop_end THEN
            wrap := CASE WHEN mode=3 AND t>gate THEN first_sample+gate*stride ELSE x END;
            IF wrap>=loop_end THEN
                x := x-floor((wrap-loop_start)/(loop_end-loop_start))*(loop_end-loop_start);
            END IF;
        END IF;
        IF x>=stop_sample THEN RETURN result[1:t-first_frame]; END IF;
        idx := floor(x)::int;
        nxt := CASE WHEN looping AND idx+1=loop_end AND (mode=1 OR t<gate)
            THEN loop_start ELSE least(idx+1,stop_sample-1) END;
        a := ((get_byte(buf,2*idx)+256*get_byte(buf,2*idx+1))#32768)-32768;
        b := ((get_byte(buf,2*nxt)+256*get_byte(buf,2*nxt+1))#32768)-32768;
        result[t-first_frame+1] := a+(b-a)*(x-idx);
    END LOOP;
    RETURN result;
END $$;

CREATE OR REPLACE FUNCTION mix_pcm_block(blk bigint, frames int)
RETURNS bytea LANGUAGE plpgsql STABLE PARALLEL SAFE COST 100000 AS $$
DECLARE
    v record;
    mix float8[] := array_fill(0::float8,ARRAY[frames]);
    dest int;
    scale float8;
    voice float8[];
BEGIN
    FOR v IN
        SELECT n.dest_offset AS shift,n.gain,p.waveform[n.src_first:n.src_last] AS fragment
        FROM scheduled_notes n JOIN prepared_samples p USING(id)
        WHERE n.block_frame=blk ORDER BY n.onset,n.id
    LOOP
        dest := v.shift;
        scale := v.gain;
        voice := v.fragment;
        FOR j IN 1..cardinality(voice) LOOP
            mix[dest+j] := mix[dest+j]+scale*voice[j];
        END LOOP;
    END LOOP;
    RETURN (SELECT string_agg(int2send(
        ((((s & 255)<<8 | ((s>>8)&255))#32768)-32768)::smallint),''::bytea ORDER BY i)
        FROM (SELECT i,round(30000*tanh(mix[i]/30000))::int s
              FROM generate_series(1,frames) i) samples);
END $$;

CREATE OR REPLACE FUNCTION prepare_pitch(sample_key int,step float8,frames int,
    first_pos int,end_pos int,ls int,le int,mode int,gate bigint)
RETURNS float8[] LANGUAGE plpgsql STABLE PARALLEL SAFE COST 100000 AS $$
DECLARE
    pitched float8[];
BEGIN
    SELECT pcm_interpolate(pcm,step,0,frames-1,first_pos,end_pos,ls,le,mode,gate)
    INTO STRICT pitched FROM sf_samples WHERE id=sample_key;
    RETURN pitched;
END $$;

CREATE OR REPLACE FUNCTION prepare_voice(pitch_key bigint,shape_key int,release_key int,
    frames int,gate bigint,lifetime bigint)
RETURNS float8[] LANGUAGE plpgsql STABLE PARALLEL SAFE COST 100000 AS $$
DECLARE
    voice float8[];
    shape float8[];
    fade float8[];
BEGIN
    SELECT samples[1:frames] INTO STRICT voice FROM pitches WHERE pitch_id=pitch_key;
    SELECT amplitudes INTO STRICT shape FROM shapes WHERE shape_id=shape_key;
    SELECT amplitudes INTO STRICT fade FROM fades WHERE tail=release_key;
    FOR j IN 1..cardinality(voice) LOOP
        voice[j] := shape[j] *
            CASE WHEN j>gate+1 THEN fade[j-gate-1] ELSE 1::float8 END *
            least(1::float8,(lifetime-j)/96::float8) * voice[j];
    END LOOP;
    RETURN voice;
END $$;

CREATE OR REPLACE PROCEDURE render_pcm(path text)
LANGUAGE plpgsql SET jit=off SET max_parallel_workers_per_gather=12 SET parallel_leader_participation=on
SET min_parallel_table_scan_size=0 SET parallel_setup_cost=0 SET parallel_tuple_cost=0 AS $$
DECLARE
    total bigint;
    block_size CONSTANT int := 9600;
    preview_ms int := nullif(current_setting('midi.preview_ms',true),'')::int;
    missing int;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext(path));
    DELETE FROM rendered_sources WHERE song=path;
    CREATE TEMP TABLE playing ON COMMIT DROP AS
    SELECT *,start_ms*48 AS onset,duration_ms*48 AS gate,
        CASE WHEN channel=10 AND mode NOT IN (1,3)
             THEN ceil((last_sample-first_sample)/stride)::bigint
             ELSE duration_ms*48+tail END AS lifetime
    FROM sf_voices WHERE song=path;
    SELECT count(*) INTO missing FROM midi_frequencies f WHERE f.song=path AND NOT EXISTS (
        SELECT FROM playing w WHERE (w.track,w.channel,w.start_ms,w.frequency_hz,w.velocity)
        =(f.track,f.channel,f.start_ms,f.frequency_hz,f.velocity));
    IF missing>0 THEN RAISE EXCEPTION 'No SoundFont zone for % notes',missing; END IF;
    SELECT max(onset+lifetime) INTO total FROM playing;
    IF total IS NULL THEN RAISE EXCEPTION 'No playable voices for %',path; END IF;
    IF preview_ms>0 THEN total := least(total,48::bigint*preview_ms); END IF;
    DELETE FROM pcm_blocks WHERE song=path;
    -- Workers cannot read temporary tables. Serialize access to the transaction's
    -- unlogged scratch relations, which are dropped before commit.
    PERFORM pg_advisory_xact_lock(48000,4800);
    CREATE UNLOGGED TABLE scheduled_notes(
        block_frame bigint, id int, onset bigint, gain float8,
        dest_offset int, src_first int, src_last int
    );
    CREATE TEMP TABLE voice_groups ON COMMIT DROP AS
        WITH groups AS (
            SELECT sample_id,stride,mode,ls,le,first_sample,last_sample,attack,hold,decay,
                   sustain,tail,lifetime,channel,
                   CASE WHEN channel=10 AND mode NOT IN (1,3) THEN lifetime ELSE gate END gate,
                   array_agg(onset ORDER BY onset,gain) starts,
                   array_agg(gain ORDER BY onset,gain) gains,
                   least(lifetime,total-min(onset)) hi
            FROM playing WHERE onset<total
            GROUP BY 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
        )
        -- Mode 3 exits the loop at note-off, so its pitch cache must include the gate.
        SELECT ranked.*,max(hi) OVER (PARTITION BY pitch_id) AS longest,
               row_number() OVER (ORDER BY pitch_id,gate,tail,attack,hold,decay,sustain,channel)::int AS id
        FROM (SELECT groups.*,dense_rank() OVER (ORDER BY sample_id,stride,mode,ls,le,
            first_sample,last_sample,CASE WHEN mode=3 THEN gate END) AS pitch_id FROM groups) ranked;

    CREATE UNLOGGED TABLE shapes AS
    SELECT row_number() OVER ()::int AS shape_id,attack,hold,decay,sustain,ARRAY(
        SELECT least(1::float8,j::float8/attack) *
               greatest(sustain,exp(-9.21::float8*least(1::float8,
                   greatest(0,j-attack-hold)::float8/decay)))
        FROM generate_series(0,frames-1) j ORDER BY j
    ) AS amplitudes
    FROM (SELECT attack,hold,decay,sustain,max(hi)::int frames FROM voice_groups
          GROUP BY attack,hold,decay,sustain) lengths;
    CREATE UNLOGGED TABLE fades AS
    SELECT tail,ARRAY(
        SELECT exp(-9.21::float8*j/tail) FROM generate_series(1,frames) j ORDER BY j
    ) AS amplitudes
    FROM (SELECT tail,greatest(0,max(hi-gate-1))::int frames FROM voice_groups GROUP BY tail) lengths;

    CREATE UNLOGGED TABLE pitch_jobs WITH (parallel_workers=12,fillfactor=10) AS
        SELECT DISTINCT ON (pitch_id) pitch_id,sample_id,stride,longest,first_sample,
               last_sample,ls,le,mode,gate
        FROM voice_groups ORDER BY pitch_id,id;
    -- Keep the leader free to drain large waveform arrays from the workers.
    SET LOCAL parallel_leader_participation=off;
    CREATE UNLOGGED TABLE pitches AS
        SELECT pitch_id,prepare_pitch(sample_id,stride,longest::int,first_sample,
               last_sample,ls,le,mode,gate) AS samples FROM pitch_jobs;
    CREATE UNIQUE INDEX ON pitches(pitch_id);

    CREATE UNLOGGED TABLE voice_jobs WITH (parallel_workers=12,fillfactor=10) AS
        SELECT id,pitch_id,shape_id,tail,hi,gate,lifetime
        FROM voice_groups JOIN shapes USING(attack,hold,decay,sustain)
        ORDER BY hashint4(id);
    CREATE UNLOGGED TABLE prepared_samples AS
        SELECT id,prepare_voice(pitch_id,shape_id,tail,hi::int,gate,lifetime) AS waveform
        FROM voice_jobs;
    SET LOCAL parallel_leader_participation=on;
    CREATE UNIQUE INDEX ON prepared_samples(id);
    -- [start,finish) in frames; waveform slices use inclusive one-based bounds.
    INSERT INTO scheduled_notes
    WITH lengths AS MATERIALIZED (SELECT id,cardinality(waveform) AS frames FROM prepared_samples)
    SELECT base,id,start_at,volume,greatest(0,start_at-base),
           greatest(1,base-start_at+1),least(base+block_size,finish)-start_at
    FROM voice_groups g JOIN lengths p USING(id)
    CROSS JOIN LATERAL unnest(g.starts,g.gains) AS events(start_at,volume)
    CROSS JOIN LATERAL (SELECT least(total,start_at+p.frames) AS finish) bounds
    CROSS JOIN LATERAL generate_series(start_at/block_size*block_size,
                                       finish-1,block_size) base
    WHERE finish>start_at;
    CREATE INDEX ON scheduled_notes(block_frame,onset,id);
    DROP TABLE voice_groups,shapes,fades,pitch_jobs,pitches,voice_jobs;
    ANALYZE scheduled_notes;
    ANALYZE prepared_samples;
    -- Overlap-add: one row per active voice, not one row per input sample.
    -- Spread adjacent (often equally busy) blocks across heap pages.
    CREATE UNLOGGED TABLE pcm_jobs WITH (parallel_workers=12,fillfactor=15) AS
        SELECT blk,least(block_size,total-blk)::int AS frames
        FROM generate_series(0,total-1,block_size) blk ORDER BY hashint8(blk);
    CREATE TEMP TABLE mixed_blocks ON COMMIT DROP AS
        SELECT blk/48 AS start_ms,mix_pcm_block(blk,frames) AS pcm FROM pcm_jobs;
    INSERT INTO pcm_blocks SELECT path,start_ms,pcm FROM mixed_blocks;
    DROP TABLE playing,scheduled_notes,prepared_samples,pcm_jobs,mixed_blocks;
END $$;
