import { ConvexError, v } from "convex/values";
import { action, mutation, internalMutation, internalQuery, internalAction } from "./_generated/server";
import type { ActionCtx } from "./_generated/server";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { auth } from "./auth";
import { affectedCommit, awaitsAutomaticBuild, isBuildingAutomatically, isTemporaryBuildFailure } from "./lib/automaticBuilds";
import { commitSummary } from "./lib/commitMessages";
import { decidePaperRefresh } from "./lib/paperChanges";
import { determineIfUpToDate } from "./lib/paperHelpers";
import { isFileNotFoundError } from "./lib/providers/types";
import { checkUserRateLimit, type UserRateLimitAction } from "./lib/rateLimit";
import { resolveBackgroundRefreshEnabled } from "./lib/settings";
import { normalizeRepositorySyncError, summarizeBuildError, summarizeRepositoryError } from "./lib/syncErrors";
import { updateNoticeSettings } from "./lib/updateNotices";

interface SyncResult {
  updated: boolean;
  commitHash?: string;
  dateIsFallback?: boolean;
  skipped?: boolean;
  superseded?: boolean;
  reason?: string;
  failed?: boolean;
  // An automatic build that hit a temporary problem and is tried again later
  postponed?: boolean;
  fileNotFound?: boolean;
  filePath?: string;
}

const MAX_STORED_SYNC_ERROR_CHARS = 25000;

function truncateStoredSyncError(error: string | undefined): string | undefined {
  if (!error) return undefined;
  return error.length > MAX_STORED_SYNC_ERROR_CHARS
    ? `${error.slice(0, MAX_STORED_SYNC_ERROR_CHARS)}\n...(truncated)`
    : error;
}

// Minimum time between update notifications for the same out-of-sync paper
const UPDATE_NOTIFICATION_COOLDOWN_MS = 30 * 60 * 1000;

/**
 * Calculate commit time from a commit response.
 *
 * When the commit is unchanged (Overleaf optimization), use the repository's
 * cached lastCommitTime to ensure consistency between repo and paper timestamps.
 * Returns undefined if no reliable commit time is available.
 */
function getCommitTime(
  latestCommit: { unchanged?: boolean; date?: string; dateIsFallback?: boolean },
  repositoryLastCommitTime: number | undefined
): number | undefined {
  if (latestCommit.unchanged) {
    return repositoryLastCommitTime;
  }
  if (!latestCommit.date || latestCommit.dateIsFallback) {
    return undefined;
  }
  const parsed = Date.parse(latestCommit.date);
  return Number.isNaN(parsed) ? undefined : parsed;
}

/**
 * Get the commit author name.
 *
 * When the commit is unchanged (Overleaf optimization) or author is not available
 * (e.g., Overleaf git fetch failed), use the repository's cached lastCommitAuthor.
 */
function getCommitAuthor(
  latestCommit: { unchanged?: boolean; authorName?: string },
  repositoryLastCommitAuthor: string | undefined
): string | undefined {
  if (latestCommit.unchanged || !latestCommit.authorName) {
    return repositoryLastCommitAuthor;
  }
  return latestCommit.authorName;
}

// An unchanged commit arrives without its message, but the refresh that found
// it may have stored the message on the paper.
function getCommitMessage(
  latestCommit: { sha: string; message?: string },
  paper: Doc<"papers">
): string | undefined {
  return commitSummary(latestCommit.message)
    ?? (paper.lastAffectedCommitHash === latestCommit.sha ? commitSummary(paper.lastAffectedCommitMessage) : undefined);
}

// Check if repository is currently syncing (used for optimistic locking)
export const getRepositorySyncStatus = internalQuery({
  args: { id: v.id("repositories") },
  handler: async (ctx, args) => {
    const repo = await ctx.db.get(args.id);
    return repo?.syncStatus || "idle";
  },
});

// Get papers for a repository (internal, for sync operations)
export const getPapersForRepository = internalQuery({
  args: { repositoryId: v.id("repositories") },
  handler: async (ctx, args) => {
    const papers = await ctx.db
      .query("papers")
      .withIndex("by_repository", (q) => q.eq("repositoryId", args.repositoryId))
      .collect();
    return papers;
  },
});

// Get tracked file by ID (internal)
export const getTrackedFileById = internalQuery({
  args: { id: v.id("trackedFiles") },
  handler: async (ctx, args) => {
    return await ctx.db.get(args.id);
  },
});

// Get multiple tracked files by IDs (batch query for sync optimization)
export const getTrackedFilesByIds = internalQuery({
  args: { ids: v.array(v.id("trackedFiles")) },
  handler: async (ctx, args) => {
    const files = await Promise.all(args.ids.map(id => ctx.db.get(id)));
    return files.filter((f): f is NonNullable<typeof f> => f !== null);
  },
});

// Sync lock timeout in milliseconds (2 minutes - reduced from 5 to prevent long stuck syncs)
const SYNC_LOCK_TIMEOUT_MS = 2 * 60 * 1000;

// Build lock timeout in milliseconds (5 minutes - longer for compilation)
const BUILD_LOCK_TIMEOUT_MS = 5 * 60 * 1000;

// Generate a unique attempt ID
export function generateAttemptId(): string {
  return `${Date.now()}-${Math.random().toString(36).substring(2, 15)}`;
}

// Try to acquire sync lock - returns attempt ID if acquired, null if already syncing
export const tryAcquireSyncLock = internalMutation({
  args: { id: v.id("repositories") },
  handler: async (ctx, args): Promise<{ acquired: boolean; attemptId: string | null }> => {
    const repo = await ctx.db.get(args.id);
    if (!repo) return { acquired: false, attemptId: null };

    const now = Date.now();

    // If already syncing, check if the lock has timed out
    if (repo.syncStatus === "syncing") {
      // Use dedicated syncLockAcquiredAt field for timeout calculation
      const lockStartTime = repo.syncLockAcquiredAt || 0;
      const timeSinceLockAcquired = now - lockStartTime;

      if (timeSinceLockAcquired < SYNC_LOCK_TIMEOUT_MS) {
        // Lock is still valid, don't allow new sync
        return { acquired: false, attemptId: null };
      }
      // Lock has timed out, allow override
      console.log(`Sync lock for repository ${args.id} timed out after ${timeSinceLockAcquired}ms, allowing new sync`);
    }

    // Generate a new attempt ID
    const attemptId = generateAttemptId();

    // Acquire the lock by setting status to syncing and recording lock acquisition time
    await ctx.db.patch(args.id, {
      syncStatus: "syncing",
      syncLockAcquiredAt: now,
      currentSyncAttemptId: attemptId,
    });
    return { acquired: true, attemptId };
  },
});

// Validate that the given attempt ID matches the current sync attempt
export const validateSyncAttempt = internalQuery({
  args: {
    repositoryId: v.id("repositories"),
    attemptId: v.string(),
  },
  handler: async (ctx, args): Promise<boolean> => {
    const repo = await ctx.db.get(args.repositoryId);
    if (!repo) return false;
    return repo.currentSyncAttemptId === args.attemptId;
  },
});

// Release sync lock (set status to idle or error)
export const releaseSyncLock = internalMutation({
  args: {
    id: v.id("repositories"),
    status: v.union(v.literal("idle"), v.literal("error")),
    attemptId: v.optional(v.string()),
  },
  handler: async (ctx, args) => {
    // If attemptId is provided, validate it first
    if (args.attemptId) {
      const repo = await ctx.db.get(args.id);
      if (repo && repo.currentSyncAttemptId !== args.attemptId) {
        console.log(`Sync attempt ${args.attemptId} superseded, skipping lock release`);
        return;
      }
    }
    await ctx.db.patch(args.id, { syncStatus: args.status });
  },
});

