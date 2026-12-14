-- Ethora.com platform, copyright: Dappros Ltd (c) 2026, all rights reserved
--
-- ai-service Postgres schema baseline + forward-compatible migrations.
--
-- Applied by deploy/scripts/setup-ai-postgres.sh after the managed Postgres
-- container becomes ready. Idempotent end-to-end (CREATE ... IF NOT EXISTS,
-- ADD COLUMN IF NOT EXISTS) so re-runs on existing installs are no-ops and
-- pre-existing tables aren't disturbed.
--
-- This file is the source of truth for what columns the `documents` table
-- needs. If you add a column to services/ai/ai-service/src/dbpg/schema.ts,
-- add a matching `ADD COLUMN IF NOT EXISTS` here in the same PR. Existing
-- prod hosts pick it up on the next update.sh run; fresh installs pick it
-- up at first install. There's no separate "migrations" directory — drift
-- between code and DB is the bug class we're trying to avoid.

-- pgvector extension. The container image (pgvector/pgvector:pg16) ships
-- with the extension's files but `CREATE EXTENSION` still has to run
-- per-database before queries can use it. Safe to re-run.
CREATE EXTENSION IF NOT EXISTS vector;

-- documents: RAG corpus (chunked website / doc content + their embeddings).
CREATE TABLE IF NOT EXISTS documents (
    id          serial PRIMARY KEY,
    "appId"     text NOT NULL,
    -- Phase 1: per-Agent RAG namespace. Backfill columns rather than
    -- failing the deploy if they're missing (which is what happens on
    -- prod installs that were provisioned before the Phase 1 schema
    -- change). New rows always carry agentId; legacy rows keep it NULL
    -- and are still queryable via the appId fallback in [openai.ts].
    "agentId"   text,
    url         text,
    origin_url  text,
    content     text NOT NULL,
    embedding   vector(256),
    created_at  timestamp NOT NULL DEFAULT now(),
    updated_at  timestamp NOT NULL DEFAULT now()
);

-- Forward-compatible columns. Each one is wrapped in its own IF NOT EXISTS
-- so a partial migration history doesn't break the deploy. Order doesn't
-- matter; group by feature for clarity.
ALTER TABLE documents ADD COLUMN IF NOT EXISTS "agentId" text;
-- 2612 knowledge search: 1536-dimension vectors (halfvec, 16-bit floats), the model that made them, and
-- each chunk's context line. The ai-service adds them too at start and
-- re-embeds older rows in the background (src/pgMigrate.ts, src/reindex.ts).
ALTER TABLE documents ADD COLUMN IF NOT EXISTS embedding_1536 halfvec(1536);
ALTER TABLE documents ADD COLUMN IF NOT EXISTS embedding_model text;
ALTER TABLE documents ADD COLUMN IF NOT EXISTS context text;

-- Indexes. HNSW for vector similarity (the hot path in retrieval) + a btree
-- on agentId for the per-Agent partition lookup.
CREATE INDEX IF NOT EXISTS embedding_index
    ON documents USING hnsw (embedding vector_cosine_ops);

CREATE INDEX IF NOT EXISTS documents_agent_id_idx
    ON documents ("agentId");

CREATE INDEX IF NOT EXISTS documents_embedding_1536_idx
    ON documents USING hnsw (embedding_1536 halfvec_cosine_ops);

CREATE INDEX IF NOT EXISTS documents_embedding_model_idx
    ON documents (embedding_model);

-- Keyword search (ragSearch.ts) runs on exactly this expression.
CREATE INDEX IF NOT EXISTS documents_fts_idx
    ON documents USING gin (to_tsvector('simple', coalesce(context, '') || ' ' || content));

-- 2612 agent quality (ai-service src/qualitySchema.ts, also created at start):
-- questions the knowledge did not answer, grouped by meaning, and answer
-- checks (owner-written test questions) with their graded runs.
CREATE TABLE IF NOT EXISTS knowledge_gaps (
    id serial PRIMARY KEY,
    app_id text NOT NULL,
    agent_id text,
    question text NOT NULL,
    examples jsonb NOT NULL DEFAULT '[]'::jsonb,
    asked integer NOT NULL DEFAULT 1,
    coverage text NOT NULL DEFAULT 'no',
    status text NOT NULL DEFAULT 'open',
    first_at timestamptz NOT NULL DEFAULT now(),
    last_at timestamptz NOT NULL DEFAULT now(),
    status_at timestamptz,
    embedding halfvec(1536),
    embedding_model text
);
CREATE INDEX IF NOT EXISTS knowledge_gaps_owner_idx ON knowledge_gaps (app_id, agent_id, last_at DESC);
-- The community topic a gap was asked in or answered by, and who resolved it.
ALTER TABLE knowledge_gaps ADD COLUMN IF NOT EXISTS community_url text;
ALTER TABLE knowledge_gaps ADD COLUMN IF NOT EXISTS resolved_by text;

CREATE TABLE IF NOT EXISTS answer_checks (
    agent_id text PRIMARY KEY,
    app_id text NOT NULL,
    questions jsonb NOT NULL DEFAULT '[]'::jsonb,
    nightly boolean NOT NULL DEFAULT true,
    run_requested_at timestamptz,
    last_run_at timestamptz,
    nightly_checked_at timestamptz,
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS answer_check_runs (
    id serial PRIMARY KEY,
    agent_id text NOT NULL,
    app_id text NOT NULL,
    trigger text NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    total integer NOT NULL DEFAULT 0,
    passed integer NOT NULL DEFAULT 0,
    partial integer NOT NULL DEFAULT 0,
    results jsonb NOT NULL DEFAULT '[]'::jsonb,
    model text
);
CREATE INDEX IF NOT EXISTS answer_check_runs_agent_idx ON answer_check_runs (agent_id, started_at DESC);
