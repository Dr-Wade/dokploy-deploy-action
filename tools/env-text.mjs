// The pure half of dokploy-to-infisical.mjs: reading a Dokploy env text the way Dokploy reads it,
// and planning a move of its values into Infisical. No I/O. Values pass through these functions
// (they have to be copied), but nothing here prints, logs or writes anything.

// dotenv's own line grammar (motdotla/dotenv, BSD-2-Clause), which Dokploy uses to read an env:
// KEY=value, KEY="multi\nline", KEY='literal', KEY=`backtick`, `export` prefixes, `#` comments.
const LINE = /(?:^|^)\s*(?:export\s+)?([\w.-]+)(?:\s*=\s*?|:\s+?)(\s*'(?:\\'|[^'])*'|\s*"(?:\\"|[^"])*"|\s*`(?:\\`|[^`])*`|[^#\r\n]+)?\s*(?:#.*)?(?:$|$)/gm;

/**
 * Every assignment in an env text, in order: its name, its value as dotenv yields it, and where
 * the whole assignment sits in the text (so it can be replaced without touching anything else).
 */
export function parseEnv(text) {
    const src = (text ?? "").replace(/\r\n?/g, "\n");
    const out = [];
    for (const m of src.matchAll(LINE)) {
        let value = (m[2] ?? "").trim();
        const quote = value[0];
        value = value.replace(/^(['"`])([\s\S]*)\1$/m, "$2");
        if (quote === '"') value = value.replace(/\\n/g, "\n").replace(/\\r/g, "\r");
        // dotenv's `\s*` can take the newline at the very end of the text: never replace it.
        out.push({ name: m[1], value, start: m.index, end: m.index + m[0].replace(/\s+$/, "").length });
    }
    return { text: src, entries: out };
}

const REFERENCE = /^\$\{\{\s*([a-z]+)\./;

/**
 * What a move of one Dokploy env into one Infisical folder would do.
 * @param env      parseEnv(...) of the app's env
 * @param existing Map name -> value already in the Infisical folder
 * @returns names by outcome, the secrets to create and update, and the env text with each moved
 *          assignment replaced by its vault reference (every other byte as it was)
 */
export function planMove(env, existing, { provider, folder, overwrite = false }) {
    const plan = { create: [], update: [], same: [], conflict: [], references: [], duplicates: [], unusable: [], expands: [], backticks: [] };
    const seen = new Map();
    for (const e of env.entries) seen.set(e.name, (seen.get(e.name) ?? 0) + 1);
    plan.duplicates = [...seen].filter(([, n]) => n > 1).map(([k]) => k).sort();

    const moved = [];
    for (const e of env.entries) {
        if (plan.duplicates.includes(e.name)) continue;
        if (REFERENCE.test(e.value)) { plan.references.push(`${e.name} (${e.value.match(REFERENCE)[1]})`); continue; }
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(e.name)) { plan.unusable.push(e.name); continue; }
        // The reference is written in backticks (below), so a value holding one can't come through.
        if (e.value.includes("`")) { plan.backticks.push(e.name); continue; }
        // Infisical reads ${X} in a value as a reference to another secret when it expands them.
        if (/\$\{[^{]/.test(e.value)) plan.expands.push(e.name);
        if (existing.has(e.name)) {
            if (existing.get(e.name) === e.value) plan.same.push(e.name);
            else if (overwrite) plan.update.push({ secretKey: e.name, secretValue: e.value });
            else { plan.conflict.push(e.name); continue; }
        } else {
            plan.create.push({ secretKey: e.name, secretValue: e.value });
        }
        moved.push(e);
    }
    // Replace from the end so the earlier offsets stay right. In backticks: Dokploy pastes the
    // resolved value into this text before dotenv parses it, and only backticks keep a multi-line
    // value, a `#` or surrounding spaces intact without rewriting a literal \n.
    let next = env.text;
    const ref = (k) => (folder === "/" ? k : `${folder}:${k}`);
    for (const e of [...moved].sort((a, b) => b.start - a.start)) {
        next = next.slice(0, e.start) + `${e.name}=\`\${{vault.${provider}.${ref(e.name)}}}\`` + next.slice(e.end);
    }
    plan.env = next;
    plan.moved = moved.map((e) => e.name);
    return plan;
}
