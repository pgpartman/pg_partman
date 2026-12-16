-- Included once per path by test-upgrade-2pc.sql. \gset requires exactly one match.
\echo Testing :path
SELECT source, target, path LIKE '%5.3.1--5.4.0%' AS renamed
FROM pg_extension_update_paths('pg_partman') WHERE path = :'path' \gset

CREATE DATABASE partman_2pc;
\connect partman_2pc
REVOKE TEMP ON DATABASE partman_2pc FROM PUBLIC;
GRANT CREATE ON DATABASE partman_2pc TO partman_2pc_owner;
CREATE SCHEMA pm;
GRANT USAGE, CREATE ON SCHEMA pm TO partman_2pc_owner;
SET ROLE partman_2pc_owner;
CREATE EXTENSION pg_partman SCHEMA pm VERSION :'source';
GRANT EXECUTE ON ALL ROUTINES IN SCHEMA pm TO partman_2pc_grantee;

CREATE FUNCTION pm.check_upgrade(p_version text, p_renamed boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_routine text;
BEGIN
    IF (SELECT extversion FROM pg_extension WHERE extname = 'pg_partman') IS DISTINCT FROM p_version THEN
        RAISE EXCEPTION 'expected pg_partman version %', p_version;
    END IF;
    IF EXISTS (SELECT FROM pg_class WHERE relname = 'partman_preserve_privs_temp') THEN
        RAISE EXCEPTION 'scratch table left behind at version %', p_version;
    END IF;

    -- Effective EXECUTE via PUBLIC is not evidence that an explicit grant survived.
    FOREACH v_routine IN ARRAY ARRAY[
        'check_subpart_sameconfig', 'partition_gap_fill', 'partition_data_time',
        'partition_data_id', 'show_partition_info', 'reapply_constraints_proc', 'partition_data_proc',
        CASE WHEN p_renamed THEN 'create_partition' ELSE 'create_parent' END,
        CASE WHEN p_renamed THEN 'create_sub_partition' ELSE 'create_sub_parent' END
    ] LOOP
        IF NOT EXISTS (
            SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
            WHERE p.oid = ('pm.' || v_routine)::regproc
              AND acl.grantee = 'partman_2pc_grantee'::regrole
              AND acl.privilege_type = 'EXECUTE'
        ) THEN
            RAISE EXCEPTION 'missing explicit EXECUTE on % at version %', v_routine, p_version;
        END IF;
    END LOOP;
END
$$;

SELECT pm.check_upgrade(:'source');
BEGIN;
ALTER EXTENSION pg_partman UPDATE TO :'target';
PREPARE TRANSACTION 'partman_2pc_rollback';
ROLLBACK PREPARED 'partman_2pc_rollback';
SELECT pm.check_upgrade(:'source');

BEGIN;
ALTER EXTENSION pg_partman UPDATE TO :'target';
PREPARE TRANSACTION 'partman_2pc_commit';
COMMIT PREPARED 'partman_2pc_commit';
SELECT pm.check_upgrade(:'target', :'renamed');

\connect :admin_db
DROP DATABASE partman_2pc;
