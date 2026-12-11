import assert from "node:assert/strict";
import test from "node:test";
import remarkSourceRegions, { extractRegions } from "./source-regions.mjs";

const source = [
	"import a",
	"",
	"// #region first",
	"pub fn first() {",
	"  // #region inner",
	"  inner()",
	"  // #endregion inner",
	"}",
	"// #endregion first",
	"",
	"// #region split",
	"type A",
	"// #endregion split",
	"type B",
	"// #region split",
	"type C",
	"// #endregion split",
].join("\n");

test("a region excludes marker lines, including nested markers", () => {
	assert.equal(extractRegions(source, ["first"]), "pub fn first() {\n  inner()\n}");
});

test("a nested region is dedented", () => {
	assert.equal(extractRegions(source, ["inner"]), "inner()");
});

test("blocks with one name, and several names, join with a blank line", () => {
	assert.equal(extractRegions(source, ["split"]), "type A\n\ntype C");
	assert.equal(extractRegions(source, ["inner", "split"]), "inner()\n\ntype A\n\ntype C");
});

test("missing, unclosed, and unopened regions fail", () => {
	assert.throws(() => extractRegions(source, ["missing"]), /no region named "missing"/);
	assert.throws(() => extractRegions("// #region open\nx", ["open"]), /never closed/);
	assert.throws(() => extractRegions("x\n// #endregion stray", ["stray"]), /without opening/);
});

function codeNode(meta, value = "") {
	return { type: "code", lang: "gleam", meta, value };
}

test("the remark plugin fills a fence and titles it with the file name", () => {
	const node = codeNode('file="examples/live_poll/src/live_poll/timer.gleam#after"');
	remarkSourceRegions()({ type: "root", children: [node] });
	assert.match(node.value, /^pub fn after\(/);
	assert.equal(node.meta, 'title="timer.gleam"');
});

test("the remark plugin keeps an explicit title and other meta", () => {
	const node = codeNode('title="Timer" file="examples/live_poll/src/live_poll/timer.gleam#after" {2}');
	remarkSourceRegions()({ type: "root", children: [node] });
	assert.equal(node.meta, 'title="Timer" {2}');
});

test("the remark plugin rejects a fence that already has code", () => {
	const node = codeNode('file="examples/live_poll/src/live_poll/timer.gleam#after"', "stale()");
	assert.throws(() => remarkSourceRegions()({ type: "root", children: [node] }), /must be empty/);
});
