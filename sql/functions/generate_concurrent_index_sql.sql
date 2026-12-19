CREATE FUNCTION @extschema@.generate_concurrent_index_sql (
    p_parent_table text
    , p_index_name text
    , p_index_columns text
    , p_unique boolean DEFAULT false
    , p_index_method text DEFAULT 'btree'
)
    RETURNS SETOF text
    LANGUAGE plpgsql STABLE
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE

v_child_index           text;
v_parent_index          text;
v_parent_schema         text;
v_parent_tablename      text;
v_row                   record;

BEGIN
/*
 * Return the SQL statements needed to add an index to an entire partition set without blocking writes.
 * CREATE INDEX CONCURRENTLY cannot be run on a partitioned table nor inside a function or transaction block,
 *  so this function only generates the commands. Run them in order, each as its own top level statement (for example, with psql).
 * The statements returned are, in order:
 *      1. CREATE INDEX ... ON ONLY for the parent and any intermediate partitioned tables (this creates invalid indexes)
 *      2. CREATE INDEX CONCURRENTLY on every leaf partition
 *      3. ALTER INDEX ... ATTACH PARTITION, deepest tables first, so that each index becomes valid once all its children are attached
 */

IF p_index_name IS NULL OR p_index_columns IS NULL THEN
    RAISE EXCEPTION 'p_index_name and p_index_columns are required';
END IF;

IF NOT EXISTS (SELECT 1 FROM @extschema@.part_config WHERE parent_table = p_parent_table) THEN
    RAISE EXCEPTION 'Given parent table not managed by pg_partman: %', p_parent_table;
END IF;

SELECT n.nspname, c.relname INTO v_parent_schema, v_parent_tablename
FROM pg_catalog.pg_class c
JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
WHERE n.nspname = split_part(p_parent_table, '.', 1)::name
AND c.relname = split_part(p_parent_table, '.', 2)::name;

IF v_parent_tablename IS NULL THEN
    RAISE EXCEPTION 'Given parent table not found in system catalogs: %', p_parent_table;
END IF;

-- Step 1: invalid indexes on the parent and any intermediate partitioned tables, shallowest first
FOR v_row IN
    SELECT n.nspname AS schemaname
        , c.relname AS tablename
        , t.level
    FROM pg_catalog.pg_partition_tree(format('%I.%I', v_parent_schema, v_parent_tablename)::regclass) t
    JOIN pg_catalog.pg_class c ON c.oid = t.relid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE NOT t.isleaf
    ORDER BY t.level, n.nspname, c.relname
LOOP
    RETURN NEXT format('CREATE %sINDEX %I ON ONLY %I.%I USING %s (%s)'
        , CASE WHEN p_unique THEN 'UNIQUE ' ELSE '' END
        , CASE WHEN v_row.level = 0 THEN p_index_name ELSE @extschema@.check_name_length(v_row.tablename, '_' || p_index_name) END
        , v_row.schemaname
        , v_row.tablename
        , p_index_method
        , p_index_columns);
END LOOP;

-- Step 2: concurrent index builds on the leaf partitions
-- Foreign tables are skipped since they cannot have indexes
FOR v_row IN
    SELECT n.nspname AS schemaname
        , c.relname AS tablename
    FROM pg_catalog.pg_partition_tree(format('%I.%I', v_parent_schema, v_parent_tablename)::regclass) t
    JOIN pg_catalog.pg_class c ON c.oid = t.relid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE t.isleaf
    AND c.relkind = 'r'
    ORDER BY n.nspname, c.relname
LOOP
    RETURN NEXT format('CREATE %sINDEX CONCURRENTLY %I ON %I.%I USING %s (%s)'
        , CASE WHEN p_unique THEN 'UNIQUE ' ELSE '' END
        , @extschema@.check_name_length(v_row.tablename, '_' || p_index_name)
        , v_row.schemaname
        , v_row.tablename
        , p_index_method
        , p_index_columns);
END LOOP;

-- Step 3: attach, deepest tables first so intermediate indexes are complete before they are attached upward
FOR v_row IN
    SELECT n.nspname AS schemaname
        , c.relname AS tablename
        , t.level
        , pn.nspname AS parent_schemaname
        , pc.relname AS parent_tablename
        , t.parentrelid
    FROM pg_catalog.pg_partition_tree(format('%I.%I', v_parent_schema, v_parent_tablename)::regclass) t
    JOIN pg_catalog.pg_class c ON c.oid = t.relid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_class pc ON pc.oid = t.parentrelid
    JOIN pg_catalog.pg_namespace pn ON pn.oid = pc.relnamespace
    WHERE t.level > 0
    AND c.relkind IN ('r', 'p')
    ORDER BY t.level DESC, n.nspname, c.relname
LOOP
    v_parent_index := CASE
        WHEN v_row.parentrelid = format('%I.%I', v_parent_schema, v_parent_tablename)::regclass THEN p_index_name
        ELSE @extschema@.check_name_length(v_row.parent_tablename, '_' || p_index_name) END;
    v_child_index := @extschema@.check_name_length(v_row.tablename, '_' || p_index_name);
    RETURN NEXT format('ALTER INDEX %I.%I ATTACH PARTITION %I.%I'
        , v_row.parent_schemaname
        , v_parent_index
        , v_row.schemaname
        , v_child_index);
END LOOP;

RETURN;

END
$$;
