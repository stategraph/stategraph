"use client";

import { useCallback, useEffect, useState, type FormEvent } from "react";
import { PageHeader, PageSection, PageSurface } from "@/components/page";
import { CopyButton } from "@/components/ui/copy-button";
import { Timestamp } from "@/components/ui/timestamp";
import { useAuth } from "@/components/auth";
import { isTenantAdmin } from "@/lib/api/capabilities";
import { useTenant } from "@/contexts/TenantContext";
import { useUrlSyncedParam } from "@/hooks";
import {
  createRegistryModule,
  createRegistryNamespace,
  deleteRegistryModule,
  listRegistryModuleReleases,
  listRegistryModules,
  listRegistryNamespaces,
  syncRegistryModule,
  type RegistryModule,
  type RegistryModuleRelease,
  type RegistryNamespace,
} from "@/lib/api/client";
import { registryErrorMessage } from "@/lib/api/registryErrors";
import { track } from "@/lib/analytics";

const inputStyle = {
  backgroundColor: "var(--sg-bg-0)",
  border: "1px solid var(--sg-border)",
  color: "var(--sg-text)",
};
const labelClass = "flex flex-col gap-1 text-xs w-full sm:w-auto";
const fieldClass = "rounded-md px-2 py-1.5 text-sm";
const cellClass = "px-4 py-3 text-sm";
const headClass = "px-4 py-3 text-left text-xs font-medium uppercase";
const actionClass = "rounded px-2 py-1 disabled:opacity-50";
const actionStyle = { border: "1px solid var(--sg-border)", color: "var(--sg-text)" };

function SubmitButton({ busy, disabled, label }: { busy: boolean; disabled: boolean; label: string }) {
  return (
    <button
      type="submit"
      disabled={busy || disabled}
      className="rounded-md px-3 py-1.5 text-sm font-medium disabled:opacity-50 w-full sm:w-auto"
      style={{ backgroundColor: "var(--sg-accent)", color: "var(--sg-bg-0)" }}
    >
      {busy ? `${label}…` : label}
    </button>
  );
}

function SyncStatus({ module }: { module: RegistryModule }) {
  if (module.last_sync_error) {
    return <span style={{ color: "var(--sg-error)" }}>{module.last_sync_error}</span>;
  }
  if (module.last_synced_at) {
    return <Timestamp date={module.last_synced_at} relative />;
  }
  return <span style={{ color: "var(--sg-text-dim)" }}>Not synced yet</span>;
}

function ReleaseNote({ release }: { release: RegistryModuleRelease }) {
  if (release.tag_deleted_at) {
    return <span style={{ color: "var(--sg-warning)" }}>Tag deleted. The release stays.</span>;
  }
  if (release.tag_moved_at) {
    return (
      <span style={{ color: "var(--sg-warning)" }}>
        Tag moved. The release keeps its first commit.
      </span>
    );
  }
  return null;
}

// Keyed by the tenant, so a switch of tenant starts the page with no state of the previous tenant.
export function RegistryContent() {
  const { currentTenant } = useTenant();
  return <TenantRegistry key={currentTenant?.id ?? ""} />;
}

