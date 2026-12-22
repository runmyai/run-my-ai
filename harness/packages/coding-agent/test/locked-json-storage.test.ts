import { existsSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import lockfile from "proper-lockfile";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { FileLockedJsonStorageBackend } from "../src/core/locked-json-storage.ts";

describe("FileLockedJsonStorageBackend", () => {
	const tempDir = join(tmpdir(), `pi-test-locked-json-storage-${Date.now()}-${Math.random().toString(36).slice(2)}`);
	const authJsonPath = join(tempDir, "auth.json");

	beforeEach(() => {
		if (existsSync(tempDir)) rmSync(tempDir, { recursive: true });
		mkdirSync(tempDir, { recursive: true });
	});

	afterEach(() => {
		if (existsSync(tempDir)) rmSync(tempDir, { recursive: true });
		vi.restoreAllMocks();
	});

	function writeAuthJson(data: Record<string, unknown>): void {
		writeFileSync(authJsonPath, JSON.stringify(data));
	}

	test("retries a briefly contended file lock", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const release = vi.fn(async () => {});
		const lockSpy = vi
			.spyOn(lockfile, "lock")
			.mockRejectedValueOnce(Object.assign(new Error("locked"), { code: "ELOCKED" }))
			.mockResolvedValueOnce(release);
		vi.spyOn(Math, "random").mockReturnValue(0);
		const update = vi.fn(async () => ({ result: undefined }));

		await backend.withLockAsync(update);

		expect(lockSpy).toHaveBeenCalledTimes(2);
		expect(update).toHaveBeenCalledTimes(1);
		expect(release).toHaveBeenCalledTimes(1);
	});

	describe("Windows EPERM on lock acquisition", () => {
		// #10801: a delete-pending lock directory on Windows makes mkdir fail with EPERM briefly.
		const eperm = () => Object.assign(new Error("operation not permitted"), { code: "EPERM" });
		const originalPlatform = process.platform;
		const setPlatform = (platform: NodeJS.Platform) =>
			Object.defineProperty(process, "platform", { value: platform, configurable: true });

		afterEach(() => {
			setPlatform(originalPlatform);
		});

		test("retries transient EPERM on Windows (async)", async () => {
			setPlatform("win32");
			writeAuthJson({});
			const backend = new FileLockedJsonStorageBackend(authJsonPath);
			const release = vi.fn(async () => {});
			const lockSpy = vi.spyOn(lockfile, "lock").mockRejectedValueOnce(eperm()).mockResolvedValueOnce(release);
			vi.spyOn(Math, "random").mockReturnValue(0);
			const update = vi.fn(async () => ({ result: undefined }));

			await backend.withLockAsync(update);

			expect(lockSpy).toHaveBeenCalledTimes(2);
			expect(update).toHaveBeenCalledTimes(1);
			expect(release).toHaveBeenCalledTimes(1);
		});

		test("surfaces persistent EPERM on Windows after a bounded number of retries (async)", async () => {
			setPlatform("win32");
			writeAuthJson({});
			const backend = new FileLockedJsonStorageBackend(authJsonPath);
			const lockSpy = vi.spyOn(lockfile, "lock").mockImplementation(async () => {
				throw eperm();
			});
			vi.spyOn(Math, "random").mockReturnValue(0);
			const update = vi.fn(async () => ({ result: undefined }));

			await expect(backend.withLockAsync(update)).rejects.toMatchObject({ code: "EPERM" });

			expect(lockSpy).toHaveBeenCalledTimes(6);
			expect(update).not.toHaveBeenCalled();
		});

		test("does not retry EPERM on other platforms (async)", async () => {
			setPlatform("linux");
			writeAuthJson({});
			const backend = new FileLockedJsonStorageBackend(authJsonPath);
			const lockSpy = vi.spyOn(lockfile, "lock").mockRejectedValueOnce(eperm());

			await expect(backend.withLockAsync(async () => ({ result: undefined }))).rejects.toMatchObject({
				code: "EPERM",
			});
			expect(lockSpy).toHaveBeenCalledTimes(1);
		});

		test("retries transient EPERM on Windows (sync)", () => {
			setPlatform("win32");
			writeAuthJson({});
			const backend = new FileLockedJsonStorageBackend(authJsonPath);
			const release = vi.fn();
			const lockSpy = vi
				.spyOn(lockfile, "lockSync")
				.mockImplementationOnce(() => {
					throw eperm();
				})
				.mockReturnValueOnce(release);
			const update = vi.fn(() => ({ result: undefined }));

			backend.withLock(update);

			expect(lockSpy).toHaveBeenCalledTimes(2);
			expect(update).toHaveBeenCalledTimes(1);
			expect(release).toHaveBeenCalledTimes(1);
		});
	});

	test("surfaces a compromised file storage lock", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const update = vi.fn(async () => ({ result: undefined, next: JSON.stringify({}) }));
		const compromised = new Error("lock compromised");
		vi.spyOn(lockfile, "lock").mockImplementation(async (_file, options) => {
			options?.onCompromised?.(compromised);
			return async () => {};
		});

		await expect(backend.withLockAsync(update)).rejects.toThrow(compromised);
		expect(update).not.toHaveBeenCalled();
		expect(JSON.parse(readFileSync(authJsonPath, "utf8"))).toEqual({
			anthropic: { type: "api_key", key: "stored" },
		});
	});

	test("pre-aborted file operations do not create the backing file or run the mutation", async () => {
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const controller = new AbortController();
		controller.abort();
		const update = vi.fn(async () => ({ result: undefined, next: JSON.stringify({}) }));

		await expect(backend.withLockAsync(update, { signal: controller.signal })).rejects.toMatchObject({
			name: "AbortError",
		});
		expect(update).not.toHaveBeenCalled();
		expect(existsSync(authJsonPath)).toBe(false);
	});

	// #11655: aliases of the same auth.json must share one lock.
	test("a symlinked auth.json path waits for the lock held on the real file", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const aliasPath = join(tempDir, "alias.json");
		symlinkSync(authJsonPath, aliasPath);
		const release = await lockfile.lock(authJsonPath, { realpath: false });
		const backend = new FileLockedJsonStorageBackend(aliasPath);
		const update = vi.fn(async () => ({ result: undefined, next: JSON.stringify({}) }));
		const syncUpdate = vi.fn(() => ({ result: undefined, next: JSON.stringify({}) }));

		try {
			const controller = new AbortController();
			const pending = backend.withLockAsync(update, { signal: controller.signal });
			await new Promise((resolve) => setTimeout(resolve, 200));
			controller.abort();
			await expect(pending).rejects.toMatchObject({ name: "AbortError" });
			expect(() => backend.withLock(syncUpdate)).toThrow(expect.objectContaining({ code: "ELOCKED" }));
		} finally {
			await release();
		}
		expect(update).not.toHaveBeenCalled();
		expect(syncUpdate).not.toHaveBeenCalled();
		expect(JSON.parse(readFileSync(authJsonPath, "utf8"))).toEqual({
			anthropic: { type: "api_key", key: "stored" },
		});
	});

	test("aborts while waiting for a held file lock without running the mutation later", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const release = await lockfile.lock(authJsonPath, { realpath: false });
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const controller = new AbortController();
		const update = vi.fn(async () => ({ result: undefined, next: JSON.stringify({}) }));
		const pending = backend.withLockAsync(update, { signal: controller.signal });

		await new Promise((resolve) => setTimeout(resolve, 10));
		controller.abort();
		await expect(pending).rejects.toMatchObject({ name: "AbortError" });
		expect(update).not.toHaveBeenCalled();

		await release();
		await new Promise((resolve) => setTimeout(resolve, 150));
		expect(update).not.toHaveBeenCalled();
		expect(JSON.parse(readFileSync(authJsonPath, "utf8"))).toEqual({
			anthropic: { type: "api_key", key: "stored" },
		});
	});

	test("releases a file lock acquired concurrently with cancellation before mutation", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const controller = new AbortController();
		const release = vi.fn(async () => {});
		vi.spyOn(lockfile, "lock").mockImplementation(async () => {
			controller.abort();
			return release;
		});
		const update = vi.fn(async () => ({ result: undefined, next: JSON.stringify({}) }));

		await expect(backend.withLockAsync(update, { signal: controller.signal })).rejects.toMatchObject({
			name: "AbortError",
		});
		await new Promise((resolve) => setTimeout(resolve, 0));
		expect(update).not.toHaveBeenCalled();
		expect(release).toHaveBeenCalledTimes(1);
	});

	test("holds the file lock until a cancelled active callback settles without committing it", async () => {
		writeAuthJson({ anthropic: { type: "api_key", key: "stored" } });
		const backend = new FileLockedJsonStorageBackend(authJsonPath);
		const controller = new AbortController();
		let markStarted: (() => void) | undefined;
		let finish: (() => void) | undefined;
		const started = new Promise<void>((resolve) => {
			markStarted = resolve;
		});
		const blocked = new Promise<void>((resolve) => {
			finish = resolve;
		});
		const pending = backend.withLockAsync(
			async () => {
				markStarted?.();
				await blocked;
				return { result: undefined, next: JSON.stringify({ openai: { type: "api_key", key: "cancelled" } }) };
			},
			{ signal: controller.signal },
		);

		await started;
		controller.abort();
		const competingMutation = vi.fn(async () => ({
			result: undefined,
			next: JSON.stringify({ google: { type: "api_key", key: "committed" } }),
		}));
		const competing = backend.withLockAsync(competingMutation);
		await new Promise((resolve) => setTimeout(resolve, 20));
		expect(competingMutation).not.toHaveBeenCalled();

		finish?.();
		await expect(pending).rejects.toMatchObject({ name: "AbortError" });
		await competing;
		expect(competingMutation).toHaveBeenCalledTimes(1);
		expect(JSON.parse(readFileSync(authJsonPath, "utf8"))).toEqual({
			google: { type: "api_key", key: "committed" },
		});
	});
});
