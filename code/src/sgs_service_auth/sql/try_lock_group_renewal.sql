-- Take the lock of the reads of the groups of $user_id, held until the end of the current
-- transaction, unless another read holds it: then the answer is false. One read at a time per user,
-- across servers, so a rotating refresh token is never used twice at once.
--
-- 3600 names this critical section (the issue that introduced it); the second key is the user.
select pg_try_advisory_xact_lock(3600, hashtext($user_id::text))
