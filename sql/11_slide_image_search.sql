-- Step 11: embed whole slide images and search them with text. Text from
-- AI_PARSE_DOCUMENT misses what a chart or photo shows; an image embedding
-- includes it. Run 10_slide_image_procedure.sql first.
--
-- AI_MULTI_EMBED runs natively in AWS US East 1. In other regions it needs
-- cross-region inference enabled by your instructor.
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

-- 11b. Embed each image. Text and images from this model share one vector
-- space, so a text query can rank images. This step calls AI and incurs
-- charges, one call per page.
CREATE OR REPLACE TABLE slide_image_embeddings AS
SELECT i.slide_id, i.deck_id, i.page_number, i.image_path,
       AI_MULTI_EMBED('twelvelabs-marengo-embed-3-0',
                      TO_FILE('@slide_images', i.image_path)) AS raw_result
FROM slide_images i;

-- Expect zero rows.
SELECT slide_id, raw_result:error AS error
FROM slide_image_embeddings
WHERE raw_result:error::STRING IS NOT NULL;

CREATE OR REPLACE VIEW slide_image_vectors AS
SELECT slide_id, deck_id, page_number, image_path,
       raw_result:value[0]:embedding::VECTOR(FLOAT, 512) AS embedding
FROM slide_image_embeddings
WHERE raw_result:error::STRING IS NULL;

-- 11c. Search the images with text, then compare with slide text search.
SET image_question = 'Chart plotting ground truth methods by reliability versus manual effort';

WITH q AS (
    SELECT (AI_MULTI_EMBED('twelvelabs-marengo-embed-3-0', $image_question))
               :value[0]:embedding::VECTOR(FLOAT, 512) AS v
)
SELECT p.lesson_title, p.source_filename, p.page_number,
       ROUND(VECTOR_COSINE_SIMILARITY(i.embedding, q.v), 3) AS similarity,
       LEFT(p.content, 120) AS parsed_text,
       GET_PRESIGNED_URL(@slide_images, i.image_path, 3600) AS image_url
FROM slide_image_vectors i
JOIN slide_pages p ON p.slide_id = i.slide_id
CROSS JOIN q
ORDER BY similarity DESC
LIMIT 5;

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
       (AI_MULTI_EMBED('twelvelabs-marengo-embed-3-0', q.question))
           :value[0]:embedding::VECTOR(FLOAT, 512) AS embedding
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
