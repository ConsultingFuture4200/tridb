-- ============================================================================
-- tridb_dense_id.sql -- server-side dense-id allocation (issue #36)
-- ============================================================================
--
-- Why
-- ---
-- In the Discord community-memory deployment
-- (docs/case_study_discord_community_memory.md, sections 2/5), entity ids are
-- DENSE (1..N) and the invariant ext_id == vid (the external/graph id equals
-- the vector id) was enforced by APPLICATION CONVENTION: the single writer
-- computed max(id)+1 before each insert.
--
-- That is safe only while the topology guarantees a single writer. Every
-- additional writing tool (a backfill script, a second MCP session) is a
-- footgun: two writers that read max(id)+1 before either inserts allocate the
-- SAME id, and nothing engine-side stops it. The plan-100 advisory lock
-- serializes structural graph writes, but it does not make interleaved
-- max(id)+1 reads safe.
--
-- This helper closes that gap at write time, in the server:
--
--   tridb.vid_seq            the id space is a SEQUENCE, not a max() read;
--                            nextval() is atomic across all backends, so two
--                            writers can never be handed the same id.
--   tridb.next_vid()         allocation helper for writers that assign ids
--                            outside a trigger (backfills, MCP tools):
--                            SELECT tridb.next_vid() replaces
--                            SELECT max(id)+1 FROM <t>.
--   tridb.assign_vid()       BEFORE INSERT trigger: fills NEW.vid from the
--                            sequence when the writer left it NULL.
--   tridb.enforce_dense_id() BEFORE INSERT OR UPDATE trigger: raises if a
--                            writer supplies ext_id <> vid, otherwise copies
--                            vid -> ext_id, so the invariant is enforced by
--                            the engine, not by convention.
--
-- Wiring (table names are deployment-specific; the Discord deployment points
-- both triggers at the entity table, which must have columns vid bigint and
-- ext_id bigint):
--
--   CREATE TRIGGER trg_assign_vid
--       BEFORE INSERT ON <entity_table>
--       FOR EACH ROW EXECUTE FUNCTION tridb.assign_vid();
--   CREATE TRIGGER trg_enforce_dense_id
--       BEFORE INSERT OR UPDATE ON <entity_table>
--       FOR EACH ROW EXECUTE FUNCTION tridb.enforce_dense_id();
--
-- Adopting an existing table: seed the sequence above the current max so the
-- next allocation stays dense, then backfill the missing ext_id values:
--
--   SELECT setval('tridb.vid_seq', COALESCE(max(vid), 0) + 1)
--       FROM <entity_table>;
--   UPDATE <entity_table> SET ext_id = vid WHERE ext_id IS NULL;
--
-- Idempotent (IF NOT EXISTS / OR REPLACE throughout): safe to re-run and to
-- \i from the extension packaging (graph_store_am--*.sql) or ad hoc. The
-- sequence makes ALLOCATION collision-free; DENSITY (no gaps) additionally
-- assumes append-mostly writes, like the Discord workload.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS tridb;

-- The id space. Only nextval()/setval() may advance it.
CREATE SEQUENCE IF NOT EXISTS tridb.vid_seq;

-- Atomic allocation for writers that assign ids outside a trigger
-- (backfills, MCP tools). Replaces the unsafe SELECT max(id)+1 read.
CREATE OR REPLACE FUNCTION tridb.next_vid() RETURNS bigint
LANGUAGE sql VOLATILE AS $$
    SELECT nextval('tridb.vid_seq');
$$;

-- BEFORE INSERT: fill NEW.vid from the sequence when the writer left it
-- NULL. A writer-supplied vid is kept (backfills may allocate explicitly
-- with tridb.next_vid() and pass the id in).
CREATE OR REPLACE FUNCTION tridb.assign_vid() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.vid IS NULL THEN
        NEW.vid := nextval('tridb.vid_seq');
    END IF;
    RETURN NEW;
END;
$$;

-- BEFORE INSERT OR UPDATE: enforce ext_id == vid at write time. A writer
-- that tries to break the invariant gets a loud error instead of a silent
-- convention violation; otherwise vid is copied into ext_id.
CREATE OR REPLACE FUNCTION tridb.enforce_dense_id() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.vid IS NULL THEN
        RAISE EXCEPTION 'tridb dense-id: vid is required (allocate with tridb.next_vid() or the assign trigger)';
    END IF;
    IF NEW.ext_id IS NOT NULL AND NEW.ext_id <> NEW.vid THEN
        RAISE EXCEPTION 'tridb dense-id: ext_id (%) must equal vid (%)', NEW.ext_id, NEW.vid;
    END IF;
    NEW.ext_id := NEW.vid;
    RETURN NEW;
END;
$$;
