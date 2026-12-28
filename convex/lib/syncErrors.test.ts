import { describe, expect, it } from "vitest";
import { normalizeRepositorySyncError, summarizeBuildError, summarizeRepositoryError } from "./syncErrors";

describe("normalizeRepositorySyncError", () => {
  it("normalizes nested Overleaf authentication errors", () => {
    const normalized = normalizeRepositorySyncError(
      new Error(
        "Uncaught Error: Uncaught Error: Failed to get Overleaf commit: " +
        "{\"error\":\"remote: Enter your Git authentication token when prompted for a password.\"}"
      )
    );

    expect(normalized).toEqual({
      message: "Overleaf authentication failed. Update your Overleaf Git token in Settings and retry.",
      isAuthenticationError: true,
      isConfigurationError: false,
    });
  });

  it("normalizes missing Overleaf credentials", () => {
    expect(
      normalizeRepositorySyncError(new Error("Overleaf credentials not configured."))
    ).toEqual({
      message: "Overleaf credentials are not configured. Connect your Overleaf account in Settings and retry.",
      isAuthenticationError: false,
      isConfigurationError: true,
    });
  });

  it("preserves existing GitLab reconnect messaging", () => {
    expect(
      normalizeRepositorySyncError(
        new Error("GitLab token expired. Please disconnect and reconnect your GitLab account in Settings.")
      )
    ).toEqual({
      message: "GitLab token expired. Please disconnect and reconnect your GitLab account in Settings.",
      isAuthenticationError: true,
      isConfigurationError: false,
    });
  });
});

describe("summarizeBuildError", () => {
  it("exposes a useful compilation summary without the log or stack", () => {
    expect(summarizeBuildError(new Error("Uncaught Error: Compilation failed\n\nLog:\nprivate source\n at handler")))
      .toBe("Compilation failed. Open the paper's build log for details.");
  });

  it("distinguishes timeouts and repository authentication failures", () => {
    expect(summarizeBuildError(new Error("Job exceeded its total time limit"))).toContain("time limit");
    expect(summarizeBuildError(new Error("Failed to get Overleaf commit: Enter your Git authentication token")))
      .toBe("Overleaf authentication failed. Update your Overleaf Git token and retry.");
  });

  it("does not expose unexpected internal error details", () => {
    expect(summarizeBuildError(new Error("Database failure: secret")))
      .toBe("The paper could not be built. Open the paper's build log for details.");
  });
});

describe("summarizeRepositoryError", () => {
  it.each([
    ["Failed to get Overleaf commit: remote: Enter your Git authentication token", "Overleaf authentication failed."],
    ["Overleaf credentials not configured.", "Overleaf is not connected."],
    ["LATEX_SERVICE_URL not configured. Required for Overleaf support.", "Overleaf projects are not supported"],
    ["GitLab token expired. Please disconnect and reconnect your GitLab account in Settings.", "GitLab authentication failed."],
    ["GitLab API error: 401 Unauthorized - private detail", "GitLab authentication failed."],
    ["Not authenticated with GitHub", "GitHub authentication failed."],
    ["Authentication failed for Lab. Your Personal Access Token may be expired or invalid.", "Self-hosted GitLab access failed."],
    ["Repository not found: owner/secret-name. Check that you have access to this repository.", "Repository not found or access denied."],
    ["Invalid repository URL: \"x\". Expected format: https://github.com/owner/repo", "This link is not supported."],
    ["Request timed out after 30000ms", "The repository host took too long"],
    ["Token is not encrypted. All tokens must be encrypted. Please re-authenticate to encrypt your tokens.", "Your saved login can no longer be used."],
    ["Failed to get Overleaf commit: private remote output", "The repository could not be reached."],
  ])("reports %j without provider output", (message, expected) => {
    const summary = summarizeRepositoryError(new Error(`Uncaught Error: ${message}`));
    expect(summary).toContain(expected);
    expect(summary).not.toMatch(/private|secret-name|LATEX_SERVICE_URL/);
  });
});
