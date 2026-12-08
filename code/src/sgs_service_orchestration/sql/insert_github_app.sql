insert into orchestration.github_app (id, slug, pem, client_id, client_secret, webhook_secret, html_url, loaded_at)
values ($id, $slug, $pem, $client_id, $client_secret, $webhook_secret, $html_url, null)
