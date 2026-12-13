import type { ExtensionAPI } from "../../core/extensions/types.ts";
import { createTokenWingProvider } from "./provider.ts";

export default function tokenWingExtension(pi: ExtensionAPI): void {
	pi.registerProvider(createTokenWingProvider());
}
