"""Full-text search across sessions: titles, summaries, and what was said.

Two layers, both in Postgres:

* **Keyword** — `messages.search_tsv` (English stemming, GIN-indexed).
  The query uses web-search syntax (`"exact phrase"`, `or`, `-exclude`),
  and the last word also matches as a prefix so results track typing.
* **Fuzzy fallback** — `pg_trgm` on the raw text: literal substrings
  (code identifiers, paths) and near-miss spellings. A fuzzy-only hit
  always ranks below a keyword hit.

Only the user's and the agent's messages count — not operator chatter,
errors, or compaction markers. Sessions are ranked mostly by their best
message, plus title/summary matches, a small bonus for more matching
messages (capped by log so long sessions don't win by length), and a
small recency bonus. Each result carries a snippet of its best message
showing why it matched.
"""

from __future__ import annotations

import difflib
import re
import uuid

from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncSession

# Below this, a fuzzy match is mostly noise (and trigram indexes can't
# help with 1–2 character patterns).
MIN_FUZZY_CHARS = 3

_HL_START = "\x01"
_HL_STOP = "\x02"
_HEADLINE_OPTS = (
    f"StartSel={_HL_START}, StopSel={_HL_STOP}, "
    "MaxWords=28, MinWords=12, ShortWord=2, MaxFragments=1"
)
_SNIPPET_WORDS = 28

# Last token of the query, eligible for prefix matching: a plain word at
# the end of the input, not negated, not inside an open quote.
_LAST_WORD = re.compile(r"(?:^|\s)([^\W_]{2,})$")
_OPERATORS = re.compile(r'"|(?:^|\s)-\S|\sor\s', re.IGNORECASE)


def _tsquery_sql(query: str, params: dict) -> str:
    """SQL expression for the keyword query; fills `params`."""
    # Prefix-match the last word while typing — unless the query uses
    # search syntax, whose meaning splitting it off would change.
    m = None if _OPERATORS.search(query) else _LAST_WORD.search(query)
    if m:
        params["q_head"] = query[: m.start(1)]
        params["q_last"] = m.group(1)
        params["q_prefix"] = f"{m.group(1)}:*"
        return (
            "(websearch_to_tsquery('english', :q_head) && "
            "(websearch_to_tsquery('english', :q_last) || to_tsquery('simple', :q_prefix)))"
        )
    params["q_full"] = query
    return "websearch_to_tsquery('english', :q_full)"


def _like_pattern(query: str) -> str:
    escaped = query.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    return f"%{escaped}%"


