// Background jobs end-to-end: the bash tool on the real terminal
// helper — a command outlives its wait, becomes a job, the notice wakes an
// idle focused chat; a busy chat gets the notice at reply end; a harness
// restart (new registry/client, same helper) takes the jobs over.
//
// Skipped unless the helper binary has been built:
//   cargo build   (in native/term-helper at the repo root)
import { type ChildProcess, spawn } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai";
import { Type } from "typebox";
import { afterEach, describe, expect, it, vi } from "vitest";
import { HelperClient } from "../../src/core/jobs/helper-client.ts";
import { JobRegistry, setJobRegistryForTest } from "../../src/core/jobs/registry.ts";
import { helperAddress } from "../fake-helper.ts";
import { createHarness, getMessageText, type Harness } from "./harness.ts";

const here = dirname(fileURLToPath(import.meta.url));
const HELPER_BIN = join(
	here,
	"..",
	"..",
	"..",
	"..",
	"..",
	"native",
	"term-helper",
	"target",
	"debug",
	process.platform === "win32" ? "term-helper.exe" : "term-helper",
);

// Condition waits with a generous bound: under heavy machine load the
// bare vi.waitFor default (1 s) is not enough for events that are merely
// slow, which made these suites flaky while passing alone.
const waitFor = (cond: () => void, opts?: { timeout?: number; interval?: number }) =>
	vi.waitFor(cond, { timeout: Math.max(opts?.timeout ?? 0, 120000), interval: opts?.interval ?? 25 });