// Rate limit check as a single mutation (replaces the multi-step internalAction).
// All DB reads and writes happen in one transaction, saving 2-4 function calls per invocation.
export const checkAndRecordRateLimit = internalMutation({
  args: {
    userId: v.id("users"),
    action: v.union(
      v.literal("refresh_repository"),
      v.literal("build_paper"),
      v.literal("refresh_all_repositories"),
      v.literal("background_refresh"),
      v.literal("automatic_build")
    ),
  },
  handler: async (ctx, args) => {
    return await checkUserRateLimit(ctx, args.userId, args.action as UserRateLimitAction);
  },
});

// Public mutation to reset a stuck sync status (for manual intervention)
export const resetSyncStatus = mutation({
  args: { repositoryId: v.id("repositories") },
  handler: async (ctx, args) => {
    // Verify the user owns this repository
    const authenticatedUserId = await auth.getUserId(ctx);
    if (!authenticatedUserId) {
      throw new Error("Not authenticated");
    }

    const repo = await ctx.db.get(args.repositoryId);
    if (!repo || repo.userId !== authenticatedUserId) {
      throw new Error("Repository not found or access denied");
    }

    // Reset the sync status to idle
    await ctx.db.patch(args.repositoryId, { syncStatus: "idle", lastSyncError: undefined });
    return { success: true };
  },
});

// Try to acquire build lock for a paper - returns attempt ID if acquired, null if already building
export const tryAcquireBuildLock = internalMutation({
  args: { id: v.id("papers") },
  handler: async (ctx, args): Promise<{ acquired: boolean; attemptId: string | null }> => {
    const paper = await ctx.db.get(args.id);
    if (!paper) return { acquired: false, attemptId: null };

    const now = Date.now();
    if (isBuildingAutomatically(paper, now)) return { acquired: false, attemptId: null };

    // If already building, check if the lock has timed out
    if (paper.buildStatus === "building") {
      const lockStartTime = paper.buildLockAcquiredAt || 0;
      const timeSinceLockAcquired = now - lockStartTime;

      if (timeSinceLockAcquired < BUILD_LOCK_TIMEOUT_MS) {
        // Lock is still valid, don't allow new build
        return { acquired: false, attemptId: null };
      }
      // Lock has timed out, allow override
      console.log(`Build lock for paper ${args.id} timed out after ${timeSinceLockAcquired}ms, allowing new build`);
    }

    // Generate a new attempt ID
    const attemptId = generateAttemptId();

    // Acquire the lock by setting status to building and recording lock acquisition time
    await ctx.db.patch(args.id, {
      buildStatus: "building",
      buildLockAcquiredAt: now,
      currentBuildAttemptId: attemptId,
    });
    return { acquired: true, attemptId };
  },
});

// Validate that the given attempt ID matches the current build attempt
export const validateBuildAttempt = internalQuery({
  args: {
    paperId: v.id("papers"),
    attemptId: v.string(),
  },
  handler: async (ctx, args): Promise<boolean> => {
    const paper = await ctx.db.get(args.paperId);
    if (!paper) return false;
    return paper.currentBuildAttemptId === args.attemptId;
  },
});

// Release build lock (set status to idle or error)
export const releaseBuildLock = internalMutation({
  args: {
    id: v.id("papers"),
    status: v.union(v.literal("idle"), v.literal("error")),
    attemptId: v.optional(v.string()),
  },
  handler: async (ctx, args) => {
    // If attemptId is provided, validate it first
    const paper = await ctx.db.get(args.id);
    if (!paper) return;
    if (args.attemptId && paper.currentBuildAttemptId !== args.attemptId) {
      console.log(`Build attempt ${args.attemptId} superseded, skipping lock release`);
      return;
    }
    await ctx.db.patch(args.id, { buildStatus: args.status });
  },
});

// Public mutation to reset a stuck build status (for manual intervention)
export const resetBuildStatus = mutation({
  args: { paperId: v.id("papers") },
  handler: async (ctx, args) => {
    // Verify the user owns this paper
    const authenticatedUserId = await auth.getUserId(ctx);
    if (!authenticatedUserId) {
      throw new Error("Not authenticated");
    }

    const paper = await ctx.db.get(args.paperId);
    if (!paper) {
      throw new Error("Paper not found");
    }

    // Check ownership through repository or direct upload
    if (paper.repositoryId) {
      const repo = await ctx.db.get(paper.repositoryId);
      if (!repo || repo.userId !== authenticatedUserId) {
        throw new Error("Paper not found or access denied");
      }
    } else if (paper.userId !== authenticatedUserId) {
      throw new Error("Paper not found or access denied");
    }

    // Reset the build status to idle
    await ctx.db.patch(args.paperId, { buildStatus: "idle" });
    return { success: true };
  },
});

// Internal mutation to update repository after sync
export const updateRepositoryAfterSync = internalMutation({
  args: {
    id: v.id("repositories"),
    lastCommitHash: v.string(),
    lastCommitTime: v.optional(v.number()),
    lastCommitAuthor: v.optional(v.union(v.string(), v.null())),
    lastSyncedAt: v.number(),
    syncStatus: v.union(v.literal("idle"), v.literal("syncing"), v.literal("error")),
    attemptId: v.optional(v.string()),
  },
  handler: async (ctx, args): Promise<{ success: boolean; reason?: string }> => {
    const repo = await ctx.db.get(args.id);
    // If attemptId is provided, validate it first
    if (args.attemptId && repo && repo.currentSyncAttemptId !== args.attemptId) {
      console.log(`Sync attempt ${args.attemptId} superseded, skipping repository update`);
      return { success: false, reason: "superseded" };
    }

    const patchData: Record<string, unknown> = {
      lastCommitHash: args.lastCommitHash,
      lastSyncedAt: args.lastSyncedAt,
      syncStatus: args.syncStatus,
      lastSyncError: undefined,
    };

    if (args.lastCommitTime !== undefined) {
      patchData.lastCommitTime = args.lastCommitTime;
    }

    if (args.lastCommitAuthor && args.lastCommitAuthor !== null) {
      patchData.lastCommitAuthor = args.lastCommitAuthor;
    }

    await ctx.db.patch(args.id, patchData);

    // Also without a new commit: an earlier build may have been postponed.
    if (repo?.autoBuildEnabled) {
      const papers = await ctx.db
        .query("papers")
        .withIndex("by_repository", (q) => q.eq("repositoryId", args.id))
        .collect();
      let isAnyWaiting = false;
      for (const paper of papers) {
        const checked = { ...repo, lastCommitHash: args.lastCommitHash };
        if (!paper.trackedFileId || determineIfUpToDate(paper, checked) !== false) continue;
        // Papers without a PDF, and old ones, are outdated without being flagged.
        // A build that failed for them is not repeated for the same commit.
        if (paper.needsSync !== true) {
          if (paper.lastBuildError) continue;
          await ctx.db.patch(paper._id, { needsSync: true, needsSyncSetAt: Date.now() });
        }
        isAnyWaiting ||= awaitsAutomaticBuild({ ...paper, needsSync: true });
      }
      if (isAnyWaiting) {
        await ctx.scheduler.runAfter(0, internal.automaticBuilds.buildNext, { repositoryId: args.id });
      }
    }
    return { success: true };
  },
});