async def search_sessions(
    db: AsyncSession,
    user_id: str,
    query: str,
    label_filter: str | None = None,
    project_filter: str | None = None,
    limit: int = 50,
    offset: int = 0,
) -> list[dict]:
    """Ranked matches: [{session_id, score, match}] best first, where
    `match` is the best message's snippet or None for title-only hits."""
    query = query.strip()
    if not query:
        return []
    params: dict = {
        "uid": user_id,
        "q": query,
        "like": _like_pattern(query),
        "limit": limit,
        "offset": offset,
    }
    tsq = _tsquery_sql(query, params)
    # Quotes, `-exclude` and `or` are explicit instructions the fuzzy
    # matcher can't honour, so leave it out when they're used.
    fuzzy = len(query) >= MIN_FUZZY_CHARS and not _OPERATORS.search(query)

    filters = ""
    if project_filter:
        filters += " AND s.project_id = :project"
        params["project"] = project_filter
    if label_filter:
        filters += (
            " AND EXISTS (SELECT 1 FROM session_labels sl JOIN labels l"
            " ON l.label_id = sl.label_id"
            " WHERE sl.session_id = s.session_id AND l.name = :label)"
        )
        params["label"] = label_filter

    if fuzzy:
        msg_match = (
            f"(m.search_tsv @@ {tsq} OR m.text_content ILIKE :like"
            " OR :q <% m.text_content)"
        )
        msg_score = f"""
            CASE WHEN m.search_tsv @@ {tsq} THEN 0.5 + ts_rank_cd(m.search_tsv, {tsq}, 32)
                     -- The query verbatim (a phrase, an identifier) beats
                     -- its words scattered through the message.
                     + CASE WHEN m.text_content ILIKE :like THEN 0.3 ELSE 0 END
                 WHEN m.text_content ILIKE :like THEN 0.4
                 ELSE 0.4 * word_similarity(:q, m.text_content) END"""
        title_score = f"""
            CASE WHEN ts_filter(s.search_tsv, '{{a}}') @@ {tsq} THEN 1.0 + ts_rank(s.search_tsv, {tsq}, 32)
                 WHEN s.search_tsv @@ {tsq} THEN 0.6 + ts_rank(s.search_tsv, {tsq}, 32)
                 WHEN coalesce(s.name, '') ILIKE :like THEN 0.6
                 WHEN EXISTS (SELECT 1 FROM session_labels sl JOIN labels l
                              ON l.label_id = sl.label_id
                              WHERE sl.session_id = s.session_id AND l.name ILIKE :like) THEN 0.5
                 WHEN coalesce(s.summary, '') ILIKE :like THEN 0.4
                 WHEN :q <% coalesce(s.name, '') THEN 0.4 * word_similarity(:q, s.name)
                 WHEN a.name ILIKE :like THEN 0.3
                 ELSE 0 END"""
    else:
        msg_match = f"m.search_tsv @@ {tsq}"
        msg_score = f"0.5 + ts_rank_cd(m.search_tsv, {tsq}, 32)"
        title_score = f"""
            CASE WHEN ts_filter(s.search_tsv, '{{a}}') @@ {tsq} THEN 1.0 + ts_rank(s.search_tsv, {tsq}, 32)
                 WHEN s.search_tsv @@ {tsq} THEN 0.6 + ts_rank(s.search_tsv, {tsq}, 32)
                 ELSE 0 END"""

    sql = f"""
    WITH hits AS (
        SELECT m.session_id, m.message_id, m.created_at, {msg_score} AS score
        FROM messages m
        JOIN sessions s ON s.session_id = m.session_id
        WHERE s.user_id = :uid AND s.deleted_at IS NULL
          AND m.role IN ('user', 'agent')  -- matches the partial indexes
          AND {msg_match}
          {filters}
    ),
    per_session AS (
        SELECT session_id, max(score) AS best, count(*) AS n,
               (array_agg(message_id ORDER BY score DESC, created_at DESC))[1] AS best_msg
        FROM hits GROUP BY session_id
    ),
    titles AS (
        SELECT s.session_id, s.last_active, {title_score} AS score
        FROM sessions s
        JOIN agents a ON a.agent_id = s.agent_id
        WHERE s.user_id = :uid AND s.deleted_at IS NULL {filters}
    )
    SELECT t.session_id, p.best_msg,
           t.score + coalesce(p.best, 0)
             + 0.1 * ln(1 + coalesce(p.n, 0))
             + 0.15 * exp(-extract(epoch FROM now() - t.last_active) / 86400.0 / 30.0)
             AS total
    FROM titles t
    LEFT JOIN per_session p ON p.session_id = t.session_id
    WHERE t.score > 0 OR p.best IS NOT NULL
    ORDER BY total DESC, t.last_active DESC
    LIMIT :limit OFFSET :offset
    """
    rows = (await db.execute(text(sql), params)).all()
    if not rows:
        return []

    snippets = await _snippets(db, [r.best_msg for r in rows if r.best_msg], query, tsq, params)
    return [
        {
            "session_id": r.session_id,
            "score": float(r.total),
            "match": snippets.get(r.best_msg) if r.best_msg else None,
        }
        for r in rows
    ]


