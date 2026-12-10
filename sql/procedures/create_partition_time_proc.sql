CREATE PROCEDURE @extschema@.create_partition_time_proc(
    p_parent_table text
    , p_partition_times timestamptz[]
    , p_start_partition text DEFAULT NULL
)
    LANGUAGE plpgsql
    AS $$
DECLARE
v_control                   text;
v_control_type              text;
v_datetime_string           text;
v_default_oid               oid;
v_default_schema            text;
v_default_table             text;
v_epoch                     text;
v_exclusion_constraint      text;
v_parent_oid                oid;
v_parent_schema             text;
v_parent_table              text;
v_partition_end             timestamptz;
v_partition_interval        interval;
v_partition_name            text;
v_time                      timestamptz;
v_time_encoder              text;
BEGIN

SELECT control, partition_interval::interval, epoch, time_encoder, datetime_string
INTO v_control, v_partition_interval, v_epoch, v_time_encoder, v_datetime_string
FROM @extschema@.part_config
WHERE parent_table = p_parent_table;
IF NOT FOUND THEN
    RAISE EXCEPTION 'No pg_partman configuration for %', p_parent_table;
END IF;

v_parent_oid := pg_catalog.to_regclass(p_parent_table);
SELECT n.nspname, c.relname
INTO v_parent_schema, v_parent_table
FROM pg_catalog.pg_class c
JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
WHERE c.oid = v_parent_oid;
IF NOT FOUND THEN
    RAISE EXCEPTION 'Parent table does not exist: %', p_parent_table;
END IF;

SELECT general_type INTO v_control_type
FROM @extschema@.check_control_type(v_parent_schema, v_parent_table, v_control);
IF v_control_type IS DISTINCT FROM 'time'
    OR v_epoch IS DISTINCT FROM 'none' OR v_time_encoder IS NOT NULL THEN
    RAISE EXCEPTION 'create_partition_time_proc requires a native date/timestamp control column with epoch = none';
END IF;
IF p_partition_times IS NULL OR pg_catalog.cardinality(p_partition_times) = 0 THEN
    RETURN;
END IF;
IF EXISTS (SELECT 1 FROM pg_catalog.unnest(p_partition_times) t WHERE t IS NULL OR NOT pg_catalog.isfinite(t)) THEN
    RAISE EXCEPTION 'Partition start times must be finite and non-NULL';
END IF;

FOREACH v_time IN ARRAY p_partition_times LOOP
    v_partition_end := v_time + v_partition_interval;
    v_partition_name := @extschema@.check_name_length(
        v_parent_table, pg_catalog.to_char(v_time, v_datetime_string), true);

    -- Let the original function handle an already attached child without
    -- temporarily restricting writes to the default partition.
    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_inherits i
        JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
        WHERE i.inhparent = v_parent_oid
        AND c.relnamespace = (SELECT relnamespace FROM pg_catalog.pg_class WHERE oid = v_parent_oid)
        AND c.relname = v_partition_name
    ) THEN
        PERFORM @extschema@.create_partition_time(p_parent_table, ARRAY[v_time], p_start_partition);
        COMMIT;
        CONTINUE;
    END IF;

    SELECT c.oid, n.nspname, c.relname
    INTO v_default_oid, v_default_schema, v_default_table
    FROM pg_catalog.pg_inherits i
    JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE i.inhparent = v_parent_oid
    AND pg_catalog.pg_get_expr(c.relpartbound, c.oid) = 'DEFAULT';

    IF v_default_oid IS NOT NULL THEN
        -- Reuse checks committed by an interrupted call. These names are
        -- reserved for this procedure; keep the maintenance timezone consistent.
        v_exclusion_constraint := 'partman_create_excl_' || pg_catalog.md5(
            p_parent_table || ':' || extract(epoch FROM v_time)::text || ':' ||
            extract(epoch FROM v_partition_end)::text);
        IF NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_constraint
            WHERE conrelid = v_default_oid AND conname = v_exclusion_constraint
        ) THEN
            EXECUTE pg_catalog.format(
                'ALTER TABLE %I.%I ADD CONSTRAINT %I '
                'CHECK (%I < %L OR %I >= %L) NOT VALID'
                , v_default_schema, v_default_table, v_exclusion_constraint
                , v_control, v_time, v_control, v_partition_end);
        END IF;
        -- Release ADD CONSTRAINT's ACCESS EXCLUSIVE lock before the scan.
        COMMIT;

        EXECUTE pg_catalog.format('ALTER TABLE %I.%I VALIDATE CONSTRAINT %I'
            , v_default_schema, v_default_table, v_exclusion_constraint);
        COMMIT;
    END IF;

    PERFORM @extschema@.create_partition_time(p_parent_table, ARRAY[v_time], p_start_partition);
    IF v_default_oid IS NOT NULL THEN
        EXECUTE pg_catalog.format('ALTER TABLE %I.%I DROP CONSTRAINT %I'
            , v_default_schema, v_default_table, v_exclusion_constraint);
    END IF;
    COMMIT;
END LOOP;
END
$$;
