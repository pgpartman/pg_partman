-- ########## ID TESTS - UNDO WHILE ANOTHER SESSION INSERTS ##########
-- Additional tests:
    -- Rows that another session commits while undo_partition() waits for its locks are moved to the target table

-- Requires the dblink extension in order to use several sessions, so this test cannot run within a rolled back transaction. All its objects are dropped again at the end.

\set ON_ERROR_STOP true

SELECT set_config('search_path','partman, public',false);

CREATE EXTENSION IF NOT EXISTS dblink SCHEMA public;

SELECT plan(4);

CREATE SCHEMA partman_test;

CREATE TABLE partman_test.id_taptest_table (
    col1 bigint primary key
    , col2 text
) PARTITION BY RANGE (col1);
CREATE TABLE partman_test.undo_taptest (LIKE partman_test.id_taptest_table INCLUDING ALL);

SELECT create_partition('partman_test.id_taptest_table', 'col1', '10');
INSERT INTO partman_test.id_taptest_table (col1) VALUES (generate_series(1,5));

SELECT format('host=%s port=%s dbname=%s user=%s', split_part(current_setting('unix_socket_directories'), ',', 1), current_setting('port'), current_database(), current_user) AS conninfo \gset
SELECT dblink_connect('insert_session', :'conninfo');
SELECT dblink_connect('undo_session', :'conninfo');

-- One row in a child table that has other rows and one in the default table, not committed yet
SELECT dblink_exec('insert_session', 'BEGIN');
SELECT dblink_exec('insert_session', 'INSERT INTO partman_test.id_taptest_table (col1) VALUES (6), (1001)');

SELECT dblink_send_query('undo_session', $$SELECT * FROM partman.undo_partition('partman_test.id_taptest_table', 'partman_test.undo_taptest', p_loop_count := 20, p_keep_table := false)$$);

-- Commit once the undo waits for a lock
DO $$
BEGIN
    WHILE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE datname = current_database() AND query LIKE '%undo_partition%' AND pid <> pg_backend_pid() AND wait_event_type = 'Lock') LOOP
        PERFORM pg_sleep(0.1);
        PERFORM pg_stat_clear_snapshot();
    END LOOP;
END
$$;
SELECT dblink_exec('insert_session', 'COMMIT');

SELECT results_eq('SELECT rows_undone FROM dblink_get_result(''undo_session'') AS r (partitions_undone int, rows_undone bigint)', ARRAY[7::bigint], 'Check rows_undone');
SELECT results_eq('SELECT count(*)::int FROM partman_test.undo_taptest', ARRAY[7], 'Check count from target table');
SELECT results_eq('SELECT col1::int FROM partman_test.undo_taptest WHERE col1 > 5 ORDER BY col1', ARRAY[6, 1001], 'Check rows of the other session are in the target table');
SELECT hasnt_table('partman_test', 'id_taptest_table_default', 'Check id_taptest_table_default does not exist');

SELECT dblink_disconnect('insert_session');
SELECT dblink_disconnect('undo_session');
DROP SCHEMA partman_test CASCADE;

SELECT * FROM finish();
