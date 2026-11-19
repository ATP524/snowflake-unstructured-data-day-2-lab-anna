-- Step 6: combine transcript chunks, slide pages, and academy FAQs into one
-- searchable corpus with citations, then embed it with AI_EMBED.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 6a. One row per searchable unit. search_text starts with a short context
-- header so a chunk still says which lesson or deck it belongs to.
CREATE OR REPLACE TABLE search_corpus AS
SELECT chunk_id                         AS source_id,
       'transcript'                     AS source_type,
       lesson_id, lesson_slug, lesson_title,
       -- Times are estimated from position in the text (step 4), hence "about".
       lesson_title || ', transcript about ' || fmt_ts(start_seconds) || '-' || fmt_ts(end_seconds)
                                        AS citation,
       'Lesson: ' || lesson_title || '\n' || chunk_text AS search_text,
       start_seconds, end_seconds,
       NULL::VARCHAR AS deck_id, NULL::NUMBER AS page_number, NULL::NUMBER AS faq_id,
       NULL::VARCHAR AS source_filename
FROM transcript_chunks
UNION ALL
SELECT slide_id,
       'slide',
       lesson_id, lesson_slug, lesson_title,
       lesson_title || ', ' || source_filename || ' page ' || page_number || ' of ' || page_count,
       'Lesson: ' || lesson_title || '\nSlides: ' || COALESCE(pdf_title, source_filename)
           || ', page ' || page_number || ' of ' || page_count || '\n' || content,
       NULL, NULL,
       deck_id, page_number, NULL,
       source_filename
FROM slide_pages
UNION ALL
SELECT 'faq:' || faq_id,
       'faq',
       NULL, NULL, NULL,
       'Academy FAQ: ' || question,
       'DataExpert.io Academy FAQ\nQ: ' || question || '\nA: ' || answer,
       NULL, NULL,
       NULL, NULL, faq_id,
       NULL
FROM academy_faqs;

SELECT source_type, COUNT(*) AS rows_, ROUND(AVG(LENGTH(search_text))) AS avg_characters
FROM search_corpus
GROUP BY source_type;

-- IDs must be unique, because evaluation and citations join on them.
SELECT source_id, COUNT(*) FROM search_corpus GROUP BY source_id HAVING COUNT(*) > 1;

-- 6b. Embed every row. This step calls AI and incurs charges, one call per row
-- (about 150 for program 908).
CREATE OR REPLACE TABLE text_embeddings AS
SELECT source_id,
       source_type,
       'snowflake-arctic-embed-l-v2.0' AS embedding_model,
       AI_EMBED('snowflake-arctic-embed-l-v2.0', search_text) AS embedding
FROM search_corpus;

SELECT source_type, COUNT(*) AS embedded, COUNT_IF(embedding IS NULL) AS failed
FROM text_embeddings
GROUP BY source_type;

-- 6c. Your first vector search. Embed the question with the same model, then
-- rank by cosine similarity. The arctic-embed v2 model card recommends a
-- 'query: ' prefix on queries, but not on documents.
SET question = 'Why should I convert video to MP3 before transcribing it?';

WITH q AS (
    SELECT AI_EMBED('snowflake-arctic-embed-l-v2.0', 'query: ' || $question) AS v
)
SELECT c.source_type,
       c.citation,
       ROUND(VECTOR_COSINE_SIMILARITY(e.embedding, q.v), 3) AS similarity,
       LEFT(c.search_text, 220) AS preview
FROM text_embeddings e
JOIN search_corpus c ON c.source_id = e.source_id
CROSS JOIN q
ORDER BY similarity DESC
LIMIT 5;
