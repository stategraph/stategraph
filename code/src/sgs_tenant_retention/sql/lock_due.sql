-- Locks each tenant of a batch whose deletion is due, and its schedule row, for the transaction of
-- the deletion of the batch, and answers them.  A tenant of the batch that is not answered is not
-- due.  The locks are taken in the order of the tenant ids, so that two runners that lock the same
-- tenants do not deadlock.
select d.tenant_id
from tenant_deletions as d
inner join tenants as t on t.id = d.tenant_id
where d.tenant_id = any($tenant_ids)
    and d.deleted_at is null
    and d.hold is null
    and d.delete_after <= now()
    and t.ended_at is not null
order by d.tenant_id
for update of d, t