export const markRepositorySyncFailure = internalMutation({
  args: {
    repositoryId: v.id("repositories"),
    error: v.string(),
    attemptId: v.optional(v.string()),
  },
  handler: async (ctx, args): Promise<{ success: boolean; updatedPapers: number }> => {
    if (args.attemptId) {
      const repo = await ctx.db.get(args.repositoryId);
      if (repo && repo.currentSyncAttemptId !== args.attemptId) {
        console.log(`Sync attempt ${args.attemptId} superseded, skipping repository error update`);
        return { success: false, updatedPapers: 0 };
      }
    }

    const now = Date.now();
    const errorMessage = truncateStoredSyncError(args.error);

    await ctx.db.patch(args.repositoryId, {
      syncStatus: "error",
      lastSyncedAt: now,
      lastSyncError: summarizeRepositoryError(args.error),
    });

    const papers = await ctx.db
      .query("papers")
      .withIndex("by_repository", (q) => q.eq("repositoryId", args.repositoryId))
      .collect();

    for (const paper of papers) {
      await ctx.db.patch(paper._id, {
        lastSyncError: errorMessage,
        updatedAt: now,
      });
    }

    return { success: true, updatedPapers: papers.length };
  },
});

// Check whether a committed PDF's blob still matches the one we stored.
async function committedPdfUnchanged(
  ctx: ActionCtx,
  repository: Doc<"repositories">,
  filePath: string,
  cachedPdfBlobHash: string,
  userId: Id<"users">
): Promise<boolean> {
  try {
    const hashes = await ctx.runAction(internal.git.fetchFileHashBatchInternal, {
      gitUrl: repository.gitUrl,
      filePaths: [filePath],
      branch: repository.defaultBranch,
      userId,
    });
    return hashes[filePath] === cachedPdfBlobHash;
  } catch (error) {
    console.log(`Could not check PDF hash for ${filePath}: ${error}`);
    return false;
  }
}

// Fetch the latest commit of a repository and flag the papers it affects.
// Shared by user-initiated, batch and background refreshes. Failures are
// recorded on the repository's papers and returned as `failed`.
async function refreshRepositoryForUser(
  ctx: ActionCtx,
  repository: Doc<"repositories">,
  userId: Id<"users">
): Promise<SyncResult> {
  const repositoryId = repository._id;

  // Try to acquire sync lock (optimistic locking to prevent concurrent syncs)
  const lockResult = await ctx.runMutation(internal.sync.tryAcquireSyncLock, {
    id: repositoryId,
  });

  if (!lockResult.acquired || !lockResult.attemptId) {
    // Repository is already syncing - return gracefully instead of throwing
    return { updated: false, skipped: true, reason: "Repository is already syncing" };
  }

  const attemptId = lockResult.attemptId;

  try {
    // Fetch latest commit (pass knownSha to skip expensive date fetch if unchanged)
    let latestCommit = await ctx.runAction(internal.git.fetchLatestCommitInternal, {
      gitUrl: repository.gitUrl,
      branch: repository.defaultBranch,
      knownSha: repository.lastCommitHash,
      userId,
    });

    if (latestCommit.unchanged && !repository.lastCommitTime) {
      latestCommit = await ctx.runAction(internal.git.fetchLatestCommitInternal, {
        gitUrl: repository.gitUrl,
        branch: repository.defaultBranch,
        userId,
      });
    }

    // Convert commit date to Unix timestamp
    const commitTime = getCommitTime(latestCommit, repository.lastCommitTime);
    const commitAuthor = getCommitAuthor(latestCommit, repository.lastCommitAuthor);

    // Check if we need to update
    if (repository.lastCommitHash === latestCommit.sha) {
      // No changes, just update sync time
      const result = await ctx.runMutation(internal.sync.updateRepositoryAfterSync, {
        id: repositoryId,
        lastCommitHash: latestCommit.sha,
        lastCommitTime: commitTime,
        lastCommitAuthor: commitAuthor,
        lastSyncedAt: Date.now(),
        syncStatus: "idle",
        attemptId,
      });
      if (!result.success) {
        console.log(`Sync attempt ${attemptId} was superseded`);
        return { updated: false, commitHash: latestCommit.sha, dateIsFallback: latestCommit.dateIsFallback };
      }
      await ctx.runMutation(internal.sync.clearPaperSyncErrors, { repositoryId });
      return { updated: false, commitHash: latestCommit.sha, dateIsFallback: latestCommit.dateIsFallback };
    }

    // Validate attempt before expensive operations
    const isStillValid = await ctx.runQuery(internal.sync.validateSyncAttempt, {
      repositoryId,
      attemptId,
    });
    if (!isStillValid) {
      console.log(`Sync attempt ${attemptId} was superseded before processing papers`);
      return { updated: false, commitHash: latestCommit.sha, superseded: true, dateIsFallback: latestCommit.dateIsFallback };
    }

    // New commit detected - list the changed files to find the affected papers.
    // null means unknown: first sync, Overleaf, or a failed/truncated comparison.
    let changedFiles: ReadonlySet<string> | null = null;
    if (repository.lastCommitHash) {
      const files = await ctx.runAction(internal.git.fetchChangedFilesInternal, {
        gitUrl: repository.gitUrl,
        baseCommit: repository.lastCommitHash,
        headCommit: latestCommit.sha,
        userId,
      });
      console.log(`Found ${files.length} changed files between commits`);
      if (files.length > 0) changedFiles = new Set(files);
    }

    const papers: Doc<"papers">[] = await ctx.runQuery(internal.sync.getPapersForRepository, { repositoryId });

    // Batch load all tracked files upfront to avoid O(n) sequential queries
    const trackedFileIds = papers
      .map(p => p.trackedFileId)
      .filter((id): id is Id<"trackedFiles"> => id !== undefined);
    const trackedFiles: Doc<"trackedFiles">[] = await ctx.runQuery(internal.sync.getTrackedFilesByIds, { ids: trackedFileIds });
    const trackedFileMap = new Map(trackedFiles.map(tf => [tf._id, tf]));

    // Pre-fetch notification preferences once for the user (avoids N lookups in the paper loop)
    const preferences = await ctx.runQuery(internal.notifications.getPreferencesForUserInternal, {
      userId,
    });
    const noticeSettings = updateNoticeSettings(preferences);

    const affectedByCommit = {
      repositoryId,
      attemptId,
      lastAffectedCommitHash: latestCommit.sha,
      lastAffectedCommitTime: commitTime,
      lastAffectedCommitMessage: latestCommit.message,
      lastAffectedCommitAuthor: commitAuthor,
      cachedNotificationsEnabled: noticeSettings.enabled,
      cachedNotificationCooldownMs: noticeSettings.cooldownMs,
    };

    for (const paper of papers) {
      // Skip papers without tracked files
      if (!paper.trackedFileId) continue;

      const trackedFile = trackedFileMap.get(paper.trackedFileId);
      let action = decidePaperRefresh(paper, trackedFile, changedFiles, latestCommit.sha);

      if (action === "checkPdfBlob") {
        const unchanged = trackedFile && paper.cachedPdfBlobHash
          ? await committedPdfUnchanged(ctx, repository, trackedFile.filePath, paper.cachedPdfBlobHash, userId)
          : false;
        action = unchanged ? "advance" : "markOutdated";
      }

      if (action === "advance") {
        await ctx.runMutation(internal.sync.updatePaperCommitOnly, {
          id: paper._id,
          cachedCommitHash: latestCommit.sha,
          repositoryId,
          attemptId,
        });
      } else if (action === "markOutdated" || action === "recordChange") {
        // recordChange: the PDF already reflects this commit, so only the
        // last-change information moves and no notification is sent.
        await ctx.runMutation(internal.sync.updatePaperNeedsSync, {
          id: paper._id,
          needsSync: action === "markOutdated",
          ...affectedByCommit,
        });
      }
      // "keep": the paper stays outdated from an earlier commit.
    }

    // Update repository with new commit
    const result = await ctx.runMutation(internal.sync.updateRepositoryAfterSync, {
      id: repositoryId,
      lastCommitHash: latestCommit.sha,
      lastCommitTime: commitTime,
      lastCommitAuthor: commitAuthor,
      lastSyncedAt: Date.now(),
      syncStatus: "idle",
      attemptId,
    });

    if (!result.success) {
      console.log(`Sync attempt ${attemptId} was superseded at final update`);
      return { updated: true, commitHash: latestCommit.sha, superseded: true, dateIsFallback: latestCommit.dateIsFallback };
    }

    await ctx.runMutation(internal.sync.clearPaperSyncErrors, { repositoryId });
    return { updated: true, commitHash: latestCommit.sha, dateIsFallback: latestCommit.dateIsFallback };
  } catch (error) {
    const normalizedError = normalizeRepositorySyncError(error);
    await ctx.runMutation(internal.sync.markRepositorySyncFailure, {
      repositoryId,
      error: normalizedError.message,
      attemptId,
    });
    return { updated: false, failed: true, reason: normalizedError.message };
  }
}

