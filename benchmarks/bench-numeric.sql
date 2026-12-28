\set ON_ERROR_STOP on
BEGIN;
CREATE TEMP TABLE baseline AS SELECT * FROM pcm_blocks WHERE song='/midi/examples/popcorn-4.mid';
-- Reuse the actual importer and preparation stages, replacing only the mixer in this transaction.
DO $test$
DECLARE
    blk bigint := 0;
    block_end bigint;
    src text := pg_get_functiondef('render_pcm(text)'::regprocedure);
    pos int := strpos(src,'-- Overlap-add:');
BEGIN
    IF pos=0 THEN RAISE EXCEPTION 'Mixer not found'; END IF;
    -- 16 decimal digits per frame must fit PostgreSQL's NUMERIC limit.
    EXECUTE regexp_replace(left(src,pos-1),'block_size CONSTANT int := [0-9]+;',
                           'block_size CONSTANT int := 4800;')||$body$
    RAISE NOTICE 'Preparation: %',clock_timestamp()-transaction_timestamp();
    DECLARE
        started timestamptz := clock_timestamp();
        packed bytea;
        bias constant text := '0010000000000000';
        cnt int;
        stamp timestamptz;
        adding interval := interval '0';
    BEGIN
        CREATE TEMP TABLE digits(id int,gain float8,data bytea,PRIMARY KEY(id,gain));
        ALTER TABLE digits ALTER COLUMN data SET STORAGE EXTERNAL;
        INSERT INTO digits
        SELECT d.id,d.gain,convert_to((
            SELECT string_agg(lpad((10000000000000+round(x*d.gain*1e8::float8)::bigint)::text,16,'0'),
                              '' ORDER BY ord)
            FROM unnest(p.waveform) WITH ORDINALITY u(x,ord)
        ),'UTF8')
        FROM (SELECT DISTINCT id,gain FROM scheduled_notes) d JOIN prepared_samples p USING(id);
        ANALYZE digits;
        RAISE NOTICE 'Packing: %, distinct voices with gain: %, bytes: %',clock_timestamp()-started,
            (SELECT count(*) FROM digits),(SELECT sum(length(data)) FROM digits);
        started := clock_timestamp();
        WHILE blk<total LOOP
            block_end := least(blk+block_size,total);
            stamp := clock_timestamp();
            SELECT count(*),numeric_send(sum((
                repeat(bias,n.dest_offset) ||
                convert_from(substring(d.data,1+16*(n.src_first-1),16*(n.src_last-n.src_first+1)),'UTF8') ||
                repeat(bias,block_size-n.dest_offset-n.src_last+n.src_first-1)
            )::numeric)) INTO cnt,packed
            FROM scheduled_notes n JOIN digits d USING(id,gain)
            WHERE n.block_frame=blk;
            adding := adding+(clock_timestamp()-stamp);
            IF cnt>500 THEN RAISE EXCEPTION 'Carry risk'; END IF;
            IF cnt=0 THEN
                INSERT INTO pcm_blocks VALUES(path,blk/48,decode(repeat('00',2*(block_end-blk)::int),'hex'));
            ELSE
                -- numeric_send has four header words followed by base-10000 digits.
                packed := decode(repeat('00',2*(4*block_size-1-get_byte(packed,2)*256-get_byte(packed,3))),'hex')
                          ||substring(packed,9);
                packed := packed||decode(repeat('00',8*block_size-length(packed)),'hex');
                INSERT INTO pcm_blocks
                SELECT path,blk/48,string_agg(int2send(
                    ((((s & 255)<<8 | ((s>>8)&255))#32768)-32768)::smallint),''::bytea ORDER BY i)
                FROM (SELECT i,round(30000*tanh((
                    (get_byte(packed,i)*256+get_byte(packed,i+1))*1000000000000::bigint+
                    (get_byte(packed,i+2)*256+get_byte(packed,i+3))*100000000::bigint+
                    (get_byte(packed,i+4)*256+get_byte(packed,i+5))*10000+
                    get_byte(packed,i+6)*256+get_byte(packed,i+7)-cnt*10000000000000
                )/3e12::float8))::int s
                FROM generate_series(0,8*(block_end-blk)::int-1,8) i) samples;
            END IF;
            blk := block_end;
        END LOOP;
        RAISE NOTICE 'Align and sum: %, decode and encode: %',adding,clock_timestamp()-started-adding;
    END;
END $procedure$;
$body$;
END $test$;
\timing on
CALL import_midi('/midi/examples/popcorn-4.mid');
WITH diffs AS (
    SELECT a.pcm x,b.pcm y FROM baseline a FULL JOIN
        (SELECT * FROM pcm_blocks WHERE song='/midi/examples/popcorn-4.mid') b USING(start_ms)
    WHERE a.pcm IS DISTINCT FROM b.pcm
)
SELECT (SELECT count(*) FROM diffs) changed_blocks,
       (SELECT count(*) FROM diffs WHERE length(x) IS DISTINCT FROM length(y)) bad_length,
       count(*) FILTER(WHERE delta<>0) changed_samples,max(abs(delta)) max_error
FROM (SELECT (((get_byte(x,i)+256*get_byte(x,i+1))#32768)-
              ((get_byte(y,i)+256*get_byte(y,i+1))#32768)) delta
      FROM diffs CROSS JOIN LATERAL generate_series(0,least(length(x),length(y))-1,2) i) d;
ROLLBACK;
