export interface NormalizedRepositorySyncError {
  message: string;
  isAuthenticationError: boolean;
  isConfigurationError: boolean;
}

function unwrapErrorPrefix(message: string): string {
  let normalized = message.trim();
  while (normalized.startsWith("Uncaught Error: ")) {
    normalized = normalized.slice("Uncaught Error: ".length).trim();
  }
  return normalized;
}

// Only expose known, actionable summaries to clients; keep full logs and
// unexpected internal errors out of action error payloads.
export function summarizeBuildError(error: unknown): string {
  const normalized = normalizeRepositorySyncError(error);
  if (normalized.isAuthenticationError || normalized.isConfigurationError) {
    // Provider errors may contain raw remote output. Only use our fixed messages.
    if (normalized.message.startsWith("Overleaf authentication failed.")) {
      return "Overleaf authentication failed. Update your Overleaf Git token and retry.";
    }
    return "Could not access the repository. Check its connection settings and retry.";
  }
  if (normalized.message.startsWith("Compilation exceeded its time limit") ||
      normalized.message.startsWith("Job exceeded its total time limit")) {
    return "Compilation exceeded its time limit. Open the paper's build log for details.";
  }
  if (normalized.message.startsWith("Compilation failed")) {
    return "Compilation failed. Open the paper's build log for details.";
  }
  return "The paper could not be built. Open the paper's build log for details.";
}

// Same rule for repository access: provider errors can contain raw remote
// output, so only these fixed messages reach clients.
export function summarizeRepositoryError(error: unknown): string {
  const { message } = normalizeRepositorySyncError(error);
  const lower = message.toLowerCase();

  if (lower.includes("overleaf authentication failed")) {
    return "Overleaf authentication failed. Update your Overleaf Git token on the Carrel website and retry.";
  }
  if (lower.includes("overleaf credentials")) {
    return "Overleaf is not connected. Connect your Overleaf account on the Carrel website and retry.";
  }
  if (lower.includes("overleaf support is not configured")) {
    return "Overleaf projects are not supported on this server.";
  }
  if (lower.includes("invalid repository url") || lower.includes("invalid overleaf url")) {
    return "This link is not supported. Use the link of a GitHub, GitLab, or Overleaf project.";
  }
  if (/\bpat\b|personal access token|self-hosted gitlab|token for gitlab instance/.test(lower)) {
    return "Self-hosted GitLab access failed. Check the instance and its personal access token on the Carrel website and retry.";
  }
  if (/gitlab (token expired|authentication failed|api error: 40[13])|not authenticated with gitlab/.test(lower)) {
    return "GitLab authentication failed. Reconnect your GitLab account on the Carrel website and retry.";
  }
  if (/github api error: 401|not authenticated with github/.test(lower)) {
    return "GitHub authentication failed. Reconnect your GitHub account on the Carrel website and retry.";
  }
  if (lower.includes("re-authenticate")) {
    return "Your saved login can no longer be used. Reconnect your account on the Carrel website and retry.";
  }
  if (/not found|access denied/.test(lower)) {
    return "Repository not found or access denied. Check the link and your account's access to it.";
  }
  if (/timed out|timeout|aborted/.test(lower)) {
    return "The repository host took too long to respond. Try again later.";
  }
  return "The repository could not be reached. Try again later.";
}

export function normalizeRepositorySyncError(error: unknown): NormalizedRepositorySyncError {
  const rawMessage = error instanceof Error ? error.message : String(error ?? "Repository sync failed.");
  const message = unwrapErrorPrefix(rawMessage);

  if (
    message.includes("Failed to get Overleaf commit:")
    && message.includes("Enter your Git authentication token")
  ) {
    return {
      message: "Overleaf authentication failed. Update your Overleaf Git token in Settings and retry.",
      isAuthenticationError: true,
      isConfigurationError: false,
    };
  }

  if (
    message.includes("Failed to access Overleaf project:")
    && message.includes("Enter your Git authentication token")
  ) {
    return {
      message: "Overleaf authentication failed. Update your Overleaf Git token in Settings and retry.",
      isAuthenticationError: true,
      isConfigurationError: false,
    };
  }

  if (message.includes("Overleaf credentials not configured.")) {
    return {
      message: "Overleaf credentials are not configured. Connect your Overleaf account in Settings and retry.",
      isAuthenticationError: false,
      isConfigurationError: true,
    };
  }

  if (message.includes("LATEX_SERVICE_URL not configured.")) {
    return {
      message: "Overleaf support is not configured on the server. Set LATEX_SERVICE_URL and retry.",
      isAuthenticationError: false,
      isConfigurationError: true,
    };
  }

  return {
    message,
    isAuthenticationError: message.includes("token expired") || message.includes("authentication failed"),
    isConfigurationError: false,
  };
}
