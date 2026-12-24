/**
 * Connector status and actions for the app, registered by the MCP extension.
 *
 * The extension owns the connections; RPC mode (which serves the app's Settings page) reads here.
 * Sign-in is two-phase for the same reason the manager's is: the authorization URL is known only
 * once discovery finishes, so `signIn` resolves with it (or an error line) while the browser flow
 * itself keeps running in the harness — the app opens the URL and polls `statuses()` for the result.
 */

export interface ConnectorStatus {
	name: string;
	transport: "stdio" | "http";
	url?: string;
	enabled: boolean;
	/** Connection state, or `disabled` for a switched-off entry. */
	state: string;
	error?: string;
	signedIn: boolean;
	authExpired: boolean;
	toolsChanged: boolean;
	tools: string[];
	prompts: string[];
}

export interface ConnectorActions {
	statuses(): Promise<ConnectorStatus[]>;
	/** Start a sign-in; resolves with the authorization URL once known, or an error line. */
	signIn(name: string): Promise<string>;
	/** Cancel a sign-in started earlier (the browser flow stops; nothing is stored). */
	cancelSignIn(name: string): void;
	retry(name: string): Promise<string | undefined>;
	signOut(name: string): Promise<boolean>;
	acknowledgeToolsChanged(name: string): void;
}

let actions: ConnectorActions | undefined;
const authExpiredListeners = new Set<(name: string) => void>();

export function setConnectorActions(next: ConnectorActions | undefined): void {
	actions = next;
}

export function getConnectorActions(): ConnectorActions | undefined {
	return actions;
}

/** Subscribe to "this connector's sign-in expired" (the app shows a card in the chat). */
export function onConnectorAuthExpired(listener: (name: string) => void): () => void {
	authExpiredListeners.add(listener);
	return () => authExpiredListeners.delete(listener);
}

export function emitConnectorAuthExpired(name: string): void {
	for (const listener of authExpiredListeners) listener(name);
}
