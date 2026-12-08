-- Hold the row of a job until the transaction of the caller ends.  The restart
-- of a drift job is decided by a read of the restart rows of the job, so two
-- deliveries of one result both read no restart and both make one.  The row
-- lock is the mutex: the contender waits, and its read then sees the restart
-- that the winner committed.
--
-- The lock is its own statement, for the reason lock_work_manifest_job.sql
-- gives: a statement that locks the row and reads the rows that decide the
-- answer keeps the snapshot from before the lock.
select id
from jobs
where id = $job_id
for update
