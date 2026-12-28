import { test } from 'node:test';
import assert from 'node:assert/strict';
import { decide, parse, format, bumpBetween, releaseBody, plan, publish, github, RELEASE_MARKER } from './version.mjs';

const v = (s) => parse(`v${s}`);
const pr = (o) => ({ number: 7, title: '', labels: [], body: '', ...o });

test('no label and no version in the title: a patch', () => {
  const d = decide(v('1.2.3'), pr({ title: 'Fix the date' }));
  assert.equal(format(d.version), '1.2.4');
  assert.equal(d.bump, 'patch');
});

test('no PR at all: a patch', () => {
  assert.equal(format(decide(v('1.2.3'), null).version), '1.2.4');
});

test('a release label wins over the title, the highest one counts', () => {
  const d = decide(v('1.2.3'), pr({ title: 'release: x v1.3.0 (minor)', labels: [{ name: 'release:patch' }, { name: 'release:major' }] }));
  assert.equal(format(d.version), '2.0.0');
  assert.equal(d.bump, 'major');
});

test('a release:patch label on the release PR overrules a minor title', () => {
  assert.equal(format(decide(v('1.2.3'), pr({ title: 'release: x v1.3.0 (minor)', labels: [{ name: 'release:patch' }] })).version), '1.2.4');
});

test('the version Atlas wrote in the title is taken when it follows the previous one', () => {
  const d = decide(v('1.2.3'), pr({ title: 'release: customer-portal v1.3.0 (minor)' }));
  assert.equal(format(d.version), '1.3.0');
  assert.equal(d.bump, 'minor');
});

test('a stale version in the title falls back to its bump word', () => {
  const d = decide(v('1.3.0'), pr({ title: 'release: customer-portal v1.3.0 (minor)' }));
  assert.equal(format(d.version), '1.4.0');
  assert.match(d.note, /does not follow/);
});

test('before 1.0.0 a major is a minor', () => {
  assert.equal(format(decide(v('0.3.1'), pr({ labels: ['release:major'] })).version), '0.4.0');
});

test('going live is a v1.0.0 a person writes in the title', () => {
  assert.equal(format(decide(v('0.4.2'), pr({ title: 'release: kurs v1.0.0 (major)' })).version), '1.0.0');
});

test('bumpBetween only accepts the three next versions', () => {
  assert.equal(bumpBetween(v('1.2.3'), v('1.2.4')), 'patch');
  assert.equal(bumpBetween(v('1.2.3'), v('1.3.0')), 'minor');
  assert.equal(bumpBetween(v('1.2.3'), v('2.0.0')), 'major');
  assert.equal(bumpBetween(v('1.2.3'), v('1.4.0')), null);
  assert.equal(bumpBetween(v('1.2.3'), v('1.2.3')), null);
});

test('release notes: the release PR text without Atlas marker and footer', () => {
  const body = `${RELEASE_MARKER}\nEverything merged.\n\n### Pull requests\n- #5 x\n\nAtlas keeps this PR open while develop is ahead. **A person merges it**.\n`;
  const r = releaseBody(pr({ number: 9, body }));
  assert.equal(r.generate, false);
  assert.ok(r.body.startsWith('Release PR #9.'));
  assert.ok(!r.body.includes(RELEASE_MARKER));
  assert.ok(!r.body.includes('Atlas keeps'));
  assert.ok(r.body.includes('- #5 x'));
});

test('release notes: generated for a hotfix', () => {
  assert.equal(releaseBody(pr({ title: 'Fix' })).generate, true);
});

// A fake GitHub: routes keyed "METHOD path" (path without query).
function fake(routes) {
  const calls = [];
  const fetchImpl = async (url, init) => {
    const path = url.replace('https://api.github.com', '').split('?')[0];
    const key = `${init.method} ${path}`;
    calls.push({ key, body: init.body ? JSON.parse(init.body) : undefined });
    const handler = routes[key];
    const [status, json] = typeof handler === 'function' ? handler(init) : handler ?? [404, { message: 'Not Found' }];
    return { status, text: async () => JSON.stringify(json), headers: { get: () => null } };
  };
  return { gh: github({ token: 't', fetchImpl }), calls };
}

