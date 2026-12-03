// node --test "tools/*.test.mjs" — the CLI against a fake Dokploy + Infisical on a random port.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";

const run = promisify(execFile);
const CLI = new URL("./dokploy-to-infisical.mjs", import.meta.url).pathname;

async function fake({ env, store = {}, shared = {}, imports = ["/app/_shared"], subfolders = [], failBatch = false, noFolder = false }) {
    // Two folders: the app's (/app/api) and the one it imports (/app/_shared).
    const state = { env, store: { ...store }, shared: { ...shared }, saved: null, calls: [] };
    const box = (path) => (path === "/app/_shared" ? state.shared : state.store);
    const server = createServer(async (req, res) => {
        let body = "";
        for await (const c of req) body += c;
        const url = new URL(req.url, "http://x");
        state.calls.push(`${req.method} ${url.pathname}`);
        const json = (code, data) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(data)); };
        const notFound = () => json(404, { message: "Folder with path '/app/api' in environment 'production' was not found.", error: "NotFound", statusCode: 404 });
        const list = (o, view) => Object.entries(o).map(([k, v]) => ({ secretKey: k, ...(view ? { secretValue: v } : {}) }));
        if (url.pathname === "/api/application.one") return json(200, { env: state.env, buildArgs: "B=1", buildSecrets: null, createEnvFile: false });
        if (url.pathname === "/api/application.saveEnvironment") { state.saved = JSON.parse(body); return json(200, {}); }
        if (url.pathname === "/api/v2/folders") return noFolder ? notFound() : json(200, { folders: subfolders.map((name) => ({ name })) });
        if (url.pathname === "/api/v2/secret-imports") return json(200, { secretImports: imports.map((importPath) => ({ importPath, importEnv: { slug: "production" } })) });
        if (url.pathname === "/api/v4/secrets") {
            const view = url.searchParams.get("viewSecretValue") === "true";
            const path = url.searchParams.get("secretPath");
            const withImports = url.searchParams.get("includeImports") === "true" && path === "/app/api";
            return json(200, { secrets: list(box(path), view), ...(withImports ? { imports: [{ secretPath: "/app/_shared", secrets: list(state.shared, view) }] } : {}) });
        }
        if (url.pathname === "/api/v4/secrets/batch") {
            if (failBatch) return json(500, { secret: "never printed" });
            const b = JSON.parse(body);
            for (const s of b.secrets) box(b.secretPath)[s.secretKey] = s.secretValue;
            return json(200, {});
        }
        json(404, {});
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const url = `http://127.0.0.1:${server.address().port}`;
    return { state, url, close: () => server.close() };
}

async function cli(url, args, home) {
    try {
        const { stdout, stderr } = await run(process.execPath, [CLI, "--id", "app-1", "--infisical-url", url, "--project", "p",
            "--environment", "production", "--path", "/app/api", "--provider", "inf-prod", ...args], {
            env: { ...process.env, DOKPLOY_URL: url, DOKPLOY_TOKEN: "t", INFISICAL_TOKEN: "i", HOME: home },
        });
        return { code: 0, out: stdout + stderr };
    } catch (e) {
        return { code: e.code, out: e.stdout + e.stderr };
    }
}

test("moves values, then references them; build settings kept; backup is mode 600; no value printed", async () => {
    const f = await fake({ env: "# keep\nDB_URL=postgres://secret-db\nTOKEN=\"s3cr3t-token\"\n" });
    const home = mkdtempSync(join(tmpdir(), "d2i-"));
    try {
        const r = await cli(f.url, [], home);
        assert.equal(r.code, 0, r.out);
        assert.deepEqual(f.state.store, { DB_URL: "postgres://secret-db", TOKEN: "s3cr3t-token" });
        assert.equal(f.state.saved.env, "# keep\nDB_URL=`${{vault.inf-prod./app/api:DB_URL}}`\nTOKEN=`${{vault.inf-prod./app/api:TOKEN}}`\n");
        assert.equal(f.state.saved.buildArgs, "B=1");
        assert.equal(f.state.saved.createEnvFile, false);
        assert.ok(!/secret-db|s3cr3t/.test(r.out), "no value in the output");
        const dir = join(home, ".local/state/dokploy-to-infisical");
        const [file] = readdirSync(dir);
        assert.equal(statSync(join(dir, file)).mode & 0o777, 0o600);
        assert.match(readFileSync(join(dir, file), "utf8"), /secret-db/);
    } finally { f.close(); }
});

