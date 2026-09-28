import { v } from "convex/values";
import type { ActionCtx } from "./_generated/server";
import { action, internalAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { auth } from "./auth";
import {
  parseOverleafUrl,
  getProviderFromUrl,
} from "./lib/gitProviders";
import {
  getGitHubToken,
  getGitLabToken,
  getOverleafCredentials,
  getAllSelfHostedGitLabInstances,
  getGitHubTokenByUserId,
  getGitLabTokenByUserId,
  getOverleafCredentialsByUserId,
  getAllSelfHostedGitLabInstancesByUserId,
} from "./git";
import type { Id } from "./_generated/dataModel";
import {
  fetchWithRetry,
  getLatexServiceHeaders,
  type DependencyHash,
} from "./lib/http";
import { FileNotFoundError } from "./lib/providers/types";
import { trimCompilationLog } from "./lib/buildDiagnostics";

// Helper to get authentication for any git provider
async function getAuthForProvider(
  ctx: ActionCtx,
  provider: string,
  gitUrl: string,
  selfHostedInstances: Array<{ url: string; token: string }>,
  userId?: Id<"users">
): Promise<{ username: string; password: string } | undefined> {
  if (provider === "overleaf") {
    const creds = userId
      ? await getOverleafCredentialsByUserId(ctx, userId)
      : await getOverleafCredentials(ctx);
    return creds ?? undefined;
  }
  if (provider === "github") {
    const token = userId
      ? await getGitHubTokenByUserId(ctx, userId)
      : await getGitHubToken(ctx);
    return token ? { username: "x-access-token", password: token } : undefined;
  }
  if (provider === "gitlab") {
    const token = userId
      ? await getGitLabTokenByUserId(ctx, userId)
      : await getGitLabToken(ctx);
    return token ? { username: "oauth2", password: token } : undefined;
  }
  if (provider === "selfhosted-gitlab") {
    // Find the matching instance by URL
    const matching = selfHostedInstances.find(i => gitUrl.startsWith(i.url));
    return matching ? { username: "oauth2", password: matching.token } : undefined;
  }
  return undefined;
}

// Compile LaTeX file using LaTeX service
export const compileLatex = action({
  args: {
    gitUrl: v.string(),
    filePath: v.string(),
    branch: v.string(),
    compiler: v.optional(v.union(
      v.literal("pdflatex"),
      v.literal("xelatex"),
      v.literal("lualatex")
    )),
  },
  handler: async (ctx, args) => {
    const userId = await auth.getUserId(ctx);
    if (!userId) {
      throw new Error("Not authenticated");
    }
    // Delegate to the internal implementation
    return await ctx.runAction(internal.latex.compileLatexInternal, {
      ...args,
      userId,
    });
  },
});

// Internal action wrapper for compileLatex
export const compileLatexInternal = internalAction({
  args: {
    gitUrl: v.string(),
    filePath: v.string(),
    branch: v.string(),
    compiler: v.optional(v.union(
      v.literal("pdflatex"),
      v.literal("xelatex"),
      v.literal("lualatex")
    )),
    paperId: v.optional(v.id("papers")),
    userId: v.optional(v.id("users")), // Optional userId for mobile auth
    commitHash: v.optional(v.string()),
  },
  handler: async (ctx, args) => {
    // Helper to update progress in UI
    const updateProgress = async (message: string | null) => {
      if (args.paperId) {
        await ctx.runMutation(internal.papers.updateCompilationProgress, {
          paperId: args.paperId,
          progress: message,
        });
      }
    };

    try {
      // Get the LaTeX service URL from environment
      const latexServiceUrl = process.env.LATEX_SERVICE_URL;
      if (!latexServiceUrl) {
        throw new Error("LATEX_SERVICE_URL not configured. Required for LaTeX compilation.");
      }

      // Get all self-hosted GitLab instances - use userId if provided (mobile)
      const selfHostedInstances = args.userId
        ? await getAllSelfHostedGitLabInstancesByUserId(ctx, args.userId)
        : await getAllSelfHostedGitLabInstances(ctx);
      const provider = getProviderFromUrl(args.gitUrl, selfHostedInstances);

      // Get authentication for the provider
      const auth = await getAuthForProvider(ctx, provider, args.gitUrl, selfHostedInstances, args.userId);

      // For Overleaf, convert project URL to git URL
      let compileGitUrl = args.gitUrl;
      if (provider === "overleaf") {
        const overleafParsed = parseOverleafUrl(args.gitUrl);
        if (overleafParsed) {
          compileGitUrl = overleafParsed.gitUrl;
        }
      }

      // Build progress callback configuration
      // The latex service will call back to Convex HTTP endpoint with progress updates
      // CONVEX_SITE_URL may be built-in, or we derive it from CONVEX_URL
      let convexSiteUrl = process.env.CONVEX_SITE_URL;
      if (!convexSiteUrl && process.env.CONVEX_URL) {
        // Derive site URL from cloud URL: xxx.convex.cloud -> xxx.convex.site
        convexSiteUrl = process.env.CONVEX_URL.replace(".convex.cloud", ".convex.site");
      }
      const compileSecret = process.env.LATEX_COMPILE_SECRET;

      const progressCallback = (convexSiteUrl && compileSecret && args.paperId) ? {
        url: `${convexSiteUrl}/api/compile-progress`,
        paperId: args.paperId,
        secret: compileSecret,
      } : undefined;

      await updateProgress("Starting...");

      const pdfResponse = await fetchWithRetry(`${latexServiceUrl}/compile-from-git`, {
        method: "POST",
        headers: getLatexServiceHeaders(),
        body: JSON.stringify({
          gitUrl: compileGitUrl,
          branch: args.branch,
          auth,
          target: args.filePath,
          compiler: args.compiler ?? "pdflatex",
          progressCallback,
          commitHash: args.commitHash,
        }),
        timeout: 600000, // 10 minutes for clone + compile of large repos
        returnLastResponse: true,
      }, 2);

      if (!pdfResponse.ok) {
        await updateProgress(null);
        let errorMessage = "LaTeX compilation failed";
        try {
          const responseText = await pdfResponse.text();
          let parsedError: { error?: string; log?: string } | null = null;

          if (!responseText.trim().startsWith("<")) {
            try {
              parsedError = JSON.parse(responseText) as { error?: string; log?: string };
            } catch {
              parsedError = null;
            }
          }

          if (pdfResponse.status === 404) {
            const notFoundMessage = parsedError?.error ?? responseText;
            if (notFoundMessage.includes("Target file not found")) {
              throw new FileNotFoundError(args.filePath, "latex-service");
            }
          }

          // Check if response is an HTML error page (proxy error, login page, etc.)
          if (responseText.trim().startsWith("<!DOCTYPE") || responseText.trim().startsWith("<html")) {
            errorMessage = `LaTeX service returned an HTML error page (HTTP ${pdfResponse.status}). ` +
              "This usually indicates a proxy error, service outage, or misconfiguration.";
          } else {
            // Use parsed JSON if available
            if (parsedError) {
              errorMessage = parsedError.error || errorMessage;
              if (parsedError.log) {
                const trimmedLog = trimCompilationLog(parsedError.log);
                errorMessage += "\n\nLog:\n" + trimmedLog;
              }
            } else {
              // Not JSON, use raw text (truncated if too long)
              errorMessage = responseText.length > 500
                ? responseText.substring(0, 500) + "..."
                : responseText;
            }
          }
        } catch (error) {
          if (error instanceof FileNotFoundError) {
            throw error;
          }
          errorMessage = `LaTeX compilation failed with HTTP ${pdfResponse.status}`;
        }
        throw new Error(errorMessage);
      }

      console.log(`Compile succeeded for ${args.filePath}`);

      // Get dependencies from X-Dependencies header (parsed from .fls file by latex-service)
      let finalDependencies: string[] = [];
      let dependenciesComplete = false;
      const depsHeader = pdfResponse.headers.get("X-Dependencies");
      if (depsHeader) {
        try {
          const parsed: unknown = JSON.parse(depsHeader);
          if (Array.isArray(parsed)) {
            finalDependencies = [...new Set(parsed.filter((path): path is string => typeof path === "string"))];
            dependenciesComplete = pdfResponse.headers.get("X-Dependencies-Complete") === "1";
          }
          console.log(`Detected ${finalDependencies.length} dependencies from .fls`);
        } catch {
          console.log("Failed to parse X-Dependencies header");
        }
      }

      // Always include the target file as a dependency (it might be missing from .fls parsing)
      if (!finalDependencies.includes(args.filePath)) {
        finalDependencies.push(args.filePath);
        console.log(`Added target file ${args.filePath} to dependencies`);
      }
      finalDependencies = Array.from(new Set(finalDependencies));

      let dependencyHashes: DependencyHash[] = [];
      try {
        const parsed: unknown = JSON.parse(pdfResponse.headers.get("X-Dependency-Hashes") ?? "[]");
        if (Array.isArray(parsed)) {
          dependencyHashes = parsed.filter((dep): dep is DependencyHash =>
            dep !== null && typeof dep === "object" &&
            typeof dep.path === "string" && typeof dep.hash === "string" &&
            finalDependencies.includes(dep.path)
          );
        }
      } catch {
        console.log("Failed to parse X-Dependency-Hashes header");
      }

      // Store PDF
      await updateProgress("Storing PDF...");
      const pdfBuffer = await pdfResponse.arrayBuffer();

      const blob = new Blob([pdfBuffer], { type: "application/pdf" });
      const storageId = await ctx.storage.store(blob);

      await updateProgress(null);

      return {
        storageId,
        size: pdfBuffer.byteLength,
        dependencies: dependencyHashes,
        dependencyPaths: finalDependencies,
        dependenciesComplete,
      };
    } catch (error) {
      // Clear progress on any error before re-throwing
      await updateProgress(null);
      throw error;
    }
  },
});
