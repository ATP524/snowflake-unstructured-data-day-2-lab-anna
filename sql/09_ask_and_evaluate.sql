-- Step 9: ask cited questions, then measure which retrieval method finds the
-- right source.
USE ROLE all_users_role;
USE DATABASE bootcamp;
USE SCHEMA student_your_name;  -- Replace with your schema.

------------------------------------------------------------------------------
-- 9a. Ask. ask_course retrieves with Cortex Search, sends numbered sources to
-- AI_COMPLETE, and logs the answer. The default model is claude-sonnet-4-5;
-- pass a different one if your region lacks it, for example
-- CALL ask_course('...', 6, 'llama3.3-70b');
------------------------------------------------------------------------------
CALL ask_course('Why should I convert video to MP3 before transcribing it?');
CALL ask_course('What is the refund policy for live boot camps?');
CALL ask_course('What are the three AI_PARSE_DOCUMENT modes and when do I use each?');
-- Not in the course materials. The right answer is a refusal.
CALL ask_course('What is the parking policy at the DataExpert office?');

-- Check every answer: each [n] citation must point at a retrieved source.
SELECT asked_at, question, answer,
       ARRAY_SIZE(sources) AS sources_retrieved,
       REGEXP_SUBSTR_ALL(answer, '\\[([0-9]+)\\]', 1, 1, 'e', 1) AS cited,
       answer ILIKE 'I could not find that in the course materials%' AS declined
FROM ask_log
ORDER BY asked_at DESC
LIMIT 10;

-- Unpack one answer's sources to open the original slide page or recording time.
SELECT s.value:n::INT AS n, s.value:citation::VARCHAR AS citation, c.source_type,
       c.source_filename, c.page_number, fmt_ts(c.start_seconds) AS starts_at
FROM (SELECT sources FROM ask_log ORDER BY asked_at DESC LIMIT 1) a,
     LATERAL FLATTEN(INPUT => a.sources) s
LEFT JOIN search_corpus c ON c.source_id = s.value:source_id::VARCHAR
ORDER BY n;

------------------------------------------------------------------------------
-- 9b. Labeled questions. Each expected source was checked against program
-- 908's transcripts, slides, and FAQs. A transcript match is any chunk that
-- overlaps the time window. Questions about another program need new labels.
------------------------------------------------------------------------------
CREATE OR REPLACE TABLE eval_questions (
    question_id VARCHAR, question VARCHAR, answerable BOOLEAN, note VARCHAR
);
INSERT INTO eval_questions VALUES
 ('Q01', 'Why should I convert video files to MP3 before transcribing them?', TRUE, 'transcript + slide'),
 ('Q02', 'What share of all data is unstructured text, video, and audio?', TRUE, 'transcript + slide'),
 ('Q03', 'When should I use an array data type?', TRUE, 'transcript + slide'),
 ('Q04', 'Which data types compress best in Snowflake?', TRUE, 'transcript + slide'),
 ('Q05', 'What are the three AI_PARSE_DOCUMENT modes?', TRUE, 'exact function name'),
 ('Q06', 'How can I create ground truth to evaluate AI extraction?', TRUE, 'transcript + slides'),
 ('Q07', 'When are live classes held?', TRUE, 'FAQ + schedule slide'),
 ('Q08', 'What is the refund policy for live boot camps?', TRUE, 'FAQ + slide'),
 ('Q09', 'How do I connect the lab GitHub repository in Snowflake Workspaces?', TRUE, 'two transcripts'),
 ('Q10', 'How do I reset my Snowflake password during onboarding?', TRUE, 'transcript'),
 ('Q11', 'How do I submit homework and how is it graded?', TRUE, 'slide'),
 ('Q12', 'How are study groups formed?', TRUE, 'slide'),
 ('Q13', 'Which three financial metrics does the Day 1 lab extract first?', TRUE, 'transcript'),
 ('Q14', 'Chart plotting ground truth methods by reliability versus manual effort', TRUE, 'visual slide'),
 ('Q15', 'Line chart of data volume in zettabytes from 2010 to 2025', TRUE, 'visual slide'),
 ('Q16', 'What is the parking policy at the DataExpert office?', FALSE, 'unanswerable');

