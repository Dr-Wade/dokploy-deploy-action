#!/usr/bin/env node
// Versions a production release: works out the next vX.Y.Z for the commit a push to the release
// branch landed, and (mode=publish) tags that commit and publishes a GitHub Release for it.
//
// Which version, in order:
//   1. The commit already has a vX.Y.Z tag: that one (a re-run tags nothing twice).
//   2. A `release:major|minor|patch` label on the PR the commit merged: that bump.
//   3. A vX.Y.Z in that PR's title (Atlas writes it on a release PR) that is a valid next version.
//   4. A `(major|minor|patch)` word in that title.
//   5. Otherwise a patch.
// Before 1.0.0 a major bump is a minor one: v0 says the project is not live yet. Going to v1.0.0
// is a decision a person writes into the release PR title.
//
// `plan` never fails: a release must not wait on its version. It warns and leaves the outputs
// empty instead. `publish` fails when it cannot tag, after the deploy, so the run goes red.

import { appendFileSync } from 'node:fs';

export const LABELS = { major: 'release:major', minor: 'release:minor', patch: 'release:patch' };
const RANK = { patch: 1, minor: 2, major: 3 };
export const RELEASE_MARKER = '<!-- atlas:release -->';

export function parse(tag) {
  const m = /^v(\d+)\.(\d+)\.(\d+)$/.exec(tag);
  return m ? { major: Number(m[1]), minor: Number(m[2]), patch: Number(m[3]) } : null;
}

export function format(v) {
  return `${v.major}.${v.minor}.${v.patch}`;
}

export function compare(a, b) {
  return a.major - b.major || a.minor - b.minor || a.patch - b.patch;
}

/** The bump that applies: before 1.0.0 a major is a minor. */
export function effective(bump, previous) {
  return bump === 'major' && previous.major === 0 ? 'minor' : bump;
}

export function bumped(previous, bump) {
  const b = effective(bump, previous);
  if (b === 'major') return { major: previous.major + 1, minor: 0, patch: 0 };
  if (b === 'minor') return { major: previous.major, minor: previous.minor + 1, patch: 0 };
  return { major: previous.major, minor: previous.minor, patch: previous.patch + 1 };
}

/** The bump that leads from `previous` to `next`, or null when `next` is not a valid next version. */
export function bumpBetween(previous, next) {
  const candidates = [
    ['major', { major: previous.major + 1, minor: 0, patch: 0 }],
    ['minor', { major: previous.major, minor: previous.minor + 1, patch: 0 }],
    ['patch', { major: previous.major, minor: previous.minor, patch: previous.patch + 1 }],
  ];
  return candidates.find(([, v]) => compare(v, next) === 0)?.[0] ?? null;
}

/** The highest bump among `release:*` labels, or null. */
export function bumpOfLabels(labels) {
  let best = null;
  for (const name of labels) {
    const bump = Object.keys(LABELS).find((k) => LABELS[k] === name);
    if (bump && (!best || RANK[bump] > RANK[best])) best = bump;
  }
  return best;
}

/**
 * The next version for a release whose previous version is `previous`, from the PR it merged.
 * Returns { version, bump, source, note? }.
 */
export function decide(previous, pr) {
  const labelBump = pr ? bumpOfLabels((pr.labels ?? []).map((l) => (typeof l === 'string' ? l : l.name))) : null;
  if (labelBump) {
    return { version: bumped(previous, labelBump), bump: effective(labelBump, previous), source: `label ${LABELS[labelBump]} on #${pr.number}` };
  }
  const title = pr?.title ?? '';
  const inTitle = /\bv(\d+\.\d+\.\d+)\b/.exec(title);
  let note;
  if (inTitle) {
    const v = parse(`v${inTitle[1]}`);
    const bump = bumpBetween(previous, v);
    if (bump) return { version: v, bump, source: `title of #${pr.number}` };
    note = `#${pr.number}'s title names v${inTitle[1]}, which does not follow v${format(previous)}; ignored`;
  }
  const word = /\((major|minor|patch)\)/.exec(title);
  if (word) {
    return { version: bumped(previous, word[1]), bump: effective(word[1], previous), source: `"(${word[1]})" in the title of #${pr.number}`, note };
  }
  return { version: bumped(previous, 'patch'), bump: 'patch', source: pr ? `default (no release label on #${pr.number})` : 'default (no PR for the commit)', note };
}

/** The release notes: the release PR's own text, or GitHub's generated notes for anything else. */
export function releaseBody(pr) {
  if (pr?.body?.includes(RELEASE_MARKER)) {
    const text = pr.body.replace(RELEASE_MARKER, '').replace(/\n*Atlas keeps this PR open[^\n]*\n?/, '\n').trim();
    return { body: `Release PR #${pr.number}.\n\n${text}\n`, generate: false };
  }
  return { body: pr ? `#${pr.number} ${pr.title}\n` : '', generate: true };
}

