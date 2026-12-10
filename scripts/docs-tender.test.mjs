import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { matchesGlob } from "node:path";
import test from "node:test";

const read = (path) =>
	readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const compiled = read(".github/workflows/beryl-docs-tender.lock.yml");
const workflow = read(".github/workflows/beryl-docs-tender.md");
const ci = read(".github/workflows/ci.yml");
const handlerConfig = compiled.match(
	/^\s+GH_AW_SAFE_OUTPUTS_HANDLER_CONFIG: (".+")$/m,
);
assert.ok(handlerConfig, "Compiled safe-output configuration must be present");
const outputs = JSON.parse(JSON.parse(handlerConfig[1]));
const publication = outputs.create_pull_request;
const allowed = (path) =>
	publication.allowed_files.some((pattern) => matchesGlob(path, pattern));

test("a docs batch can span READMEs and guides without admitting generated or executable files", () => {
	for (const path of [
		"README.md",
		"packages/beryl/README.md",
		"examples/README.md",
		"examples/live_poll/README.md",
		"website/src/content/docs/installation.mdx",
		"website/src/content/docs/guides/channels.md",
		"website/src/content/docs/tutorial/index.md",
		"website/src/content/docs/reference/index.md",
	]) {
		assert.ok(allowed(path), `${path} should be publishable`);
	}
	for (const path of [
		"website/src/content/docs/reference/api/beryl.md",
		"website/src/components/tutorial-demo.ts",
		"packages/beryl/src/beryl.gleam",
		"packages/beryl/src/README.md",
		"packages/beryl/test/runtime_test.gleam",
		"examples/live_poll/src/live_poll.gleam",
		"examples/live_poll/gleam.toml",
		"docs/adr/0001-type-erased-channel-registry.md",
		".changes/unreleased/docs.toml",
		"packages/beryl/CHANGELOG.md",
		".github/workflows/ci.yml",
		".github/instructions/use-ste.instructions.md",
		"AGENTS.md",
		"DEV.md",
	]) {
		assert.equal(allowed(path), false, `${path} must not be published`);
	}
});

test("publication credentials stay downstream of the agent and detector", () => {
	const job = (name) => {
		const start = compiled.indexOf(`\n  ${name}:\n`);
		assert.ok(start >= 0, `Missing ${name} job`);
		return compiled.slice(start + 1).split(/\n  [a-z_]+:\n/)[0];
	};
	for (const name of [
		"pre_activation",
		"activation",
		"agent",
		"detection",
		"conclusion",
	]) {
		assert.doesNotMatch(job(name), /secrets\.RELEASE_APP_/);
	}
	assert.doesNotMatch(job("agent"), /(?:contents|pull-requests): write/);
	assert.match(job("safe_outputs"), /needs\.detection\.result == 'success'/);
	assert.match(job("safe_outputs"), /secrets\.RELEASE_APP_PRIVATE_KEY/);
	assert.match(job("safe_outputs"), /permission-contents: write/);
	assert.match(job("safe_outputs"), /permission-pull-requests: write/);
	assert.equal(publication.draft, true);
	assert.equal(publication.fallback_as_issue, false);
	assert.equal(publication.protected_files_policy, "blocked");
	assert.deepEqual(Object.keys(outputs).sort(), [
		"create_check_run",
		"create_pull_request",
		"noop",
	]);
});

test("allowed README fixes trigger Docs CI and reuse its dependency cache key", () => {
	const docsFilter = ci.match(
		/^            docs:\n((?:              - .+\n)+)/m,
	);
	assert.ok(docsFilter, "Docs CI path filter must be present");
	const patterns = [...docsFilter[1].matchAll(/- '([^']+)'/g)].map(
		([, pattern]) => pattern,
	);
	for (const path of [
		".github/aw/actions-lock.json",
		".github/workflows/beryl-docs-tender.md",
		".github/workflows/beryl-docs-tender.lock.yml",
		"scripts/docs-tender.test.mjs",
		"README.md",
		"packages/beryl/README.md",
		"examples/README.md",
		"examples/live_poll/README.md",
		"examples/chatrooms/README.md",
	]) {
		assert.ok(
			patterns.some((pattern) => matchesGlob(path, pattern)),
			`${path} must trigger Docs CI`,
		);
	}
	const key = /key: (gleam-deps-v2-.+)/;
	assert.equal(workflow.match(key)?.[1], ci.match(key)?.[1]);
	assert.ok(workflow.match(key), "Tender must restore the shared CI cache");
});
