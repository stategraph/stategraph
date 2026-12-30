/**
 * Tests for the module registry page's refusal messages.
 * Run with: npx tsx lib/api/registryErrors.test.ts
 */

import { registryErrorMessage } from "./registryErrors";

console.log("🧪 Testing module registry messages\n");
console.log("=".repeat(60));

let passed = 0;
let failed = 0;

interface TestCase {
  name: string;
  fn: () => boolean;
}

/** Build an error shaped like the one thrown by `fetchAPI`. */
function apiError(status: number, id: string, data?: string): unknown {
  return Object.assign(new Error(`API error: ${status} - ${id}: ${data ?? ""}`), {
    status,
    body: { id, data },
  });
}

const tests: TestCase[] = [
  {
    name: "a taken namespace gets a sentence of its own",
    fn: () =>
      registryErrorMessage(apiError(409, "REGISTRY_NAMESPACE_TAKEN"), "x") ===
      "That namespace is taken.",
  },
  {
    name: "an unknown repository points at its path",
    fn: () =>
      registryErrorMessage(apiError(400, "REGISTRY_REPOSITORY_NOT_FOUND"), "x").includes(
        "Check its path"
      ),
  },
  {
    name: "a server without GitLab says so",
    fn: () =>
      registryErrorMessage(apiError(400, "REGISTRY_GITLAB_NOT_CONFIGURED"), "x") ===
      "GitLab is not configured on this server.",
  },
  {
    name: "a GitLab group that cannot be read points at its access token",
    fn: () =>
      registryErrorMessage(apiError(502, "REGISTRY_GITLAB_UNAVAILABLE"), "x").includes(
        "Check the access token"
      ),
  },
  {
    name: "a namespace of no tenant asks for a claim first",
    fn: () =>
      registryErrorMessage(apiError(400, "REGISTRY_NAMESPACE_NOT_FOUND"), "x").includes(
        "Claim it first"
      ),
  },
  {
    name: "a namespace with modules asks to delete them first",
    fn: () =>
      registryErrorMessage(apiError(409, "REGISTRY_NAMESPACE_IN_USE"), "x") ===
      "That namespace has modules. Delete them first.",
  },
  {
    name: "an invalid field reads back the server's rule",
    fn: () =>
      registryErrorMessage(apiError(400, "REGISTRY_INVALID", "system: lower case letters"), "x") ===
      "Invalid system: lower case letters.",
  },
  {
    name: "an unknown id reports what threw",
    fn: () => {
      const err = apiError(500, "SOMETHING_ELSE");
      return registryErrorMessage(err, "x") === (err as Error).message;
    },
  },
  {
    name: "a non-Error throw falls back",
    fn: () =>
      registryErrorMessage({ oops: true }, "Failed to add the module") ===
        "Failed to add the module" && registryErrorMessage(null, "fallback") === "fallback",
  },
];

tests.forEach((test) => {
  try {
    if (test.fn()) {
      console.log(`✅ PASS: ${test.name}`);
      passed++;
    } else {
      console.log(`❌ FAIL: ${test.name}`);
      failed++;
    }
  } catch (error) {
    console.log(`❌ FAIL: ${test.name} (threw error: ${error})`);
    failed++;
  }
});

console.log("\n" + "=".repeat(60));
console.log(`\n📊 Results: ${passed} passed, ${failed} failed out of ${tests.length} tests`);

process.exit(failed > 0 ? 1 : 0);
