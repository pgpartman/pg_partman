\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

SELECT set_config('search_path','partman, public',false);

SELECT plan(15);

-- Time based set with 2 days retention and a retention schema: the child table from 3 days ago is moved
SELECT hasnt_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD')||' does not exist in partman_test (-3 days)');
SELECT has_table('partman_retention_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD')||' got moved to partman_retention_test');
SELECT results_eq('SELECT count(*)::int FROM partman_retention_test.'||quote_ident('time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - '3 days'::interval, 'YYYYMMDD'))
    , ARRAY[10], 'Check that the moved child table still contains its data');
SELECT is_empty('SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_retention_test'' AND c.relispartition'
    , 'Check that the moved child table is no longer a partition');
SELECT is_empty('SELECT indexname FROM pg_catalog.pg_indexes WHERE schemaname = ''partman_retention_test'''
    , 'Check that the indexes of the moved child table were dropped');
SELECT is_empty('SELECT con.conname FROM pg_catalog.pg_constraint con JOIN pg_catalog.pg_class c ON c.oid = con.conrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = ''partman_retention_test'' AND con.contype = ''c'''
    , 'Check that the moved child table does not have the CHECK constraint added by the concurrent detach');
SELECT is_empty('SELECT 1 FROM pg_catalog.pg_publication_rel pr JOIN pg_catalog.pg_publication p ON p.oid = pr.prpubid WHERE p.pubname = ''partman_test_publication'''
    , 'Check that the moved child table was removed from partman_test_publication');
SELECT has_table('partman_test', 'time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD'),
    'Check time_taptest_table_p'||to_char(CURRENT_TIMESTAMP - (d || ' days')::interval, 'YYYYMMDD')||' exists ('||(-d)||' days)')
FROM generate_series(2, -2, -1) d;
SELECT results_eq('SELECT count(*)::int FROM partman_test.time_taptest_table', ARRAY[50], 'Check count from time_taptest_table');

-- Id based set has no eligible child tables left, so it must be unchanged
SELECT results_eq('SELECT count(*)::int FROM show_partitions(''partman_test.id_taptest_table'')', ARRAY[5], 'Check that id_taptest_table still has 5 child tables');

SELECT is_empty('SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhparent IN (''partman_test.time_taptest_table''::regclass, ''partman_test.id_taptest_table''::regclass) AND i.inhdetachpending'
    , 'Check that no child table is left in a pending detach state');

DROP PUBLICATION partman_test_publication;
SELECT config_cleanup('partman_test.time_taptest_table');
SELECT config_cleanup('partman_test.id_taptest_table');
SELECT config_cleanup('partman_test.epoch_taptest_table');
SELECT config_cleanup('partman_test.text_taptest_table');
DROP SCHEMA IF EXISTS partman_test CASCADE;
DROP SCHEMA IF EXISTS partman_retention_test CASCADE;

SELECT diag('!!! Final test complete !!!');

SELECT * FROM finish();