SET lecture = 'unstructureddatamodelingonsnowflakeday1lecture-nov26';
SET lab = 'unstructureddatamodelingonsnowflakeday1lab-nov26';
SET onboarding = 'snowflakeonboardinginstructions-e4b81';
SET kickoff = 'kickoff-nov26';

CREATE OR REPLACE TABLE eval_expected (
    question_id VARCHAR, source_type VARCHAR, lesson_slug VARCHAR,
    page_number NUMBER, faq_id NUMBER, start_seconds FLOAT, end_seconds FLOAT
);
INSERT INTO eval_expected VALUES
 ('Q01', 'transcript', $lecture, NULL, NULL, 955, 1000),
 ('Q01', 'slide', $lecture, 13, NULL, NULL, NULL),
 ('Q02', 'transcript', $lecture, NULL, NULL, 535, 575),
 ('Q02', 'slide', $lecture, 8, NULL, NULL, NULL),
 ('Q03', 'transcript', $lecture, NULL, NULL, 1700, 1770),
 ('Q03', 'slide', $lecture, 24, NULL, NULL, NULL),
 ('Q04', 'transcript', $lecture, NULL, NULL, 2180, 2210),
 ('Q04', 'slide', $lecture, 32, NULL, NULL, NULL),
 ('Q05', 'transcript', $lecture, NULL, NULL, 1060, 1115),
 ('Q05', 'slide', $lecture, 15, NULL, NULL, NULL),
 ('Q06', 'transcript', $lecture, NULL, NULL, 1227, 1530),
 ('Q06', 'slide', $lecture, 17, NULL, NULL, NULL),
 ('Q06', 'slide', $lecture, 19, NULL, NULL, NULL),
 ('Q06', 'slide', $lecture, 20, NULL, NULL, NULL),
 ('Q07', 'faq', NULL, NULL, 8, NULL, NULL),
 ('Q07', 'slide', $kickoff, 9, NULL, NULL, NULL),
 ('Q08', 'faq', NULL, NULL, 9, NULL, NULL),
 ('Q08', 'slide', $kickoff, 14, NULL, NULL, NULL),
 ('Q09', 'transcript', $lab, NULL, NULL, 20, 70),
 ('Q09', 'transcript', $onboarding, NULL, NULL, 125, 160),
 ('Q10', 'transcript', $onboarding, NULL, NULL, 70, 100),
 ('Q11', 'slide', $kickoff, 10, NULL, NULL, NULL),
 ('Q12', 'slide', $kickoff, 7, NULL, NULL, NULL),
 ('Q13', 'transcript', $lab, NULL, NULL, 1655, 1680),
 ('Q14', 'slide', $lecture, 19, NULL, NULL, NULL),
 ('Q15', 'slide', $lecture, 3, NULL, NULL, NULL);

-- Every expected source must exist in your corpus. Expect zero rows; a row
-- here means a lesson was not ingested or a deck changed.
SELECT e.*
FROM eval_expected e
WHERE NOT EXISTS (
    SELECT 1 FROM search_corpus c
    WHERE c.source_type = e.source_type
      AND (   (e.source_type = 'faq' AND c.faq_id = e.faq_id)
           OR (e.source_type = 'slide' AND c.lesson_slug = e.lesson_slug
               AND c.page_number = e.page_number)
           OR (e.source_type = 'transcript' AND c.lesson_slug = e.lesson_slug
               AND c.start_seconds <= e.end_seconds AND c.end_seconds >= e.start_seconds)));

CREATE OR REPLACE VIEW eval_relevant_sources AS
SELECT DISTINCT e.question_id, c.source_id
FROM eval_expected e
JOIN search_corpus c
  ON c.source_type = e.source_type
 AND (   (e.source_type = 'faq' AND c.faq_id = e.faq_id)
      OR (e.source_type = 'slide' AND c.lesson_slug = e.lesson_slug
          AND c.page_number = e.page_number)
      OR (e.source_type = 'transcript' AND c.lesson_slug = e.lesson_slug
          AND c.start_seconds <= e.end_seconds AND c.end_seconds >= e.start_seconds));

