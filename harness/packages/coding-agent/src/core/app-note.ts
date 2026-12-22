/**
 * [text] as news from the app. These messages reach the model in the user's place, so the start says who wrote them
 * (the opening's rules explain it).
 */
export const appNote = (text: string): string => `[App note] ${text}`;
