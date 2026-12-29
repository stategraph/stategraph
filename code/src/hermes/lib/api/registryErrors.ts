/**
 * The sentences the module registry page shows for a refused claim, module, or deletion, keyed on
 * the id of the server's error response. A refusal without a known id falls back to the thrown
 * message, then to [fallback].
 */

const MESSAGES: Record<string, string> = {
  REGISTRY_NAMESPACE_TAKEN: "That namespace is taken.",
  REGISTRY_NAMESPACE_NOT_FOUND: "This tenant does not hold that namespace. Claim it first.",
  REGISTRY_NAMESPACE_IN_USE: "That namespace has modules. Delete them first.",
  REGISTRY_REPOSITORY_NOT_FOUND:
    "No GitHub installation of this tenant has that repository. Check the owner and name.",
  REGISTRY_MODULE_EXISTS: "A module with that namespace, name, and system exists.",
};

export function registryErrorMessage(err: unknown, fallback: string): string {
  const body = (err as { body?: { id?: unknown; data?: unknown } } | null)?.body;
  const id = typeof body?.id === "string" ? body.id : undefined;
  if (id && id in MESSAGES) return MESSAGES[id];
  if (id === "REGISTRY_INVALID" && typeof body?.data === "string") return `Invalid ${body.data}.`;
  return err instanceof Error ? err.message : fallback;
}
