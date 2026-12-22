-- The batch of a tenant: the tenant, and each tenant whose HCL names a state of a tenant of the
-- batch as a remote state.  The delete of a state fails while the HCL of another tenant names it
-- (hcl_remote_state_id_fkey), so delete_tenant.sql deletes the tenants of a batch together.  Two
-- tenants that name the states of each other are in the batch of each.  No row: the tenant does
-- not exist.
with recursive
batch as (
    select id as tenant_id from tenants where id = $tenant_id
    union
    select referencing.tenant_id
    from batch as b
    inner join states as referenced on referenced.tenant_id = b.tenant_id
    inner join hcl as h on h.remote_state_id = referenced.id
    inner join states as referencing on referencing.id = h.state_id
)
select tenant_id from batch
