#!/usr/bin/env python

import argparse, psycopg2, sys
from psycopg2 import sql

partman_version = "5.2.0"

parser = argparse.ArgumentParser(description="Script for applying a retention policy to a partition set by detaching the expired child tables with ALTER TABLE ... DETACH PARTITION ... CONCURRENTLY. Unlike run_maintenance() or the drop_partition_time()/drop_partition_id() functions, this does not take an ACCESS EXCLUSIVE lock on the parent table, so normal reads and writes on the partition set are not blocked while a child table is detached. Concurrent detaching cannot be done inside a transaction block, so it cannot be done by any function inside the database. The retention policy must be given to this script and must NOT be set in part_config for the given parent table, otherwise run_maintenance() would still apply it with a blocking detach. Other retention options (retention_keep_table, retention_keep_index, retention_keep_publication, retention_schema) are read from part_config and can be overridden with the options below. The CHECK constraint that a concurrent detach adds to a child table is dropped again if the table is kept, so it is left the same as after a blocking detach. Note that PostgreSQL does not allow concurrent detaching if the partition set has a default partition.")
parser.add_argument('-p', '--parent', help="Parent table of an already created partition set managed by pg_partman (schema qualified). Required.")
parser.add_argument('-r', '--retention', help="Retention period. Child tables containing only data older than this are detached (and then dropped, moved or kept according to the other retention options). Takes a PostgreSQL interval for time based partitioning (including epoch, text and uuid based time partitioning) or an integer value for id based partitioning. Works the same as the retention column in part_config. Required.")
parser.add_argument('-c', '--connection', default="host=", help="""Connection string for use by psycopg. Defaults to "host=" (local socket). Session settings such as lock_timeout can be given with the options keyword, e.g. "host= options='-c lock_timeout=5s'".""")
parser.add_argument('--keep_table', choices=["true", "false"], help="Override retention_keep_table from part_config. If true, the child table is only detached and kept as a standalone table.")
parser.add_argument('--keep_index', choices=["true", "false"], help="Override retention_keep_index from part_config. If false, indexes are dropped from child tables that are kept or moved to the retention schema.")
parser.add_argument('--keep_publication', choices=["true", "false"], help="Override retention_keep_publication from part_config. If false, child tables that are kept or moved to the retention schema are removed from any publications they are a member of.")
parser.add_argument('--retention_schema', help="Override retention_schema from part_config. If set, detached child tables are moved to this schema instead of being dropped. The schema must be owned by the same role that owns the child tables.")
parser.add_argument('--dryrun', action="store_true", help="Show what the script will do without actually running it against the database. Highly recommend reviewing this before running for the first time.")
parser.add_argument('-q', '--quiet', action="store_true", help="Turn off all output except errors.")
parser.add_argument('--version', action="store_true", help="Print out the minimum version of pg_partman this script is meant to work with. The version of pg_partman installed may be greater than this.")
parser.add_argument('--debug', action="store_true", help="Show additional debugging output")
args = parser.parse_args()


class RetentionError(Exception):
    pass


def print_info(message):
    if not args.quiet:
        print(message, flush=True)


def print_debug(message):
    if args.debug:
        print("DEBUG: " + message, flush=True)


def execute(cur, query, params=None):
    print_debug(cur.mogrify(query, params).decode())
    cur.execute(query, params)


def to_bool(value, default):
    if value is None:
        return default
    return value == "true"


def create_conn():
    conn = psycopg2.connect(args.connection)
    conn.autocommit = True
    return conn


def get_partman_schema(cur):
    execute(cur, "SELECT n.nspname FROM pg_catalog.pg_namespace n JOIN pg_catalog.pg_extension e ON e.extnamespace = n.oid WHERE e.extname = 'pg_partman'")
    result = cur.fetchone()
    if result is None:
        raise RetentionError("pg_partman extension is not installed in this database")
    return result[0]


