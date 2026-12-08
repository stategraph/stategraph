select gi.name, gi.state
from orchestration.gitlab_installations as gi
where gi.id = $group_id
