const MAX_CHARACTERS = 200;
// Overleaf names every commit the same, which tells versions apart from nothing.
const PLACEHOLDERS = /^(overleaf commit|update on overleaf\.?)$/i;

/** The first line of a commit message, or undefined when it says nothing. */
export function commitSummary(message: string | undefined): string | undefined {
  const line = message?.trim().split(/\r?\n/, 1)[0].trim();
  if (!line || PLACEHOLDERS.test(line)) return undefined;
  const characters = Array.from(line);
  return characters.length > MAX_CHARACTERS ? `${characters.slice(0, MAX_CHARACTERS).join("")}…` : line;
}