def get_config(cur, partman_schema):
    execute(cur, sql.SQL("""
        SELECT c.control
            , c.partition_interval
            , c.epoch
            , c.retention
            , c.retention_keep_table
            , c.retention_keep_index
            , c.retention_keep_publication
            , c.retention_schema
            , t.general_type
            , cl.oid
            , n.nspname
            , cl.relname
            , pt.partdefid <> 0
        FROM {partman_schema}.part_config c
        JOIN pg_catalog.pg_namespace n ON n.nspname = split_part(c.parent_table, '.', 1)::name
        JOIN pg_catalog.pg_class cl ON cl.relnamespace = n.oid AND cl.relname = split_part(c.parent_table, '.', 2)::name
        JOIN pg_catalog.pg_partitioned_table pt ON pt.partrelid = cl.oid
        CROSS JOIN LATERAL {partman_schema}.check_control_type(n.nspname, cl.relname, c.control) t
        WHERE c.parent_table = %s
        """).format(partman_schema=sql.Identifier(partman_schema)), [args.parent])
    row = cur.fetchone()
    if row is None:
        raise RetentionError("Given parent table is not a natively partitioned table managed by pg_partman: " + args.parent)
    config = {
        "control": row[0]
        , "partition_interval": row[1]
        , "epoch": row[2]
        , "retention": row[3]
        , "keep_table": to_bool(args.keep_table, row[4])
        , "keep_index": to_bool(args.keep_index, row[5])
        , "keep_publication": to_bool(args.keep_publication, row[6])
        , "retention_schema": args.retention_schema if args.retention_schema is not None else row[7]
        , "control_type": row[8]
        , "parent_oid": row[9]
        , "parent_schema": row[10]
        , "parent_tablename": row[11]
        , "has_default": row[12]
    }
    # Same classification as run_maintenance()
    if config["control_type"] == "time" or (config["control_type"] == "id" and config["epoch"] != "none") or config["control_type"] in ("text", "uuid"):
        config["time_based"] = True
    elif config["control_type"] == "id":
        config["time_based"] = False
    else:
        raise RetentionError("Unsupported control column type for partition set " + args.parent)
    print_debug("config: " + str(config))
    return config


def get_children(cur, partman_schema, config):
    """
    Returns all child tables of the partition set in ascending order, excluding the default.
    Each entry is a dict with schema, tablename, eligible and pending (detach pending) keys.
    """
    if config["time_based"]:
        # Same check as drop_partition_time()
        execute(cur, sql.SQL("""
            SELECT p.partition_schemaname
                , p.partition_tablename
                , (i.child_start_time + %(interval)s::interval) < (CURRENT_TIMESTAMP - %(retention)s::interval)
            FROM {partman_schema}.show_partitions(%(parent)s, 'ASC') WITH ORDINALITY AS p(partition_schemaname, partition_tablename, ord)
            CROSS JOIN LATERAL {partman_schema}.show_partition_info(p.partition_schemaname || '.' || p.partition_tablename, %(interval)s, %(parent)s) i
            ORDER BY p.ord
            """).format(partman_schema=sql.Identifier(partman_schema))
            , {"interval": config["partition_interval"], "retention": args.retention, "parent": args.parent})
        rows = cur.fetchall()
    else:
        try:
            retention = int(args.retention)
        except ValueError:
            raise RetentionError("Retention must be an integer value for id based partition sets")
        execute(cur, sql.SQL("SELECT partition_schemaname, partition_tablename FROM {partman_schema}.show_partitions(%s, 'DESC')").format(partman_schema=sql.Identifier(partman_schema)), [args.parent])
        # Same as drop_partition_id(), get the current max value from the newest child table that contains data
        max_id = None
        for schemaname, tablename in cur.fetchall():
            execute(cur, sql.SQL("SELECT trunc(max({control})) FROM {schema}.{table}").format(
                control=sql.Identifier(config["control"]), schema=sql.Identifier(schemaname), table=sql.Identifier(tablename)))
            max_id = cur.fetchone()[0]
            if max_id is not None:
                break
        print_debug("max_id: " + str(max_id))
        execute(cur, sql.SQL("""
            SELECT p.partition_schemaname
                , p.partition_tablename
                , %(retention)s::numeric <= (%(max_id)s::numeric - (i.child_start_id + %(interval)s::bigint))
            FROM {partman_schema}.show_partitions(%(parent)s, 'ASC') WITH ORDINALITY AS p(partition_schemaname, partition_tablename, ord)
            CROSS JOIN LATERAL {partman_schema}.show_partition_info(p.partition_schemaname || '.' || p.partition_tablename, %(interval)s, %(parent)s) i
            ORDER BY p.ord
            """).format(partman_schema=sql.Identifier(partman_schema))
            , {"interval": config["partition_interval"], "retention": retention, "max_id": max_id, "parent": args.parent})
        rows = cur.fetchall()

    execute(cur, """
        SELECT n.nspname, c.relname
        FROM pg_catalog.pg_inherits i
        JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE i.inhparent = %s
        AND i.inhdetachpending
        """, [config["parent_oid"]])
    pending = cur.fetchone()

    children = [{"schema": r[0], "tablename": r[1], "eligible": bool(r[2]), "pending": False} for r in rows]
    if pending is not None:
        pending_child = next((c for c in children if c["schema"] == pending[0] and c["tablename"] == pending[1]), None)
        if pending_child is None or not pending_child["eligible"]:
            raise RetentionError("Child table {}.{} has a pending concurrent detach but is not eligible for the given retention. Only one partition can be pending detach at a time. Review it and complete the detach manually with ALTER TABLE ... DETACH PARTITION ... FINALIZE.".format(pending[0], pending[1]))
        pending_child["pending"] = True
        # The pending detach has to be completed before any other partition can be detached
        children.remove(pending_child)
        children.insert(0, pending_child)
    return children


