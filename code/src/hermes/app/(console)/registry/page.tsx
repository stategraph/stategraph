"use client";

import { Suspense } from "react";
import { PageLoading } from "@/components/page";
import { RegistryContent } from "./content";

export default function RegistryPage() {
  return (
    <Suspense fallback={<PageLoading label="module registry" />}>
      <RegistryContent />
    </Suspense>
  );
}