function TenantRegistry() {
  const { user } = useAuth();
  const { currentTenant } = useTenant();
  const tenantId = currentTenant?.id ?? "";
  const canManage = isTenantAdmin(user?.capabilities, currentTenant?.id);

  const [namespaces, setNamespaces] = useState<RegistryNamespace[]>([]);
  const [modules, setModules] = useState<RegistryModule[]>([]);
  const [loading, setLoading] = useState(true);
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  const [selectedId, setSelectedId] = useUrlSyncedParam("module", "");
  const [releases, setReleases] = useState<RegistryModuleRelease[]>([]);
  const [releasesLoading, setReleasesLoading] = useState(false);

  const [newNamespace, setNewNamespace] = useState("");
  const [claiming, setClaiming] = useState(false);

  const [moduleNamespace, setModuleNamespace] = useState("");
  const [moduleName, setModuleName] = useState("");
  const [moduleSystem, setModuleSystem] = useState("");
  const [repository, setRepository] = useState("");
  const [subdir, setSubdir] = useState("");
  const [tagPrefix, setTagPrefix] = useState("");
  const [gitScheme, setGitScheme] = useState("https");
  const [adding, setAdding] = useState(false);

  const refresh = useCallback(async () => {
    if (!tenantId) return;
    setLoading(true);
    try {
      const [ns, ms] = await Promise.all([
        listRegistryNamespaces(tenantId),
        listRegistryModules(tenantId),
      ]);
      setNamespaces(ns);
      setModules(ms);
      setLoaded(true);
      setError(null);
    } catch (e) {
      setError(registryErrorMessage(e, "Failed to load the module registry"));
    } finally {
      setLoading(false);
    }
  }, [tenantId]);

  useEffect(() => {
    void refresh();
  }, [refresh]);

  // A refresh gives a new [modules], so the releases of the selected module load again after it.
  useEffect(() => {
    if (!tenantId || !selectedId || !modules.some((m) => m.id === selectedId)) return;
    let cancelled = false;

    async function loadReleases() {
      setReleasesLoading(true);
      try {
        const found = await listRegistryModuleReleases(tenantId, selectedId);
        if (!cancelled) setReleases(found);
      } catch (e) {
        if (cancelled) return;
        setReleases([]);
        setError(registryErrorMessage(e, "Failed to load the releases"));
      } finally {
        if (!cancelled) setReleasesLoading(false);
      }
    }

    void loadReleases();

    return () => {
      cancelled = true;
    };
  }, [tenantId, selectedId, modules]);

  // A module in the URL counts only when it is a module of this tenant.
  useEffect(() => {
    if (loaded && selectedId && !modules.some((m) => m.id === selectedId)) setSelectedId("");
  }, [loaded, modules, selectedId, setSelectedId]);

  const targetNamespace = moduleNamespace || namespaces[0]?.namespace || "";
  const selected = modules.find((m) => m.id === selectedId) ?? null;

  const withBusy = async (id: string, fn: () => Promise<unknown>) => {
    setBusyId(id);
    setError(null);
    try {
      await fn();
      await refresh();
    } catch (e) {
      setError(registryErrorMessage(e, "Action failed"));
    } finally {
      setBusyId(null);
    }
  };

  const sync = (m: RegistryModule) => withBusy(m.id, () => syncRegistryModule(tenantId, m.id));

  const handleClaim = async (e: FormEvent) => {
    e.preventDefault();
    if (!tenantId || !newNamespace) return;
    setClaiming(true);
    setError(null);
    try {
      const created = await createRegistryNamespace(tenantId, newNamespace.trim());
      track("registry_namespace_claimed", {});
      setNewNamespace("");
      setModuleNamespace(created.namespace);
      await refresh();
    } catch (err) {
      setError(registryErrorMessage(err, "Failed to claim the namespace"));
    } finally {
      setClaiming(false);
    }
  };

  const handleAdd = async (e: FormEvent) => {
    e.preventDefault();
    if (!tenantId || !targetNamespace || !moduleName || !moduleSystem || !repository) return;
    setAdding(true);
    setError(null);
    try {
      const created = await createRegistryModule(tenantId, {
        namespace: targetNamespace,
        name: moduleName.trim(),
        system: moduleSystem.trim(),
        repository: repository.trim(),
        subdir: subdir.trim() || undefined,
        tag_prefix: tagPrefix.trim() || undefined,
        git_scheme: gitScheme,
      });
      track("registry_module_created", { git_scheme: gitScheme });
      setModuleName("");
      setModuleSystem("");
      setRepository("");
      setSubdir("");
      setTagPrefix("");
      await refresh();
      setSelectedId(created.id);
      await sync(created);
    } catch (err) {
      setError(registryErrorMessage(err, "Failed to add the module"));
    } finally {
      setAdding(false);
    }
  };

  const remove = (m: RegistryModule) => {
    if (
      !window.confirm(
        `Delete module "${m.source}"? Its releases are removed, and runs that use it stop resolving it.`
      )
    )
      return;
    if (m.id === selectedId) setSelectedId("");
    void withBusy(m.id, () => deleteRegistryModule(tenantId, m.id));
  };

  return (
    <div className="flex flex-col w-full">
      <PageHeader
        title="Module registry"
        subtitle="Private Terraform and OpenTofu modules. Each version tag of a repository is a release."
      />

      {error && (
        <div
          className="mx-6 my-4 rounded-md px-4 py-2 text-sm"
          style={{
            backgroundColor: "var(--sg-bg-1)",
            color: "var(--sg-error)",
            border: "1px solid var(--sg-border)",
          }}
        >
          {error}
        </div>
      )}

      <PageSection title="Namespaces">
        <PageSurface>
          <div className="flex flex-wrap gap-2 p-4 text-sm" style={{ color: "var(--sg-text)" }}>
            {loading ? (
              <span style={{ color: "var(--sg-text-muted)" }}>Loading…</span>
            ) : namespaces.length === 0 ? (
              <span style={{ color: "var(--sg-text-muted)" }}>
                No namespaces yet. A module lives in a namespace of its tenant.
              </span>
            ) : (
              namespaces.map((n) => (
                <span
                  key={n.namespace}
                  className="rounded px-2 py-1 font-mono text-xs"
                  style={{ border: "1px solid var(--sg-border)" }}
                >
                  {n.namespace}
                </span>
              ))
            )}
          </div>
          {canManage && (
            <form
              className="flex flex-col sm:flex-row sm:items-end gap-3 px-4 pb-4"
              onSubmit={handleClaim}
            >
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Namespace
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="acme"
                  value={newNamespace}
                  onChange={(e) => setNewNamespace(e.target.value)}
                />
              </label>
              <SubmitButton busy={claiming} disabled={!newNamespace.trim()} label="Claim" />
            </form>
          )}
        </PageSurface>
      </PageSection>

      {canManage && namespaces.length > 0 && (
        <PageSection title="Add a module">
          <PageSurface>
            <form
              className="flex flex-col sm:flex-row sm:flex-wrap sm:items-end gap-3 p-4"
              onSubmit={handleAdd}
            >
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Namespace
                <select
                  className={fieldClass}
                  style={inputStyle}
                  value={targetNamespace}
                  onChange={(e) => setModuleNamespace(e.target.value)}
                >
                  {namespaces.map((n) => (
                    <option key={n.namespace} value={n.namespace}>
                      {n.namespace}
                    </option>
                  ))}
                </select>
              </label>
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Name
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="vpc"
                  value={moduleName}
                  onChange={(e) => setModuleName(e.target.value)}
                />
              </label>
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                System
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="aws"
                  value={moduleSystem}
                  onChange={(e) => setModuleSystem(e.target.value)}
                />
              </label>
              <label
                className="flex flex-col gap-1 text-xs w-full sm:flex-1 sm:min-w-[16rem]"
                style={{ color: "var(--sg-text-muted)" }}
              >
                GitHub repository
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="owner/terraform-aws-vpc"
                  value={repository}
                  onChange={(e) => setRepository(e.target.value)}
                />
              </label>
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Folder
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="modules/vpc"
                  value={subdir}
                  onChange={(e) => setSubdir(e.target.value)}
                />
              </label>
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Tag prefix
                <input
                  className={fieldClass}
                  style={inputStyle}
                  placeholder="vpc/"
                  value={tagPrefix}
                  onChange={(e) => setTagPrefix(e.target.value)}
                />
              </label>
              <label className={labelClass} style={{ color: "var(--sg-text-muted)" }}>
                Clone over
                <select
                  className={fieldClass}
                  style={inputStyle}
                  value={gitScheme}
                  onChange={(e) => setGitScheme(e.target.value)}
                >
                  <option value="https">HTTPS</option>
                  <option value="ssh">SSH</option>
                </select>
              </label>
              <SubmitButton
                busy={adding}
                disabled={!moduleName.trim() || !moduleSystem.trim() || !repository.trim()}
                label="Add module"
              />
            </form>
          </PageSurface>
        </PageSection>
      )}

      <PageSection title="Modules">
        <PageSurface>
          {loading ? (
            <p className="p-4 text-sm" style={{ color: "var(--sg-text-muted)" }}>
              Loading…
            </p>
          ) : modules.length === 0 ? (
            <p className="p-4 text-sm" style={{ color: "var(--sg-text-muted)" }}>
              No modules yet.
            </p>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full">
                <thead>
                  <tr style={{ borderBottom: "1px solid var(--sg-border)" }}>
                    {["Source", "Repository", "Last sync", ""].map((h) => (
                      <th key={h} className={headClass} style={{ color: "var(--sg-text-muted)" }}>
                        {h}
                      </th>
                    ))}
                  </tr>
                </thead>
                <tbody>
                  {modules.map((m) => (
                    <tr
                      key={m.id}
                      style={{
                        borderBottom: "1px solid var(--sg-border)",
                        backgroundColor: m.id === selectedId ? "var(--sg-bg-1)" : undefined,
                      }}
                    >
                      <td className={cellClass} style={{ color: "var(--sg-text)" }}>
                        <span className="inline-flex items-center gap-2 font-mono text-xs">
                          {m.source}
                          <CopyButton text={m.source} title="Copy source" />
                        </span>
                      </td>
                      <td className={cellClass} style={{ color: "var(--sg-text-muted)" }}>
                        <span className="font-mono text-xs">
                          {m.repository}
                          {m.subdir ? `//${m.subdir}` : ""}
                        </span>
                        {m.tag_prefix && (
                          <span className="block text-xs">Tags {m.tag_prefix}v1.2.3</span>
                        )}
                      </td>
                      <td className={cellClass}>
                        <SyncStatus module={m} />
                      </td>
                      <td className={cellClass}>
                        <div className="flex flex-wrap gap-2 text-xs">
                          <button
                            onClick={() => setSelectedId(m.id === selectedId ? "" : m.id)}
                            className={actionClass}
                            style={actionStyle}
                          >
                            Releases
                          </button>
                          {canManage && (
                            <>
                              <button
                                onClick={() => sync(m)}
                                disabled={busyId === m.id}
                                className={actionClass}
                                style={actionStyle}
                              >
                                {busyId === m.id ? "Syncing…" : "Sync now"}
                              </button>
                              <button
                                onClick={() => remove(m)}
                                disabled={busyId === m.id}
                                className={actionClass}
                                style={{ ...actionStyle, color: "var(--sg-error)" }}
                              >
                                Delete
                              </button>
                            </>
                          )}
                        </div>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </PageSurface>
      </PageSection>

      {selected && (
        <PageSection title={`Releases of ${selected.source}`}>
          <PageSurface>
            {releasesLoading || busyId === selected.id ? (
              <p className="p-4 text-sm" style={{ color: "var(--sg-text-muted)" }}>
                {busyId === selected.id ? "Syncing…" : "Loading…"}
              </p>
            ) : releases.length === 0 ? (
              <p className="p-4 text-sm" style={{ color: "var(--sg-text-muted)" }}>
                No releases yet. Push a version tag such as {selected.tag_prefix}v1.0.0, then sync.
              </p>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full">
                  <thead>
                    <tr style={{ borderBottom: "1px solid var(--sg-border)" }}>
                      {["Version", "Tag", "Commit", "First seen", ""].map((h) => (
                        <th key={h} className={headClass} style={{ color: "var(--sg-text-muted)" }}>
                          {h}
                        </th>
                      ))}
                    </tr>
                  </thead>
                  <tbody>
                    {releases.map((r) => (
                      <tr key={r.version} style={{ borderBottom: "1px solid var(--sg-border)" }}>
                        <td className={cellClass} style={{ color: "var(--sg-text)" }}>
                          {r.version}
                        </td>
                        <td className={cellClass} style={{ color: "var(--sg-text-muted)" }}>
                          <span className="font-mono text-xs">{r.tag}</span>
                        </td>
                        <td className={cellClass} style={{ color: "var(--sg-text-muted)" }}>
                          <span className="font-mono text-xs" title={r.commit_sha}>
                            {r.commit_sha.slice(0, 12)}
                          </span>
                        </td>
                        <td className={cellClass} style={{ color: "var(--sg-text-muted)" }}>
                          <Timestamp date={r.first_seen_at} relative />
                        </td>
                        <td className={cellClass}>
                          <ReleaseNote release={r} />
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </PageSurface>
        </PageSection>
      )}
    </div>
  );
}
