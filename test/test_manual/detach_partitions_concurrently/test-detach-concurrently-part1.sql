-- ########## DETACH PARTITIONS CONCURRENTLY TESTS ##########
-- Tests the bin/common/detach_partitions_concurrently.py script. A concurrent detach cannot be run inside a transaction block,
--  so the script has to be run manually in between the parts of this test as shown by the instructions at the end of each part.
-- The script must be installed (make install) and be able to connect to the database the test is run in.
--  Adjust the connection string given in the instructions if needed.
-- Tests: time, id, epoch and text (time encoder/decoder) based partition sets without a default partition, dropping child tables,
--  keeping child tables as standalone tables, moving a child table to a retention schema while dropping its indexes
--  and removing it from a publication, dropping the CHECK constraint that a concurrent detach adds to kept child tables,
--  run without any eligible child tables

\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

SELECT set_config('search_path','partman, public',false);

SELECT plan(37);
CREATE SCHEMA partman_test;
CREATE SCHEMA partman_retention_test;

CREATE TABLE partman_test.time_taptest_table (
    col1 int
    , col2 text
    , col3 timestamptz NOT NULL DEFAULT now())
PARTITION BY RANGE (col3);
CREATE INDEX ON partman_test.time_taptest_table (col1);

SELECT create_partition('partman_test.time_taptest_table', 'col3', '1 day', p_premake := 2, p_default_table := false
    , p_start_partition := to_char(date_trunc('day', CURRENT_TIMESTAMP) - '8 days'::interval, 'YYYY-MM-DD HH24:MI:SS'));

INSERT INTO partman_test.time_taptest_table (col1, col3)
SELECT g, CURRENT_TIMESTAMP - (d || ' days')::interval FROM generate_series(-2, 8) d, generate_series(1, 10) g;

SELECT is_partitioned('partman_test', 'time_taptest_table', 'Check that time_taptest_table is natively partitioned');
SELECT hasnt_table('partman_test', 'time_taptest_table_default', 'Check that time_taptest_table_default does not exist');
SELECT has_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')||' exists ('||(-d)||' days)')
FROM generate_series(8, -2, -1) d;
SELECT hasnt_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '9 days'::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '9 days'::interval, 'YYYYMMDD')||' does not exist (-9 days)');
SELECT hasnt_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 days'::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 days'::interval, 'YYYYMMDD')||' does not exist (+3 days)');
SELECT results_eq('SELECT count(*)::int FROM partman_test.time_taptest_table', ARRAY[110], 'Check count from time_taptest_table');

CREATE TABLE partman_test.id_taptest_table (
    col1 bigint NOT NULL
    , col2 text)
PARTITION BY RANGE (col1);

SELECT create_partition('partman_test.id_taptest_table', 'col1', '10', p_premake := 7, p_default_table := false);

INSERT INTO partman_test.id_taptest_table (col1) SELECT generate_series(1, 55);

SELECT is_partitioned('partman_test', 'id_taptest_table', 'Check that id_taptest_table is natively partitioned');
SELECT hasnt_table('partman_test', 'id_taptest_table_default', 'Check that id_taptest_table_default does not exist');
SELECT has_table('partman_test', 'id_taptest_table_p'||i, 'Check id_taptest_table_p'||i||' exists') FROM generate_series(0, 70, 10) i;
SELECT hasnt_table('partman_test', 'id_taptest_table_p80', 'Check id_taptest_table_p80 does not exist');
SELECT results_eq('SELECT count(*)::int FROM partman_test.id_taptest_table', ARRAY[55], 'Check count from id_taptest_table');

CREATE TABLE partman_test.epoch_taptest_table (
    col1 int
    , col2 text
    , col3 bigint NOT NULL)
PARTITION BY RANGE (col3);

SELECT create_partition('partman_test.epoch_taptest_table', 'col3', '1 day', p_epoch := 'seconds', p_premake := 2, p_default_table := false
    , p_start_partition := to_char(date_trunc('day', CURRENT_TIMESTAMP) - '8 days'::interval, 'YYYY-MM-DD HH24:MI:SS'));

INSERT INTO partman_test.epoch_taptest_table (col1, col3)
SELECT g, extract('epoch' FROM CURRENT_TIMESTAMP - (d || ' days')::interval)::bigint FROM generate_series(-2, 8) d, generate_series(1, 10) g;

