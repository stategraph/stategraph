-- Accept an invitation: the single statement that makes acceptance single-use.
--
-- The state and expiry predicates live in the WHERE clause, so under READ COMMITTED two concurrent
-- accepts of the same token serialise on the row lock and the loser re-evaluates against the
-- committed row, sees state = 'accepted', and updates nothing.  No SELECT FOR UPDATE, no advisory
-- lock, no retry loop -- and no window in which both callers believe they won.
--
-- expires_at > now() here is the security boundary for expiry.  Do not rely on the 'expired' state
-- being set, which is only ever a lazy bookkeeping update.
--
-- A closed tenant takes no new member: the invitation stays pending, and its accept works again
-- once the tenant is reopened.
update tenant_invitations
set state = 'accepted',
    accepted_at = now(),
    accepted_by = $user_id
where token_hash = $token_hash
  and state = 'pending'
  and expires_at > now()
  and exists (
      select 1 from tenants as t where t.id = tenant_invitations.tenant_id and t.ended_at is null
  )
returning id, tenant_id, email, role
