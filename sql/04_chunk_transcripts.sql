-- Step 4: chunk each full transcript with SPLIT_TEXT_RECURSIVE_CHARACTER.
-- No cues: the splitter works on the punctuated transcript_text directly, and
-- each chunk gets an estimated time range from where it sits in the text.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 4a. Look at what you are splitting: one long, punctuated string per lesson.
SELECT lesson_slug, LENGTH(transcript_text) AS characters,
       fmt_ts(duration_seconds) AS duration,
    LEFT(transcript_text, 400) AS preview
FROM lesson_transcripts
WHERE TRIM(transcript_text) <> ''
ORDER BY lesson_slug;

-- 4b. Chunk. Sizes are characters, not tokens: 1,500 characters is roughly
-- 300 tokens or 90 seconds of speech, under the 512-token chunk size
-- Snowflake recommends for Cortex Search. The 200-character overlap repeats
-- a sentence or two so a sentence on a boundary appears whole in at least one
-- chunk. The default separators go from coarse to fine: paragraphs, lines,
-- words, then characters as a last resort.
--
-- Times are estimates. Speech runs at a roughly steady rate, so a chunk that
-- starts 40% of the way through the text starts about 40% of the way through
-- the recording. Expect them to drift by tens of seconds.
CREATE OR REPLACE TABLE transcript_chunks AS
WITH clean AS (
    -- Collapse repeated spaces first. The splitter drops empty pieces, so
    -- double spaces would make a chunk impossible to find in the original.
    SELECT lesson_id, lesson_slug, lesson_title, duration_seconds,
           TRIM(REGEXP_REPLACE(transcript_text, '[ \\t]+', ' ')) AS full_text
    FROM lesson_transcripts
    WHERE TRIM(transcript_text) <> ''
),
split AS (
    SELECT c.lesson_id, c.lesson_slug, c.lesson_title,
           c.duration_seconds,
           LENGTH(c.full_text) AS total_characters,
           s.index AS chunk_index,
           s.value::VARCHAR AS chunk_text,
           -- Where the chunk starts in the full text (1-based; 0 = not found).
           POSITION(s.value::VARCHAR IN c.full_text) AS start_char
    FROM clean c,
         LATERAL FLATTEN(INPUT => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(
             c.full_text, 'none', 1500, 200)) s
)
SELECT lesson_slug || ':t' || LPAD(chunk_index::VARCHAR, 4, '0') AS chunk_id,
       lesson_id, lesson_slug, lesson_title, chunk_index,
       NULLIF(start_char, 0) AS start_char,
       NULLIF(start_char, 0) + LENGTH(chunk_text) - 1 AS end_char,
       ROUND((NULLIF(start_char, 0) - 1) / total_characters * duration_seconds, 1)
                                                                 AS start_seconds,
       ROUND(LEAST(NULLIF(start_char, 0) - 1 + LENGTH(chunk_text), total_characters)
                 / total_characters * duration_seconds, 1) AS end_seconds,
       TRIM(REGEXP_REPLACE(chunk_text, '\\s+', ' ')) AS chunk_text
FROM split;

-- 4c. Inspect. Every chunk should have a time range and overlap the next one.
SELECT chunk_id, fmt_ts(start_seconds) AS starts, fmt_ts(end_seconds) AS ends,
       LENGTH(chunk_text) AS characters,
    LEFT(chunk_text, 160) AS preview,
    RIGHT(chunk_text, 80) AS ending
FROM transcript_chunks
ORDER BY lesson_slug, chunk_index
    LIMIT 25;

SELECT lesson_slug,
       COUNT(*) AS chunks,
       ROUND(AVG(LENGTH(chunk_text))) AS avg_characters,
       ROUND(AVG(end_seconds - start_seconds)) AS avg_seconds,
       -- Overlap between neighbors, in characters. Expect up to about 200.
       ROUND(AVG(prev_end_char - start_char + 1)) AS avg_overlap_characters
FROM (SELECT *, LAG(end_char) OVER (PARTITION BY lesson_slug ORDER BY chunk_index)
                AS prev_end_char
      FROM transcript_chunks)
GROUP BY lesson_slug;

-- Chunks with no position? Expect 0 rows. A row means the splitter changed
-- the text (for example whitespace), so the chunk has no estimated time.
SELECT chunk_id, LEFT(chunk_text, 160) AS preview
FROM transcript_chunks
WHERE start_char IS NULL;

-- Gaps? Expect 0 rows: each chunk should start at or before the previous
-- chunk's end, so no part of the transcript is skipped.
SELECT lesson_slug, chunk_index, prev_end_char, start_char
FROM (SELECT lesson_slug, chunk_index, start_char,
             LAG(end_char) OVER (PARTITION BY lesson_slug ORDER BY chunk_index)
                 AS prev_end_char
      FROM transcript_chunks)
WHERE start_char > prev_end_char + 2;

-- 4d. Compare: the same split with no overlap. Look at the chunk endings:
-- without overlap, a sentence cut at a boundary is never seen whole.
SELECT t.lesson_slug, s.index AS chunk_index, LENGTH(s.value::VARCHAR) AS characters,
    RIGHT(s.value::VARCHAR, 120) AS chunk_ending
FROM lesson_transcripts t,
    LATERAL FLATTEN(INPUT => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(
    t.transcript_text, 'none', 1500, 0)) s
ORDER BY t.lesson_slug, chunk_index
    LIMIT 10;
