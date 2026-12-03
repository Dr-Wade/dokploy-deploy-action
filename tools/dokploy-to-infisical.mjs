#!/usr/bin/env node
// Move the values typed into one Dokploy application's (or compose's) env into one Infisical
// folder, then replace each of them in Dokploy with its vault reference. Run once per app and
// environment, by a person, when an app moves to Infisical; afterwards the action's Infisical
// inputs keep the env equal to the folder.
//
//   DOKPLOY_URL=… DOKPLOY_TOKEN=… INFISICAL_TOKEN=… node tools/dokploy-to-infisical.mjs \
//     --type application --id <dokploy id> \
//     --infisical-url https://infisical.example.com --project <id> --environment production \
//     --path /my-app/api --provider infisical-production [--dry-run] [--overwrite]
//
// INFISICAL_TOKEN: a token that can write the folder (`infisical login`, then
// `infisical user get token --plain`), or INFISICAL_CLIENT_ID / INFISICAL_CLIENT_SECRET of a
// machine identity with write access.
//
// What it promises:
// - Prints names only. Values go from Dokploy's API to Infisical's API in memory.
// - Refuses a key Infisical already holds with a different value (--overwrite replaces it), a
//   duplicate key, and writes nothing to Dokploy unless every secret reached Infisical.
// - Rewrites only the moved assignments in Dokploy's env; comments and other references stay.
// - Keeps the env as it was in a mode-600 file and prints its path: delete it once the app
//   has deployed on references.
// - Leaves build args and build secrets alone (they're build-time, and named here if present).
import { mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { parseEnv, planMove } from "./env-text.mjs";

const { values: o } = parseArgs({
    options: {
        type: { type: "string", default: "application" },
        id: { type: "string" },
        "infisical-url": { type: "string" },
        project: { type: "string" },
        environment: { type: "string" },
        path: { type: "string", default: "/" },
        provider: { type: "string" },
        "dry-run": { type: "boolean" },
        overwrite: { type: "boolean" },
    },
});
const fail = (m) => { console.error(m); process.exit(1); };
for (const k of ["id", "infisical-url", "project", "environment", "provider"]) if (!o[k]) fail(`--${k} is required.`);
if (!["application", "compose"].includes(o.type)) fail("--type is application or compose.");
const { DOKPLOY_URL, DOKPLOY_TOKEN } = process.env;
if (!DOKPLOY_URL || !DOKPLOY_TOKEN) fail("DOKPLOY_URL and DOKPLOY_TOKEN are required.");
const folder = ("/" + o.path.replace(/^\/+|\/+$/g, "")).replace(/^\/$/, "/");
const where = `${o.environment}:${folder}`;
const inf = o["infisical-url"].replace(/\/+$/, "");
const idField = o.type === "compose" ? "composeId" : "applicationId";

async function call(url, init, what) {
    const res = await fetch(url, init);
    // Never print a response body: it may hold values. A refused read is the exception: its body is
    // an error such as Infisical's "Folder with path '/x' in environment 'staging' was not found",
    // and only its `message` is printed. A write's error is never printed: it could quote the input.
    if (!res.ok) fail(`${what} answered ${res.status}.${(init.method ?? "GET") === "GET" ? await reason(res) : ""}`);
    return res.status === 204 ? null : res.json();
}
async function reason(res) {
    const err = await res.json().catch(() => null);
    const message = typeof err?.message === "string" && ("error" in err || "statusCode" in err) ? err.message : "";
    return message ? ` ${message.slice(0, 300)}` : "";
}
const dokploy = (path, init = {}) => call(`${DOKPLOY_URL.replace(/\/+$/, "")}/api/${path}`, {
    ...init, headers: { "x-api-key": DOKPLOY_TOKEN, "content-type": "application/json" },
}, `Dokploy ${path.split("?")[0]}`);

let token = process.env.INFISICAL_TOKEN;
if (!token) {
    const { INFISICAL_CLIENT_ID: clientId, INFISICAL_CLIENT_SECRET: clientSecret } = process.env;
    if (!clientId || !clientSecret) fail("INFISICAL_TOKEN, or INFISICAL_CLIENT_ID and INFISICAL_CLIENT_SECRET, is required.");
    token = (await call(`${inf}/api/v1/auth/universal-auth/login`, {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ clientId, clientSecret }),
    }, "Infisical login")).accessToken;
}
const infisical = (path, init = {}) => call(`${inf}/api/v4/${path}`, {
    ...init, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
}, `Infisical ${init.method ?? "GET"} ${path.split("?")[0]}`);