async def _snippets(
    db: AsyncSession, message_ids: list[uuid.UUID], query: str, tsq: str, params: dict,
) -> dict[uuid.UUID, dict]:
    if not message_ids:
        return {}
    sql = f"""
    SELECT message_id, role, created_at, text_content,
           ts_headline('english', text_content, {tsq}, :hl_opts) AS headline
    FROM messages WHERE message_id = ANY(:ids)
    """
    rows = (await db.execute(text(sql), {**params, "ids": message_ids, "hl_opts": _HEADLINE_OPTS})).all()
    # More than one plain word (spaces, `snake_case`, paths) and no
    # search syntax.
    verbatim = not _OPERATORS.search(query) and not re.fullmatch(r"[^\W_]+", query)
    out: dict[uuid.UUID, dict] = {}
    for r in rows:
        if verbatim and query.lower() in r.text_content.lower():
            # A phrase or identifier that appears as typed: show it whole
            # rather than its words highlighted wherever they fall.
            segments = _fuzzy_segments(r.text_content, query)
        elif _HL_START in (r.headline or ""):
            segments = _headline_segments(r.headline, r.text_content)
        else:
            # Fuzzy-only hit: Postgres can't highlight it, so find the
            # closest stretch of text ourselves.
            segments = _fuzzy_segments(r.text_content, query)
        out[r.message_id] = {
            "message_id": str(r.message_id),
            "role": r.role,
            "created_at": r.created_at.isoformat(),
            "segments": segments,
        }
    return out


def _segments_from_marked(marked: str) -> list[dict]:
    segments: list[dict] = []
    for i, part in enumerate(re.split(f"[{_HL_START}{_HL_STOP}]", marked)):
        if part:
            segments.append({"text": part, "hit": i % 2 == 1})
    return segments


def _flatten(s: str) -> str:
    return " ".join(s.split())


def _headline_segments(headline: str, full: str) -> list[dict]:
    plain = headline.replace(_HL_START, "").replace(_HL_STOP, "").strip()
    flat_full = _flatten(full)
    flat_plain = _flatten(plain)
    marked = _flatten(headline)
    if flat_plain and not flat_full.startswith(flat_plain):
        marked = "… " + marked
    if flat_plain and not flat_full.endswith(flat_plain):
        marked = marked + " …"
    return _segments_from_marked(marked)


def _fuzzy_segments(content: str, query: str) -> list[dict]:
    q = query.lower()
    pos = content.lower().find(q)
    if pos >= 0:
        # Literal substring: highlight exactly the matched characters.
        end = pos + len(query)
        marked = f"{content[:pos]}{_HL_START}{content[pos:end]}{_HL_STOP}{content[end:]}"
        words = marked.split()
        first = next(i for i, w in enumerate(words) if _HL_START in w)
        last = next(i for i, w in enumerate(words) if _HL_STOP in w)
        return _window(words, first, last)

    # Near-miss spelling: highlight the words closest to any query term.
    words = content.split()
    if not words:
        return []
    terms = [t for t in re.findall(r"\w+", q) if len(t) >= 2]

    def closeness(word: str) -> float:
        w = re.sub(r"\W+", "", word.lower())
        if not w or not terms:
            return 0.0
        return max(difflib.SequenceMatcher(None, w, t).ratio() for t in terms)

    scores = [closeness(w) for w in words]
    best = max(range(len(words)), key=lambda i: scores[i])
    words = [f"{_HL_START}{w}{_HL_STOP}" if sc >= 0.75 else w for w, sc in zip(words, scores)]
    return _window(words, best, best)


def _window(words: list[str], first: int, last: int) -> list[dict]:
    """About `_SNIPPET_WORDS` words around words[first..last]."""
    start = max(0, first - _SNIPPET_WORDS // 3)
    end = min(len(words), max(last + 1, start + _SNIPPET_WORDS))
    marked = " ".join(words[start:end])
    if start > 0:
        marked = "… " + marked
    if end < len(words):
        marked += " …"
    return _segments_from_marked(marked)
