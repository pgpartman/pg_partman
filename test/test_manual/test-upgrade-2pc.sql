-- Run with psql, not pg_prove. See README_test.md for the 5.0.1 fixture.
\set ON_ERROR_STOP on
SELECT current_database() AS admin_db \gset
CREATE ROLE partman_2pc_grantee;

CREATE DATABASE partman_2pc_pub;
\connect partman_2pc_pub
CREATE SCHEMA partman;
CREATE EXTENSION pg_partman SCHEMA partman VERSION '5.0.1';
GRANT EXECUTE ON FUNCTION partman.check_subpart_sameconfig(text) TO partman_2pc_grantee;

\if :{?baseline}
    -- Only PREPARE should fail with the original update script.
    BEGIN;
    ALTER EXTENSION pg_partman UPDATE TO '5.1.0';
    \set ON_ERROR_STOP off
    PREPARE TRANSACTION 'partman_2pc_baseline';
    \set ON_ERROR_STOP on
    \set prepare_state :SQLSTATE
    \if :ERROR
        \echo PREPARE returned :prepare_state (expected 0A000)
    \else
        ROLLBACK PREPARED 'partman_2pc_baseline';
    \endif
    SELECT :'prepare_state' AS expected_error WHERE :'prepare_state' = '0A000' \gset
\else
    CREATE TABLE partman.partman_preserve_privs_temp (statement text);
    INSERT INTO partman.partman_preserve_privs_temp VALUES ('keep me');
    DO $$
    BEGIN
        BEGIN
            ALTER EXTENSION pg_partman UPDATE TO '5.1.0';
            RAISE EXCEPTION 'update unexpectedly replaced an existing table';
        EXCEPTION WHEN duplicate_table THEN
            NULL;
        END;
        IF (SELECT array_agg(statement) FROM partman.partman_preserve_privs_temp)
                IS DISTINCT FROM ARRAY['keep me'] THEN
            RAISE EXCEPTION 'update modified the existing table';
        END IF;
    END
    $$;
    DROP TABLE partman.partman_preserve_privs_temp;
\endif

DO $$
BEGIN
    IF (SELECT extversion FROM pg_extension WHERE extname = 'pg_partman') IS DISTINCT FROM '5.0.1'
            OR to_regclass('partman.partman_preserve_privs_temp') IS NOT NULL THEN
        RAISE EXCEPTION 'failed update did not roll back cleanly';
    END IF;
END
$$;

\if :{?baseline}
    \connect :admin_db
\else
    -- A logged scratch table would publish its INSERTs even though it is dropped.
    CREATE TABLE public.marker (id int PRIMARY KEY);
    CREATE PUBLICATION partman_2pc_all FOR ALL TABLES;
    -- Create the slot separately to avoid waiting on CREATE SUBSCRIPTION in this cluster.
    SELECT pg_create_logical_replication_slot('partman_2pc_sub', 'pgoutput');
    SELECT format('dbname=partman_2pc_pub port=%s user=postgres', current_setting('port')) AS publisher \gset
    CREATE DATABASE partman_2pc_sub;
    \connect partman_2pc_sub
    CREATE SCHEMA partman;
    CREATE EXTENSION pg_partman SCHEMA partman VERSION '5.1.0';
    CREATE TABLE public.marker (id int PRIMARY KEY);
    CREATE SUBSCRIPTION partman_2pc_sub CONNECTION :'publisher' PUBLICATION partman_2pc_all
        WITH (create_slot = false, copy_data = false);

    \connect partman_2pc_pub
    INSERT INTO public.marker VALUES (1);
    BEGIN;
    ALTER EXTENSION pg_partman UPDATE TO '5.1.0';
    PREPARE TRANSACTION 'partman_2pc_publish';
    COMMIT PREPARED 'partman_2pc_publish';
    INSERT INTO public.marker VALUES (2);

    \connect partman_2pc_sub
    SET statement_timeout = '30s';
    DO $$
    BEGIN
        IF to_regclass('partman.partman_preserve_privs_temp') IS NOT NULL THEN
            RAISE EXCEPTION 'subscriber must not have the scratch table';
        END IF;
        WHILE (SELECT count(*) FROM public.marker WHERE id IN (1, 2)) < 2 LOOP
            PERFORM pg_sleep(0.1);
        END LOOP;
    END
    $$;
    RESET statement_timeout;
    DROP SUBSCRIPTION partman_2pc_sub;
    \connect :admin_db
    DROP DATABASE partman_2pc_sub;

    CREATE ROLE partman_2pc_owner NOSUPERUSER;
    \set path '5.0.1--5.1.0'
    \ir upgrade-2pc-path.sql
    \set path '5.1.0--5.2.0'
    \ir upgrade-2pc-path.sql
    \set path '5.2.4--5.3.0'
    \ir upgrade-2pc-path.sql
    \set path '5.2.4--5.3.0--5.3.1'
    \ir upgrade-2pc-path.sql
    \set path '5.3.1--5.4.0'
    \ir upgrade-2pc-path.sql
    \set path '5.4.3--5.5.0'
    \ir upgrade-2pc-path.sql
    \set path '5.0.1--5.1.0--5.2.0--5.2.1--5.2.2--5.2.3--5.2.4--5.3.0--5.3.1--5.4.0--5.4.1--5.4.2--5.4.3--5.5.0--5.5.1'
    \ir upgrade-2pc-path.sql
    DROP ROLE partman_2pc_owner;
\endif

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_prepared_xacts WHERE starts_with(gid, 'partman_2pc_')) THEN
        RAISE EXCEPTION 'unresolved pg_partman test transaction';
    END IF;
END
$$;
DROP DATABASE partman_2pc_pub;
DROP ROLE partman_2pc_grantee;
