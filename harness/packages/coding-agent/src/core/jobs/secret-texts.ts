// Texts and helpers for passwords a command asks for: the model's hidden pick among saved passwords, the
// save-a-password tool, and the `$NAME` keys a command can carry (filled by the app, never seen by the model).

/** One entry in the pick list, as the app phrases its known uses. */
export interface SecretPickEntryText {
	name: string;
	uses: Array<{ program: string; target: string }>;
}

/** The hidden pick's question (proposed wording, texts file section 4). */
export function secretPickQuestionText(input: {
	prompt: string;
	command: string;
	entries: SecretPickEntryText[];
}): string {
	const lines = [
		`A command needs a password (${input.prompt}, from ${input.command}). Saved passwords:`,
		"0. None of these",
		...input.entries.map((entry, i) => {
			const uses = entry.uses.map((u) => (u.target ? `${u.program} ${u.target}` : u.program)).join(", ");
			return `${i + 1}. ${entry.name}${uses ? ` - used for ${uses}` : ""}`;
		}),
		"Answer with just the number.",
	];
	return lines.join("\n");
}

/** After a wrong pick answer (proposed wording, texts file section 4). */
export const SECRET_PICK_WRONG_ANSWER_LINE =
	'Your last answer was not a number, so it was taken as "none of these". The user is being asked to type the password.';

/** An unknown secret name in the job tool (texts file section 4). */
export function unknownJobSecretLine(name: string): string {
	return `There is no saved password or key called ${name}.`;
}

/** The save-secret tool's description (proposed wording, texts file section 4). */
export const SAVE_SECRET_TOOL_DESCRIPTION =
	'Offer the user a small pop-up to save a password or key they gave you. Only the user can save it; never pass the secret itself. description: the name to offer, e.g. "GitHub token".';

/** The save-secret tool's result (proposed wording, texts file section 4). */
export const SAVE_SECRET_TOOL_RESULT = "The pop-up is shown. You will be told if the user saved it.";

/** Told to the model after the user saved from the pop-up (proposed wording). */
export function secretSaveSavedLine(name: string): string {
	return `The user saved the password as "${name}".`;
}

/** Told to the model after the user declined the pop-up (proposed wording). */
export const SECRET_SAVE_NOT_SAVED_LINE = "The user did not save the password.";

/** The `$NAME` tokens in a command (a backslash-escaped `\$` is literal), in order, deduped. */
export function secretFillNames(command: string): string[] {
	const names: string[] = [];
	for (const match of command.matchAll(/(?<!\\)\$([A-Za-z_][A-Za-z0-9_]*)/g)) {
		const name = match[1]!;
		if (!names.includes(name)) names.push(name);
	}
	return names;
}
