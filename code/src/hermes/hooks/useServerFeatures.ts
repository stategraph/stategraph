"use client";

import { useMemo } from "react";

import type { ServerFeatures } from "@/config/products";
import { useCapabilities } from "./useCapabilities";

/** The areas and screens this server runs, or `null` until the capabilities have loaded. */
export function useServerFeatures(): ServerFeatures | null {
  const { capabilities } = useCapabilities();
  const costs = capabilities?.costs?.enabled;
  const security = capabilities?.security?.enabled;
  const registry = capabilities?.registry?.enabled;
  const loaded = capabilities !== null;
  return useMemo(
    () =>
      loaded
        ? { costs: costs === true, security: security === true, registry: registry === true }
        : null,
    [loaded, costs, security, registry],
  );
}
