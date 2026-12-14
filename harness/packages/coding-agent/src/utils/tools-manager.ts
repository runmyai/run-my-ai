import { existsSync } from "node:fs";
import { delimiter, join } from "node:path";
import { spawnSync } from "child_process";
import { platform } from "os";

interface ToolConfig {
	name: string;
	binaryName: string;
	systemBinaryNames?: string[];
	notFoundMessage: string;
}

const TOOLS: Record<string, ToolConfig> = {
	fd: {
		name: "fd",
		binaryName: "fd",
		systemBinaryNames: ["fd", "fdfind"],
		notFoundMessage:
			"fd not found. Install fd with your system package manager and ensure `fd` (or `fdfind` on Debian/Ubuntu) is on PATH.",
	},
	rg: {
		name: "ripgrep",
		binaryName: "rg",
		notFoundMessage:
			"ripgrep not found. Install ripgrep with your system package manager and ensure `rg` is on PATH.",
	},
};

// Check if a command exists in PATH by trying to run it
function commandExists(cmd: string): boolean {
	try {
		const result = spawnSync(cmd, ["--version"], { stdio: "pipe" });
		// Check for ENOENT error (command not found)
		return result.error === undefined || result.error === null;
	} catch {
		return false;
	}
}

/** Folders holding our shipped tools, named by the app (`RUNMYAI_RUNTIME_BIN`). */
function runtimeBinDirs(): string[] {
	const value = process.env.RUNMYAI_RUNTIME_BIN;
	if (!value) return [];
	return value.split(delimiter).filter(Boolean);
}

// Get the path to a tool: our shipped copy (named by the app, never via
// PATH) first, then PATH; null when neither has it.
export function getToolPath(tool: "fd" | "rg"): string | null {
	const config = TOOLS[tool];
	if (!config) return null;

	const exeSuffix = platform() === "win32" ? ".exe" : "";
	for (const dir of runtimeBinDirs()) {
		const candidate = join(dir, `${config.binaryName}${exeSuffix}`);
		if (existsSync(candidate)) return candidate;
	}

	const systemBinaryNames = config.systemBinaryNames ?? [config.binaryName];
	for (const systemBinaryName of systemBinaryNames) {
		if (commandExists(systemBinaryName)) {
			return systemBinaryName;
		}
	}

	return null;
}

// Termux package names for tools
const TERMUX_PACKAGES: Record<string, string> = {
	fd: "fd",
	rg: "ripgrep",
};

export interface ToolStatus {
	type: "info" | "warning";
	message: string;
}

/**
 * Ensure a tool is available on PATH.
 * Reports through `onStatus` when the tool is missing.
 * Returns the tool path, or undefined if unavailable.
 */
export async function ensureTool(
	tool: "fd" | "rg",
	onStatus?: (status: ToolStatus) => void,
): Promise<string | undefined> {
	const existingPath = getToolPath(tool);
	if (existingPath) {
		return existingPath;
	}

	const config = TOOLS[tool];
	if (!config) return undefined;

	// On Android/Termux, users install tools with pkg.
	if (platform() === "android") {
		const pkgName = TERMUX_PACKAGES[tool] ?? tool;
		onStatus?.({ type: "warning", message: `${config.name} not found. Install with: pkg install ${pkgName}` });
		return undefined;
	}

	onStatus?.({ type: "warning", message: config.notFoundMessage });
	return undefined;
}
