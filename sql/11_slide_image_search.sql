-- Step 11: embed whole slide images and search them with text. Text from
-- AI_PARSE_DOCUMENT misses what a chart or photo shows; an image embedding
-- includes it. Run 10_slide_image_procedure.sql first.
--
-- Image embeddings use AI_EMBED with voyage-multimodal-3. Image input runs
-- natively in AWS US West 2, AWS US East 1, AWS Europe Central 1, and Azure
-- West Europe. In other regions it needs cross-region inference enabled by
-- your instructor.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

-- 11a. Render every page to an image (no AI calls). About a minute for 52 pages.
CALL render_slide_images(1600, FALSE);

SELECT i.slide_id, i.page_number, i.width_px, i.height_px,
       ROUND(i.image_bytes / 1024) AS kb, p.source_filename
FROM slide_images i
         JOIN slide_pages p ON p.slide_id = i.slide_id
ORDER BY i.deck_id, i.page_number;

-- Open one rendered page in your browser. The URL expires in an hour.
SELECT slide_id, GET_PRESIGNED_URL(@slide_images, image_path, 3600) AS image_url
FROM slide_images
WHERE page_number = 19
    LIMIT 2;

-- 11b. Embed each image with AI_EMBED. voyage-multimodal-3 puts text and
-- images in one vector space, so a text query can rank images. AI_EMBED
-- returns a VECTOR directly, with no JSON to unpack.
--
-- Check first that the model also takes text in your account. Snowflake's
-- AI_EMBED reference lists voyage-multimodal-3 under images only. Expect one
-- row with 1024 dimensions. If this errors, stop and tell your instructor:
-- 11c and 11d need text queries.
SELECT ARRAY_SIZE(AI_EMBED('voyage-multimodal-3', 'reliability versus manual effort chart')::ARRAY) AS dimensions;

-- One call per page; this step incurs charges. Images must be PNG, JPEG,
-- WEBP, or BMP, under 10 MB and 8,000 x 8,000 pixels. The rendered pages are.
CREATE OR REPLACE TABLE slide_image_embeddings AS
SELECT i.slide_id, i.deck_id, i.page_number, i.image_path,
       AI_EMBED('voyage-multimodal-3', TO_FILE('@slide_images', i.image_path)) AS embedding
FROM slide_images i;

-- Expect zero rows.
SELECT slide_id
FROM slide_image_embeddings
WHERE embedding IS NULL;

CREATE OR REPLACE VIEW slide_image_vectors AS
SELECT slide_id, deck_id, page_number, image_path, embedding
FROM slide_image_embeddings
WHERE embedding IS NOT NULL;

-- 11c. Search the images with text, then compare with slide text search.
SET image_question = 'Chart plotting ground truth methods by reliability versus manual effort';

WITH q AS (
    SELECT AI_EMBED('voyage-multimodal-3', $image_question) AS v
)
SELECT p.lesson_title, p.source_filename, p.page_number,
       ROUND(VECTOR_COSINE_SIMILARITY(i.embedding, q.v), 3) AS similarity,
    LEFT(p.content, 120) AS parsed_text,
    GET_PRESIGNED_URL(@slide_images, i.image_path, 3600) AS image_url
FROM slide_image_vectors i
    JOIN slide_pages p ON p.slide_id = i.slide_id
    CROSS JOIN q
ORDER BY similarity DESC
    LIMIT 10;

-- The same question against parsed slide text only.
WITH q AS (
    SELECT AI_EMBED('snowflake-arctic-embed-l-v2.0', 'query: ' || $image_question) AS v
)
SELECT c.citation,
       ROUND(VECTOR_COSINE_SIMILARITY(e.embedding, q.v), 3) AS similarity,
    LEFT(c.search_text, 160) AS preview
FROM text_embeddings e
    JOIN search_corpus c ON c.source_id = e.source_id
    CROSS JOIN q
WHERE c.source_type = 'slide'
ORDER BY similarity DESC
    LIMIT 5;

-- 11d. Add IMAGE to the evaluation from step 9 (slide questions only).
-- Scores from different models are not comparable, so compare ranks.
CREATE OR REPLACE TABLE eval_image_query_embeddings AS
SELECT q.question_id,
       AI_EMBED('voyage-multimodal-3', q.question) AS embedding
FROM eval_questions q
WHERE q.answerable
  AND q.question_id IN (SELECT question_id FROM eval_expected WHERE source_type = 'slide');

DELETE FROM retrieval_results WHERE method = 'IMAGE';
INSERT INTO retrieval_results (method, question_id, result_rank, source_id)
SELECT 'IMAGE', q.question_id,
       ROW_NUMBER() OVER (PARTITION BY q.question_id
                          ORDER BY VECTOR_COSINE_SIMILARITY(i.embedding, q.embedding) DESC),
    i.slide_id
FROM eval_image_query_embeddings q
         CROSS JOIN slide_image_vectors i
    QUALIFY ROW_NUMBER() OVER (PARTITION BY q.question_id
                           ORDER BY VECTOR_COSINE_SIMILARITY(i.embedding, q.embedding) DESC) <= 10;

SELECT * FROM retrieval_scores ORDER BY method;

SELECT question_id, question,
       MAX(IFF(method = 'VECTOR', first_relevant_rank, NULL)) AS vector_rank,
       MAX(IFF(method = 'CORTEX_SEARCH', first_relevant_rank, NULL)) AS search_rank,
       MAX(IFF(method = 'IMAGE', first_relevant_rank, NULL)) AS image_rank
FROM retrieval_question_scores
GROUP BY question_id, question
HAVING MAX(IFF(method = 'IMAGE', 1, 0)) = 1
ORDER BY question_id;

-- 11e. Optional: describe text-light slides with a vision model, so the text
-- search can find them too. One AI_COMPLETE call per slide. Check that the model
-- accepts images in your region.
CREATE OR REPLACE TABLE slide_descriptions AS
SELECT p.slide_id,
       AI_COMPLETE('claude-sonnet-4-5',
                   PROMPT('Describe this lecture slide for search in at most 80 words. Name any chart type, axes, labels, and people shown. {0}',
                          TO_FILE('@slide_images', i.image_path))) AS description
FROM slide_pages p
         JOIN slide_images i ON i.slide_id = p.slide_id
WHERE LENGTH(p.content) < 120;

SELECT d.slide_id, p.content AS parsed_text, d.description
FROM slide_descriptions d
         JOIN slide_pages p ON p.slide_id = d.slide_id;
-- To use them, append each description to its slide's search_text in step 6,
-- then rerun steps 6, 7, and 9 and compare scores.