// Refresh a repository - fetch latest commit and check if papers need updates
// (renamed from syncRepository for clearer terminology)
export const refreshRepository = action({
  args: { repositoryId: v.id("repositories") },
  handler: async (ctx, args): Promise<SyncResult> => {
    const userId = await auth.getUserId(ctx);
    if (!userId) {
      throw new Error("Not authenticated");
    }

    // Check rate limit for refresh operations
    const rateLimitResult = await ctx.runMutation(internal.sync.checkAndRecordRateLimit, {
      userId,
      action: "refresh_repository",
    });
    if (!rateLimitResult.allowed) {
      throw new ConvexError(`Rate limit exceeded. Try again in ${Math.ceil(rateLimitResult.retryAfter! / 1000)} seconds.`);
    }

    const repository = await ctx.runQuery(internal.git.getRepository, {
      id: args.repositoryId,
    });
    if (!repository || repository.userId !== userId) {
      throw new Error("Unauthorized");
    }

    const result = await refreshRepositoryForUser(ctx, repository, userId);
    if (result.failed) {
      throw new ConvexError(summarizeRepositoryError(result.reason));
    }
    return result;
  },
});

// Update paper with PDF info using paper-level build lock
export const updatePaperPdfWithBuildLock = internalMutation({
  args: {
    id: v.id("papers"),
    pdfFileId: v.id("_storage"),
    cachedCommitHash: v.string(),
    fileSize: v.number(),
    cachedDependencies: v.optional(v.array(v.object({
      path: v.string(),
      hash: v.string(),
    }))),
    cachedDependencyPaths: v.optional(v.array(v.string())),
    cachedDependenciesComplete: v.optional(v.boolean()),
    cachedPdfBlobHash: v.optional(v.string()),
    attemptId: v.optional(v.string()),
    lastAffectedCommitHash: v.optional(v.string()),
    lastAffectedCommitTime: v.optional(v.number()),
    lastAffectedCommitMessage: v.optional(v.string()),
    lastAffectedCommitAuthor: v.optional(v.union(v.string(), v.null())),
    // The paper's last-change commit when the build started (null if none).
    affectedCommitAtStart: v.optional(v.union(v.string(), v.null())),
    builtFromCommitHash: v.optional(v.string()),
    builtFromCommitTime: v.optional(v.number()),
    builtFromCommitAuthor: v.optional(v.union(v.string(), v.null())),
    builtFromCommitMessage: v.optional(v.string()),
    automatic: v.optional(v.boolean()),
  },
  handler: async (ctx, args): Promise<{ success: boolean; reason?: string }> => {
    const paper = await ctx.db.get(args.id);
    if (!paper) return { success: false, reason: "deleted" };
    // If attemptId is provided, validate against paper's build attempt
    if (args.attemptId && paper.currentBuildAttemptId !== args.attemptId) {
      console.log(`Build attempt ${args.attemptId} superseded, skipping paper PDF update`);
      return { success: false, reason: "superseded" };
    }

    if (paper.pdfFileId && paper.cachedCommitHash) {
      // Create a version entry for the current (soon to be previous) PDF.
      // updatedAt moved when this build started, so the file itself tells when
      // that PDF was made; cachedCommitHash may be a later, unrelated commit.
      const storedPdf = await ctx.db.system.get(paper.pdfFileId);
      await ctx.db.insert("paperVersions", {
        paperId: args.id,
        commitHash: paper.builtFromCommitHash ?? paper.cachedCommitHash,
        commitMessage: paper.builtFromCommitMessage,
        versionCreatedAt: storedPdf?._creationTime ?? paper.updatedAt,
        pdfFileId: paper.pdfFileId,
        thumbnailFileId: paper.thumbnailFileId,
        fileSize: paper.fileSize,
        pageCount: paper.pageCount,
      });

      // Schedule cleanup of old versions (keep last 5 non-pinned + all pinned)
      await ctx.scheduler.runAfter(0, internal.papers.cleanupOldVersions, {
        paperId: args.id,
        keepCount: 5,
      });
    }

    // A refresh may have flagged a newer commit while this build ran. The PDF
    // does not contain that change, so the paper stays outdated.
    const flaggedDuringBuild = paper.needsSync === true
      && args.affectedCommitAtStart !== undefined
      && (paper.lastAffectedCommitHash ?? null) !== args.affectedCommitAtStart
      && paper.lastAffectedCommitHash !== args.builtFromCommitHash;

    const patchData: Record<string, unknown> = {
      pdfFileId: args.pdfFileId,
      cachedCommitHash: args.cachedCommitHash,
      fileSize: args.fileSize,
      cachedDependencies: args.cachedDependencies,
      cachedDependencyPaths: args.cachedDependencyPaths,
      cachedDependenciesComplete: args.cachedDependenciesComplete,
      cachedPdfBlobHash: args.cachedPdfBlobHash,
      lastBuildError: undefined,
      lastSyncError: undefined,
      buildStatus: "idle", // Clear build status on success
      updatedAt: Date.now(),
    };
    if (!flaggedDuringBuild) {
      patchData.needsSync = false;
      patchData.needsSyncSetAt = undefined;
      patchData.lastUpdateNotificationAt = undefined;
    }

    // Repository refreshes record which commit changed a paper's inputs; a
    // build only fills in the last-change commit for a paper without one.
    if (!paper.lastAffectedCommitHash && args.lastAffectedCommitHash) {
      patchData.lastAffectedCommitHash = args.lastAffectedCommitHash;
      if (args.lastAffectedCommitTime) {
        patchData.lastAffectedCommitTime = args.lastAffectedCommitTime;
      }
      if (args.lastAffectedCommitMessage) {
        patchData.lastAffectedCommitMessage = args.lastAffectedCommitMessage;
      }
      if (args.lastAffectedCommitAuthor && args.lastAffectedCommitAuthor !== null) {
        patchData.lastAffectedCommitAuthor = args.lastAffectedCommitAuthor;
      }
    }

    // Update builtFromCommit fields (the commit used to build this PDF)
    if (args.builtFromCommitHash) {
      patchData.builtFromCommitHash = args.builtFromCommitHash;
      // Cleared when unknown: the previous message belongs to another commit.
      patchData.builtFromCommitMessage = args.builtFromCommitMessage;
    }
    if (args.builtFromCommitTime) {
      patchData.builtFromCommitTime = args.builtFromCommitTime;
    }
    if (args.builtFromCommitAuthor && args.builtFromCommitAuthor !== null) {
      patchData.builtFromCommitAuthor = args.builtFromCommitAuthor;
    }

    await ctx.db.patch(args.id, patchData);
    await ctx.scheduler.runAfter(0, internal.notifications.notifyBuildCompleted, {
      paperId: args.id,
      status: "success",
      attemptId: args.attemptId,
      automatic: args.automatic,
    });
    return { success: true };
  },
});

