-- Step 5: parse every staged slide deck into one row per page and attach
-- the PDF metadata to each page.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

CREATE TABLE IF NOT EXISTS slide_parse_results (
                                                   deck_id     VARCHAR,
                                                   parse_mode  VARCHAR,
                                                   raw_result  VARIANT,
                                                   parsed_at   TIMESTAMP_TZ DEFAULT CURRENT_TIMESTAMP()
    );

-- 5a. One AI_PARSE_DOCUMENT call per deck that has not been parsed yet.
-- page_split returns a pages array. return_error_details (the third argument)
-- wraps the result as {value, error} so failures are visible, not NULL.
-- This step calls AI and incurs charges: 52 pages for program 908's two decks.
-- Check the decks and staged files you are about to parse.
SELECT * FROM slide_decks;
SELECT * FROM DIRECTORY(@lesson_slides);

INSERT INTO slide_parse_results (deck_id, parse_mode, raw_result)
SELECT d.deck_id, 'LAYOUT',
       TO_VARIANT(AI_PARSE_DOCUMENT(
               TO_FILE('@lesson_slides', d.stage_path),
               OBJECT_CONSTRUCT('mode', 'LAYOUT', 'page_split', TRUE),
               TRUE))
FROM slide_decks d
WHERE NOT EXISTS (SELECT 1 FROM slide_parse_results r
                  WHERE r.deck_id = d.deck_id AND r.parse_mode = 'LAYOUT'
                    AND r.raw_result:error::STRING IS NULL);

-- 5b. Check for parse errors. Expect zero rows.
SELECT deck_id, raw_result:error AS error, raw_result:value:errorInformation AS detail
FROM slide_parse_results
WHERE raw_result:error::STRING IS NOT NULL
   OR raw_result:value:errorInformation::STRING IS NOT NULL;

-- 5c. One row per page, carrying the parent PDF's metadata. page_index is
-- zero-based like AI_PARSE_DOCUMENT; page_number is what people cite.
CREATE OR REPLACE TABLE slide_pages AS
WITH latest_parse AS (
    SELECT deck_id, raw_result
    FROM slide_parse_results
    WHERE parse_mode = 'LAYOUT' AND raw_result:error::STRING IS NULL
    QUALIFY ROW_NUMBER() OVER (PARTITION BY deck_id ORDER BY parsed_at DESC) = 1
),
pages AS (
    SELECT r.deck_id,
           r.raw_result:value:metadata:pageCount::INT AS parsed_page_count,
           p.value:index::INT AS page_index,
           TRIM(COALESCE(p.value:content::VARCHAR, '')) AS content
    FROM latest_parse r,
         LATERAL FLATTEN(INPUT => r.raw_result:value:pages) p
)
SELECT d.deck_id || ':p' || LPAD((p.page_index + 1)::VARCHAR, 3, '0') AS slide_id,
       d.deck_id,
       d.lesson_id,
       d.lesson_slug,
       d.lesson_title,
       d.source_filename,
       d.source_url,
       d.stage_path,
       d.sha256,
       d.pdf_title,
       d.pdf_author,
       d.pdf_created_at,
       COALESCE(p.parsed_page_count, d.pdf_page_count) AS page_count,
       p.page_index,
       p.page_index + 1 AS page_number,
       p.content
FROM pages p
         JOIN slide_decks d ON d.deck_id = p.deck_id;

-- 5d. Inspect. Every page should exist, even pages with almost no text.
SELECT lesson_slug, source_filename, pdf_title, page_count,
       COUNT(*) AS pages_parsed,
       COUNT_IF(LENGTH(content) < 40) AS nearly_empty_pages
FROM slide_pages
GROUP BY lesson_slug, source_filename, pdf_title, page_count;

SELECT slide_id, page_number, LENGTH(content) AS characters, LEFT(content, 200) AS preview
FROM slide_pages
ORDER BY lesson_slug, page_index;

-- Charts and photos produce little text. Slides like these are why step 11
-- embeds page images too.
SELECT slide_id, page_number, content
FROM slide_pages
WHERE LENGTH(content) < 120
ORDER BY lesson_slug, page_index;
