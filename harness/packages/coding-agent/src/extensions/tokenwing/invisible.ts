import type { Context, Message, TextContent, Tool } from "@earendil-works/pi-ai";

// Characters text can hide instructions in: zero-width spaces, the word joiner and a byte-order mark inside text,
// the bidirectional embeddings / overrides / isolates, the Mongolian vowel separator, and the tag block.
// Zero-width joiner and non-joiner stay: emoji sequences and several scripts need them.
const INVISIBLE = /[​⁠﻿᠎‪-‮⁦-⁩\u{E0000}-\u{E007F}]/gu;

/** [text] without the invisible characters above (the same text when it has none). */
export function stripInvisible(text: string): string {
	return text.replace(INVISIBLE, "");
}

const cleanText = (part: TextContent): TextContent =>
	part.text === stripInvisible(part.text) ? part : { ...part, text: stripInvisible(part.text) };
const cleanTool = (tool: Tool): Tool =>
	tool.description === stripInvisible(tool.description)
		? tool
		: { ...tool, description: stripInvisible(tool.description) };

function cleanMessage(message: Message): Message {
	switch (message.role) {
		case "system":
			return {
				...message,
				content:
					typeof message.content === "string" ? stripInvisible(message.content) : message.content.map(cleanText),
				...(message.sections && {
					sections: Object.fromEntries(
						Object.entries(message.sections).map(([name, text]) => [
							name,
							text === null ? null : stripInvisible(text),
						]),
					),
				}),
				...(message.toolsAdded && { toolsAdded: message.toolsAdded.map(cleanTool) }),
			};
		case "toolResult":
			return { ...message, content: message.content.map((part) => (part.type === "text" ? cleanText(part) : part)) };
		default:
			// The user's own words and the model's replies are left as they are.
			return message;
	}
}

/**
 * The model call's context with the invisible characters taken out of everything that does not come from the user or
 * the model: the system text (project notes, skills list), system messages, tool descriptions and tool results.
 * The same input always gives the same output, so the engine's saved memory of the chat stays valid.
 */
export function cleanInvisible(context: Context): Context {
	return {
		...context,
		...(context.systemPrompt !== undefined && { systemPrompt: stripInvisible(context.systemPrompt) }),
		messages: context.messages.map(cleanMessage),
		...(context.tools && { tools: context.tools.map(cleanTool) }),
	};
}