// Store why a build failed and release its lock, or clear the previous error
// when a build starts.
export const updatePaperBuildError = internalMutation({
  args: {
    id: v.id("papers"),
    error: v.optional(v.string()),
    attemptId: v.optional(v.string()),
    automatic: v.optional(v.boolean()),
  },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.id);
    if (!paper) return;
    // If attemptId is provided, validate against paper's build attempt
    if (args.attemptId && paper.currentBuildAttemptId !== args.attemptId) {
      console.log(`Skipping stale error update for paper ${args.id} (build attempt ${args.attemptId} superseded)`);
      return;
    }
    await ctx.db.patch(args.id, {
      lastBuildError: truncateStoredSyncError(args.error),
      ...(args.error !== undefined && { buildStatus: "error" as const }),
      updatedAt: Date.now(),
    });
    // Builds clear the previous error when they start; only failures notify.
    if (args.error === undefined) return;
    await ctx.scheduler.runAfter(2_000, internal.notifications.notifyBuildCompleted, {
      paperId: args.id,
      status: "failure",
      error: args.error,
      attemptId: args.attemptId,
      automatic: args.automatic,
    });
  },
});

// Update paper commit hash only (when its inputs haven't changed)
export const updatePaperCommitOnly = internalMutation({
  args: {
    id: v.id("papers"),
    cachedCommitHash: v.string(),
    repositoryId: v.optional(v.id("repositories")),
    attemptId: v.optional(v.string()),
    buildAttemptId: v.optional(v.string()),
  },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.id);
    if (!paper) return;
    if (args.buildAttemptId) {
      if (paper.currentBuildAttemptId !== args.buildAttemptId) {
        console.log(`Skipping stale build commit update for paper ${args.id} (attempt ${args.buildAttemptId} superseded)`);
        return;
      }
      // A refresh flagged a newer commit after this build found nothing to do.
      if (paper.needsSync === true) return;
    }
    // If attemptId and repositoryId are provided, validate first to prevent stale updates
    if (args.attemptId && args.repositoryId) {
      const repo = await ctx.db.get(args.repositoryId);
      if (repo && repo.currentSyncAttemptId !== args.attemptId) {
        console.log(`Skipping stale commit update for paper ${args.id} (attempt ${args.attemptId} superseded)`);
        return;
      }
    }
    await ctx.db.patch(args.id, {
      cachedCommitHash: args.cachedCommitHash,
      needsSync: false,
      needsSyncSetAt: undefined, // Clear the timestamp when sync completes
      lastSyncError: undefined,
      updatedAt: Date.now(),
    });
  },
});

// Clear repository refresh errors for all papers in a repository (called after
// a successful refresh). Build errors live in lastBuildError and are kept.
export const clearPaperSyncErrors = internalMutation({
  args: {
    repositoryId: v.id("repositories"),
  },
  handler: async (ctx, args) => {
    const papers = await ctx.db
      .query("papers")
      .withIndex("by_repository", (q) => q.eq("repositoryId", args.repositoryId))
      .collect();

    // Clear lastSyncError for all papers that have one
    for (const paper of papers) {
      if (paper.lastSyncError) {
        await ctx.db.patch(paper._id, { lastSyncError: undefined });
      }
    }

    return { clearedCount: papers.filter((p) => p.lastSyncError).length };
  },
});

// Update paper's needsSync flag (used during quick sync)
// Accepts optional cachedNotificationsEnabled/cachedNotificationCooldownMs to avoid
// redundant preference lookups when called in a loop for the same user.
export const updatePaperNeedsSync = internalMutation({
  args: {
    id: v.id("papers"),
    needsSync: v.boolean(),
    repositoryId: v.optional(v.id("repositories")),
    attemptId: v.optional(v.string()),
    lastAffectedCommitHash: v.optional(v.string()),
    lastAffectedCommitTime: v.optional(v.number()),
    lastAffectedCommitMessage: v.optional(v.string()),
    lastAffectedCommitAuthor: v.optional(v.union(v.string(), v.null())),
    // Pre-fetched notification settings (avoids per-paper preference lookups)
    cachedNotificationsEnabled: v.optional(v.boolean()),
    cachedNotificationCooldownMs: v.optional(v.number()),
  },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.id);
    if (!paper) return;

    const repo = args.repositoryId
      ? await ctx.db.get(args.repositoryId)
      : paper.repositoryId
        ? await ctx.db.get(paper.repositoryId)
        : null;

    // If attemptId and repositoryId are provided, validate first to prevent stale updates
    if (args.attemptId && args.repositoryId) {
      if (repo && repo.currentSyncAttemptId !== args.attemptId) {
        console.log(`Skipping stale needsSync update for paper ${args.id} (attempt ${args.attemptId} superseded)`);
        return;
      }
    }

    const now = Date.now();
    const wasNeedsSync = paper.needsSync === true;
    const previousAffectedCommit = paper.lastAffectedCommitHash ?? null;
    const nextAffectedCommit = args.lastAffectedCommitHash ?? null;
    const patchData: Record<string, unknown> = {
      needsSync: args.needsSync,
    };

    // Track when needsSync was set to true (for detecting stale flags)
    if (args.needsSync) {
      if (!wasNeedsSync) {
        patchData.needsSyncSetAt = now;
      }
    } else {
      patchData.needsSyncSetAt = undefined;
      patchData.lastUpdateNotificationAt = undefined;
    }

    // Update lastAffectedCommit info if provided
    if (args.lastAffectedCommitHash) {
      patchData.lastAffectedCommitHash = args.lastAffectedCommitHash;
    }
    if (args.lastAffectedCommitTime) {
      patchData.lastAffectedCommitTime = args.lastAffectedCommitTime;
    }
    if (args.lastAffectedCommitMessage || (nextAffectedCommit && nextAffectedCommit !== previousAffectedCommit)) {
      // Cleared when unknown: the previous message belongs to another commit.
      patchData.lastAffectedCommitMessage = args.lastAffectedCommitMessage || undefined;
    }
    if (args.lastAffectedCommitAuthor && args.lastAffectedCommitAuthor !== null) {
      patchData.lastAffectedCommitAuthor = args.lastAffectedCommitAuthor;
    }

    // Use cached notification settings if provided, otherwise fetch them
    let notificationsEnabled: boolean;
    let cooldownMs: number;

    if (args.cachedNotificationsEnabled !== undefined && args.cachedNotificationCooldownMs !== undefined) {
      notificationsEnabled = args.cachedNotificationsEnabled;
      cooldownMs = args.cachedNotificationCooldownMs;
    } else {
      const ownerUserId = paper.userId ?? repo?.userId ?? null;
      notificationsEnabled = true;
      cooldownMs = UPDATE_NOTIFICATION_COOLDOWN_MS;

      if (ownerUserId) {
        const preferences = await ctx.runQuery(internal.notifications.getPreferencesForUserInternal, {
          userId: ownerUserId,
        });
        const settings = updateNoticeSettings(preferences);
        notificationsEnabled = settings.enabled;
        cooldownMs = settings.cooldownMs;
      }
    }

    const lastNotifiedAt = paper.lastUpdateNotificationAt ?? 0;
    const cooldownElapsed = cooldownMs <= 0 || now - lastNotifiedAt >= cooldownMs;
    const commitChanged = nextAffectedCommit && nextAffectedCommit !== previousAffectedCommit;
    // A paper that is about to be built is announced once its PDF is ready.
    const shouldNotify = notificationsEnabled && args.needsSync && !repo?.autoBuildEnabled && (
      !wasNeedsSync || (commitChanged && cooldownElapsed)
    );

    if (shouldNotify) {
      patchData.lastUpdateNotificationAt = now;
      patchData.announcedCommitHash = nextAffectedCommit ?? affectedCommit(paper);
    }

    await ctx.db.patch(args.id, patchData);

    if (shouldNotify) {
      await ctx.scheduler.runAfter(0, internal.notifications.notifyPaperUpdated, {
        paperId: args.id,
      });
    }
  },
});