SELECT is_partitioned('partman_test', 'epoch_taptest_table', 'Check that epoch_taptest_table is natively partitioned');
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.epoch_taptest_table'')', ARRAY[11], 'Check that epoch_taptest_table has 11 child tables');
SELECT results_eq('SELECT count(*)::int FROM partman_test.epoch_taptest_table', ARRAY[110], 'Check count from epoch_taptest_table');
-- pg_partman adds a CHECK constraint to each child table of an epoch based set. It must be kept on child tables that are kept.
SELECT results_eq('SELECT count(*)::int FROM pg_catalog.pg_constraint con JOIN pg_catalog.pg_inherits i ON i.inhrelid = con.conrelid WHERE i.inhparent = ''partman_test.epoch_taptest_table''::regclass AND con.contype = ''c'' AND con.conname LIKE ''%\_partition\_check'''
    , ARRAY[11], 'Check that each child table of epoch_taptest_table has the partition_check constraint created by pg_partman');

CREATE FUNCTION partman_test.encode_timestamp(
    p_timestamp TIMESTAMPTZ,
    OUT encoded TEXT
)
    RETURNS TEXT
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    SELECT concat('INV', to_char(p_timestamp, 'YYYYMMDD')) INTO encoded;
END
$$;

CREATE FUNCTION partman_test.decode_timestamp(
    p_str TEXT,
    OUT ts TIMESTAMPTZ
)
    RETURNS TIMESTAMPTZ
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    SELECT substr(p_str, 4) INTO ts;
END
$$;

CREATE TABLE partman_test.text_taptest_table (
    col1 int
    , col2 text
    , col3 text NOT NULL)
PARTITION BY RANGE (col3);
CREATE INDEX ON partman_test.text_taptest_table (col1);

SELECT create_partition('partman_test.text_taptest_table', 'col3', '1 day', p_premake := 2, p_default_table := false
    , p_start_partition := to_char(date_trunc('day', CURRENT_TIMESTAMP) - '8 days'::interval, 'YYYY-MM-DD HH24:MI:SS')
    , p_time_encoder := 'partman_test.encode_timestamp', p_time_decoder := 'partman_test.decode_timestamp');

INSERT INTO partman_test.text_taptest_table (col1, col3)
SELECT g, partman_test.encode_timestamp(CURRENT_TIMESTAMP - (d || ' days')::interval) FROM generate_series(-2, 8) d, generate_series(1, 10) g;

SELECT is_partitioned('partman_test', 'text_taptest_table', 'Check that text_taptest_table is natively partitioned');
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.text_taptest_table'')', ARRAY[11], 'Check that text_taptest_table has 11 child tables');
SELECT results_eq('SELECT count(*)::int FROM partman_test.text_taptest_table', ARRAY[110], 'Check count from text_taptest_table');

-- The child table that will be moved to the retention schema in part2 is added to a publication to check that it gets removed from it
SELECT format('CREATE PUBLICATION partman_test_publication FOR TABLE partman_test.%I'
    , 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD')) \gexec

SELECT results_eq('SELECT count(*)::int FROM pg_catalog.pg_publication_rel pr JOIN pg_catalog.pg_publication p ON p.oid = pr.prpubid WHERE p.pubname = ''partman_test_publication'''
    , ARRAY[1], 'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD')||' is a member of partman_test_publication');

SELECT is_empty('SELECT parent_table FROM part_config WHERE parent_table IN (''partman_test.time_taptest_table'', ''partman_test.id_taptest_table'', ''partman_test.epoch_taptest_table'', ''partman_test.text_taptest_table'') AND retention IS NOT NULL'
    , 'Check that no retention is set in part_config, the script refuses to run otherwise');

SELECT diag('!!! In separate terminal, please run the following (adjusting connection string if needed): '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.time_taptest_table -r ''3 days'' --keep_table false', current_database()));
SELECT diag('!!! And then: '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.id_taptest_table -r 20 --keep_table false', current_database()));
SELECT diag('!!! And then: '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.epoch_taptest_table -r ''3 days'' --keep_table true', current_database()));
SELECT diag('!!! And then: '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.text_taptest_table -r ''3 days'' --keep_table true --keep_index false', current_database()));
SELECT diag('!!! After that, run part2 of this script to check result !!!');

SELECT * FROM finish();