def check_retention_schema(cur, config, child):
    execute(cur, """
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON c.relnamespace = n.oid
        JOIN pg_catalog.pg_namespace rn ON rn.nspname = %s AND rn.nspowner = c.relowner
        WHERE n.nspname = %s
        AND c.relname = %s
        """, [config["retention_schema"], child["schema"], child["tablename"]])
    if cur.fetchone() is None:
        raise RetentionError("The target retention schema must exist and be owned by the same role that owns the child table {}.{}. This helps prevent taking over child tables in multi-tenant environments.".format(child["schema"], child["tablename"]))


def is_detach_pending(cur, config, child):
    execute(cur, """
        SELECT 1
        FROM pg_catalog.pg_inherits i
        JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE i.inhparent = %s
        AND n.nspname = %s
        AND c.relname = %s
        AND i.inhdetachpending
        """, [config["parent_oid"], child["schema"], child["tablename"]])
    return cur.fetchone() is not None


def get_matching_checks(cur, child_oid, partition_constraintdef):
    """
    Returns oid and name of the CHECK constraints of the given table that have the same definition as the given partition constraint.
    """
    execute(cur, """
        SELECT oid, conname
        FROM pg_catalog.pg_constraint
        WHERE conrelid = %s
        AND contype = 'c'
        AND pg_catalog.pg_get_constraintdef(oid) = 'CHECK (' || %s || ')'
        ORDER BY conname
        """, [child_oid, partition_constraintdef])
    return cur.fetchall()


def detach_child(cur, config, child):
    """
    Detaches the child table from the partition set.
    DETACH PARTITION ... CONCURRENTLY adds a CHECK constraint to the child table that duplicates its partition constraint,
    unless an existing constraint already implies it. A blocking detach does not do this. For child tables that are kept,
    the name of the constraint added by this detach is stored in child["added_checks"] so it can be dropped again.
    PostgreSQL adds at most one constraint. If more than one new matching constraint is found, another session added an
    identical one in the meantime and the one added by PostgreSQL cannot be told apart, so they are stored in
    child["ambiguous_checks"] and are only reported.
    For a pending detach it cannot be determined whether a matching constraint existed before the interrupted detach,
    so those are stored in child["pending_checks"] and are only reported.
    """
    mode = "FINALIZE" if child["pending"] else "CONCURRENTLY"
    print_info("Detaching {}.{} ({})".format(child["schema"], child["tablename"], mode))
    child["added_checks"] = []
    child["ambiguous_checks"] = []
    child["pending_checks"] = []
    keep = config["keep_table"] or config["retention_schema"] is not None
    if keep:
        # The partition constraint can only be read while the table is still a partition
        execute(cur, """
            SELECT c.oid, pg_catalog.pg_get_partition_constraintdef(c.oid)
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = %s
            AND c.relname = %s
            """, [child["schema"], child["tablename"]])
        row = cur.fetchone()
        if row is None:
            raise RetentionError("Child table {}.{} does not exist anymore".format(child["schema"], child["tablename"]))
        child_oid, partition_constraintdef = row
        existing_checks = get_matching_checks(cur, child_oid, partition_constraintdef)
        if child["pending"]:
            child["pending_checks"] = [conname for oid, conname in existing_checks]
    if args.dryrun:
        return
    try:
        execute(cur, sql.SQL("ALTER TABLE {}.{} DETACH PARTITION {}.{} " + mode).format(
            sql.Identifier(config["parent_schema"]), sql.Identifier(config["parent_tablename"])
            , sql.Identifier(child["schema"]), sql.Identifier(child["tablename"])))
    except psycopg2.Error as e:
        if not cur.connection.closed and is_detach_pending(cur, config, child):
            raise RetentionError("Detaching {}.{} did not complete and it is left in a pending detach state. The next run of this script finalizes the detach if the child table is still eligible for retention. Error: {}".format(child["schema"], child["tablename"], str(e).strip()))
        raise
    if keep and not child["pending"]:
        existing_oids = [oid for oid, conname in existing_checks]
        new_checks = [conname for oid, conname in get_matching_checks(cur, child_oid, partition_constraintdef) if oid not in existing_oids]
        if len(new_checks) > 1:
            child["ambiguous_checks"] = new_checks
        else:
            child["added_checks"] = new_checks


