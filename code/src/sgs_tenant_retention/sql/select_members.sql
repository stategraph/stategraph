select distinct user_id from tenant_users where tenant_id = any($tenant_ids)
