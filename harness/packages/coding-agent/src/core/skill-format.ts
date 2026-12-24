import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { ENV_AGENT_DIR, getAgentDir } from "../config.ts";

/** What the model reads when the user asks it to write or change a skill. */
export const skillFormatText = `# How to write a skill

A skill is a folder with a file named SKILL.md in it. Name the folder like the skill. Scripts and other files the skill needs go in the same folder.

\`\`\`text
pdf-tools/
  SKILL.md
  scripts/extract.sh
\`\`\`

SKILL.md starts with two fields, then the instructions:

\`\`\`markdown
---
name: pdf-tools
description: "Extract text and tables from PDF files. Use when reading, converting or checking PDFs."
---

# PDF tools

Run scripts/extract.sh with the PDF's path. It prints the text.
\`\`\`

- name: lowercase letters, numbers and hyphens, at most 64 characters.
- description: what the skill does and when to use it, in double quotes, at most 1024 characters. The list of installed skills shows only the name and the description, so the description decides when the skill is used. Name the words and situations it is for.
- The instructions are read when the skill is opened. Write them as direct steps, and name the skill's own files relative to its folder.
- Name the programs and libraries the skill needs, and how to install them.
- Keep SKILL.md under 500 lines. Put long details in files of their own, and say in SKILL.md when to read each one.

A new or changed skill counts from the next message on.
`;

let writtenTo: string | undefined;

/**
 * The page with [skillFormatText], in the app's data folder (written once per start, when the app gave one): a path
 * inside the app is another one at every start of an AppImage.
 */
export function skillFormatPath(): string {
	const path = join(getAgentDir(), "docs", "skill-format.md");
	if (process.env[ENV_AGENT_DIR] && writtenTo !== path) {
		try {
			mkdirSync(dirname(path), { recursive: true });
			writeFileSync(path, skillFormatText);
			writtenTo = path;
		} catch {
			// (the model is told when it can't be read)
		}
	}
	return path;
}
