import {
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	rmSync,
	symlinkSync,
	utimesSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
	checkSkillNeeds,
	clearDisabledSkills,
	compatibilityAllows,
	detectKeyNames,
	detectNodeNeeds,
	detectProgramLines,
	detectSkillNeeds,
	getSkillCatalog,
	isSkillDisabled,
	openSkill,
	packageForImport,
	pythonStdlibNames,
	setDisabledSkills,
	setSavedSkillKeys,
	skillsPythonPathFor,
} from "../src/extensions/tokenwing/skills.ts";

function writeSkill(dir: string, name: string, body: string, extraFrontmatter = ""): string {
	const skillDir = join(dir, name);
	mkdirSync(skillDir, { recursive: true });
	const file = join(skillDir, "SKILL.md");
	writeFileSync(file, `---\nname: ${name}\ndescription: The ${name} skill\n${extraFrontmatter}---\n${body}\n`);
	return file;
}

describe("skills catalog", { timeout: 60000 }, () => {
	let root: string;
	let project: string;
	let ours: string;

	beforeEach(() => {
		root = mkdtempSync(join(tmpdir(), "pi-skills-"));
		project = join(root, "project");
		ours = join(root, "skills");
		mkdirSync(project, { recursive: true });
		mkdirSync(ours, { recursive: true });
	});
	afterEach(() => {
		setDisabledSkills([]);
		setSavedSkillKeys([]);
		rmSync(root, { recursive: true, force: true });
	});

	it("keeps a skill file the loader drops (no description) as a broken entry with its diagnostics", () => {
		writeSkill(ours, "good", "good body");
		const brokenDir = join(ours, "broken");
		mkdirSync(brokenDir, { recursive: true });
		writeFileSync(join(brokenDir, "SKILL.md"), "---\nname: broken\n---\nno description here\n");

		const catalog = getSkillCatalog({ projectDir: null, oursDir: ours });
		const broken = catalog.find((e) => e.name === "broken")!;
		expect(broken).toBeDefined();
		expect(broken.description).toBe("");
		expect(broken.diagnostics.join(" ")).toContain("description");
		expect(broken.filePath).toBe(join(brokenDir, "SKILL.md"));
		expect(catalog.find((e) => e.name === "good")).toBeDefined();
	});

	it("sees a SKILL.md edit without any folder mtime changing (item 16)", () => {
		const file = writeSkill(ours, "evolving", "body one");
		const first = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "evolving")!;
		expect(first.description).toContain("The evolving skill");
		writeFileSync(file, "---\nname: evolving\ndescription: An evolved description\n---\nbody two\n");
		const bumped = new Date(Date.now() + 5000);
		utimesSync(file, bumped, bumped);
		const second = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "evolving")!;
		expect(second.description).toBe("An evolved description");
	});

	it("loads project sources in .agents > .pi > .claude order, then ours; project wins a clash", () => {
		writeSkill(join(project, ".agents", "skills"), "alpha", "agents alpha");
		writeSkill(join(project, ".pi", "skills"), "alpha", "pi alpha");
		writeSkill(join(project, ".claude", "skills"), "beta", "claude beta");
		writeSkill(ours, "alpha", "ours alpha");
		writeSkill(ours, "gamma", "ours gamma");

		const catalog = getSkillCatalog({ projectDir: project, oursDir: ours });
		const active = catalog.filter((e) => !e.shadowed);
		expect(active.map((e) => e.name).sort()).toEqual(["alpha", "beta", "gamma"]);
		const alpha = active.find((e) => e.name === "alpha")!;
		expect(alpha.sourceLabel).toBe(".agents");
		expect(alpha.filePath).toContain(".agents");
		expect(
			catalog
				.filter((e) => e.shadowed)
				.map((e) => e.name)
				.sort(),
		).toEqual(["alpha", "alpha"]);
		expect(catalog.find((e) => e.name === "gamma")!.sourceLabel).toBe("ours");
	});

	it("dedupes the same file reached through a symlink", () => {
		const file = writeSkill(ours, "linked", "linked body");
		mkdirSync(join(project, ".agents", "skills"), { recursive: true });
		symlinkSync(join(ours, "linked"), join(project, ".agents", "skills", "linked"), "dir");
		const catalog = getSkillCatalog({ projectDir: project, oursDir: ours });
		expect(catalog.filter((e) => e.name === "linked")).toHaveLength(1);
		expect(existsSync(file)).toBe(true);
	});

	it("honours switches and disable-model-invocation; saved prompts are flagged", () => {
		writeSkill(ours, "on-skill", "body");
		writeSkill(ours, "off-skill", "body");
		writeSkill(
			ours,
			"mine-only",
			"prompt body",
			'disable-model-invocation: true\nmetadata:\n  runmyai.saved-prompt: "true"\n',
		);
		setDisabledSkills(["off-skill"]);

		const catalog = getSkillCatalog({ projectDir: null, oursDir: ours });
		expect(isSkillDisabled("off-skill")).toBe(true);
		expect(isSkillDisabled("on-skill")).toBe(false);
		expect(catalog.find((e) => e.name === "off-skill")!.disabled).toBe(true);
		const mine = catalog.find((e) => e.name === "mine-only")!;
		expect(mine.disableModelInvocation).toBe(true);
		expect(mine.savedPrompt).toBe(true);
	});

	it("parses declared needs and detects python imports from scripts and code blocks", async () => {
		const dir = join(ours, "needs-skill");
		mkdirSync(join(dir, "scripts"), { recursive: true });
		writeFileSync(
			join(dir, "SKILL.md"),
			`---\nname: needs-skill\ndescription: Needs things\nmetadata:\n  runmyai.needs-programs: "git, ffmpeg"\n  runmyai.needs-python: "requests>=2"\n---\n# Needs\n\n\`\`\`python\nimport httpx\nimport os\n\`\`\`\n`,
		);
		writeFileSync(join(dir, "scripts", "run.py"), "import os\nimport requests\nfrom helper import x\n");
		writeFileSync(join(dir, "scripts", "helper.py"), "x = 1\n");
		mkdirSync(join(dir, "deep", "helpers"), { recursive: true });
		writeFileSync(join(dir, "deep", "helpers", "use.py"), "import bs4\n");
		writeFileSync(join(dir, "requirements.txt"), "numpy>=2.0\nrequests>=2\n# comment\n-r other.txt\n");

		const catalog = getSkillCatalog({ projectDir: null, oursDir: ours });
		const entry = catalog.find((e) => e.name === "needs-skill")!;
		expect(entry.needs.programs).toEqual(["git", "ffmpeg"]);
		// Each python need carries both names: the import and the package to install.
		expect(entry.needs.python).toEqual(
			expect.arrayContaining([
				{ module: "requests", package: "requests>=2" },
				{ module: "httpx", package: "httpx" },
				{ module: "bs4", package: "beautifulsoup4" },
				{ module: "numpy", package: "numpy>=2.0" },
			]),
		);
		expect(entry.needs.python.map((n) => n.module)).not.toContain("os");
		expect(entry.needs.python.map((n) => n.module)).not.toContain("helper");
	});

	it("reads Python imports like Python: ignores strings, docstrings and comments", () => {
		const dir = join(ours, "py-strings");
		mkdirSync(join(dir, "scripts"), { recursive: true });
		writeFileSync(
			join(dir, "SKILL.md"),
			'---\nname: py-strings\ndescription: Python strings\n---\n\n```python\n"""from an earlier render"""\n```\n',
		);
		writeFileSync(
			join(dir, "scripts", "legacy.py"),
			`"""\nfrom an earlier render\nimport fake_in_docstring\n"""\nmessage = "from an earlier render"\nmsg2 = 'import ghost'\n# import from_comment\nimport os, sys\nimport numpy as np\nfrom cv2 import imread\nfrom localmod import thing\nx = 1; import semicolon_pkg\n`,
		);
		writeFileSync(join(dir, "scripts", "localmod.py"), "x = 1\n");
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "py-strings")!;
		const modules = entry.needs.python.map((p) => p.module);
		expect(modules).toEqual(expect.arrayContaining(["numpy", "cv2", "semicolon_pkg"]));
		expect(modules).not.toContain("an");
		expect(modules).not.toContain("ghost");
		expect(modules).not.toContain("fake_in_docstring");
		expect(modules).not.toContain("from_comment");
		expect(modules).not.toContain("os");
		expect(modules).not.toContain("sys");
		expect(modules).not.toContain("localmod");
	});

	it("maps import names to install packages via the vendored pipreqs mapping", () => {
		expect(packageForImport("cv2")).toBe("opencv-python");
		expect(packageForImport("yaml")).toBe("PyYAML");
		expect(packageForImport("PIL")).toBe("Pillow");
		expect(packageForImport("sklearn")).toBe("scikit-learn");
		expect(packageForImport("bs4")).toBe("beautifulsoup4");
		expect(packageForImport("requests")).toBe("requests");
		expect(packageForImport("some_unknown_module_xyz")).toBe("some_unknown_module_xyz");
	});

	it("asks the env python for the stdlib list (cached), with a small built-in fallback", () => {
		const fromEnv = pythonStdlibNames("python3");
		expect(fromEnv.has("json")).toBe(true);
		expect(fromEnv.has("zoneinfo")).toBe(true);
		expect(fromEnv.size).toBeGreaterThan(200);
		// Cached per interpreter: the same Set comes back.
		expect(pythonStdlibNames("python3")).toBe(fromEnv);
		const fallback = pythonStdlibNames(null);
		// (names with an underscore are internal to one Python version)
		for (const name of fromEnv) if (!name.startsWith("_")) expect(fallback.has(name), name).toBe(true);
		expect(fallback.has("distutils")).toBe(true);
	});

	it("takes a skill's own folders and files as local, not as libraries", () => {
		const file = writeSkill(ours, "own", "body");
		const dir = join(ours, "own");
		mkdirSync(join(dir, "office", "helpers"), { recursive: true });
		writeFileSync(join(dir, "office", "helpers", "merge.py"), "x = 1\n");
		writeFileSync(join(dir, "main.py"), "from office.helpers import merge\nimport helpers\nimport shlex, openpyxl\n");
		const needs = detectSkillNeeds({ baseDir: dir, filePath: file }, "body");
		expect(needs.python.map((n) => n.module)).toEqual(["openpyxl"]);
	});

	it("checks program and python needs against the environment", async () => {
		const binDir = join(root, "bin");
		mkdirSync(binDir, { recursive: true });
		writeFileSync(join(binDir, "git"), "#!/bin/sh\n");
		const { missingPrograms, missingPython } = await checkSkillNeeds(
			{
				programs: ["git", "definitely-not-a-program-xyz"],
				node: [],
				keys: [],
				references: [],
				files: [],
				programLines: [],
				python: [
					{ module: "json", package: "json" },
					{ module: "definitely_not_a_real_module_xyz", package: "definitely-not-a-real-module-xyz" },
				],
			},
			{ pythonPath: "python3", pathDirs: [binDir] },
		);
		expect(missingPrograms).toEqual(["definitely-not-a-program-xyz"]);
		expect(missingPython).toEqual([
			{ module: "definitely_not_a_real_module_xyz", package: "definitely-not-a-real-module-xyz" },
		]);

		const noEnv = await checkSkillNeeds(
			{
				programs: ["git"],
				python: [{ module: "json", package: "json" }],
				node: [],
				keys: [],
				references: [],
				files: [],
				programLines: [],
			},
			{ pythonPath: null, pathDirs: [binDir] },
		);
		expect(noEnv.missingPython).toEqual([{ module: "json", package: "json" }]);
		expect(noEnv.missingPrograms).toEqual([]);
	});

	it("opens a skill whole with its framing, and notes missing needs", async () => {
		writeSkill(
			ours,
			"plain",
			"Do the thing.\nSecond line.",
			'metadata:\n  runmyai.needs-programs: "definitely-not-a-program-xyz"\n',
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "plain")!;
		const result = await openSkill(entry, "", { contextWindow: 100000, pathDirs: [] });
		expect(result.text).toContain(`Instructions of the plain skill (its files are in ${join(ours, "plain")}):`);
		expect(result.text).toContain("Do the thing.");
		expect(result.text).toContain(
			"Not found: definitely-not-a-program-xyz. If you need them, install them (for a project, inside the project). If that fails, tell the user what's missing.",
		);
		expect(result.cut).toBe(false);
	});

	it("cuts an over-share skill to its first part plus headings and the cut line", async () => {
		const lines: string[] = [];
		for (let i = 1; i <= 400; i++) {
			if (i % 50 === 0) lines.push(`## Section ${i / 50}`);
			lines.push(`body line ${i} with some words to estimate tokens`);
		}
		writeSkill(ours, "long-skill", lines.join("\n"));
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "long-skill")!;
		const result = await openSkill(entry, "", { contextWindow: 4000, pathDirs: [] });
		expect(result.cut).toBe(true);
		expect(result.text).toContain("body line 1");
		expect(result.text).not.toContain("body line 400");
		expect(result.text).toContain(
			"(The rest of long-skill is cut here: it's longer than the room this chat has. Its sections:",
		);
		// The cut line's line numbers count in the FILE (frontmatter included),
		// since they tell the model to read the file for the rest.
		const fileLines = readFileSync(entry.filePath, "utf8").split("\n");
		const section8Line = fileLines.findIndex((l) => l.includes("## Section 8")) + 1;
		expect(result.text).toContain(`Section 8 (line ${section8Line})`);
		expect(result.text).toContain(`Read ${entry.filePath} for the rest when you need it.)`);
	});

	it("finds the shared skills python beside the runtime when the env var is unset", () => {
		const agentDir = join(root, "harness", "agent");
		mkdirSync(agentDir, { recursive: true });
		expect(skillsPythonPathFor(agentDir)).toBeUndefined();
		const envPython = join(
			root,
			"runtime",
			"skills-env",
			...(process.platform === "win32" ? ["Scripts", "python.exe"] : ["bin", "python"]),
		);
		mkdirSync(dirname(envPython), { recursive: true });
		writeFileSync(envPython, "");
		expect(skillsPythonPathFor(agentDir)).toBe(envPython);
		const previous = process.env.RUNMYAI_SKILLS_PYTHON;
		process.env.RUNMYAI_SKILLS_PYTHON = "/elsewhere/python";
		try {
			expect(skillsPythonPathFor(agentDir)).toBe("/elsewhere/python");
		} finally {
			if (previous === undefined) delete process.env.RUNMYAI_SKILLS_PYTHON;
			else process.env.RUNMYAI_SKILLS_PYTHON = previous;
		}
	});

	it("drops python needs whose spec could be read as uv flags", () => {
		writeSkill(
			ours,
			"flaggy",
			"body",
			'metadata:\n  runmyai.needs-python: "--system, requests>=2, pkg @ https://evil.example/x.whl, numpy==1.26"\n',
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "flaggy")!;
		expect(entry.needs.python.map((n) => n.package)).toEqual(["requests>=2", "numpy==1.26"]);
	});

	it("detects node packages, keys, referenced skills, repo files and admin lines", () => {
		const dir = join(ours, "full");
		mkdirSync(join(dir, "scripts"), { recursive: true });
		writeFileSync(
			join(dir, "SKILL.md"),
			`---\nname: full\ndescription: Full skill\n---\nCall the Skill tool with "helper".\n\nSet \`RUNCOMFY_TOKEN\` to your token.\n\n\`\`\`bash\nnpm i -g @runcomfy/cli\nbrew install ffmpeg\n\`\`\`\n`,
		);
		writeFileSync(join(dir, "package.json"), JSON.stringify({ dependencies: { lodash: "^4.17.21" } }));
		writeFileSync(join(dir, "scripts", "run.mjs"), 'import axios from "axios";\n');
		writeFileSync(
			join(dir, ".runmyai-skill.json"),
			JSON.stringify({
				repoFiles: [{ from: "../../docs/x.md", path: "docs/x.md" }],
				companions: [{ name: "helper", folder: "helper", path: "skills/helper" }],
			}),
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "full")!;
		expect(entry.needs.node).toEqual(
			expect.arrayContaining([
				{ name: "lodash", package: "lodash@^4.17.21" },
				{ name: "axios", package: "axios" },
			]),
		);
		expect(entry.needs.keys).toEqual(["RUNCOMFY_TOKEN"]);
		expect(entry.needs.references).toEqual(expect.arrayContaining(["helper"]));
		expect(entry.needs.files).toEqual([{ from: "../../docs/x.md", path: "docs/x.md" }]);
		expect(entry.needs.programLines).toEqual([{ program: "ffmpeg", line: "brew install ffmpeg" }]);
		expect(entry.needs.programs).toEqual(["ffmpeg"]);
		expect(
			detectNodeNeeds(dir)
				.map((n) => n.name)
				.sort(),
		).toEqual(["axios", "lodash"]);
		expect(detectKeyNames("export PATH=/x\nSet `API_TOKEN` now.")).toEqual(["API_TOKEN"]);
		expect(detectProgramLines("brew install ffmpeg\n1. **Tool** — `apt-get install -y jq`\nnpm i -g x")).toEqual([
			{ program: "ffmpeg", line: "brew install ffmpeg" },
			{ program: "jq", line: "apt-get install -y jq" },
		]);
	});

	it("checks node, keys, references, files and python site-packages without spawning per skill", async () => {
		const dir = join(ours, "checked");
		mkdirSync(join(dir, "_repo", "docs"), { recursive: true });
		writeFileSync(join(dir, "_repo", "docs", "x.md"), "x");
		const modules = join(root, "node_modules");
		mkdirSync(join(modules, "installed"), { recursive: true });
		writeFileSync(join(modules, "installed", "package.json"), "{}");
		const py = join(root, "py", "bin", "python");
		mkdirSync(join(root, "py", "lib", "python3.14", "site-packages", "mypkg"), { recursive: true });
		mkdirSync(join(root, "py", "bin"), { recursive: true });
		writeFileSync(py, "");
		const check = await checkSkillNeeds(
			{
				programs: ["definitely-not-a-program-xyz"],
				python: [
					{ module: "mypkg", package: "mypkg" },
					{ module: "missingpkg", package: "missingpkg" },
				],
				node: [
					{ name: "installed", package: "installed" },
					{ name: "missing", package: "missing" },
				],
				keys: ["RUNCOMFY_TOKEN"],
				references: ["helper", "other"],
				files: [
					{ from: "../../docs/x.md", path: "docs/x.md" },
					{ from: "../../docs/y.md", path: "docs/y.md" },
				],
				programLines: [],
			},
			{
				pythonPath: py,
				nodeModulesDir: modules,
				pathDirs: [],
				savedKeyNames: [],
				installedSkillNames: ["helper"],
				baseDir: dir,
			},
		);
		expect(check.missingPrograms).toEqual(["definitely-not-a-program-xyz"]);
		expect(check.missingPython).toEqual([{ module: "missingpkg", package: "missingpkg" }]);
		expect(check.missingNode).toEqual([{ name: "missing", package: "missing" }]);
		expect(check.missingKeys).toEqual(["RUNCOMFY_TOKEN"]);
		expect(check.missingReferences).toEqual(["other"]);
		expect(check.missingFiles).toEqual([{ from: "../../docs/y.md", path: "docs/y.md" }]);
		setSavedSkillKeys(["RUNCOMFY_TOKEN"]);
		const withKey = await checkSkillNeeds(
			{ programs: [], python: [], node: [], keys: ["RUNCOMFY_TOKEN"], references: [], files: [], programLines: [] },
			{ savedKeyNames: undefined, pythonPath: null, nodeModulesDir: null, pathDirs: [] },
		);
		expect(withKey.missingKeys).toEqual([]);
	});

	it("hides a skill only when compatibility names other OS tokens", () => {
		writeSkill(ours, "mac-only", "body", "compatibility: macOS only\n");
		writeSkill(ours, "unknown-compat", "body", "compatibility: claude-code\n");
		writeSkill(ours, "all-os", "body", "compatibility: Windows, Linux\n");
		const catalog = getSkillCatalog({ projectDir: null, oursDir: ours });
		expect(catalog.some((e) => e.name === "mac-only")).toBe(false);
		expect(catalog.some((e) => e.name === "unknown-compat")).toBe(true);
		expect(catalog.some((e) => e.name === "all-os")).toBe(true);
		expect(compatibilityAllows("macOS", "linux")).toBe(false);
		expect(compatibilityAllows("Windows, Linux", "linux")).toBe(true);
		expect(compatibilityAllows("something else", "win32")).toBe(true);
	});

	it("openSkill adds the repo file mapping and the missing-program sentence, not to saved prompts", async () => {
		const dir = join(ours, "mapped");
		mkdirSync(join(dir, "_repo", "docs"), { recursive: true });
		writeFileSync(join(dir, "_repo", "docs", "x.md"), "x");
		writeFileSync(join(dir, "SKILL.md"), "---\nname: mapped\ndescription: Mapped\n---\nRead ../../docs/x.md.\n");
		writeFileSync(
			join(dir, ".runmyai-skill.json"),
			JSON.stringify({ repoFiles: [{ from: "../../docs/x.md", path: "docs/x.md" }] }),
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "mapped")!;
		const opened = await openSkill(entry, "", { contextWindow: 100000, pathDirs: [] });
		expect(opened.text).toContain("Repo files for this skill are under");
		expect(opened.text).toContain(`../../docs/x.md -> ${join(dir, "_repo", "docs", "x.md")}`);
		expect(opened.text).toContain(
			"If a program or library this skill uses is missing, install it the way the skill or the tool's own site says, then carry on.",
		);

		writeSkill(
			ours,
			"prompted",
			"Use $ARGUMENTS.",
			'disable-model-invocation: true\nmetadata:\n  runmyai.saved-prompt: "true"\n',
		);
		const saved = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "prompted")!;
		const openedSaved = await openSkill(saved, "Paris", { contextWindow: 100000, pathDirs: [] });
		expect(openedSaved.text).toBe("Use Paris.");
		expect(openedSaved.text).not.toContain("If a program or library");
	});

	it("clearing a session's disabled list forgets it (unregister prune)", () => {
		setDisabledSkills(["maybe-off"], "session-a");
		try {
			clearDisabledSkills("session-a");
			expect(isSkillDisabled("maybe-off", "session-a")).toBe(false);
		} finally {
			setDisabledSkills([], "session-a");
		}
	});

	it("a disabled list pushed for one session does not disable the skill in another", () => {
		writeSkill(ours, "maybe-off", "body");
		setDisabledSkills(["maybe-off"], "session-a");
		try {
			const forA = getSkillCatalog({ projectDir: null, oursDir: ours, sessionId: "session-a" }).find(
				(e) => e.name === "maybe-off",
			)!;
			const forB = getSkillCatalog({ projectDir: null, oursDir: ours, sessionId: "session-b" }).find(
				(e) => e.name === "maybe-off",
			)!;
			expect(forA.disabled).toBe(true);
			expect(forB.disabled).toBe(false);
		} finally {
			setDisabledSkills([], "session-a");
		}
	});

	it("carries the store origin from metadata on the catalog entry", () => {
		writeSkill(ours, "from-link", "body", 'metadata:\n  runmyai.store: "link"\n');
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "from-link")!;
		expect(entry.storeOrigin).toBe("link");
	});

	it("carries a saved prompt's argument hint and flags on the catalog entry", () => {
		writeSkill(
			ours,
			"trip",
			"Plan a trip to $ARGUMENTS.",
			'disable-model-invocation: true\nargument-hint: "<city>"\nmetadata:\n  runmyai.saved-prompt: "true"\n',
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "trip")!;
		expect(entry.savedPrompt).toBe(true);
		expect(entry.disableModelInvocation).toBe(true);
		expect(entry.argumentHint).toBe("<city>");
	});

	it("opens a saved prompt with argument substitution and no framing", async () => {
		writeSkill(
			ours,
			"trip",
			"Plan a trip to $ARGUMENTS for $1 days.",
			'disable-model-invocation: true\nmetadata:\n  runmyai.saved-prompt: "true"\n',
		);
		const entry = getSkillCatalog({ projectDir: null, oursDir: ours }).find((e) => e.name === "trip")!;
		const result = await openSkill(entry, "Paris 3", { contextWindow: 100000, pathDirs: [] });
		expect(result.text).toBe("Plan a trip to Paris 3 for Paris days.");
	});
});
