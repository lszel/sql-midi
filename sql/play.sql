BEGIN;
SELECT pg_advisory_xact_lock(hashtext(:'song')) AS locked \gset
\if :skip
\else
    SELECT NOT :'force'::boolean AND EXISTS (
        SELECT FROM rendered_sources WHERE song=:'song' AND source=pg_read_binary_file(:'song')
    ) AND EXISTS (SELECT FROM pcm_blocks WHERE song=:'song') AS cached \gset
    \if :cached
    \else
        SET LOCAL midi.preview_ms = :'preview';
        CALL import_midi(:'song');
    \endif
\endif
SELECT replace(encode(midi_wav(:'song',:preview),'base64'),E'\n','');
-- A preview must not replace the full song or its MIDI tables.
\if :{?cached}
    SELECT :preview > 0 AS partial \gset
    \if :partial
        ROLLBACK;
    \else
        COMMIT;
    \endif
\else
    COMMIT;
\endif
