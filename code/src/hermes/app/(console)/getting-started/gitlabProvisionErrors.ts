/**
 * The sentences the GitLab connect wizard shows when provisioning does not end the way the
 * operator meant it to. Kept next to the wizard's queries, out of the component, so the mapping
 * can be tested without rendering anything: which failure gets a sentence of our own and which
 * is better told in the server's words is the part with a decision in it.
 */

const LINKED_TO_OTHER_TENANT = "GITLAB_LINKED_TO_OTHER_TENANT";

/**
 * Whether a failed provision is the 409 for a group connected to this tenant, the one answer where
 * rotating its credentials or resuming its setup can succeed.
 */
export function gitlabProvisionConflictInTenant(err: unknown): boolean {
  const status = (err as { status?: number } | null)?.status;
  const body = (err as { body?: { id?: string } | null } | null)?.body;
  return status === 409 && body?.id !== LINKED_TO_OTHER_TENANT;
}

/**
 * The message for a failed GitLab provision, falling back to [fallback] when the throw carries
 * nothing to say.
 *
 * Three refusals get a sentence of their own. 409 is the one an operator hits when the group's
 * installation is already connected, and the raw "API error: 409 Conflict - ..." that fetchAPI
 * assembles hides the way forward. Connected to this tenant, the wizard offers rotating the
 * credentials or skipping ahead when the webhook already works. Connected to another tenant
 * (GITLAB_LINKED_TO_OTHER_TENANT), nothing in this tenant can change that. 503 is the server running
 * without orchestration. 403 arrives with no body from the capability gate, so "403 Forbidden"
 * alone would not say that tenant admin is what is missing. A 403 with a GITLAB_ id is GitLab not
 * confirming the access token's role in the group, and the server's sentence names the fix. A
 * network fault
 * (fetch's TypeError) gets one too: the one-shot POST is never re-sent, so the operator cannot
 * tell whether the group was connected, and a resubmit that did land answers 409. Everything
 * else -- a 400 naming the bad field -- already reads as what went wrong.
 */
export function gitlabProvisionErrorMessage(err: unknown, fallback: string): string {
  const status = (err as { status?: number } | null)?.status;
  const body = (err as { body?: { id?: string; data?: string } | null } | null)?.body;
  if (status === 409 && body?.id === LINKED_TO_OTHER_TENANT)
    return "This GitLab group is connected to another tenant. An instance admin can move it to this tenant.";
  if (status === 409)
    return "This GitLab group is already connected to this tenant. Rotate its credentials for a new webhook secret. If the webhook already works, skip ahead to the remaining setup steps.";
  if (status === 503)
    return "Orchestration is not enabled on this server, so GitLab groups cannot be connected yet.";
  if (status === 403 && body?.id?.startsWith("GITLAB_") && body.data) return body.data;
  if (status === 403) return "Connecting a GitLab group requires admin on this tenant.";
  if (err instanceof TypeError)
    return "The request did not complete, so it is unknown whether the group was connected. If submitting again says the group is already connected to this tenant, rotate its credentials to get a new webhook secret.";
  return err instanceof Error ? err.message : fallback;
}
