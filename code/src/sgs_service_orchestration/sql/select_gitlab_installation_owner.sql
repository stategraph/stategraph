-- The group's installation and the tenant it is linked to, if any.
select gi.state, m.core_id, tvi.tenant_id
from orchestration.gitlab_installations as gi
inner join orchestration.gitlab_installations_map as m on m.installation_id = gi.id
left join tenant_vcs_installations as tvi
  on tvi.provider = 'gitlab' and tvi.installation_core_id = m.core_id
where gi.id = $group_id