interface PaperBuild {
  paper: Doc<"papers">;
  trackedFile: Doc<"trackedFiles">;
  repository: Doc<"repositories">;
  userId: Id<"users">;
  attemptId: string;
  force?: boolean;
  automatic?: { isLastAttempt: boolean };
  isRetry?: boolean;
}

// Build a single paper - compile/fetch its PDF using paper-level locks.
// Shared by the web, mobile and automatic builds; the caller authenticates the
// user. Automatic builds already hold the build lock.
export async function buildPaperForUser(
  ctx: ActionCtx,
  args: {
    paperId: Id<"papers">;
    userId: Id<"users">;
    force?: boolean;
    automatic?: { attemptId: string; isLastAttempt: boolean };
  }
): Promise<SyncResult> {
  // Get paper and related data
  const paper = await ctx.runQuery(internal.git.getPaper, { id: args.paperId });
  if (!paper) throw new Error("Paper not found");

  if (!paper.trackedFileId || !paper.repositoryId) {
    throw new ConvexError("Paper is not linked to a repository");
  }

  const trackedFile = await ctx.runQuery(internal.git.getTrackedFile, { id: paper.trackedFileId });
  if (!trackedFile) throw new Error("Tracked file not found");

  const repository = await ctx.runQuery(internal.git.getRepository, { id: paper.repositoryId });
  if (!repository) throw new Error("Repository not found");
  if (repository.userId !== args.userId) {
    throw new Error("Unauthorized");
  }
  if (trackedFile.repositoryId !== repository._id) {
    throw new Error("Invalid paper configuration");
  }

  const lock: { attemptId: string | null } = args.automatic
    // Allows concurrent builds of different papers
    ?? await ctx.runMutation(internal.sync.tryAcquireBuildLock, { id: args.paperId });
  if (!lock.attemptId) {
    // Paper is already building - return gracefully instead of throwing
    return { updated: false, skipped: true, reason: "Paper is already building" };
  }
  const attemptId = lock.attemptId;

  // Clear any previous build error at the start
  await ctx.runMutation(internal.sync.updatePaperBuildError, {
    id: args.paperId,
    error: undefined,
    attemptId,
  });

  try {
    return await runPaperBuild(ctx, {
      paper,
      trackedFile,
      repository,
      userId: args.userId,
      attemptId,
      force: args.force,
      automatic: args.automatic,
    });
  } finally {
    if (repository.autoBuildEnabled && !args.automatic) {
      await ctx.runMutation(internal.automaticBuilds.continueAfterManualBuild, {
        paperId: args.paperId,
        affectedCommitAtStart: affectedCommit(paper),
      });
    }
  }
}

