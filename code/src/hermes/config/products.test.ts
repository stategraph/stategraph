import assert from "node:assert";
import { readdirSync, readFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import {
  accountNav,
  getProductByHref,
  getProductById,
  isStateAreaNav,
  mainNav,
  navEntryActive,
  navForFeatures,
  navForMode,
  serverFeatureGate,
  stateAreaForRoute,
  type NavEntry,
  type ProductId,
} from "./products";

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

const allNav: NavEntry[] = [...mainNav, ...accountNav];

/** Assert a pathname lights exactly one nav entry, the expected one. */
function litBy(pathname: string, expectedId: string) {
  const lit = allNav.filter((e) => navEntryActive(e, pathname)).map((e) => e.product.id);
  assert.deepEqual(lit, [expectedId], `${pathname} lit ${JSON.stringify(lit)}`);
}

test("every route lights exactly one nav entry", () => {
  litBy("/", "home");
  litBy("/orchestration", "orchestration");
  // Orchestration screens are its nav children
  litBy("/pull-requests", "orchestration");
  litBy("/repositories", "orchestration");
  litBy("/repositories/detail", "orchestration");
  litBy("/workspaces", "orchestration");
  litBy("/workspaces/detail", "orchestration");
  litBy("/audit", "orchestration");
  litBy("/drift", "orchestration");
  // Orchestration hosts the runs routes as standalone pages
  litBy("/runs", "orchestration");
  litBy("/runs/wm", "orchestration");
  litBy("/runs/detail", "orchestration");
  // ...and the Stacks screen with its per-stack page
  litBy("/stacks", "orchestration");
  litBy("/stacks/detail", "orchestration");
  // Inventory screens are its nav children
  litBy("/instances", "inventory");
  litBy("/states", "inventory");
  litBy("/states/detail", "inventory");
  litBy("/modules", "inventory");
  litBy("/types", "inventory");
  litBy("/gap-analysis", "inventory");
  litBy("/inventory", "inventory");
  // Insights
  litBy("/timeline", "insights");
  litBy("/state-changes", "insights");
  litBy("/timeline/detail", "insights");
  litBy("/search", "insights");
  litBy("/blast-radius", "insights");
  litBy("/graph-explorer", "insights");
  litBy("/insights", "insights");
  // Analyze — /dashboard (viewer) and /dashboards (index) are distinct routes
  litBy("/query", "analyze");
  litBy("/dashboards", "analyze");
  litBy("/dashboard", "analyze");
  litBy("/visualization", "analyze");
  litBy("/analyze", "analyze");
  // Security
  litBy("/security", "security");
  litBy("/security/findings", "security");
  litBy("/security/findings/detail", "security");
  // Costs
  litBy("/costs", "costs");
  litBy("/cost-overview", "costs");
  litBy("/cost-explorer", "costs");
  litBy("/cost-analysis", "costs");
  litBy("/cost-budgets", "costs");
  litBy("/cost-policies", "costs");
  litBy("/cost-optimization", "costs");
  litBy("/billing-connections", "costs");
  // Footer
  litBy("/getting-started", "getting-started");
  litBy("/support", "support");
  litBy("/settings", "settings");
  litBy("/migrate-stategraph", "getting-started");
});

test("every main nav product has a sidebar tagline", () => {
  // The sidebar renders a second line under each main nav label; a product
  // added to mainNav without one shows up as a bare single-line row.
  const missing = mainNav.filter((e) => !e.product.navTagline).map((e) => e.product.id);
  assert.deepEqual(missing, [], `mainNav entries without navTagline: ${missing.join(", ")}`);
});

test("prefix matching respects segment boundaries", () => {
  // A hypothetical /insight route must not light Insights, and /statesman
  // must not light States.
  const insights = mainNav.find((e) => e.product.id === "insights")!;
  const inventory = mainNav.find((e) => e.product.id === "inventory")!;
  assert.equal(navEntryActive(insights, "/insight"), false);
  // /statesman must not light Inventory via its States child.
  assert.equal(navEntryActive(inventory, "/statesman"), false);
  assert.equal(navEntryActive(inventory, "/states/inspect"), true);
});

test("every console route directory is lit or explicitly exempt", () => {
  // Routes that deliberately light no nav entry. Adding a route directory
  // without either wiring it into mainNav/accountNav or listing it here
  // fails this test.
  const exempt = new Set([
    "/home", // pure redirect to "/"; the sidebar links to "/" only
    "/provision", // reached from the migrate flow, not the sidebar
  ]);
  const consoleDir = join(__dirname, "..", "app", "(console)");
  const routes = readdirSync(consoleDir, { withFileTypes: true })
    .filter((d) => d.isDirectory() && existsSync(join(consoleDir, d.name, "page.tsx")))
    .map((d) => `/${d.name}`);
  assert.ok(routes.length > 20, `suspiciously few routes found: ${routes.length}`);
  for (const route of routes) {
    const lit = allNav.filter((e) => navEntryActive(e, route)).map((e) => e.product.id);
    if (exempt.has(route)) {
      assert.deepEqual(lit, [], `${route} is exempt but lights ${JSON.stringify(lit)} — remove it from the list`);
    } else {
      assert.equal(lit.length, 1, `${route} lights ${JSON.stringify(lit)} (want exactly one; add nav wiring or an exemption)`);
    }
  }
});

test("area child routes light exactly one child", () => {
  const childLit = (areaId: string, pathname: string): string[] => {
    const area = mainNav.find((e) => e.product.id === areaId)!;
    return area.children!.filter((c) => navEntryActive(c, pathname)).map((c) => c.product.id);
  };
  const cases: Array<[string, string, string]> = [
    ["orchestration", "/runs", "runs"],
    ["orchestration", "/runs/wm", "runs"],
    ["orchestration", "/pull-requests/detail", "pull-requests"],
    ["orchestration", "/stacks", "stacks"],
    ["orchestration", "/stacks/detail", "stacks"],
    ["orchestration", "/repositories", "repositories"],
    ["orchestration", "/registry", "registry"],
    ["orchestration", "/workspaces/detail", "workspaces"],
    ["orchestration", "/drift", "drift"],
    ["orchestration", "/audit", "audit"],
    ["inventory", "/instances", "instances"],
    ["inventory", "/states", "states"],
    ["inventory", "/states/detail", "states"],
    ["inventory", "/modules", "modules"],
    ["inventory", "/types", "types"],
    ["inventory", "/gap-analysis", "gap-analysis"],
    ["insights", "/timeline", "timeline"],
    ["insights", "/timeline/detail", "timeline"],
    ["insights", "/state-changes", "state-changes"],
    ["insights", "/search", "search"],
    ["insights", "/blast-radius", "blast-radius"],
    ["insights", "/graph-explorer", "graph-explorer"],
    ["analyze", "/query", "query"],
    ["analyze", "/dashboards", "dashboards"],
    // The dashboard viewer and the chart builder highlight the Dashboards child.
    ["analyze", "/dashboard", "dashboards"],
    ["analyze", "/visualization", "dashboards"],
    ["security", "/security/overview", "security-overview"],
    ["security", "/security/findings", "security-findings"],
    ["security", "/security/findings/detail", "security-findings"],
    ["costs", "/cost-overview", "cost-overview"],
    ["costs", "/cost-explorer", "cost-explorer"],
    ["costs", "/cost-analysis", "cost-analysis"],
    ["costs", "/cost-budgets", "cost-budgets"],
    ["costs", "/cost-policies", "cost-policies"],
    ["costs", "/cost-optimization", "cost-optimization"],
    ["costs", "/billing-connections", "billing-connections"],
  ];
  for (const [areaId, pathname, expectedId] of cases) {
    assert.deepEqual(
      childLit(areaId, pathname),
      [expectedId],
      `${pathname} lit ${JSON.stringify(childLit(areaId, pathname))}`
    );
  }
  // A hub redirect URL lights the area, never a child.
  for (const [areaId, hub] of [
    ["orchestration", "/orchestration"],
    ["inventory", "/inventory"],
    ["insights", "/insights"],
    ["analyze", "/analyze"],
    ["costs", "/costs"],
  ] as Array<[string, string]>) {
    assert.equal(childLit(areaId, hub).length, 0, `${hub} lit a child`);
  }
});

test("getProductByHref resolves nested routes to the most specific product", () => {
  assert.equal(getProductByHref("/security")?.id, "security");
  assert.equal(getProductByHref("/security/overview")?.id, "security-overview");
  assert.equal(getProductByHref("/security/findings")?.id, "security-findings");
  assert.equal(getProductByHref("/security/findings/detail")?.id, "security-findings");
  assert.equal(getProductByHref("/dashboards")?.id, "dashboards");
  assert.equal(getProductByHref("/")?.id, "home");
  assert.equal(getProductByHref("/insights")?.id, "insights");
  // Orchestration screens resolve to their own product, so the breadcrumb
  // names the screen instead of the area.
  assert.equal(getProductByHref("/runs/wm")?.id, "runs");
  assert.equal(getProductByHref("/workspaces/detail")?.id, "workspaces");
  assert.equal(getProductByHref("/stacks/detail")?.id, "stacks");
  assert.equal(getProductByHref("/state-changes")?.id, "state-changes");
});

test("getProductByHref falls back to the nav entry hosting a standalone route", () => {
  // No product has these hrefs; the owning area's activeFor claims them.
  assert.equal(getProductByHref("/migrate-stategraph")?.id, "getting-started");
  assert.equal(getProductByHref("/no-such-route"), undefined);
});

test("every painted-door page belongs to a coming_soon product", () => {
  // A painted door renders an unbuilt product; an "available" status drops
  // its Coming Soon badge and presents it as shipped (#1683).
  const consoleDir = join(__dirname, "..", "app", "(console)");
  const files = readdirSync(consoleDir, { withFileTypes: true })
    .filter((d) => d.isDirectory())
    .flatMap((d) => ["content.tsx", "page.tsx"].map((f) => join(consoleDir, d.name, f)))
    .filter((f) => existsSync(f) && readFileSync(f, "utf8").includes("<PaintedDoorPage"));
  assert.ok(files.length >= 3, `suspiciously few painted doors: ${files.length}`);
  for (const f of files) {
    const id = readFileSync(f, "utf8").match(/getProductById\("([^"]+)"\)/)?.[1];
    assert.ok(id, `${f} renders PaintedDoorPage without getProductById`);
    assert.equal(getProductById(id as ProductId)?.status, "coming_soon", `${id} renders a painted door but is not coming_soon`);
  }
});

test("the state areas are exactly the five that read a tenant's states", () => {
  const ids = (entries: NavEntry[]) => entries.filter(isStateAreaNav).map((e) => e.product.id);
  const areas = ["inventory", "insights", "analyze", "security", "costs"];
  assert.deepEqual(ids(mainNav), areas);
  assert.deepEqual(ids(navForMode(mainNav, "COMMUNISM")), areas);
  assert.deepEqual(ids(accountNav), []);
  for (const id of ["home", "orchestration", "getting-started"]) {
    const entry = mainNav.find((e) => e.product.id === id)!;
    assert.equal(isStateAreaNav(entry), false, `${id} is a state area`);
  }
});

test("a route belongs to the state area whose own or screen href it matches", () => {
  const cases: Array<[string, string, string]> = [
    ["/inventory", "inventory", "inventory"],
    ["/instances", "inventory", "instances"],
    ["/states", "inventory", "states"],
    ["/states/detail", "inventory", "states"],
    ["/modules", "inventory", "modules"],
    ["/types", "inventory", "types"],
    ["/gap-analysis", "inventory", "gap-analysis"],
    ["/insights", "insights", "insights"],
    ["/timeline/detail", "insights", "timeline"],
    ["/state-changes", "insights", "state-changes"],
    ["/search", "insights", "search"],
    ["/blast-radius", "insights", "blast-radius"],
    ["/graph-explorer", "insights", "graph-explorer"],
    ["/analyze", "analyze", "analyze"],
    ["/query", "analyze", "query"],
    ["/dashboards", "analyze", "dashboards"],
    ["/security", "security", "security"],
    ["/security/overview", "security", "security-overview"],
    ["/security/findings/detail", "security", "security-findings"],
    ["/costs", "costs", "costs"],
    ["/cost-overview", "costs", "cost-overview"],
    ["/cost-explorer", "costs", "cost-explorer"],
    ["/cost-analysis", "costs", "cost-analysis"],
    ["/billing-connections", "costs", "billing-connections"],
  ];
  for (const [pathname, area, screen] of cases) {
    assert.deepEqual(stateAreaForRoute(pathname), { area, screen }, pathname);
  }
});

test("routes outside the state areas, coming-soon screens and the routes a screen hosts belong to none", () => {
  for (const pathname of [
    "/",
    "/orchestration",
    "/runs",
    "/drift",
    "/getting-started",
    "/migrate-stategraph",
    "/settings",
    "/support",
    "/cost-budgets",
    "/cost-policies",
    "/cost-optimization",
    "/dashboard",
    "/visualization",
    "/statesman",
  ]) {
    assert.equal(stateAreaForRoute(pathname), null, pathname);
  }
});

const ALL_ON = { security: true, costs: true, registry: true };
const SECURITY_OFF = { security: false, costs: true, registry: true };
const COSTS_OFF = { security: true, costs: false, registry: true };
const REGISTRY_OFF = { security: true, costs: true, registry: false };
const ALL_OFF = { security: false, costs: false, registry: false };

test("the sidebar lists Security and Costs only when the server runs them", () => {
  const ids = (entries: NavEntry[]) => entries.map((e) => e.product.id);
  const without = (...gone: string[]) => ids(mainNav).filter((id) => !gone.includes(id));
  assert.deepEqual(ids(navForFeatures(mainNav, ALL_ON)), ids(mainNav));
  assert.deepEqual(ids(navForFeatures(mainNav, SECURITY_OFF)), without("security"));
  assert.deepEqual(ids(navForFeatures(mainNav, COSTS_OFF)), without("costs"));
  assert.deepEqual(ids(navForFeatures(mainNav, ALL_OFF)), without("security", "costs"));
  assert.deepEqual(ids(navForFeatures(mainNav, null)), without("security", "costs"));
  assert.deepEqual(ids(navForFeatures(accountNav, ALL_OFF)), ids(accountNav));
});

const SECURITY_ROUTES = [
  "/security",
  "/security/overview",
  "/security/findings",
  "/security/findings/detail",
];
const COSTS_ROUTES = [
  "/costs",
  "/cost-overview",
  "/cost-explorer",
  "/cost-analysis",
  "/cost-budgets",
  "/cost-policies",
  "/cost-optimization",
  "/billing-connections",
];

test("every route under an area the server does not run is off", () => {
  for (const pathname of SECURITY_ROUTES) {
    assert.equal(serverFeatureGate(pathname, SECURITY_OFF), "off", pathname);
    assert.equal(serverFeatureGate(pathname, COSTS_OFF), "open", pathname);
    assert.equal(serverFeatureGate(pathname, ALL_ON), "open", pathname);
  }
  for (const pathname of COSTS_ROUTES) {
    assert.equal(serverFeatureGate(pathname, COSTS_OFF), "off", pathname);
    assert.equal(serverFeatureGate(pathname, SECURITY_OFF), "open", pathname);
    assert.equal(serverFeatureGate(pathname, ALL_ON), "open", pathname);
  }
});

test("a Security or Costs route is pending until the server has answered", () => {
  for (const pathname of [...SECURITY_ROUTES, ...COSTS_ROUTES]) {
    assert.equal(serverFeatureGate(pathname, null), "pending", pathname);
  }
});

test("routes outside Security and Costs are open whatever the server runs", () => {
  for (const pathname of [
    "/",
    "/orchestration",
    "/runs",
    "/instances",
    "/states/detail",
    "/timeline",
    "/query",
    "/getting-started",
    "/settings",
    "/support",
    "/securityx",
    "/cost",
  ]) {
    for (const features of [ALL_ON, ALL_OFF, null]) {
      assert.equal(serverFeatureGate(pathname, features), "open", pathname);
    }
  }
});

test("the Orchestration area lists the module registry only when the server runs it", () => {
  const orchestrationChildren = (features: typeof ALL_ON | null) =>
    navForFeatures(mainNav, features)
      .find((e) => e.product.id === "orchestration")!
      .children!.map((c) => c.product.id);
  assert.ok(orchestrationChildren(ALL_ON).includes("registry"));
  assert.ok(!orchestrationChildren(REGISTRY_OFF).includes("registry"));
  assert.ok(!orchestrationChildren(null).includes("registry"));
  assert.deepEqual(
    orchestrationChildren(REGISTRY_OFF),
    orchestrationChildren(ALL_ON).filter((id) => id !== "registry"),
  );
});

test("the module registry route is off when the server does not run it", () => {
  assert.equal(serverFeatureGate("/registry", REGISTRY_OFF), "off");
  assert.equal(serverFeatureGate("/registry", null), "pending");
  assert.equal(serverFeatureGate("/registry", ALL_ON), "open");
  assert.equal(serverFeatureGate("/repositories", REGISTRY_OFF), "open");
  assert.equal(serverFeatureGate("/orchestration", REGISTRY_OFF), "open");
});

test("every Security and Costs screen in the sidebar is covered by the gate", () => {
  for (const id of ["security", "costs"] as const) {
    const area = mainNav.find((e) => e.product.id === id)!;
    for (const node of [area, ...(area.children ?? [])]) {
      assert.equal(serverFeatureGate(node.product.href, ALL_OFF), "off", node.product.href);
    }
  }
});

if (failures > 0) process.exit(1);
