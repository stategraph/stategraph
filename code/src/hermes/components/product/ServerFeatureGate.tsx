"use client";

import { useEffect, type ReactNode } from "react";
import { usePathname } from "next/navigation";

import { serverFeatureGate } from "@/config/products";
import { useDeepLinkRouter, useServerFeatures } from "@/hooks";

/** Renders the page. A route under an area this server does not run renders nothing and goes to
 *  Home. */
export function ServerFeatureGate({ children }: { children: ReactNode }) {
  const pathname = usePathname();
  const router = useDeepLinkRouter();
  const gate = serverFeatureGate(pathname, useServerFeatures());

  useEffect(() => {
    if (gate === "off") router.replace("/");
  }, [gate, router]);

  if (gate !== "open") return null;
  return <>{children}</>;
}