def finish_retention(cur, partman_schema, config, child):
    """
    Applies the remaining retention options to the already detached child table.
    The table is no longer part of the partition set, so this only locks the child table itself
    (and its own partitions if it is a partitioned table).
    """
    child_ident = sql.SQL("{}.{}").format(sql.Identifier(child["schema"]), sql.Identifier(child["tablename"]))
    statements = []

    if config["keep_table"] or config["retention_schema"] is not None:
        # Leave the kept table the same as a blocking detach would. Dropping the constraint also drops the copies inherited by its partitions.
        if args.dryrun and not child["pending"]:
            print_info("    The CHECK constraint that DETACH PARTITION ... CONCURRENTLY adds to {}.{}, if any, is dropped".format(child["schema"], child["tablename"]))
        for conname in child["added_checks"]:
            statements.append(sql.SQL("ALTER TABLE {} DROP CONSTRAINT {}").format(child_ident, sql.Identifier(conname)))
        if child["ambiguous_checks"]:
            print("WARNING: Child table {}.{} has more than one new CHECK constraint with the same definition as its former partition constraint ({}). DETACH PARTITION ... CONCURRENTLY adds at most one, so the others were added by another session. It cannot be determined which one was added by the detach, so none of them are dropped. Drop the unwanted ones manually.".format(child["schema"], child["tablename"], ", ".join(child["ambiguous_checks"])), file=sys.stderr)
        if child["pending_checks"]:
            print("WARNING: Child table {}.{} had a pending detach. Its CHECK constraint(s) {} have the same definition as its partition constraint and were most likely added by the interrupted DETACH PARTITION ... CONCURRENTLY. It cannot be determined whether they existed before, so they are not dropped. Drop them manually if they are not wanted.".format(child["schema"], child["tablename"], ", ".join(child["pending_checks"])), file=sys.stderr)
        if not config["keep_index"]:
            execute(cur, """
                SELECT c.relname, con.conname
                FROM pg_catalog.pg_index i
                JOIN pg_catalog.pg_class c ON i.indexrelid = c.oid
                JOIN pg_catalog.pg_class t ON i.indrelid = t.oid
                JOIN pg_catalog.pg_namespace n ON t.relnamespace = n.oid
                LEFT JOIN pg_catalog.pg_constraint con ON con.conindid = i.indexrelid AND con.conrelid = i.indrelid
                WHERE n.nspname = %s
                AND t.relname = %s
                """, [child["schema"], child["tablename"]])
            for index_name, constraint_name in cur.fetchall():
                if constraint_name is not None:
                    statements.append(sql.SQL("ALTER TABLE {} DROP CONSTRAINT {}").format(child_ident, sql.Identifier(constraint_name)))
                else:
                    statements.append(sql.SQL("DROP INDEX {}.{}").format(sql.Identifier(child["schema"]), sql.Identifier(index_name)))
        if not config["keep_publication"]:
            execute(cur, """
                SELECT p.pubname
                FROM pg_catalog.pg_publication_rel pr
                JOIN pg_catalog.pg_publication p ON p.oid = pr.prpubid
                JOIN pg_catalog.pg_class c ON c.oid = pr.prrelid
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = %s
                AND c.relname = %s
                """, [child["schema"], child["tablename"]])
            for (pubname,) in cur.fetchall():
                statements.append(sql.SQL("ALTER PUBLICATION {} DROP TABLE {}").format(sql.Identifier(pubname), child_ident))

    if config["retention_schema"] is None:
        if not config["keep_table"]:
            statements.append(sql.SQL("DROP TABLE {}").format(child_ident))
    else:
        statements.append(sql.SQL("ALTER TABLE {} SET SCHEMA {}").format(child_ident, sql.Identifier(config["retention_schema"])))

    # If child table is a subpartition parent, remove it from part_config & part_config_sub (cascades due to FK)
    statements.append(sql.SQL("DELETE FROM {}.part_config WHERE parent_table = {}").format(
        sql.Identifier(partman_schema), sql.Literal(child["schema"] + "." + child["tablename"])))

    # Rendered before running them, so they can still be listed in the error if the connection is lost
    statement_texts = [statement.as_string(cur) for statement in statements]
    for text in statement_texts:
        print_info("    " + text)
    if args.dryrun:
        return
    execute(cur, "BEGIN")
    try:
        if config["retention_schema"] is not None:
            # Re-check within the transaction that applies the change
            check_retention_schema(cur, config, child)
        for statement in statements:
            execute(cur, statement)
        execute(cur, "COMMIT")
    except (RetentionError, psycopg2.Error) as e:
        # Autocommit mode, so the explicit transaction has to be rolled back explicitly
        try:
            if not cur.connection.closed:
                cur.execute("ROLLBACK")
        except psycopg2.Error:
            # The original error is reported below, the connection is closed in main()
            pass
        raise RetentionError("Child table {}.{} was detached from {}, but applying the remaining retention options failed, so none of them were applied. Error: {}\nRun these statements manually once the cause is fixed:\n{}".format(
            child["schema"], child["tablename"], args.parent, str(e).strip(), "\n".join("    " + text + ";" for text in statement_texts)))


