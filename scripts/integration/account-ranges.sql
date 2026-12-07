-- A read-heavy SQL range aggregate with locality across account regions.
-- Permute hot regions across the table rather than clustering all hot rows.
\set rank random_zipfian(1, :regions, 1.1)
\set first 1 + (((:rank - 1) * 104729) % :regions) * 4096
SELECT sum(abalance) FROM pgbench_accounts WHERE aid >= :first AND aid < :first + 4096;
