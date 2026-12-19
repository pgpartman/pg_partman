-- ########## GENERATE_CONCURRENT_INDEX_SQL TESTS ##########
-- CREATE INDEX CONCURRENTLY cannot run inside the test transaction, so the generated statements
--  are checked as text and then executed with the CONCURRENTLY keyword removed to prove the
--  statements, their order and the generated index names are valid and result in a fully attached index.

\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

BEGIN;
SELECT set_config('search_path','partman, public',false);

SELECT plan(21);

CREATE SCHEMA partman_test;

-- Single level time partition set
CREATE TABLE partman_test.flat_table (
    col1 int
    , col2 text
    , col3 timestamptz NOT NULL DEFAULT now())
    PARTITION BY RANGE (col3);
SELECT create_parent('partman_test.flat_table', 'col3', '1 day');

CREATE TEMP TABLE flat_sql AS
    SELECT row_number() OVER () AS step, stmt
    FROM generate_concurrent_index_sql('partman_test.flat_table', 'flat_col2_idx', 'col2, col1 DESC') AS stmt;

SELECT is(
    (SELECT stmt FROM flat_sql WHERE step = 1)
    , 'CREATE INDEX flat_col2_idx ON ONLY partman_test.flat_table USING btree (col2, col1 DESC)'
    , 'Flat set: first statement creates the invalid index on the parent only');
SELECT is(
    (SELECT count(*) FROM flat_sql WHERE stmt LIKE 'CREATE INDEX CONCURRENTLY %')::int
    , (SELECT count(*)::int FROM show_partitions('partman_test.flat_table', 'ASC', true))
    , 'Flat set: one concurrent index build per child, including default');
SELECT is(
    (SELECT count(*) FROM flat_sql WHERE stmt LIKE 'ALTER INDEX % ATTACH PARTITION %')::int
    , (SELECT count(*)::int FROM show_partitions('partman_test.flat_table', 'ASC', true))
    , 'Flat set: one attach per child, including default');
SELECT is(
    (SELECT max(step) FILTER (WHERE stmt LIKE 'CREATE INDEX%') FROM flat_sql)
    , (SELECT min(step) - 1 FROM flat_sql WHERE stmt LIKE 'ALTER INDEX%')
    , 'Flat set: all index creation statements come before the first attach');
SELECT is(
    (SELECT count(*) FROM generate_concurrent_index_sql('partman_test.flat_table', 'flat_uniq', 'col3, col1', p_unique => true) AS s WHERE s LIKE 'CREATE UNIQUE INDEX%')::int
    , (SELECT count(*)::int + 1 FROM show_partitions('partman_test.flat_table', 'ASC', true))
    , 'Flat set: p_unique adds UNIQUE to every CREATE INDEX statement');
SELECT ok(
    (SELECT stmt FROM flat_sql WHERE stmt LIKE 'CREATE INDEX CONCURRENTLY %' ORDER BY step LIMIT 1) LIKE '%USING btree (col2, col1 DESC)'
    , 'Flat set: child index definition matches the requested columns');
SELECT ok(
    (SELECT stmt FROM generate_concurrent_index_sql('partman_test.flat_table', 'flat_hash_idx', 'col2', p_index_method => 'hash') AS stmt LIMIT 1) LIKE '%USING hash (col2)'
    , 'Flat set: p_index_method is honored');

-- Execute generated statements non-concurrently and confirm the result
DO $$
DECLARE
    v_stmt text;
BEGIN
    FOR v_stmt IN SELECT stmt FROM flat_sql ORDER BY step LOOP
        EXECUTE replace(v_stmt, 'INDEX CONCURRENTLY', 'INDEX');
    END LOOP;
END
$$;

SELECT ok((SELECT indisvalid FROM pg_index WHERE indexrelid = 'partman_test.flat_col2_idx'::regclass)
    , 'Flat set: parent index is valid after all children are attached');
SELECT is((SELECT count(*)::int FROM pg_inherits WHERE inhparent = 'partman_test.flat_col2_idx'::regclass)
    , (SELECT count(*)::int FROM show_partitions('partman_test.flat_table', 'ASC', true))
    , 'Flat set: every child index is attached to the parent index');

-- Two level set: id parent with time subpartitions
CREATE TABLE partman_test.sub_table (
    col1 int NOT NULL
    , col2 text
    , col3 timestamptz NOT NULL DEFAULT now())
    PARTITION BY RANGE (col1);
SELECT create_parent('partman_test.sub_table', 'col1', '10', p_start_partition => '0');
SELECT create_sub_parent('partman_test.sub_table', p_control => 'col3', p_interval => '1 day', p_declarative_check => 'yes');

