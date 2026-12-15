import { existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
	checkSkillNeeds,
	getSkillCatalog,
	isSkillDisabled,
	openSkill,
	packageForImport,
	pythonStdlibNames,
	setDisabledSkills,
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
		rmSync(root, { recursive: true, force: true });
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

		const catalog = getSkillCatalog({ projectDir: null, oursDir: ours });
		const entry = catalog.find((e) => e.name === "needs-skill")!;
		expect(entry.needs.programs).toEqual(["git", "ffmpeg"]);
		// Each python need carries both names: the import and the package to install.
		expect(entry.needs.python).toEqual(
			expect.arrayContaining([
				{ module: "requests", package: "requests>=2" },
				{ module: "httpx", package: "httpx" },
			]),
		);
		expect(entry.needs.python.map((n) => n.module)).not.toContain("os");
		expect(entry.needs.python.map((n) => n.module)).not.toContain("helper");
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
		expect(fallback.has("os")).toBe(true);
		expect(fallback.size).toBeLessThan(200);
	});

	it("checks program and python needs against the environment", async () => {
		const binDir = join(root, "bin");
		mkdirSync(binDir, { recursive: true });
		writeFileSync(join(binDir, "git"), "#!/bin/sh\n");
		const { missingPrograms, missingPython } = await checkSkillNeeds(
			{
				programs: ["git", "definitely-not-a-program-xyz"],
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
			{ programs: ["git"], python: [{ module: "json", package: "json" }] },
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
		expect(result.text).toContain("Missing: definitely-not-a-program-xyz.");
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
		expect(result.text).toContain("Section 8 (line ");
		expect(result.text).toContain(`Read ${entry.filePath} for the rest when you need it.)`);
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
