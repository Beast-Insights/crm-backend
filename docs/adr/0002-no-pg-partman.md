# 0002: Partitions without pg_partman

Date: 10 Dec 2026 · Status: accepted

The Azure server's extension allow-list is `pgcrypto, uuid-ossp`. `pg_partman` and `btree_gist` aren't allowed, and `pg_cron` runs only from the `postgres` database.

**Decision:**

- Monthly partitions are created by `platform.create_monthly_partitions()`. The worker runs it hourly for every table in `src/worker/jobs/partitions.ts`, keeping 3 months ahead.
- Every partitioned table has a `DEFAULT` partition, so a late or backdated row never fails.
- No other extensions are used.