------------------------------------------------------------------------------
-- 9c. Retrieve the top 10 for each question with both text methods.
------------------------------------------------------------------------------
CREATE OR REPLACE TABLE eval_query_embeddings AS
SELECT question_id,
       AI_EMBED('snowflake-arctic-embed-l-v2.0', 'query: ' || question) AS embedding
FROM eval_questions
WHERE answerable;

DELETE FROM retrieval_results WHERE method = 'VECTOR';
INSERT INTO retrieval_results (method, question_id, result_rank, source_id)
SELECT 'VECTOR', q.question_id,
       ROW_NUMBER() OVER (PARTITION BY q.question_id
                          ORDER BY VECTOR_COSINE_SIMILARITY(e.embedding, q.embedding) DESC),
       e.source_id
FROM eval_query_embeddings q
CROSS JOIN text_embeddings e
QUALIFY ROW_NUMBER() OVER (PARTITION BY q.question_id
                           ORDER BY VECTOR_COSINE_SIMILARITY(e.embedding, q.embedding) DESC) <= 10;

CALL run_search_eval(10);

------------------------------------------------------------------------------
-- 9d. Score. hit@k: the share of questions with a correct source in the top k.
-- MRR: the average of 1 / rank of the first correct source (0 if none in 10).
-- IMAGE (step 11) returns only slides, so it is scored only on questions
-- that have an expected slide.
------------------------------------------------------------------------------
CREATE OR REPLACE VIEW retrieval_question_scores AS
WITH slide_questions AS (
    SELECT DISTINCT question_id FROM eval_expected WHERE source_type = 'slide'
),
method_questions AS (
    SELECT m.method, q.question_id, q.question
    FROM (SELECT DISTINCT method FROM retrieval_results) m
    JOIN eval_questions q ON q.answerable
    LEFT JOIN slide_questions s ON s.question_id = q.question_id
    WHERE m.method <> 'IMAGE' OR s.question_id IS NOT NULL
)
SELECT mq.method, mq.question_id, mq.question,
       MIN(IFF(rel.source_id IS NOT NULL, r.result_rank, NULL)) AS first_relevant_rank
FROM method_questions mq
LEFT JOIN retrieval_results r
  ON r.method = mq.method AND r.question_id = mq.question_id
LEFT JOIN eval_relevant_sources rel
  ON rel.question_id = r.question_id AND rel.source_id = r.source_id
GROUP BY mq.method, mq.question_id, mq.question;

CREATE OR REPLACE VIEW retrieval_scores AS
SELECT method,
       COUNT(*) AS questions,
       ROUND(COUNT_IF(first_relevant_rank = 1) / COUNT(*), 3) AS hit_at_1,
       ROUND(COUNT_IF(first_relevant_rank <= 5) / COUNT(*), 3) AS hit_at_5,
       ROUND(AVG(COALESCE(1 / first_relevant_rank, 0)), 3) AS mrr_at_10
FROM retrieval_question_scores
GROUP BY method;

SELECT * FROM retrieval_scores ORDER BY method;

-- Where do the methods disagree? Start the discussion here.
SELECT question_id, question,
       MAX(IFF(method = 'VECTOR', first_relevant_rank, NULL)) AS vector_rank,
       MAX(IFF(method = 'CORTEX_SEARCH', first_relevant_rank, NULL)) AS search_rank,
       MAX(IFF(method = 'IMAGE', first_relevant_rank, NULL)) AS image_rank
FROM retrieval_question_scores
GROUP BY question_id, question
ORDER BY question_id;

-- What did a method return instead? Change the question and method.
SELECT r.result_rank, c.source_type, c.citation,
       rel.source_id IS NOT NULL AS relevant
FROM retrieval_results r
JOIN search_corpus c ON c.source_id = r.source_id
LEFT JOIN eval_relevant_sources rel
  ON rel.question_id = r.question_id AND rel.source_id = r.source_id
WHERE r.method = 'CORTEX_SEARCH' AND r.question_id = 'Q14'
ORDER BY r.result_rank;
