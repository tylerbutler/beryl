import { execFileSync } from "node:child_process";
import { existsSync, globSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../", import.meta.url));
const HEX_RATE_LIMIT = /rate limit .* exceeded|too many requests/i;
const INCOMPATIBLE_LOCK =
	/incompatible locked version|there's no compatible version of/i;
const RETRY_DELAYS_MS = [10_000, 30_000, 60_000];
const standaloneFixtures = [
	{
		name: "heirloom_namespace",
		path: "scripts/fixtures/heirloom_namespace",
		dependencies: ["beryl", "beryl_protocol", "beryl_heirloom"],
	},
];

function sleep(milliseconds) {
	Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, milliseconds);
}

export function retryHexRateLimits(operation, retryDelays = RETRY_DELAYS_MS) {
	for (let attempt = 0; ; attempt++) {
		try {
			return operation();
		} catch (error) {
			const output = `${error?.stdout ?? ""}\n${error?.stderr ?? ""}\n${error}`;
			const delay = retryDelays[attempt];
			if (!HEX_RATE_LIMIT.test(output) || delay === undefined) throw error;
			console.error(
				`Hex API rate limit exceeded; retrying in ${delay / 1000} seconds.`,
			);
			sleep(delay);
		}
	}
}

function downloadDependencies(directory) {
	function download() {
		return retryHexRateLimits(() => {
			try {
				const output = execFileSync("gleam", ["deps", "download"], {
					cwd: directory,
					encoding: "utf8",
				});
				process.stdout.write(output);
			} catch (error) {
				if (error?.stdout) process.stdout.write(error.stdout);
				if (error?.stderr) process.stderr.write(error.stderr);
				throw error;
			}
		});
	}
	try {
		download();
	} catch (error) {
		const output = `${error?.stdout ?? ""}\n${error?.stderr ?? ""}\n${error}`;
		const manifestPath = path.join(directory, "manifest.toml");
		if (!INCOMPATIBLE_LOCK.test(output) || !existsSync(manifestPath)) throw error;
		const manifest = readFileSync(manifestPath);
		rmSync(manifestPath);
		try {
			download();
		} catch (retryError) {
			writeFileSync(manifestPath, manifest);
			throw retryError;
		}
	}
}

function dependencyState(directory) {
	const files = globSync(["manifest.toml", "build/packages/*.config_fingerprint"], {
		cwd: directory,
	}).sort();
	return JSON.stringify(
		files.map((file) => [file, readFileSync(path.join(directory, file), "utf8")]),
	);
}

// One `gleam deps download` can leave path dependency state that the next
// Gleam command resolves again, even with gleam-lang/gleam#6246. Repeat until
// the manifest and fingerprints stop changing. To check whether the loop is
// still needed, download once and run `just deps-test`.
export function prepareDependencies(directory, pathDependencyCount) {
	let previous = dependencyState(directory);
	// Allow an initial manifest resolution, one pass per path dep, and a stable pass.
	for (let pass = 0; pass < pathDependencyCount + 2; pass++) {
		downloadDependencies(directory);
		const current = dependencyState(directory);
		if (current === previous) return;
		previous = current;
	}
	throw new Error(`Dependency state did not stabilize in ${directory}`);
}

export function selectDependencyMembers(members, names = []) {
	for (const name of names) {
		if (!members.some((member) => member.name === name)) {
			throw new Error(`Unknown dependency package: ${name}`);
		}
	}
	return members.filter((member) =>
		names.length > 0
			? names.includes(member.name)
			: !member.path.startsWith("benchmarks/"),
	);
}

export function prepareWorkspaceDependencies(root, names = []) {
	const { packages } = JSON.parse(
		execFileSync("trellis", ["list", "--json"], {
			cwd: root,
			encoding: "utf8",
		}),
	);
	const members = selectDependencyMembers([...packages, ...standaloneFixtures], names);
	for (const member of members) {
		console.log(`Preparing dependencies for ${member.name}`);
		prepareDependencies(path.join(root, member.path), member.dependencies.length);
	}
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	prepareWorkspaceDependencies(repoRoot, process.argv.slice(2));
}