CREATE TEMP TABLE sub_sql AS
    SELECT row_number() OVER () AS step, stmt
    FROM generate_concurrent_index_sql('partman_test.sub_table', 'sub_col2_idx', 'col2, col3') AS stmt;

SELECT is(
    (SELECT count(*)::int FROM sub_sql WHERE stmt LIKE '%ON ONLY%')
    , (SELECT count(*)::int FROM pg_partition_tree('partman_test.sub_table'::regclass) WHERE NOT isleaf)
    , 'Sub set: ON ONLY index for the top parent and each intermediate partitioned table');
SELECT is(
    (SELECT count(*)::int FROM sub_sql WHERE stmt LIKE 'CREATE INDEX CONCURRENTLY %')
    , (SELECT count(*)::int FROM pg_partition_tree('partman_test.sub_table'::regclass) WHERE isleaf)
    , 'Sub set: concurrent builds only for leaf partitions');
SELECT is(
    (SELECT count(*)::int FROM sub_sql WHERE stmt LIKE 'ALTER INDEX % ATTACH PARTITION %')
    , (SELECT count(*)::int FROM pg_partition_tree('partman_test.sub_table'::regclass) WHERE level > 0)
    , 'Sub set: an attach for every partition below the top parent');
SELECT ok(
    (SELECT max(step) FROM sub_sql WHERE stmt LIKE 'ALTER INDEX % ATTACH PARTITION partman_test.sub_table_p%_sub_col2_idx')
    IS NOT NULL
    , 'Sub set: attach statements are generated for the intermediate tables');
SELECT ok(
    (SELECT step FROM sub_sql WHERE stmt LIKE 'ALTER INDEX partman_test.sub_col2_idx ATTACH PARTITION %' ORDER BY step LIMIT 1)
    > (SELECT step FROM sub_sql WHERE stmt LIKE 'ALTER INDEX partman_test.sub_table_p0_sub_col2_idx ATTACH PARTITION %' ORDER BY step LIMIT 1)
    , 'Sub set: leaf indexes are attached to an intermediate index before it is attached to the top parent');

DO $$
DECLARE
    v_stmt text;
BEGIN
    FOR v_stmt IN SELECT stmt FROM sub_sql ORDER BY step LOOP
        EXECUTE replace(v_stmt, 'INDEX CONCURRENTLY', 'INDEX');
    END LOOP;
END
$$;

SELECT ok((SELECT indisvalid FROM pg_index WHERE indexrelid = 'partman_test.sub_col2_idx'::regclass)
    , 'Sub set: top level index is valid');
SELECT ok((SELECT indisvalid FROM pg_index WHERE indexrelid = 'partman_test.sub_table_p0_sub_col2_idx'::regclass)
    , 'Sub set: intermediate index is valid');
SELECT is((SELECT count(*)::int FROM pg_inherits WHERE inhparent = 'partman_test.sub_col2_idx'::regclass)
    , (SELECT count(*)::int FROM show_partitions('partman_test.sub_table', 'ASC', true))
    , 'Sub set: every intermediate index is attached to the top level index');
SELECT is((SELECT count(*)::int FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
        WHERE c.relname LIKE '%col2_idx' AND NOT i.indisvalid AND c.relnamespace = 'partman_test'::regnamespace)
    , 0
    , 'Sub set: no invalid indexes are left behind');

-- Long names must be truncated to the identifier limit
CREATE TABLE partman_test.this_is_a_deliberately_long_table_name_for_testing_x (
    col1 int, col3 timestamptz NOT NULL DEFAULT now()) PARTITION BY RANGE (col3);
SELECT create_parent('partman_test.this_is_a_deliberately_long_table_name_for_testing_x', 'col3', '1 day');
SELECT ok(
    (SELECT bool_and(length(substring(stmt FROM 'INDEX (?:CONCURRENTLY )?("?[^ "]+"?) ON')) <= 63)
     FROM generate_concurrent_index_sql('partman_test.this_is_a_deliberately_long_table_name_for_testing_x', 'long_name_col1_idx', 'col1') AS stmt
     WHERE stmt LIKE 'CREATE%')
    , 'Long table names produce index names within the identifier limit');

-- Error handling
SELECT throws_ok(
    $$SELECT * FROM generate_concurrent_index_sql('partman_test.not_managed', 'idx', 'col1')$$
    , 'Given parent table not managed by pg_partman: partman_test.not_managed'
    , 'Unmanaged table raises an exception');
SELECT throws_ok(
    $$SELECT * FROM generate_concurrent_index_sql('partman_test.flat_table', NULL, 'col1')$$
    , 'p_index_name and p_index_columns are required'
    , 'NULL index name raises an exception');

SELECT * FROM finish();
ROLLBACK;
