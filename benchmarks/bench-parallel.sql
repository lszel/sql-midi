\set ON_ERROR_STOP on
\set song '/midi/examples/popcorn-4.mid'
CREATE TEMP TABLE reference AS
SELECT midi_wav(:'song') AS wav,pg_get_functiondef('render_pcm(text)'::regprocedure) AS src;
CREATE TEMP TABLE trials(workers int,block_ms int,elapsed interval,blocks int,identical bool);

-- Each trial uses the real importer. Roll back DDL, audio and cache changes
-- before the next trial so the unlogged work tables release their disk space.
CREATE FUNCTION pg_temp.run_trial(path text,workers int,block_ms int)
RETURNS trials LANGUAGE plpgsql AS $$
DECLARE
    body text;
    started timestamptz;
    duration interval;
    result trials;
BEGIN
    SELECT src INTO STRICT body FROM reference;
    IF workers>least(current_setting('max_worker_processes')::int,
                     current_setting('max_parallel_workers')::int) THEN
        RAISE EXCEPTION 'Worker request exceeds server limits';
    END IF;
    body := regexp_replace(body,'parallel_workers=[0-9]+','parallel_workers='||workers,'g');
    body := regexp_replace(body,'max_parallel_workers_per_gather TO ''[0-9]+''',
                           format('max_parallel_workers_per_gather TO %L',workers));
    body := regexp_replace(body,'block_size CONSTANT int := [0-9]+;',
                           'block_size CONSTANT int := '||(block_ms*48)||';');
    IF strpos(body,format('max_parallel_workers_per_gather TO %L',workers))=0 OR
       strpos(body,'block_size CONSTANT int := '||(block_ms*48)||';')=0 OR
       strpos(body,'parallel_workers='||workers)=0 THEN
        RAISE EXCEPTION 'Unexpected render_pcm definition';
    END IF;
    EXECUTE body;
    started := clock_timestamp();
    CALL import_midi(path);
    duration := clock_timestamp()-started;
    SELECT workers,block_ms,duration,(SELECT count(*) FROM pcm_blocks WHERE song=path),
           wav=midi_wav(path) INTO result FROM reference;
    IF result.identical IS NOT TRUE THEN RAISE EXCEPTION 'WAV mismatch: %',result; END IF;
    RETURN result;
END $$;

BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',6,100) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',8,100) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',6,200) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',8,200) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',6,500) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
BEGIN;
SELECT * FROM pg_temp.run_trial(:'song',8,500) \gset
ROLLBACK;
INSERT INTO trials VALUES (:workers,:block_ms,:'elapsed',:blocks,:'identical') RETURNING *;
SELECT * FROM trials ORDER BY elapsed;