// The part of a build that runs while the paper's build lock is held.
async function runPaperBuild(ctx: ActionCtx, build: PaperBuild): Promise<SyncResult> {
  const { paper, trackedFile, repository, userId, attemptId, force } = build;
  const paperId = paper._id;
  const automatic = build.automatic !== undefined;

  try {
    // Fetch latest commit to check if we need to update
    // Don't pass knownSha when force=true so we always get full commit info including author
    let latestCommit = await ctx.runAction(internal.git.fetchLatestCommitInternal, {
      gitUrl: repository.gitUrl,
      branch: repository.defaultBranch,
      knownSha: force ? undefined : repository.lastCommitHash,
      userId,
    });

    if (!force && latestCommit.unchanged && !repository.lastCommitTime) {
      latestCommit = await ctx.runAction(internal.git.fetchLatestCommitInternal, {
        gitUrl: repository.gitUrl,
        branch: repository.defaultBranch,
        userId,
      });
    }

    // Validate attempt before expensive operations
    const isStillValid = await ctx.runQuery(internal.sync.validateBuildAttempt, { paperId, attemptId });
    if (!isStillValid) {
      console.log(`Build attempt ${attemptId} was superseded before paper build`);
      return { updated: false, commitHash: latestCommit.sha, superseded: true, dateIsFallback: latestCommit.dateIsFallback };
    }

    // Avoid duplicate work for an already built commit (force always rebuilds).
    const builtCommit = trackedFile.pdfSourceType === "compile"
      ? paper.builtFromCommitHash
      : paper.cachedCommitHash;
    if (!force && !paper.lastBuildError && !paper.lastSyncError && paper.needsSync !== true &&
        builtCommit === latestCommit.sha && paper.pdfFileId) {
      // Clear needsSync flag since we're up to date, then release lock
      await ctx.runMutation(internal.sync.updatePaperCommitOnly, {
        id: paperId,
        cachedCommitHash: latestCommit.sha,
        buildAttemptId: attemptId,
      });
      await ctx.runMutation(internal.sync.releaseBuildLock, { id: paperId, status: "idle", attemptId });
      return { updated: false, commitHash: latestCommit.sha, dateIsFallback: latestCommit.dateIsFallback };
    }

    let storageId: string;
    let fileSize: number;
    let dependencies: Array<{ path: string; hash: string }> | undefined;
    let dependencyPaths: string[] | undefined;
    let dependenciesComplete: boolean | undefined;
    let pdfBlobHash: string | undefined;

    if (trackedFile.pdfSourceType === "compile") {
      // Compile LaTeX - returns storage ID directly
      const result = await ctx.runAction(internal.latex.compileLatexInternal, {
        gitUrl: repository.gitUrl,
        filePath: trackedFile.filePath,
        branch: repository.defaultBranch,
        paperId,
        userId,
        compiler: trackedFile.compiler ?? "pdflatex",
        commitHash: latestCommit.sha,
      });
      storageId = result.storageId;
      fileSize = result.size;
      dependencies = result.dependencies;
      dependencyPaths = result.dependencyPaths;
      dependenciesComplete = result.dependenciesComplete;
    } else {
      // Fetch committed PDF and store directly to Convex storage
      const result = await ctx.runAction(internal.git.fetchAndStoreFileInternal, {
        gitUrl: repository.gitUrl,
        filePath: trackedFile.filePath,
        branch: repository.defaultBranch,
        commitHash: latestCommit.sha,
        userId,
        contentType: "application/pdf",
      });
      storageId = result.storageId;
      fileSize = result.size;
      pdfBlobHash = result.blobHash;
    }

    // Compute commit time for last affected tracking
    const commitTime = getCommitTime(latestCommit, repository.lastCommitTime);
    const commitAuthor = getCommitAuthor(latestCommit, repository.lastCommitAuthor);

    // Update paper with new PDF using paper-level lock validation (also clears errors and buildStatus)
    const updateResult = await ctx.runMutation(internal.sync.updatePaperPdfWithBuildLock, {
      id: paperId,
      pdfFileId: storageId as Id<"_storage">,
      cachedCommitHash: latestCommit.sha,
      fileSize,
      cachedDependencies: dependencies,
      cachedDependencyPaths: dependencyPaths,
      cachedDependenciesComplete: dependenciesComplete,
      cachedPdfBlobHash: pdfBlobHash,
      attemptId,
      lastAffectedCommitHash: latestCommit.sha,
      lastAffectedCommitTime: commitTime,
      lastAffectedCommitMessage: latestCommit.message,
      lastAffectedCommitAuthor: commitAuthor,
      affectedCommitAtStart: paper.lastAffectedCommitHash ?? null,
      builtFromCommitHash: latestCommit.sha,
      builtFromCommitTime: commitTime,
      builtFromCommitAuthor: commitAuthor,
      builtFromCommitMessage: getCommitMessage(latestCommit, paper),
      automatic,
    });

    if (!updateResult.success) {
      console.log(`Build attempt ${attemptId} was superseded at paper PDF update`);
      try {
        await ctx.storage.delete(storageId as Id<"_storage">);
      } catch {
        // Storage file may already be deleted; ignore cleanup failure
      }
      return { updated: true, commitHash: latestCommit.sha, superseded: true, dateIsFallback: latestCommit.dateIsFallback };
    }

    // Generate thumbnail (non-blocking, errors are logged but don't fail build)
    try {
      await ctx.runAction(internal.thumbnail.generateThumbnail, {
        pdfFileId: storageId as Id<"_storage">,
        paperId,
      });
    } catch (error) {
      console.error("Thumbnail generation failed:", error);
    }

    return { updated: true, commitHash: latestCommit.sha, dateIsFallback: latestCommit.dateIsFallback };
  } catch (error) {
    // Check if file was not found (deleted from repository)
    if (isFileNotFoundError(error)) {
      // For compile-type PDFs, retry once after a delay (file might be mid-rename/update)
      if (trackedFile.pdfSourceType === "compile" && !build.isRetry) {
        console.log(`File not found for compile paper ${paperId}, retrying in 5s...`);
        await new Promise((resolve) => setTimeout(resolve, 5000));
        const currentPaper = await ctx.runQuery(internal.git.getPaper, { id: paperId });
        return runPaperBuild(ctx, { ...build, paper: currentPaper ?? paper, isRetry: true });
      }

      const { filePath } = error.data;
      // Don't throw - paper keeps its last PDF
      await ctx.runMutation(internal.sync.updatePaperBuildError, {
        id: paperId,
        error: `Source file not found: ${filePath}. The file may have been deleted or renamed in the repository.`,
        attemptId,
        automatic,
      });

      console.log(`File not found for paper ${paperId}: ${filePath}`);
      return { updated: false, fileNotFound: true, filePath };
    }

    // Nobody is waiting for an automatic build, so a busy or unreachable
    // service is not worth an error until the attempts are used up.
    if (build.automatic && !build.automatic.isLastAttempt && isTemporaryBuildFailure(error)) {
      console.log(`Automatic build of paper ${paperId} postponed: ${summarizeBuildError(error)}`);
      await ctx.runMutation(internal.automaticBuilds.postpone, { paperId, attemptId });
      return { updated: false, postponed: true };
    }

    // Store the error on the paper for UI display
    const errorMessage = error instanceof Error ? error.message : "Build failed";
    await ctx.runMutation(internal.sync.updatePaperBuildError, {
      id: paperId,
      error: errorMessage,
      attemptId,
      automatic,
    });
    throw new ConvexError(summarizeBuildError(error));
  }
}

async function requireBuildQuota(ctx: ActionCtx, userId: Id<"users">): Promise<void> {
  const rateLimitResult = await ctx.runMutation(internal.sync.checkAndRecordRateLimit, {
    userId,
    action: "build_paper",
  });
  if (!rateLimitResult.allowed) {
    throw new ConvexError(`Rate limit exceeded. Try again in ${Math.ceil(rateLimitResult.retryAfter! / 1000)} seconds.`);
  }
}

// (renamed from syncPaper for clearer terminology, uses paper-level locks instead of repo-level)
export const buildPaper = action({
  args: {
    paperId: v.id("papers"),
    force: v.optional(v.boolean()),
  },
  handler: async (ctx, args): Promise<SyncResult> => {
    const userId = await auth.getUserId(ctx);
    if (!userId) {
      throw new Error("Not authenticated");
    }
    await requireBuildQuota(ctx, userId);
    return buildPaperForUser(ctx, { paperId: args.paperId, userId, force: args.force });
  },
});

// Mobile version of buildPaper (internal, auth handled by HTTP layer)
export const buildPaperForMobile = internalAction({
  args: {
    paperId: v.string(),
    userId: v.string(),
    force: v.optional(v.boolean()),
  },
  handler: async (ctx, args): Promise<SyncResult> => {
    const userId = args.userId as Id<"users">;
    await requireBuildQuota(ctx, userId);
    return buildPaperForUser(ctx, { paperId: args.paperId as Id<"papers">, userId, force: args.force });
  },
});

// Internal query to get all repositories for a user (for batch operations)
export const getUserRepositories = internalQuery({
  args: { userId: v.id("users") },
  handler: async (ctx, args) => {
    return await ctx.db
      .query("repositories")
      .withIndex("by_user", (q) => q.eq("userId", args.userId))
      .collect();
  },
});

// Internal query to list all repositories with background refresh enabled
export const listBackgroundRefreshRepositories = internalQuery({
  args: {},
  handler: async (ctx) => {
    const repositories = await ctx.db.query("repositories").collect();
    return repositories.filter((repo) => repo.backgroundRefreshEnabled !== false);
  },
});

// Internal action to refresh a single repository without auth/rate limit checks
// Used by refreshAllRepositories for batch operations
export const refreshRepositoryInternal = internalAction({
  args: { repositoryId: v.id("repositories"), userId: v.id("users") },
  handler: async (ctx, args): Promise<SyncResult> => {
    const repository = await ctx.runQuery(internal.git.getRepository, {
      id: args.repositoryId,
    });
    if (!repository || repository.userId !== args.userId) {
      return { updated: false, skipped: true, reason: "Not found or unauthorized" };
    }

    return refreshRepositoryForUser(ctx, repository, args.userId);
  },
});

// Minimum sync interval for user-initiated refreshes (in milliseconds)
const MIN_SYNC_INTERVAL = 10000;

// Minimum sync interval for background cron refreshes (~13 minutes).
// Repos synced within this window (manually or by previous cron tick) are skipped.
const BACKGROUND_MIN_SYNC_INTERVAL = 780000;