def main():
    if args.parent is None or args.retention is None:
        parser.error("--parent and --retention are required")

    conn = create_conn()
    try:
        cur = conn.cursor()
        partman_schema = get_partman_schema(cur)
        config = get_config(cur, partman_schema)

        if config["retention"] is not None:
            raise RetentionError("Partition set {} has a retention policy set in part_config. run_maintenance() would also apply it and detach child tables with a blocking DETACH PARTITION. Set part_config.retention to NULL for this partition set and give the retention period to this script with --retention instead.".format(args.parent))

        if not args.dryrun:
            # Prevent multiple runs of this script against the same partition set
            execute(cur, "SELECT pg_try_advisory_lock(hashtext('pg_partman detach_partitions_concurrently'), hashtext(%s))", [args.parent])
            if not cur.fetchone()[0]:
                print_info("detach_partitions_concurrently is already running for " + args.parent)
                return

        children = get_children(cur, partman_schema, config)
        eligible = [c for c in children if c["eligible"]]
        if not eligible:
            print_info("No child tables of {} are eligible for retention".format(args.parent))
            return

        if config["has_default"]:
            raise RetentionError("Partition set {} has a default partition. PostgreSQL does not allow DETACH PARTITION ... CONCURRENTLY when a default partition exists. Move any data out of the default (see partition_data_proc()) and drop the default partition to use this script.".format(args.parent))

        execute(cur, sql.SQL("SELECT 1 FROM {}.part_config_sub WHERE sub_parent = %s").format(sql.Identifier(partman_schema)), [args.parent])
        is_sub_parent = cur.fetchone() is not None

        if config["retention_schema"] is not None:
            for child in eligible:
                check_retention_schema(cur, config, child)

        remaining = len(children)
        detached = 0
        for child in eligible:
            # Do not allow final partition to be dropped if it is not a sub-partition parent
            if remaining == 1 and not is_sub_parent:
                print("WARNING: Attempt to drop final partition in partition set {} as part of retention policy. Advise reviewing retention policy and/or data entry into the partition set.".format(args.parent), file=sys.stderr)
                continue
            detach_child(cur, config, child)
            try:
                finish_retention(cur, partman_schema, config, child)
            except psycopg2.Error as e:
                # Failed while reading the indexes or publications, before any of the remaining steps were run
                raise RetentionError("Child table {}.{} was detached from {}, but applying the remaining retention options failed, so none of them were applied. Finish them manually. Error: {}".format(child["schema"], child["tablename"], args.parent, str(e).strip()))
            remaining -= 1
            detached += 1

        if args.dryrun:
            print_info("Dry run: {} child table(s) would be detached".format(detached))
        else:
            print_info("{} child table(s) detached".format(detached))
    finally:
        # Closing the connection also releases the advisory lock
        conn.close()


if __name__ == "__main__":
    if args.version:
        print(partman_version)
        sys.exit()
    try:
        main()
    except (RetentionError, psycopg2.Error) as e:
        print("ERROR: " + str(e).strip(), file=sys.stderr)
        sys.exit(1)