const tagRef = (name, sha) => ({ ref: `refs/tags/${name}`, object: { sha, type: 'commit' } });

test('plan: next version from the merged release PR', async () => {
  const { gh } = fake({
    'GET /repos/o/r/git/matching-refs/tags/v': [200, [tagRef('v1.0.0', 'a'), tagRef('v1.1.0', 'b'), tagRef('vnext', 'c')]],
    'GET /repos/o/r/commits/m/pulls': [200, [{ number: 12, merged_at: 'x', merge_commit_sha: 'm', title: 'release: r v1.2.0 (minor)', labels: [] }]],
  });
  const r = await plan({ gh, repo: 'o/r', sha: 'm' });
  assert.equal(r.tag, 'v1.2.0');
  assert.equal(r.previous, 'v1.1.0');
  assert.equal(r.existing, false);
});

test('plan: an already tagged commit keeps its tag', async () => {
  const { gh } = fake({
    'GET /repos/o/r/git/matching-refs/tags/v': [200, [tagRef('v1.0.0', 'a'), tagRef('v1.1.0', 'm')]],
    'GET /repos/o/r/commits/m/pulls': [200, []],
  });
  const r = await plan({ gh, repo: 'o/r', sha: 'm' });
  assert.equal(r.tag, 'v1.1.0');
  assert.equal(r.previous, 'v1.0.0');
  assert.equal(r.existing, true);
});

test('plan: no tag yet is an error, not a guess', async () => {
  const { gh } = fake({ 'GET /repos/o/r/git/matching-refs/tags/v': [200, []], 'GET /repos/o/r/commits/m/pulls': [200, []] });
  assert.match((await plan({ gh, repo: 'o/r', sha: 'm' })).error, /no vX\.Y\.Z tag yet/);
});

test('publish: tags the commit and publishes the release once', async () => {
  const { gh, calls } = fake({
    'POST /repos/o/r/git/refs': [201, {}],
    'GET /repos/o/r/releases/tags/v1.2.0': [404, {}],
    'POST /repos/o/r/releases': [201, { html_url: 'https://github.com/o/r/releases/tag/v1.2.0' }],
  });
  const result = { tag: 'v1.2.0', previous: 'v1.1.0', existing: false, pr: { number: 12, title: 'Fix', body: '' } };
  const out = await publish({ gh, repo: 'o/r', sha: 'm', result });
  assert.equal(out.created, true);
  assert.deepEqual(calls[0].body, { ref: 'refs/tags/v1.2.0', sha: 'm' });
  const rel = calls.find((c) => c.key === 'POST /repos/o/r/releases').body;
  assert.equal(rel.generate_release_notes, true);
  assert.equal(rel.previous_tag_name, 'v1.1.0');
});

test('publish: refuses to move a tag that is on another commit', async () => {
  const { gh } = fake({
    'POST /repos/o/r/git/refs': [422, { message: 'Reference already exists' }],
    'GET /repos/o/r/git/ref/tags/v1.2.0': [200, { object: { sha: 'other' } }],
  });
  await assert.rejects(publish({ gh, repo: 'o/r', sha: 'm', result: { tag: 'v1.2.0', existing: false, pr: null } }), /another commit/);
});

test('publish: a re-run finds tag and release and creates nothing', async () => {
  const { gh, calls } = fake({ 'GET /repos/o/r/releases/tags/v1.1.0': [200, { html_url: 'u' }] });
  const out = await publish({ gh, repo: 'o/r', sha: 'm', result: { tag: 'v1.1.0', existing: true, pr: null } });
  assert.equal(out.created, false);
  assert.ok(!calls.some((c) => c.key.startsWith('POST')));
});
