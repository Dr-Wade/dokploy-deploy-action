// node --test "tools/*.test.mjs"
import assert from "node:assert/strict";
import { test } from "node:test";
import { parseEnv, planMove } from "./env-text.mjs";

const text = [
    "# a comment that stays",
    "export PLAIN=value # trailing comment",
    'QUOTED="line one\\nline two"',
    "SINGLE='keeps $USER literal'",
    'PEM="-----BEGIN KEY-----',
    "abc",
    '-----END KEY-----"',
    "REF=${{vault.old.SOMETHING}}",
    "PROJ=${{project.SHARED}}",
    "",
    "LAST=x",
].join("\n");

test("parseEnv reads values the way dotenv (and so Dokploy) does", () => {
    const { entries } = parseEnv(text);
    const v = Object.fromEntries(entries.map((e) => [e.name, e.value]));
    assert.equal(v.PLAIN, "value");
    assert.equal(v.QUOTED, "line one\nline two");
    assert.equal(v.SINGLE, "keeps $USER literal");
    assert.equal(v.PEM, "-----BEGIN KEY-----\nabc\n-----END KEY-----", "a quoted multi-line value stays whole");
    assert.equal(v.LAST, "x");
});

test("planMove: creates the new, skips equal, refuses a different value, leaves references", () => {
    const existing = new Map([["PLAIN", "value"], ["LAST", "other"]]);
    const plan = planMove(parseEnv(text), existing, { provider: "infisical-production", folder: "/app" });
    assert.deepEqual(plan.create.map((s) => s.secretKey), ["QUOTED", "SINGLE", "PEM"]);
    assert.deepEqual(plan.same, ["PLAIN"]);
    assert.deepEqual(plan.conflict, ["LAST"]);
    assert.deepEqual(plan.references, ["REF (vault)", "PROJ (project)"]);
    assert.deepEqual(plan.moved, ["PLAIN", "QUOTED", "SINGLE", "PEM"]);
    assert.equal(plan.create.find((s) => s.secretKey === "PEM").secretValue, "-----BEGIN KEY-----\nabc\n-----END KEY-----");
});

test("planMove rewrites only the moved assignments; comments, references and the refused line stay byte for byte", () => {
    const plan = planMove(parseEnv(text), new Map([["LAST", "other"]]), { provider: "p", folder: "/app" });
    assert.equal(plan.env, [
        "# a comment that stays",
        "PLAIN=`${{vault.p./app:PLAIN}}`",
        "QUOTED=`${{vault.p./app:QUOTED}}`",
        "SINGLE=`${{vault.p./app:SINGLE}}`",
        "PEM=`${{vault.p./app:PEM}}`",
        "REF=${{vault.old.SOMETHING}}",
        "PROJ=${{project.SHARED}}",
        "",
        "LAST=x",
    ].join("\n"));
});

test("planMove: --overwrite updates a different value; duplicates and ${X} values are flagged", () => {
    const env = parseEnv("A=1\nA=2\nB=${HOME}/x\nC=new\n");
    const plan = planMove(env, new Map([["C", "old"]]), { provider: "p", folder: "/", overwrite: true });
    assert.deepEqual(plan.duplicates, ["A"]);
    assert.deepEqual(plan.expands, ["B"]);
    assert.deepEqual(plan.update.map((s) => s.secretKey), ["C"]);
    assert.ok(plan.env.startsWith("A=1\nA=2\nB=`${{vault.p.B}}`\nC=`${{vault.p.C}}`"), "a root folder needs no path in the reference");
});

test("planMove refuses a value holding a backtick: the reference is written in backticks", () => {
    const plan = planMove(parseEnv("A=has`tick\nB=fine\n"), new Map(), { provider: "p", folder: "/" });
    assert.deepEqual(plan.backticks, ["A"]);
    assert.deepEqual(plan.moved, ["B"]);
});

test("the written env gives Dokploy back every value intact: multi-line, #, quotes, spaces", async () => {
    // What Dokploy does at deploy: paste each resolved value into the text, then parse it with dotenv.
    const values = { PEM: "-----BEGIN KEY-----\nabc#def\n-----END KEY-----\n", HASH: "a #b", Q: "it's \"quoted\"", SP: "  padded  ", ESC: "literal\\n" };
    const env = parseEnv(Object.keys(values).map((k) => `${k}=placeholder`).join("\n"));
    const plan = planMove(env, new Map(), { provider: "p", folder: "/app" });
    const resolved = plan.env.replace(/\$\{\{vault\.p\.\/app:([A-Z]+)\}\}/g, (_, k) => values[k]);
    const back = Object.fromEntries(parseEnv(resolved).entries.map((e) => [e.name, e.value]));
    assert.deepEqual(back, values);
});