// Batch refresh all repositories for a user - much faster than individual calls
// Does auth and rate limit check once, then processes all repos in parallel
export const refreshAllRepositories = action({
  args: { force: v.optional(v.boolean()) },
  handler: async (ctx, args): Promise<{ total: number; checked?: number; updated: number; failed: number; skipped: number; datesFallback?: number }> => {
    const userId = await auth.getUserId(ctx);
    if (!userId) {
      throw new Error("Not authenticated");
    }

    // Single rate limit check for the batch operation
    const rateLimitResult = await ctx.runMutation(internal.sync.checkAndRecordRateLimit, {
      userId,
      action: "refresh_all_repositories",
    });
    if (!rateLimitResult.allowed) {
      throw new ConvexError(`Rate limit exceeded. Try again in ${Math.ceil(rateLimitResult.retryAfter! / 1000)} seconds.`);
    }

    // Fetch all repositories at once
    const repositories = await ctx.runQuery(internal.sync.getUserRepositories, { userId });

    if (repositories.length === 0) {
      return { total: 0, updated: 0, failed: 0, skipped: 0 };
    }

    // Filter repos that aren't already syncing and haven't been synced recently
    const reposToCheck = repositories.filter((repo: Doc<"repositories">) => {
      if (repo.syncStatus === "syncing") return false;
      if (args.force) return true;
      if (repo.lastSyncedAt && Date.now() - repo.lastSyncedAt < MIN_SYNC_INTERVAL) {
        return false;
      }
      return true;
    });
    const skippedDueToInterval = repositories.length - reposToCheck.length;

    // Process all repos in parallel using the internal action
    const results = await Promise.allSettled(
      reposToCheck.map((repo: Doc<"repositories">) =>
        ctx.runAction(internal.sync.refreshRepositoryInternal, {
          repositoryId: repo._id,
          userId,
        })
      )
    );

    // Tally results
    let updated = 0;
    let failed = 0;
    let skipped = 0;
    let datesFallback = 0;

    for (const result of results) {
      if (result.status === "rejected") {
        failed++;
        console.error("Repository refresh failed:", result.reason);
      } else if (result.value.failed) {
        failed++;
      } else if (result.value.skipped) {
        skipped++;
      } else {
        if (result.value.updated) {
          updated++;
        }
        if (result.value.dateIsFallback) {
          datesFallback++;
        }
      }
    }

    return {
      total: repositories.length,
      checked: reposToCheck.length,
      updated,
      failed,
      skipped: skipped + skippedDueToInterval,
      datesFallback,
    };
  },
});

// Internal action for refreshing all repositories (mobile) - takes userId
export const refreshAllRepositoriesForMobile = internalAction({
  args: {
    userId: v.id("users"),
    force: v.optional(v.boolean()),
  },
  handler: async (ctx, args): Promise<{ checked: number; updated: number; failed: number }> => {
    // Fetch all repositories at once
    const repositories = await ctx.runQuery(internal.sync.getUserRepositories, { userId: args.userId });

    if (repositories.length === 0) {
      return { checked: 0, updated: 0, failed: 0 };
    }

    // Filter repos that aren't already syncing and haven't been synced recently
    const reposToCheck = repositories.filter((repo: Doc<"repositories">) => {
      if (repo.syncStatus === "syncing") return false;
      if (args.force) return true;
      if (repo.lastSyncedAt && Date.now() - repo.lastSyncedAt < MIN_SYNC_INTERVAL) {
        return false;
      }
      return true;
    });

    // Process all repos in parallel using the internal action
    const results = await Promise.allSettled(
      reposToCheck.map((repo: Doc<"repositories">) =>
        ctx.runAction(internal.sync.refreshRepositoryInternal, {
          repositoryId: repo._id,
          userId: args.userId,
        })
      )
    );

    // Tally results
    let updated = 0;
    let failed = 0;

    for (const result of results) {
      if (result.status === "rejected") {
        failed++;
        console.error("Repository refresh failed:", result.reason);
      } else if (result.value.failed) {
        failed++;
      } else if (!result.value.skipped && result.value.updated) {
        updated++;
      }
    }

    return {
      checked: reposToCheck.length,
      updated,
      failed,
    };
  },
});

// ==================== Background Refresh (Server-Side Cron) ====================

export const backgroundRefreshForUser = internalAction({
  args: {
    userId: v.id("users"),
  },
  handler: async (ctx, args): Promise<{ userId: Id<"users">; checked: number; updated: number; failed: number; skipped: number; rateLimited: boolean }> => {
    const preferences = await ctx.runQuery(internal.notifications.getPreferencesForUserInternal, {
      userId: args.userId,
    });
    if (!preferences.backgroundSync) {
      return {
        userId: args.userId,
        checked: 0,
        updated: 0,
        failed: 0,
        skipped: 0,
        rateLimited: false,
      };
    }

    const rateLimitResult = await ctx.runMutation(internal.sync.checkAndRecordRateLimit, {
      userId: args.userId,
      action: "background_refresh",
    });

    if (!rateLimitResult.allowed) {
      return {
        userId: args.userId,
        checked: 0,
        updated: 0,
        failed: 0,
        skipped: 0,
        rateLimited: true,
      };
    }

    const repositories = await ctx.runQuery(internal.sync.getUserRepositories, {
      userId: args.userId,
    });

    const backgroundRefreshDefault = await ctx.runQuery(
      internal.users.getBackgroundRefreshDefaultInternal,
      { userId: args.userId }
    );

    const enabledRepos = repositories.filter((repo: Doc<"repositories">) =>
      resolveBackgroundRefreshEnabled({
        repoSetting: repo.backgroundRefreshEnabled,
        userDefault: backgroundRefreshDefault,
      })
    );

    if (enabledRepos.length === 0) {
      return {
        userId: args.userId,
        checked: 0,
        updated: 0,
        failed: 0,
        skipped: 0,
        rateLimited: false,
      };
    }

    const reposToCheck = enabledRepos.filter((repo: Doc<"repositories">) => {
      if (repo.syncStatus === "syncing") return false;
      // Use longer interval for background refresh to skip repos synced recently
      // (e.g. by manual refresh or a previous cron tick)
      if (repo.lastSyncedAt && Date.now() - repo.lastSyncedAt < BACKGROUND_MIN_SYNC_INTERVAL) {
        return false;
      }
      return true;
    });

    const skippedDueToState = enabledRepos.length - reposToCheck.length;

    const results = await Promise.allSettled(
      reposToCheck.map((repo: Doc<"repositories">) =>
        ctx.runAction(internal.sync.refreshRepositoryInternal, {
          repositoryId: repo._id,
          userId: args.userId,
        })
      )
    );

    let updated = 0;
    let failed = 0;
    let skipped = skippedDueToState;

    for (const result of results) {
      if (result.status === "rejected") {
        failed++;
        console.error("Background refresh failed:", result.reason);
      } else if (result.value.failed) {
        failed++;
      } else if (result.value.skipped) {
        skipped++;
      } else if (result.value.updated) {
        updated++;
      }
    }

    return {
      userId: args.userId,
      checked: reposToCheck.length,
      updated,
      failed,
      skipped,
      rateLimited: false,
    };
  },
});

export const backgroundRefreshTick = internalAction({
  args: {},
  handler: async (ctx): Promise<{ usersScheduled: number; repositories: number }> => {
    const repositories = await ctx.runQuery(internal.sync.listBackgroundRefreshRepositories, {});

    if (repositories.length === 0) {
      return { usersScheduled: 0, repositories: 0 };
    }

    const uniqueUserIds = Array.from(new Set(repositories.map((repo) => repo.userId)));

    for (const userId of uniqueUserIds) {
      await ctx.scheduler.runAfter(0, internal.sync.backgroundRefreshForUser, {
        userId,
      });
    }

    return { usersScheduled: uniqueUserIds.length, repositories: repositories.length };
  },
});
