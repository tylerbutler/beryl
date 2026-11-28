// Fills code fences from marked regions of source files, so documentation
// excerpts always match the code they quote.
//
// Name the file, relative to the repository root, and one or more regions:
//
//   ```gleam file="examples/live_poll/src/live_poll/raw.gleam#accept-join"
//   ```
//
// Mark regions in the source with `// #region name` and `// #endregion name`.
// Join several regions with commas (`#stage,message`). One name can mark more
// than one block. Blocks are dedented and joined with a blank line, and every
// marker line is left out. The fence gets the file name as its title unless it
// sets one. A missing file or region fails the build.
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../../", import.meta.url));
const FILE_META = /(?:^|\s)file="([^"#]+)#([^"]+)"/;
const MARKER = /^\s*\/\/\s*#(region|endregion)\s+(\S+)\s*$/;

export function extractRegions(source, names, label = "source") {
	const lines = source.split("\n");
	const blocks = [];
	for (const name of names) {
		let open = null;
		let found = false;
		for (const [index, line] of lines.entries()) {
			const marker = line.match(MARKER);
			if (marker === null) {
				if (open !== null) open.push(line);
				continue;
			}
			if (marker[2] !== name) continue;
			if (marker[1] === "region") {
				if (open !== null) {
					throw new Error(`${label}:${index + 1}: region "${name}" opened twice`);
				}
				open = [];
			} else {
				if (open === null) {
					throw new Error(`${label}:${index + 1}: region "${name}" closed without opening`);
				}
				blocks.push(dedent(open));
				open = null;
				found = true;
			}
		}
		if (open !== null) throw new Error(`${label}: region "${name}" is never closed`);
		if (!found) throw new Error(`${label}: no region named "${name}"`);
	}
	return blocks.join("\n\n");
}

function dedent(lines) {
	const indents = lines
		.filter((line) => line.trim() !== "")
		.map((line) => line.match(/^\s*/)[0].length);
	const shared = indents.length === 0 ? 0 : Math.min(...indents);
	return lines
		.map((line) => line.slice(shared))
		.join("\n")
		.replace(/^\n+|\n+$/g, "");
}

function fillFence(node) {
	const match = node.meta?.match(FILE_META);
	if (!match) return;
	const [, relative, regions] = match;
	if (node.value.trim() !== "") {
		throw new Error(`${relative}#${regions}: a fence with file= must be empty`);
	}
	const source = readFileSync(path.join(repoRoot, relative), "utf8");
	node.value = extractRegions(source, regions.split(","), relative);
	let meta = node.meta.replace(FILE_META, "").trim();
	if (!/(?:^|\s)title=/.test(meta)) {
		meta = `title="${path.basename(relative)}" ${meta}`.trim();
	}
	node.meta = meta;
}

export default function remarkSourceRegions() {
	return (tree) => {
		const visit = (node) => {
			if (node.type === "code") fillFence(node);
			for (const child of node.children ?? []) visit(child);
		};
		visit(tree);
	};
}