export function github({ token, api = 'https://api.github.com', fetchImpl = fetch }) {
  async function call(method, path, body) {
    const res = await fetchImpl(`${api}${path}`, {
      method,
      headers: {
        authorization: `Bearer ${token}`,
        accept: 'application/vnd.github+json',
        'x-github-api-version': '2022-11-28',
        ...(body ? { 'content-type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    const json = text ? JSON.parse(text) : null;
    return { status: res.status, json, link: res.headers.get('link') ?? '' };
  }
  async function all(path) {
    const out = [];
    let url = `${path}${path.includes('?') ? '&' : '?'}per_page=100`;
    for (let page = 0; url && page < 50; page++) {
      const r = await call('GET', url);
      if (r.status === 404) return out;
      if (r.status >= 300) throw new Error(`GET ${url}: HTTP ${r.status} ${JSON.stringify(r.json)}`);
      out.push(...r.json);
      const next = /<([^>]+)>;\s*rel="next"/.exec(r.link)?.[1];
      url = next ? next.replace(api, '') : null;
    }
    return out;
  }
  return { call, all };
}

/** The repo's vX.Y.Z tags, highest first, each with the commit it points at. */
export async function versionTags(gh, repo) {
  const refs = await gh.all(`/repos/${repo}/git/matching-refs/tags/v`);
  const tags = [];
  for (const r of refs) {
    const name = r.ref.replace('refs/tags/', '');
    const v = parse(name);
    if (!v) continue;
    let sha = r.object.sha;
    if (r.object.type === 'tag') {
      const t = await gh.call('GET', `/repos/${repo}/git/tags/${sha}`);
      sha = t.json?.object?.sha ?? sha;
    }
    tags.push({ name, v, sha });
  }
  return tags.sort((a, b) => compare(b.v, a.v));
}

/** The PR that merged `sha`: the merged one whose merge commit it is, or the first merged one. */
export async function pullOfCommit(gh, repo, sha) {
  const r = await gh.call('GET', `/repos/${repo}/commits/${sha}/pulls`);
  if (r.status >= 300 || !Array.isArray(r.json)) return null;
  const merged = r.json.filter((p) => p.merged_at);
  return merged.find((p) => p.merge_commit_sha === sha) ?? merged[0] ?? null;
}

export async function plan({ gh, repo, sha }) {
  const tags = await versionTags(gh, repo);
  const own = tags.find((t) => t.sha === sha);
  const pr = await pullOfCommit(gh, repo, sha);
  if (own) return { tag: own.name, version: format(own.v), previous: tags.find((t) => compare(t.v, own.v) < 0)?.name ?? '', bump: '', source: 'already tagged', pr, existing: true };
  const previous = tags[0];
  if (!previous) return { error: `${repo} has no vX.Y.Z tag yet. Tag the commit production runs (v1.0.0, or v0.1.0 before it is live) once by hand; every release after it is tagged here.`, pr };
  const d = decide(previous.v, pr);
  return { tag: `v${format(d.version)}`, version: format(d.version), previous: previous.name, bump: d.bump, source: d.source, note: d.note, pr, existing: false };
}

export async function publish({ gh, repo, sha, result }) {
  if (!result.existing) {
    const r = await gh.call('POST', `/repos/${repo}/git/refs`, { ref: `refs/tags/${result.tag}`, sha });
    if (r.status === 422) {
      const have = await gh.call('GET', `/repos/${repo}/git/ref/tags/${result.tag}`);
      if (have.json?.object?.sha !== sha) throw new Error(`${result.tag} already exists on another commit (${have.json?.object?.sha}); not moving it`);
    } else if (r.status >= 300) {
      throw new Error(`creating tag ${result.tag}: HTTP ${r.status} ${JSON.stringify(r.json)}`);
    }
  }
  const existing = await gh.call('GET', `/repos/${repo}/releases/tags/${result.tag}`);
  if (existing.status === 200) return { release: existing.json.html_url, created: false };
  const notes = releaseBody(result.pr);
  const r = await gh.call('POST', `/repos/${repo}/releases`, {
    tag_name: result.tag,
    name: result.tag,
    body: notes.body,
    generate_release_notes: notes.generate,
    ...(result.previous && notes.generate ? { previous_tag_name: result.previous } : {}),
    make_latest: 'true',
  });
  if (r.status >= 300) throw new Error(`creating release ${result.tag}: HTTP ${r.status} ${JSON.stringify(r.json)}`);
  return { release: r.json.html_url, created: true };
}

function output(name, value) {
  if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `${name}=${value}\n`);
}

function summary(line) {
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${line}\n`);
}

async function main() {
  const mode = process.env.INPUT_MODE || 'plan';
  const repo = process.env.INPUT_REPOSITORY;
  const sha = process.env.INPUT_SHA;
  if (!['plan', 'publish'].includes(mode)) throw new Error(`mode is "${mode}": use plan or publish`);
  const gh = github({ token: process.env.INPUT_TOKEN, api: process.env.GITHUB_API_URL || undefined });
  let result;
  try {
    result = await plan({ gh, repo, sha });
  } catch (e) {
    result = { error: e.message };
  }
  if (result.error) {
    if (mode === 'plan') {
      console.log(`::warning title=No release version::${result.error}`);
      summary(`**No release version:** ${result.error}`);
      for (const k of ['tag', 'version', 'previous', 'bump']) output(k, '');
      return;
    }
    throw new Error(result.error);
  }
  if (result.note) console.log(`::warning title=Release version::${result.note}`);
  for (const k of ['tag', 'version', 'previous', 'bump']) output(k, result[k]);
  console.log(`${result.tag} (${result.bump || 'existing'}, from ${result.source}; previous ${result.previous || 'none'})`);
  if (mode === 'plan') {
    summary(`Release **${result.tag}**: ${result.bump || 'already tagged'}, from ${result.source}.`);
    return;
  }
  const pub = await publish({ gh, repo, sha, result });
  output('release_url', pub.release);
  summary(`Released **${result.tag}** (${result.bump || 'already tagged'}, from ${result.source}): ${pub.release}`);
  console.log(`${pub.created ? 'Published' : 'Already published'}: ${pub.release}`);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => {
    console.log(`::error title=Release version::${e.message}`);
    process.exit(1);
  });
}
