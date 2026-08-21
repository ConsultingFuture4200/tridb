-- ============================================================================
-- dense_id_test.sql -- server-side dense-id allocation (issue #36)
-- ============================================================================
--
-- Prerequisite: the helper is applied in this database first:
--   psql -f src/graph_store_ext/tridb_dense_id.sql
-- Run like the other engine suites (psql -v ON_ERROR_STOP=1):
--   bash scripts/graph_test.sh <image> test/dense_id_test.sql
--
-- Every assertion is a DO block that RAISE EXCEPTION on failure (engine
-- suite convention). Covers: sequence-backed allocation, trigger-assigned
-- dense vids, the ext_id == vid enforcement, and rejection of violations at
-- write time (INSERT and UPDATE).

-- Prerequisite guard: the helper must be installed in this database.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'tridb' AND c.relname = 'vid_seq' AND c.relkind = 'S'
    ) THEN
        RAISE EXCEPTION 'prerequisite missing: apply the helper first (psql -f src/graph_store_ext/tridb_dense_id.sql)';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'tridb' AND p.proname = 'enforce_dense_id'
    ) THEN
        RAISE EXCEPTION 'prerequisite missing: tridb.enforce_dense_id() not found (psql -f src/graph_store_ext/tridb_dense_id.sql)';
    END IF;
END;
$$;

-- Scratch table with the dense-id columns; the helper's two triggers are
-- attached in name order (assign before enforce), as in the deployment.
DROP TABLE IF EXISTS public.dense_id_test;
CREATE TABLE public.dense_id_test (
    vid    bigint PRIMARY KEY,
    ext_id bigint,
    name   text
);
CREATE TRIGGER trg_dense_id_assign
    BEFORE INSERT ON public.dense_id_test
    FOR EACH ROW EXECUTE FUNCTION tridb.assign_vid();
CREATE TRIGGER trg_dense_id_enforce
    BEFORE INSERT OR UPDATE ON public.dense_id_test
    FOR EACH ROW EXECUTE FUNCTION tridb.enforce_dense_id();

-- 1. Allocation is sequence-backed: strictly increasing, distinct ids.
DO $$
DECLARE
    a bigint;
    b bigint;
    c bigint;
BEGIN
    a := tridb.next_vid();
    b := tridb.next_vid();
    c := tridb.next_vid();
    IF NOT (b > a AND c > b) THEN
        RAISE EXCEPTION 'assertion failed: tridb.next_vid() must hand out strictly increasing ids (got %, %, %)', a, b, c;
    END IF;
END;
$$;

-- 2. The assign trigger fills vid when the writer omits it, and the
-- allocated ids stay dense (contiguous, no gaps).
INSERT INTO public.dense_id_test (name) VALUES ('a'), ('b'), ('c');
DO $$
DECLARE
    n_null bigint;
    n_rows bigint;
    span   bigint;
BEGIN
    SELECT count(*) INTO n_null FROM public.dense_id_test WHERE vid IS NULL;
    IF n_null <> 0 THEN
        RAISE EXCEPTION 'assertion failed: assign trigger must fill vid (% rows still NULL)', n_null;
    END IF;
    SELECT count(*), max(vid) - min(vid) INTO n_rows, span FROM public.dense_id_test;
    IF n_rows <> 3 THEN
        RAISE EXCEPTION 'assertion failed: expected 3 rows, got %', n_rows;
    END IF;
    IF span <> n_rows - 1 THEN
        RAISE EXCEPTION 'assertion failed: allocated vids must be dense/contiguous (span %, rows %)', span, n_rows;
    END IF;
END;
$$;

-- 3. The enforce trigger copies vid -> ext_id on every row.
DO $$
DECLARE
    n_bad bigint;
BEGIN
    SELECT count(*) INTO n_bad FROM public.dense_id_test WHERE ext_id IS DISTINCT FROM vid;
    IF n_bad <> 0 THEN
        RAISE EXCEPTION 'assertion failed: ext_id must equal vid on every row (% offenders)', n_bad;
    END IF;
END;
$$;

-- 4a. INSERT with ext_id <> vid is rejected at write time; nothing lands.
DO $$
DECLARE
    caught boolean := false;
BEGIN
    BEGIN
        INSERT INTO public.dense_id_test (vid, ext_id, name) VALUES (42, 43, 'bad');
    EXCEPTION WHEN SQLSTATE 'P0001' THEN
        caught := true;
        IF SQLERRM NOT LIKE 'tridb dense-id: ext_id%' THEN
            RAISE EXCEPTION 'assertion failed: unexpected rejection message: %', SQLERRM;
        END IF;
    END;
    IF NOT caught THEN
        RAISE EXCEPTION 'assertion failed: INSERT with ext_id <> vid was NOT rejected';
    END IF;
    IF EXISTS (SELECT 1 FROM public.dense_id_test WHERE vid = 42) THEN
        RAISE EXCEPTION 'assertion failed: rejected row must not have been written';
    END IF;
END;
$$;

-- 4b. An UPDATE that would break ext_id == vid is rejected the same way.
DO $$
DECLARE
    caught boolean := false;
BEGIN
    BEGIN
        UPDATE public.dense_id_test SET ext_id = ext_id + 1000 WHERE name = 'a';
    EXCEPTION WHEN SQLSTATE 'P0001' THEN
        caught := true;
        IF SQLERRM NOT LIKE 'tridb dense-id: ext_id%' THEN
            RAISE EXCEPTION 'assertion failed: unexpected rejection message: %', SQLERRM;
        END IF;
    END;
    IF NOT caught THEN
        RAISE EXCEPTION 'assertion failed: UPDATE breaking ext_id == vid was NOT rejected';
    END IF;
    IF EXISTS (SELECT 1 FROM public.dense_id_test WHERE name = 'a' AND ext_id <> vid) THEN
        RAISE EXCEPTION 'assertion failed: rejected update must not have been applied';
    END IF;
END;
$$;

-- 5. A lockstep vid/ext_id update passes and keeps the invariant.
UPDATE public.dense_id_test SET vid = 90, ext_id = 90 WHERE name = 'a';
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.dense_id_test WHERE name = 'a' AND vid = 90 AND ext_id = 90) THEN
        RAISE EXCEPTION 'assertion failed: lockstep vid/ext_id update must pass';
    END IF;
END;
$$;

DROP TABLE public.dense_id_test;
\echo 'dense_id_test: ALL TESTS PASSED'
