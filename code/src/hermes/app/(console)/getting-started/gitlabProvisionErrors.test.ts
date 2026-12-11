import assert from "node:assert";
import { gitlabProvisionConflictInTenant, gitlabProvisionErrorMessage } from "./gitlabProvisionErrors";

let failures = 0;
function test(name: string, fn: () => void) {
  try {
    fn();
    console.log(`ok - ${name}`);
  } catch (e) {
    failures++;
    console.error(`FAIL - ${name}\n  ${e instanceof Error ? e.message : e}`);
  }
}

/** Build an error shaped like the one thrown by `fetchAPI`. */
function apiError(status: number, message: string, body: unknown = null): unknown {
  return Object.assign(new Error(message), { status, body });
}

const message = (err: unknown) => gitlabProvisionErrorMessage(err, "Failed to create the installation.");

test("409 for a group in this tenant points at rotating the credentials or skipping ahead", () => {
  const data = "This GitLab group is already connected to this tenant.";
  const err = apiError(409, `API error: 409 Conflict - GITLAB_ALREADY_PROVISIONED: ${data}`, {
    id: "GITLAB_ALREADY_PROVISIONED",
    data,
  });
  const m = message(err);
  assert.ok(m.includes("already connected to this tenant"));
  assert.ok(m.includes("Rotate its credentials"));
  assert.ok(m.includes("skip ahead"));
  assert.ok(!m.includes("instance admin"));
  assert.equal(gitlabProvisionConflictInTenant(err), true);
});

test("409 for a group in another tenant offers neither rotation nor resume", () => {
  const data = "This GitLab group is connected to another tenant.";
  const err = apiError(409, `API error: 409 Conflict - GITLAB_LINKED_TO_OTHER_TENANT: ${data}`, {
    id: "GITLAB_LINKED_TO_OTHER_TENANT",
    data,
  });
  const m = message(err);
  assert.ok(m.includes("connected to another tenant"));
  assert.ok(m.includes("instance admin"));
  assert.ok(!m.includes("otate"));
  assert.ok(!m.includes("skip ahead"));
  assert.equal(gitlabProvisionConflictInTenant(err), false);
});

test("only a 409 is a conflict in this tenant", () => {
  assert.equal(gitlabProvisionConflictInTenant(apiError(403, "API error: 403 Forbidden")), false);
  assert.equal(gitlabProvisionConflictInTenant(new TypeError("Failed to fetch")), false);
  assert.equal(gitlabProvisionConflictInTenant(null), false);
});

test("503 says orchestration is off", () => {
  assert.ok(
    message(apiError(503, "API error: 503 Service Unavailable - PROVISIONING_UNAVAILABLE: ...")).includes(
      "not enabled on this server"
    )
  );
});

test("403 names the missing capability, even with no body", () => {
  assert.ok(message(apiError(403, "API error: 403 Forbidden")).includes("requires admin"));
});

test("403 from the GitLab access check keeps the server's words", () => {
  const data = "The user of the access token must have the Maintainer or Owner role in this GitLab group.";
  assert.equal(
    message(
      apiError(403, `API error: 403 Forbidden - GITLAB_GROUP_ACCESS_INSUFFICIENT: ${data}`, {
        id: "GITLAB_GROUP_ACCESS_INSUFFICIENT",
        data,
      })
    ),
    data
  );
});

test("403 for tenant membership still names the missing capability", () => {
  assert.ok(
    message(
      apiError(403, "API error: 403 Forbidden - TENANT_MEMBERSHIP_REQUIRED", { id: "TENANT_MEMBERSHIP_REQUIRED" })
    ).includes("requires admin")
  );
});

test("400 keeps the server's words, which name the bad field", () => {
  const m =
    "API error: 400 Bad Request - GITLAB_PROVISION_INVALID: group_id must be a positive integer; name and access_token are required.";
  assert.equal(message(apiError(400, m)), m);
});

test("a network fault says the group may already be connected", () => {
  const m = message(new TypeError("Failed to fetch"));
  assert.ok(m.includes("unknown whether the group was connected"));
  assert.ok(m.includes("rotate its credentials"));
});

test("a status-less failure still reports what threw", () => {
  assert.equal(message(new Error("Failed to fetch")), "Failed to fetch");
});

test("a non-Error throw falls back rather than rendering as [object Object]", () => {
  assert.equal(message({ oops: true }), "Failed to create the installation.");
  assert.equal(message(null), "Failed to create the installation.");
});

if (failures > 0) process.exit(1);
