import { ConvexError } from "convex/values";

/**
 * The text of a caught error that can be shown to the user.
 * Messages meant for users arrive as ConvexError data. For any other server
 * error the client only sees a technical wrapper, so the fallback is used.
 */
export function getErrorMessage(error: unknown, fallback = "Something went wrong. Please try again."): string {
  if (error instanceof ConvexError) {
    return typeof error.data === "string" ? error.data : fallback;
  }
  if (error instanceof Error && error.message && !error.message.startsWith("[CONVEX")) {
    return error.message;
  }
  return fallback;
}
