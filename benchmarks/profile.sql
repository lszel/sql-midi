\set ON_ERROR_STOP on
BEGIN;
\set song '/midi/examples/popcorn-4.mid'
CREATE TEMP TABLE baseline AS SELECT midi_wav(:'song') AS wav;
-- EXPLAIN ANALYZE executes the real CTAS; rollback restores the procedure and audio.
DO $profile$
DECLARE
    src text := pg_get_functiondef('render_pcm(text)'::regprocedure);
    marker text;
    query text;
BEGIN
    FOREACH marker IN ARRAY ARRAY['CREATE UNLOGGED TABLE pitches AS',
        'CREATE UNLOGGED TABLE prepared_samples AS','CREATE TEMP TABLE mixed_blocks ON COMMIT DROP AS']
    LOOP
        query := substring(src FROM marker||'[^;]+;');
        IF query IS NULL THEN RAISE EXCEPTION 'Missing query: %',marker; END IF;
        src := replace(src,query,$code$
            RAISE NOTICE 'Elapsed: %',clock_timestamp()-transaction_timestamp();
            DECLARE line text;
            BEGIN
                FOR line IN EXECUTE $code$ ||
                quote_literal('EXPLAIN (ANALYZE,VERBOSE,TIMING OFF) '||query) ||
                $code$ LOOP RAISE NOTICE '%',line; END LOOP;
            END;
        $code$);
    END LOOP;
    EXECUTE src;
END $profile$;
\timing on
CALL import_midi(:'song');
SELECT (SELECT count(*) FROM pcm_blocks WHERE song=:'song') AS blocks,
       wav=midi_wav(:'song') AS identical FROM baseline;
ROLLBACK;
