-- Step 3: pull the catalog, choose your program, and ingest its lessons.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 3a. Land /lesson, /academy, and /program as raw JSON. Expect counts back.
CALL ingest_catalog();

-- 3b. Explore the raw JSON, then the modeled views over it.
SELECT endpoint, fetched_at, ARRAY_SIZE(payload:lessons) AS lessons_in_payload
FROM latest_api_responses;

SELECT program_id, program_name, program_slug, is_active
FROM programs
ORDER BY program_id;

-- Lessons per program. has_slides comes from the catalog; transcripts are only
-- known after requesting them.
SELECT p.program_id, p.program_name,
       COUNT(*) AS lessons,
       COUNT_IF(l.has_slides) AS lessons_with_slides
FROM lessons l
LEFT JOIN programs p ON p.program_id = l.program_id
GROUP BY p.program_id, p.program_name
ORDER BY lessons DESC;

-- 3c. Pick your program. 908 is the Senior AI Analytics Engineering Boot Camp.
SET program_id = 908;

SELECT sort_order, slug, title, module_name, has_slides
FROM lessons
WHERE program_id = $program_id
ORDER BY sort_order, lesson_id;

-- 3d. Download transcripts and slides. Lessons without them are logged as
-- MISSING. Program 908 takes about a minute.
CALL ingest_lessons($program_id, 40);

-- 3e. Check what arrived.
SELECT endpoint, status, COUNT(*) AS lessons
FROM ingest_log
WHERE run_id = (SELECT run_id FROM ingest_log
                WHERE endpoint IN ('transcript', 'slides')
                ORDER BY logged_at DESC LIMIT 1)
GROUP BY endpoint, status
ORDER BY endpoint, status;

SELECT lesson_slug, lesson_title, cue_count,
       fmt_ts(duration_seconds) AS duration,
       LENGTH(transcript_text) AS characters
FROM lesson_transcripts
ORDER BY lesson_slug;

-- Each cue is a few seconds of speech with start and end times.
SELECT lesson_slug,
       c.index AS cue_index,
       c.value:start::FLOAT AS start_seconds,
       c.value:end::FLOAT AS end_seconds,
       c.value:text::VARCHAR AS cue_text
FROM lesson_transcripts t,
     LATERAL FLATTEN(INPUT => t.transcript:cues) c
ORDER BY lesson_slug, cue_index
LIMIT 20;

-- PDF metadata travels with every slide later: lesson, file, hash, author, dates.
SELECT lesson_slug, source_filename, pdf_title, pdf_author, pdf_page_count,
       pdf_created_at, ROUND(file_bytes / 1e6, 1) AS mb, deck_id, stage_path
FROM slide_decks
ORDER BY lesson_slug;

ALTER STAGE lesson_slides REFRESH;
SELECT relative_path, size, last_modified FROM DIRECTORY(@lesson_slides);

-- Any errors? Investigate them before moving on.
SELECT * FROM ingest_log WHERE status = 'ERROR' ORDER BY logged_at DESC;
