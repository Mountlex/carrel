import { ConvexError } from "convex/values";
import { describe, expect, it } from "vitest";
import { getErrorMessage } from "./errors";
import { getGitLabAuthKind } from "./gitlabAuth";

describe("getErrorMessage", () => {
  it("shows the text the server meant for the user", () => {
    const error = new ConvexError("Rate limit exceeded. Try again in 5 seconds.");
    // The client library replaces the message with a technical wrapper.
    error.message = "[CONVEX A(sync:buildPaper)] [Request ID: 1] Server Error";
    expect(getErrorMessage(error, "Build failed")).toBe("Rate limit exceeded. Try again in 5 seconds.");
  });

  it("hides technical server errors", () => {
    expect(getErrorMessage(new Error("[CONVEX M(papers:update)] [Request ID: 1] Server Error"), "Update failed")).toBe("Update failed");
    expect(getErrorMessage(null, "Update failed")).toBe("Update failed");
  });

  it("keeps ordinary client errors", () => {
    expect(getErrorMessage(new Error("Failed to fetch"))).toBe("Failed to fetch");
  });
});

it("recognizes GitLab sign-in problems in server errors", () => {
  const error = new ConvexError("GitLab authentication failed. Reconnect your GitLab account on the Carrel website and retry.");
  error.message = "[CONVEX A(git:listUserGitLabRepos)] [Request ID: 1] Server Error";
  expect(getGitLabAuthKind(error).kind).toBe("cloud");
});