describe("background jobs end-to-end", () => {
	const cleanups: Array<() => void> = [];
	let helper: ChildProcess | undefined;
	let sockDir: string | undefined;

	afterEach(async () => {
		setJobRegistryForTest(undefined);
		helper?.kill();
		if (helper && helper.exitCode === null && helper.signalCode === null) {
			await Promise.race([new Promise((r) => helper!.once("exit", r)), new Promise((r) => setTimeout(r, 60_000))]);
		}
		helper = undefined;
		if (sockDir) rmSync(sockDir, { recursive: true, force: true });
		sockDir = undefined;
		while (cleanups.length) cleanups.pop()?.();
	});

	async function startRealHelper(): Promise<string> {
		// Short socket dir: Unix socket paths are length-capped.
		sockDir = mkdtempSync(join(tmpdir().length > 60 ? "/tmp" : tmpdir(), "th-suite-"));
		const sock = helperAddress(sockDir!, "s.sock");
		const listening = () =>
			process.platform === "win32" ? readdirSync("\\\\.\\pipe\\").includes(basename(sock)) : existsSync(sock);
		helper = spawn(HELPER_BIN, ["--agent-dir", join(sockDir!, "agent"), "--socket", sock], {
			stdio: ["ignore", "ignore", "pipe"],
		});
		const deadline = Date.now() + 120_000;
		while (!listening()) {
			if (Date.now() > deadline) throw new Error("helper socket never appeared");
			await new Promise((r) => setTimeout(r, 25));
		}
		return sock;
	}

	function wireRegistry(harness: Harness, sock: string, agentDir: string): JobRegistry {
		const registry = new JobRegistry({
			client: new HelperClient(sock),
			agentDir,
			bundleWindowMs: 10,
		});
		setJobRegistryForTest(registry);
		const session = harness.session;
		registry.registerSession({
			sessionId: session.sessionId,
			getSessionFile: () => session.sessionManager.getSessionFile() ?? null,
			getCwd: () => harness.tempDir,
			isStreaming: () => session.isStreaming,
			appendJobEntry: (data) => session.sessionManager.appendCustomEntry("runmyai-job", data),
			sendNotice: (content, opts) =>
				session.sendCustomMessage(
					{ customType: "runmyai-job-notice", content, display: false, details: { noticeIds: opts.noticeIds } },
					{ deliverAs: opts.deliverAs, triggerTurn: opts.triggerTurn },
				),
		});
		registry.setFocused(session.sessionId);
		return registry;
	}

	function customTexts(harness: Harness): string[] {
		return harness.session.messages.filter((m) => m.role === "custom").map((m) => getMessageText(m));
	}

	it("a command outliving its wait becomes a job and the notice wakes the idle chat", async () => {
		if (!existsSync(HELPER_BIN)) return;
		const sock = await startRealHelper();
		// No tools override: the session seeds the real builtin definitions
		// (bash/job active by default), which is also what gives the bash
		// tool its session context.
		const harness = await createHarness();
		cleanups.push(() => harness.cleanup());
		const registry = wireRegistry(harness, sock, join(sockDir!, "agent"));
		await registry.start();

		harness.setResponses([
			fauxAssistantMessage([fauxToolCall("bash", { command: "sleep 2; echo e2e-done", wait_seconds: 1 })], {
				stopReason: "toolUse",
			}),
			fauxAssistantMessage("backgrounded ok"),
			fauxAssistantMessage("notice received"),
		]);
		await harness.session.prompt("run it in the background");
		const toolResult = harness.session.messages.findLast((m) => m.role === "toolResult" && m.toolName === "bash");
		expect(toolResult && getMessageText(toolResult)).toContain("Still running after 1 seconds");

		// The job finishes ~1 s later; idle + focused → the notice wakes a new turn.
		await waitFor(() => expect(customTexts(harness).join("\n")).toContain("Background job finished"), {
			timeout: 20000,
			interval: 100,
		});
		expect(customTexts(harness).join("\n")).toContain("e2e-done");
		await waitFor(() =>
			expect(
				harness.session.messages.some(
					(m) => m.role === "assistant" && getMessageText(m).includes("notice received"),
				),
			),
		);
	}, 60000);

	it("a busy chat gets the notice at reply end, not mid-reply", async () => {
		if (!existsSync(HELPER_BIN)) return;
		const sock = await startRealHelper();
		let releaseWait: (() => void) | undefined;
		const waitGate = new Promise<void>((resolve) => {
			releaseWait = resolve;
		});
		const harness = await createHarness({
			extensionFactories: [
				(pi) => {
					pi.registerTool({
						name: "slow",
						label: "Slow",
						description: "Blocks until released",
						parameters: Type.Object({}),
						execute: async () => {
							await waitGate;
							return { content: [{ type: "text", text: "slow done" }], details: {} };
						},
					});
				},
			],
		});
		cleanups.push(() => harness.cleanup());
		const registry = wireRegistry(harness, sock, join(sockDir!, "agent"));
		await registry.start();

		harness.setResponses([
			fauxAssistantMessage([fauxToolCall("bash", { command: "sleep 2; echo busy-done", wait_seconds: 1 })], {
				stopReason: "toolUse",
			}),
			fauxAssistantMessage([fauxToolCall("slow", {})], { stopReason: "toolUse" }),
			fauxAssistantMessage("slow finished"),
			fauxAssistantMessage("busy notice received"),
		]);
		const promptPromise = harness.session.prompt("start");
		// Wait until the slow tool is running, then until the job has finished
		// (its notice is created while streaming → followUp delivery).
		await waitFor(() => expect(registry.listJobs().some((j) => j.exit !== undefined)).toBe(true), {
			timeout: 20000,
			interval: 100,
		});
		releaseWait?.();
		await promptPromise;
		expect(customTexts(harness).join("\n")).toContain("busy-done");
		await waitFor(() =>
			expect(
				harness.session.messages.some(
					(m) => m.role === "assistant" && getMessageText(m).includes("busy notice received"),
				),
			),
		);
		// The notice landed after the slow tool's result, not mid-tool.
		const roles = harness.session.messages.map((m) => m.role);
		const customAt = roles.indexOf("custom");
		const slowResultAt = harness.session.messages.findIndex((m) => m.role === "toolResult" && m.toolName === "slow");
		expect(customAt).toBeGreaterThan(slowResultAt);
	}, 60000);

	it("a harness restart takes the jobs over and the model is told", async () => {
		if (!existsSync(HELPER_BIN)) return;
		const sock = await startRealHelper();
		const harness = await createHarness();
		cleanups.push(() => harness.cleanup());
		const agentDir = join(sockDir!, "agent");
		const first = wireRegistry(harness, sock, agentDir);
		await first.start();

		harness.setResponses([
			fauxAssistantMessage([fauxToolCall("bash", { command: "sleep 4; echo takeover-done", wait_seconds: 1 })], {
				stopReason: "toolUse",
			}),
			fauxAssistantMessage("backgrounded"),
			fauxAssistantMessage("takeover noted"),
		]);
		await harness.session.prompt("start a long job");
		expect(harness.session.isStreaming).toBe(false);
		const jobId = first.listJobs()[0]!.jobId;

		// Harness "restart": drop the client/registry, new ones against the same helper.
		first.dispose();
		const second = wireRegistry(harness, sock, agentDir);
		await second.start();

		await waitFor(() => expect(customTexts(harness).join("\n")).toContain("Part of the app restarted"), {
			timeout: 20000,
			interval: 100,
		});
		expect(customTexts(harness).join("\n")).toContain(jobId);
		// The still-running job then finishes normally and is noticed too.
		await waitFor(() => expect(customTexts(harness).join("\n")).toContain("takeover-done"), {
			timeout: 20000,
			interval: 100,
		});
	}, 60000);
});