// ── read both sides ──────────────────────────────────────────────────────────────────────────
const app = await dokploy(`${o.type}.one?${new URLSearchParams({ [idField]: o.id })}`);
const env = parseEnv(app.env ?? "");
const q = new URLSearchParams({
    projectId: o.project, environment: o.environment, secretPath: folder,
    viewSecretValue: "true", expandSecretReferences: "false", includeImports: "false",
});
const listed = await infisical(`secrets?${q}`);
const existing = new Map(listed.secrets.map((s) => [s.secretKey, s.secretValue]));

const plan = planMove(env, existing, { provider: o.provider, folder, overwrite: o.overwrite });
const say = (label, names) => names.length && console.log(`${label}: ${names.join(", ")}`);
say("to create in Infisical", plan.create.map((s) => s.secretKey));
say("to update in Infisical (--overwrite)", plan.update.map((s) => s.secretKey));
say("already in Infisical with the same value", plan.same);
say("left in Dokploy, already references", plan.references);
say("values with ${…}, which Infisical may read as references: check them after the move", plan.expands);
if (app.buildArgs || app.buildSecrets) console.log("build args / build secrets: left as they are");
const problems = [];
if (plan.conflict.length) problems.push(`in Infisical ${where} with a different value (--overwrite to replace): ${plan.conflict.join(", ")}`);
if (plan.duplicates.length) problems.push(`set twice in Dokploy's env: ${plan.duplicates.join(", ")}`);
if (plan.unusable.length) problems.push(`not usable as variable names: ${plan.unusable.join(", ")}`);
if (plan.backticks.length) problems.push(`values holding a backtick, which can't pass through a reference intact: ${plan.backticks.join(", ")}`);
if (problems.length) fail(`Refusing, nothing written:\n  ${problems.join("\n  ")}`);
if (!plan.moved.length) { console.log("Nothing to move."); process.exit(0); }
if (o["dry-run"]) { console.log(`Dry run: would move ${plan.moved.length} values into ${where} and reference them.`); process.exit(0); }

// ── write: Infisical first, Dokploy only once every value is there ───────────────────────────
const dir = join(homedir(), ".local", "state", "dokploy-to-infisical");
mkdirSync(dir, { recursive: true, mode: 0o700 });
const backup = join(dir, `${o.type}-${o.id}-${new Date().toISOString().replace(/[:.]/g, "-")}.env`);
writeFileSync(backup, app.env ?? "", { mode: 0o600, flag: "wx" });

const batch = (method, secrets) => secrets.length && infisical("secrets/batch", {
    method, body: JSON.stringify({ projectId: o.project, environment: o.environment, secretPath: folder, secrets }),
});
await batch("POST", plan.create);
await batch("PATCH", plan.update);

const after = await infisical(`secrets?${new URLSearchParams({ ...Object.fromEntries(q), viewSecretValue: "false" })}`);
const have = new Set(after.secrets.map((s) => s.secretKey));
const missing = plan.moved.filter((k) => !have.has(k));
if (missing.length) fail(`Infisical doesn't list ${missing.join(", ")} after the write; Dokploy left as it was. Backup: ${backup}`);

const body = o.type === "compose"
    ? { composeId: o.id, env: plan.env, ...("createEnvFile" in app ? { createEnvFile: app.createEnvFile } : {}) }
    : {
        applicationId: o.id, env: plan.env, buildArgs: app.buildArgs ?? null, buildSecrets: app.buildSecrets ?? null,
        createEnvFile: app.createEnvFile ?? true,
    };
await dokploy(`${o.type}.saveEnvironment`, { method: "POST", body: JSON.stringify(body) });
console.log(`Moved ${plan.moved.length} values into ${where}; Dokploy now references them.`);
console.log(`The env as it was: ${backup} (mode 600). Delete it once the app has deployed on references.`);
