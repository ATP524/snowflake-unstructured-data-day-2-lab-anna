-- Step 7: build a Cortex Search service over the corpus and compare its hybrid
-- (keyword + vector) ranking with the vector-only ranking from step 6.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 7a. Cortex Search creates and refreshes its own embeddings, so it reads
-- search_text directly, not text_embeddings. ATTRIBUTES are filterable columns.
-- Replace COURSE_WAREHOUSE with your assigned warehouse. The first build takes
-- a few minutes.
CREATE OR REPLACE CORTEX SEARCH SERVICE course_search
    ON search_text
    ATTRIBUTES source_type, lesson_slug
    WAREHOUSE = COURSE_WAREHOUSE
    TARGET_LAG = '1 day'
    EMBEDDING_MODEL = 'snowflake-arctic-embed-l-v2.0'
AS
SELECT source_id, source_type, lesson_slug, lesson_title, citation, search_text
FROM search_corpus;

SHOW CORTEX SEARCH SERVICES LIKE 'course_search';

-- 7b. Query it. SEARCH_PREVIEW takes literal arguments only, so edit the text
-- inside the JSON to ask something else.
SELECT r.index + 1 AS result_rank,
       r.value:source_type::VARCHAR AS source_type,
    r.value:citation::VARCHAR AS citation,
       LEFT(r.value:search_text::VARCHAR, 220) AS preview
FROM TABLE(FLATTEN(INPUT => PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'course_search',
    '{"query": "Why should I convert video to MP3 before transcribing it?",
      "columns": ["source_id", "source_type", "citation", "search_text"],
      "limit": 5}'
    )):results)) r;

-- 7c. Filter with attributes: the same question, slides only.
SELECT r.index + 1 AS result_rank,
       r.value:citation::VARCHAR AS citation,
       LEFT(r.value:search_text::VARCHAR, 220) AS preview
FROM TABLE(FLATTEN(INPUT => PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'course_search',
    '{"query": "Why should I convert video to MP3 before transcribing it?",
      "columns": ["source_id", "citation", "search_text"],
      "filter": {"@eq": {"source_type": "slide"}},
      "limit": 5}'
    )):results)) r;

-- 7d. Exact terms are where keyword matching helps. Compare both rankings for
-- a query with a function name in it.
SET question = 'What does AI_PARSE_DOCUMENT LAYOUT mode do?';

WITH q AS (
    SELECT AI_EMBED('snowflake-arctic-embed-l-v2.0', 'query: ' || $question) AS v
),
     vector_rank AS (
         SELECT c.citation,
                ROW_NUMBER() OVER (ORDER BY VECTOR_COSINE_SIMILARITY(e.embedding, q.v) DESC) AS rnk
         FROM text_embeddings e
                  JOIN search_corpus c ON c.source_id = e.source_id
                  CROSS JOIN q
             QUALIFY rnk <= 5
    ),
    search_rank AS (
SELECT r.value:citation::VARCHAR AS citation, r.index + 1 AS rnk
FROM TABLE(FLATTEN(INPUT => PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'course_search',
    '{"query": "What does AI_PARSE_DOCUMENT LAYOUT mode do?",
      "columns": ["citation"], "limit": 5}'
    )):results)) r
    )
SELECT COALESCE(v.rnk, s.rnk) AS result_rank,
       v.citation AS vector_only,
       s.citation AS cortex_search
FROM vector_rank v
         FULL OUTER JOIN search_rank s ON s.rnk = v.rnk
ORDER BY result_rank;
