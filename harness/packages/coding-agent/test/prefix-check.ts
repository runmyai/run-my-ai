/** The [url] of a mark between two requests: what was read before it may change. */
export const WENT_BACK = "went back";

export interface SentRequest {
	url: string;
	headers: Record<string, string>;
	body: Record<string, unknown> | undefined;
}

const same = (a: unknown, b: unknown): boolean => JSON.stringify(a) === JSON.stringify(b);

/**
 * What the engine has read must stay word for word in every later request of the chat: a model whose memory cannot go
 * back reads the whole chat again from the first place that differs.
 *
 * The first thing each request changed of what the request before it (of the same chat) sent, as one line each.
 */
export function changesOfWhatWasRead(requests: readonly SentRequest[]): string[] {
	const found: string[] = [];
	const before = new Map<string, Record<string, unknown>>();
	for (const { url, headers, body } of requests) {
		// (the user went back, or the chat was compacted: earlier text changes on purpose)
		if (url === WENT_BACK) before.clear();
		// (a side request, as a summary, leaves the chat's own state alone)
		if (!url.includes("/chat/completions") || !body || body.cache_disk_save === false) continue;
		const chat = headers["x-conversation-id"] ?? "";
		const last = before.get(chat);
		before.set(chat, body);
		if (!last) continue;
		for (const key of ["tools", "chat_template_kwargs"]) {
			if (!same(last[key], body[key])) found.push(`${key} differ`);
		}
		const [old, now] = [last.messages as unknown[], body.messages as unknown[]];
		const at = old.findIndex((message, i) => !same(message, now[i]));
		if (at < 0) continue;
		// (a paused reply that goes on: more was written into the same message)
		if (at === old.length - 1 && last.continue_final_message && (now[at] as { role?: string })?.role === "assistant")
			continue;
		found.push(
			`message ${at} of ${old.length}: ${JSON.stringify(old[at]).slice(0, 260)} -> ${JSON.stringify(now[at])?.slice(0, 260)}`,
		);
	}
	return found;
}
