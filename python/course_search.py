"""Ask cited questions and evaluate retrieval with the course_search service.

SNOWFLAKE.CORTEX.SEARCH_PREVIEW accepts only constant arguments. These
procedures therefore build one escaped literal per query, which lets a table
of evaluation questions drive Cortex Search. Production apps would use the
Cortex Search Python or REST API instead.
"""
import json
import re

SERVICE_NAME = "course_search"
RESULT_COLUMNS = ["source_id", "source_type", "lesson_slug", "citation", "search_text"]
SOURCE_TYPES = {"transcript", "slide", "faq"}
MODEL_PATTERN = re.compile(r"^[a-z0-9][a-z0-9._-]{1,80}$")
NOT_FOUND = "I could not find that in the course materials."

PROMPT_TEMPLATE = """You answer questions from DataExpert.io boot camp students.
Use only the numbered sources below. Cite every claim with its source number, like [2].
If the sources do not answer the question, reply with exactly: {not_found}

Sources:
{context}

Question: {question}
Answer:"""


def sql_literal(value):
    """Quote text as a Snowflake single-quoted literal (backslashes are escapes)."""
    return "'" + value.replace("\\", "\\\\").replace("'", "''") + "'"


def search(session, query, limit=5, source_type=None):
    query = (query or "").strip()
    if not query or len(query) > 2000:
        raise ValueError("query must contain 1 to 2000 characters")
    limit = int(limit)
    if not 1 <= limit <= 50:
        raise ValueError("limit must be between 1 and 50")
    request = {"query": query, "columns": RESULT_COLUMNS, "limit": limit}
    if source_type:
        if source_type not in SOURCE_TYPES:
            raise ValueError(f"source_type must be one of {sorted(SOURCE_TYPES)}")
        request["filter"] = {"@eq": {"source_type": source_type}}
    statement = (f"SELECT SNOWFLAKE.CORTEX.SEARCH_PREVIEW('{SERVICE_NAME}', "
                 f"{sql_literal(json.dumps(request))})")
    raw = session.sql(statement).collect()[0][0]
    return json.loads(raw).get("results", [])


def completion_text(raw):
    """AI_COMPLETE returns a string; tolerate a JSON response with choices too."""
    if raw is None:
        return None
    text = raw if isinstance(raw, str) else json.dumps(raw)
    try:
        parsed = json.loads(text)
    except ValueError:
        return text.strip()
    if isinstance(parsed, dict) and parsed.get("choices"):
        choice = parsed["choices"][0]
        return (choice.get("messages") or choice.get("message") or "").strip()
    return parsed.strip() if isinstance(parsed, str) else text.strip()


def build_prompt(question, results):
    context = "\n\n".join(
        f"[{n}] {r.get('citation')}\n{r.get('search_text')}" for n, r in enumerate(results, 1)
    )
    return PROMPT_TEMPLATE.format(
        not_found=NOT_FOUND, context=context or "(no sources found)", question=question
    )


def ask_course(session, question, top_k=6, answer_model="claude-sonnet-4-5"):
    """Retrieve with Cortex Search, answer with AI_COMPLETE, and log the result."""
    if not MODEL_PATTERN.match(answer_model or ""):
        raise ValueError("answer_model must be a Snowflake model name such as claude-sonnet-4-5")
    top_k = int(top_k)
    if not 1 <= top_k <= 20:
        raise ValueError("top_k must be between 1 and 20")
    question = (question or "").strip()
    results = search(session, question, top_k)
    prompt = build_prompt(question, results)
    raw = session.sql(
        f"SELECT AI_COMPLETE({sql_literal(answer_model)}, ?, "
        "{'temperature': 0, 'max_tokens': 800})",
        params=[prompt],
    ).collect()[0][0]
    answer = completion_text(raw)
    sources = [
        {"n": n, "source_id": r.get("source_id"), "citation": r.get("citation")}
        for n, r in enumerate(results, 1)
    ]
    session.sql(
        """INSERT INTO ask_log (question, answer_model, answer, sources)
           SELECT ?, ?, ?, PARSE_JSON(?)""",
        params=[question, answer_model, answer, json.dumps(sources)],
    ).collect()
    return {"question": question, "answer": answer, "sources": sources}


def run_search_eval(session, top_k=10):
    """Store the top-k Cortex Search results for every answerable eval question."""
    top_k = int(top_k)
    questions = session.sql(
        "SELECT question_id, question FROM eval_questions WHERE answerable ORDER BY question_id"
    ).collect()
    rows = []
    for question_id, question in questions:
        for rank, result in enumerate(search(session, question, top_k), 1):
            rows.append(["CORTEX_SEARCH", question_id, rank, result.get("source_id")])
    session.sql("DELETE FROM retrieval_results WHERE method = 'CORTEX_SEARCH'").collect()
    if rows:
        session.create_dataframe(
            rows, schema=["METHOD", "QUESTION_ID", "RESULT_RANK", "SOURCE_ID"]
        ).write.mode("append").save_as_table("retrieval_results", column_order="name")
    return {"method": "CORTEX_SEARCH", "questions": len(questions), "rows": len(rows)}
