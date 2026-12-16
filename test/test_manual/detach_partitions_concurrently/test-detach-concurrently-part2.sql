\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

SELECT set_config('search_path','partman, public',false);

SELECT plan(31);

-- Time based set with 3 days retention: all child tables from 4 days ago and older are dropped
SELECT hasnt_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')||' does not exist ('||(-d)||' days)')
FROM generate_series(8, 4, -1) d;
SELECT hasnt_table('partman_retention_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '4 days'::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '4 days'::interval, 'YYYYMMDD')||' was dropped and not moved to the retention schema');
SELECT has_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')||' exists ('||(-d)||' days)')
FROM generate_series(3, -2, -1) d;
SELECT results_eq('SELECT count(*)::int FROM partman_test.time_taptest_table', ARRAY[60], 'Check count from time_taptest_table');

-- Id based set with retention 20 and a max value of 55: child tables p0, p10 and p20 are dropped
SELECT hasnt_table('partman_test', 'id_taptest_table_p'||i, 'Check id_taptest_table_p'||i||' does not exist') FROM generate_series(0, 20, 10) i;
SELECT results_eq('SELECT count(*)::int FROM partman_test.id_taptest_table', ARRAY[26], 'Check count from id_taptest_table');
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.id_taptest_table'')', ARRAY[5], 'Check that id_taptest_table has 5 child tables left');

-- Epoch based set with 3 days retention and keep_table: all child tables from 4 days ago and older are kept as standalone tables
SELECT results_eq('SELECT c.relname::text COLLATE "default" FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_test'' AND c.relname LIKE ''epoch\_taptest\_table\_p%'' AND c.relkind = ''r'' AND NOT c.relispartition ORDER BY 1'
    , 'SELECT ''epoch_taptest_table_p''||to_char(CURRENT_TIMESTAMP - (d || '' days'')::interval, ''YYYYMMDD'') FROM generate_series(8, 4, -1) d ORDER BY 1'
    , 'Check that the child tables of epoch_taptest_table from 8 to 4 days ago were kept as standalone tables');
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.epoch_taptest_table'')', ARRAY[6], 'Check that epoch_taptest_table has 6 child tables left');
SELECT results_eq('SELECT count(*)::int FROM partman_test.epoch_taptest_table', ARRAY[60], 'Check count from epoch_taptest_table');
SELECT results_eq((SELECT 'SELECT count(*)::int FROM (' || string_agg(format('SELECT 1 FROM partman_test.%I', 'epoch_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')), ' UNION ALL ') || ') t' FROM generate_series(8, 4, -1) d)
    , ARRAY[50], 'Check that the kept child tables of epoch_taptest_table still contain their data');
SELECT results_eq('SELECT con.conname::text COLLATE "default" FROM pg_catalog.pg_constraint con JOIN pg_catalog.pg_class c ON c.oid = con.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_test'' AND c.relname LIKE ''epoch\_taptest\_table\_p%'' AND NOT c.relispartition AND con.contype = ''c'' ORDER BY 1'
    , 'SELECT ''epoch_taptest_table_p''||to_char(CURRENT_TIMESTAMP - (d || '' days'')::interval, ''YYYYMMDD'')||''_partition_check'' FROM generate_series(8, 4, -1) d ORDER BY 1'
    , 'Check that the kept child tables of epoch_taptest_table only have the partition_check constraint created by pg_partman and not the one added by the concurrent detach');

-- Text based set with 3 days retention, keep_table and keep_index false: all child tables from 4 days ago and older are kept as standalone tables
SELECT results_eq('SELECT c.relname::text COLLATE "default" FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_test'' AND c.relname LIKE ''text\_taptest\_table\_p%'' AND c.relkind = ''r'' AND NOT c.relispartition ORDER BY 1'
    , 'SELECT ''text_taptest_table_p''||to_char(CURRENT_TIMESTAMP - (d || '' days'')::interval, ''YYYYMMDD'') FROM generate_series(8, 4, -1) d ORDER BY 1'
    , 'Check that the child tables of text_taptest_table from 8 to 4 days ago were kept as standalone tables');
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.text_taptest_table'')', ARRAY[6], 'Check that text_taptest_table has 6 child tables left');
SELECT results_eq('SELECT count(*)::int FROM partman_test.text_taptest_table', ARRAY[60], 'Check count from text_taptest_table');
SELECT results_eq((SELECT 'SELECT count(*)::int FROM (' || string_agg(format('SELECT 1 FROM partman_test.%I', 'text_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')), ' UNION ALL ') || ') t' FROM generate_series(8, 4, -1) d)
    , ARRAY[50], 'Check that the kept child tables of text_taptest_table still contain their data');
SELECT is_empty('SELECT con.conname FROM pg_catalog.pg_constraint con JOIN pg_catalog.pg_class c ON c.oid = con.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_test'' AND c.relname LIKE ''text\_taptest\_table\_p%'' AND NOT c.relispartition AND con.contype = ''c'''
    , 'Check that the kept child tables of text_taptest_table do not have the CHECK constraint added by the concurrent detach');
SELECT is_empty('SELECT indexname FROM pg_catalog.pg_indexes i JOIN pg_catalog.pg_class c ON c.relname = i.tablename JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace AND n.nspname = i.schemaname WHERE i.schemaname = ''partman_test'' AND i.tablename LIKE ''text\_taptest\_table\_p%'' AND NOT c.relispartition'
    , 'Check that the indexes of the kept child tables of text_taptest_table were dropped');

SELECT is_empty('SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhparent IN (''partman_test.time_taptest_table''::regclass, ''partman_test.id_taptest_table''::regclass, ''partman_test.epoch_taptest_table''::regclass, ''partman_test.text_taptest_table''::regclass) AND i.inhdetachpending'
    , 'Check that no child table is left in a pending detach state');
SELECT is_empty('SELECT parent_table FROM part_config WHERE parent_table IN (''partman_test.time_taptest_table'', ''partman_test.id_taptest_table'', ''partman_test.epoch_taptest_table'', ''partman_test.text_taptest_table'') AND retention IS NOT NULL'
    , 'Check that the script did not set a retention in part_config');

SELECT diag('!!! In separate terminal, please run the following (adjusting connection string if needed): '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.time_taptest_table -r ''2 days'' --retention_schema partman_retention_test --keep_index false --keep_publication false', current_database()));
SELECT diag('!!! And then the following, which should report that no child tables are eligible for retention: '
    || format('detach_partitions_concurrently.py -c "dbname=%s" -p partman_test.id_taptest_table -r 20 --keep_table false', current_database()));
SELECT diag('!!! After that, run part3 of this script to check result !!!');

SELECT * FROM finish();