test("a different value already in Infisical refuses, and nothing is written anywhere", async () => {
    const f = await fake({ env: "DB_URL=new\nOTHER=x\n", store: { DB_URL: "old" } });
    try {
        const r = await cli(f.url, [], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 1);
        assert.match(r.out, /different value .*DB_URL/);
        assert.equal(f.state.saved, null);
        assert.ok(!f.state.calls.some((c) => c.endsWith("/batch")));
    } finally { f.close(); }
});

test("an Infisical write failure leaves Dokploy untouched and prints no body", async () => {
    const f = await fake({ env: "A=1\n", failBatch: true });
    try {
        const r = await cli(f.url, [], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 1);
        assert.equal(f.state.saved, null);
        assert.ok(!r.out.includes("never printed"));
    } finally { f.close(); }
});

test("--dry-run writes nothing", async () => {
    const f = await fake({ env: "A=1\n" });
    try {
        const r = await cli(f.url, ["--dry-run"], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 0, r.out);
        assert.deepEqual([f.state.saved, f.state.store], [null, {}]);
    } finally { f.close(); }
});

test("a refused read names Infisical's reason; a missing folder writes nothing", async () => {
    const f = await fake({ env: "A=1\n", noFolder: true });
    try {
        const r = await cli(f.url, ["--dry-run"], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 1);
        assert.match(r.out, /answered 404\. Folder with path '\/app\/api' in environment 'production' was not found/);
        assert.equal(f.state.saved, null);
    } finally { f.close(); }
});

test("--shared writes those names into the imported folder; Dokploy references them through the app's", async () => {
    const f = await fake({ env: "AUTH=a1\nOWN=o1\n" });
    try {
        const r = await cli(f.url, ["--shared", "AUTH"], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 0, r.out);
        assert.deepEqual([f.state.store, f.state.shared], [{ OWN: "o1" }, { AUTH: "a1" }]);
        assert.equal(f.state.saved.env, "AUTH=`${{vault.inf-prod./app/api:AUTH}}`\nOWN=`${{vault.inf-prod./app/api:OWN}}`\n");
        assert.match(r.out, /to create in production:\/app\/_shared \(shared\): AUTH/);
    } finally { f.close(); }
});

test("--shared refuses a name the app folder also holds (it would hide the shared one), and an app folder without the import", async () => {
    const f = await fake({ env: "AUTH=a1\n", store: { AUTH: "old" } });
    const g = await fake({ env: "AUTH=a1\n", imports: [] });
    try {
        const r = await cli(f.url, ["--shared", "AUTH"], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 1);
        assert.match(r.out, /would hide/);
        const s = await cli(g.url, ["--shared", "AUTH"], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(s.code, 1);
        assert.match(s.out, /import exactly one folder/);
        assert.equal(f.state.saved ?? g.state.saved, null);
    } finally { f.close(); g.close(); }
});

test("a --path with subfolders is a repo's folder: refused before anything is read or written", async () => {
    const f = await fake({ env: "A=1\n", subfolders: ["_shared", "api"] });
    try {
        const r = await cli(f.url, [], mkdtempSync(join(tmpdir(), "d2i-")));
        assert.equal(r.code, 1);
        assert.match(r.out, /has subfolders \(_shared, api\): give --path the app's folder, e\.g\. \/app\/api\/api/);
        assert.equal(f.state.saved, null);
    } finally { f.close(); }
});
