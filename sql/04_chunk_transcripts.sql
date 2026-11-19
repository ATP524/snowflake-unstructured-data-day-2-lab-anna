-- Step 4: chunk transcripts with SPLIT_TEXT_RECURSIVE_CHARACTER and keep the
-- timestamps, so every search result can say where in the recording it came from.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 4a. One row per cue: a few seconds of speech with exact start and end times.
CREATE OR REPLACE TABLE transcript_cues AS
SELECT t.lesson_id,
       t.lesson_slug,
       t.lesson_title,
       c.index               AS cue_index,
       c.value:start::FLOAT  AS start_seconds,
       c.value:end::FLOAT    AS end_seconds,
       TRIM(c.value:text::VARCHAR) AS cue_text
FROM lesson_transcripts t,
     LATERAL FLATTEN(INPUT => t.transcript:cues) c
WHERE TRIM(c.value:text::VARCHAR) <> '';

-- 4b. The splitter only sees text. To keep timestamps, put each cue on its own
-- line with a [[cue_index]] marker. Splitting on line breaks keeps every
-- marker attached to its cue, so each chunk records which cues it contains.
CREATE OR REPLACE TABLE transcript_marked AS
SELECT lesson_id, lesson_slug, lesson_title,
       LISTAGG('[[' || cue_index || ']] ' || cue_text, '\n')
           WITHIN GROUP (ORDER BY cue_index) AS marked_text
FROM transcript_cues
GROUP BY lesson_id, lesson_slug, lesson_title;

SELECT lesson_slug, LEFT(marked_text, 400) AS preview FROM transcript_marked;

-- 4c. Chunk. Sizes are characters, not tokens: 1,800 characters with markers
-- is about 1,500 characters of speech, roughly 300 tokens or 90 seconds. That
-- stays under the 512-token chunk size Snowflake recommends for Cortex Search. The 300-character
-- overlap repeats about six cues so a sentence on a boundary appears whole in
-- at least one chunk.
CREATE OR REPLACE TABLE transcript_chunks AS
WITH split AS (
    SELECT m.lesson_id, m.lesson_slug, m.lesson_title,
           s.index AS chunk_index,
           s.value::VARCHAR AS marked_chunk
    FROM transcript_marked m,
         LATERAL FLATTEN(INPUT => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(
             m.marked_text, 'none', 1800, 300, ['\n', ' ', ''])) s
),
chunk_cues AS (
    SELECT s.lesson_slug, s.chunk_index, f.value::NUMBER AS cue_index
    FROM split s,
         LATERAL FLATTEN(INPUT => REGEXP_SUBSTR_ALL(
             s.marked_chunk, '\\[\\[([0-9]+)\\]\\]', 1, 1, 'e', 1)) f
),
bounds AS (
    SELECT lesson_slug, chunk_index,
           MIN(cue_index) AS first_cue, MAX(cue_index) AS last_cue
    FROM chunk_cues
    GROUP BY lesson_slug, chunk_index
)
SELECT s.lesson_slug || ':t' || LPAD(s.chunk_index::VARCHAR, 4, '0') AS chunk_id,
       s.lesson_id, s.lesson_slug, s.lesson_title, s.chunk_index,
       b.first_cue, b.last_cue,
       first_c.start_seconds,
       last_c.end_seconds,
       TRIM(REGEXP_REPLACE(REGEXP_REPLACE(s.marked_chunk, '\\[\\[[0-9]+\\]\\] ?', ''),
                           '\\s+', ' ')) AS chunk_text
FROM split s
JOIN bounds b
  ON b.lesson_slug = s.lesson_slug AND b.chunk_index = s.chunk_index
JOIN transcript_cues first_c
  ON first_c.lesson_slug = s.lesson_slug AND first_c.cue_index = b.first_cue
JOIN transcript_cues last_c
  ON last_c.lesson_slug = s.lesson_slug AND last_c.cue_index = b.last_cue;

-- 4d. Inspect. Every chunk should have a time range and overlap the next one.
SELECT chunk_id, fmt_ts(start_seconds) AS starts, fmt_ts(end_seconds) AS ends,
       first_cue, last_cue, LENGTH(chunk_text) AS characters,
       LEFT(chunk_text, 160) AS preview
FROM transcript_chunks
ORDER BY lesson_slug, chunk_index
LIMIT 25;

SELECT lesson_slug,
       COUNT(*) AS chunks,
       ROUND(AVG(LENGTH(chunk_text))) AS avg_characters,
       ROUND(AVG(end_seconds - start_seconds)) AS avg_seconds,
       -- Overlap between neighbors, in cues. Expect a small positive number.
       ROUND(AVG(prev_last_cue - first_cue + 1), 1) AS avg_overlap_cues
FROM (SELECT *, LAG(last_cue) OVER (PARTITION BY lesson_slug ORDER BY chunk_index)
                AS prev_last_cue
      FROM transcript_chunks)
GROUP BY lesson_slug;

-- Lost cues? Expect 0 rows: every cue should land in at least one chunk.
SELECT c.lesson_slug, c.cue_index, c.cue_text
FROM transcript_cues c
WHERE NOT EXISTS (SELECT 1 FROM transcript_chunks k
                  WHERE k.lesson_slug = c.lesson_slug
                    AND c.cue_index BETWEEN k.first_cue AND k.last_cue);

-- 4e. Compare: split the punctuated full text with no overlap. The chunks read
-- better, but you can no longer cite a time, and boundary sentences get cut.
SELECT t.lesson_slug, s.index AS chunk_index, LENGTH(s.value::VARCHAR) AS characters,
       RIGHT(s.value::VARCHAR, 120) AS chunk_ending
FROM lesson_transcripts t,
     LATERAL FLATTEN(INPUT => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(
         t.transcript_text, 'none', 1500, 0)) s
ORDER BY t.lesson_slug, chunk_index
LIMIT 10;
