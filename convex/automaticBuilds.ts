import type { FunctionReturnType } from "convex/server";
import { v } from "convex/values";
import { internalAction, internalMutation } from "./_generated/server";
import type { MutationCtx } from "./_generated/server";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import {
  affectedCommit,
  ATTEMPT_TIMEOUT_MS,
  awaitsAutomaticBuild,
  canStartAutomaticBuild,
  currentAutomaticBuild,
  isBuilding,
  isBuildingAutomatically,
  MAX_AUTOMATIC_ATTEMPTS,
} from "./lib/automaticBuilds";
import { checkUserRateLimit } from "./lib/rateLimit";
import { updateNoticeSettings } from "./lib/updateNotices";
import { buildPaperForUser, generateAttemptId } from "./sync";

type Preferences = FunctionReturnType<typeof internal.notifications.getPreferencesForUserInternal>;

interface Claim {
  paperId: Id<"papers">;
  userId: Id<"users">;
  attemptId: string;
  isLastAttempt: boolean;
}

function papersInRepository(ctx: MutationCtx, repositoryId: Id<"repositories">): Promise<Doc<"papers">[]> {
  return ctx.db
    .query("papers")
    .withIndex("by_repository", (q) => q.eq("repositoryId", repositoryId))
    .collect();
}

// Whether to send the ordinary "changes available" notification now: once for
// each change, and not more often than the user wants.
async function claimChangeNotice(ctx: MutationCtx, paper: Doc<"papers">, preferences: Preferences): Promise<boolean> {
  const settings = updateNoticeSettings(preferences);
  const now = Date.now();
  if (!settings.enabled || paper.announcedCommitHash === affectedCommit(paper)) return false;
  if (now - (paper.lastUpdateNotificationAt ?? 0) < settings.cooldownMs) return false;
  await ctx.db.patch(paper._id, { lastUpdateNotificationAt: now, announcedCommitHash: affectedCommit(paper) });
  return true;
}

// Papers that wait for an automatic build are flagged without a notification.
// If the build cannot run now, tell the user about the changes instead.
async function announceWaitingPapers(ctx: MutationCtx, userId: Id<"users">, papers: Doc<"papers">[]) {
  const preferences = await ctx.runQuery(internal.notifications.getPreferencesForUserInternal, { userId });
  for (const paper of papers) {
    if (!awaitsAutomaticBuild(paper) || isBuilding(paper, Date.now())) continue;
    if (!await claimChangeNotice(ctx, paper, preferences)) continue;
    await ctx.scheduler.runAfter(0, internal.notifications.notifyPaperUpdated, { paperId: paper._id });
  }
}

// Pick the next outdated paper and take its build lock in one transaction, so
// that overlapping refreshes and manual builds never build the same paper twice.
export const claimNext = internalMutation({
  args: { repositoryId: v.id("repositories") },
  handler: async (ctx, args): Promise<Claim | null> => {
    const repository = await ctx.db.get(args.repositoryId);
    if (!repository) return null;

    const now = Date.now();
    const papers = await papersInRepository(ctx, args.repositoryId);
    // The setting may be turned off while papers wait for their turn.
    if (!repository.autoBuildEnabled) {
      await announceWaitingPapers(ctx, repository.userId, papers);
      return null;
    }

    // The LaTeX service compiles one paper at a time: do not fill its queue.
    if (papers.some((paper) => isBuildingAutomatically(paper, now))) return null;

    const candidates = papers
      .filter((paper) => canStartAutomaticBuild(paper, now))
      .sort((a, b) =>
        (currentAutomaticBuild(a)?.attempts ?? 0) - (currentAutomaticBuild(b)?.attempts ?? 0)
        || (a.needsSyncSetAt ?? 0) - (b.needsSyncSetAt ?? 0)
      );
    const paper = candidates[0];
    if (!paper) return null;

    const quota = await checkUserRateLimit(ctx, repository.userId, "automatic_build");
    if (!quota.allowed) {
      await announceWaitingPapers(ctx, repository.userId, papers);
      return null;
    }

    const attempts = (currentAutomaticBuild(paper)?.attempts ?? 0) + 1;
    const attemptId = generateAttemptId();
    await ctx.db.patch(paper._id, {
      buildStatus: "building",
      buildLockAcquiredAt: now,
      currentBuildAttemptId: attemptId,
      // An error of an earlier commit must not count as the result of this attempt.
      lastBuildError: undefined,
      autoBuild: { commitHash: affectedCommit(paper), attempts, attemptedAt: now, attemptId },
    });
    await ctx.scheduler.runAfter(ATTEMPT_TIMEOUT_MS, internal.automaticBuilds.endUnfinished, {
      paperId: paper._id,
      attemptId,
    });
    return {
      paperId: paper._id,
      userId: repository.userId,
      attemptId,
      isLastAttempt: attempts >= MAX_AUTOMATIC_ATTEMPTS,
    };
  },
});

// Give a paper back after a temporary failure; a later repository check retries.
export const postpone = internalMutation({
  args: { paperId: v.id("papers"), attemptId: v.string() },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.paperId);
    if (!paper?.repositoryId || paper.currentBuildAttemptId !== args.attemptId) return;
    await ctx.db.patch(args.paperId, { buildStatus: "idle" });

    const repository = await ctx.db.get(paper.repositoryId);
    if (!repository) return;
    await announceWaitingPapers(ctx, repository.userId, await papersInRepository(ctx, repository._id));
  },
});

// An attempt can end without reporting a result, e.g. at the time limit of
// actions. Release its lock, and continue with the papers that waited for it.
export const endUnfinished = internalMutation({
  args: { paperId: v.id("papers"), attemptId: v.string() },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.paperId);
    if (!paper?.repositoryId || paper.buildStatus !== "building" || paper.currentBuildAttemptId !== args.attemptId) return;
    if ((paper.autoBuild?.attempts ?? 0) < MAX_AUTOMATIC_ATTEMPTS) {
      // The next attempt starts right away, so there is nothing to announce.
      await ctx.db.patch(args.paperId, { buildStatus: "idle" });
    } else {
      await ctx.runMutation(internal.sync.updatePaperBuildError, {
        id: args.paperId,
        error: "The automatic build did not finish. Build the paper again to see why.",
        attemptId: args.attemptId,
        automatic: true,
      });
    }
    await ctx.scheduler.runAfter(0, internal.automaticBuilds.buildNext, { repositoryId: paper.repositoryId });
  },
});

// A commit found during a manual build was flagged silently, because it is
// built automatically. Start with it now instead of after the next check.
export const continueAfterManualBuild = internalMutation({
  args: { paperId: v.id("papers"), affectedCommitAtStart: v.string() },
  handler: async (ctx, args) => {
    const paper = await ctx.db.get(args.paperId);
    if (!paper?.repositoryId || paper.needsSync !== true || affectedCommit(paper) === args.affectedCommitAtStart) return;
    await ctx.scheduler.runAfter(0, internal.automaticBuilds.buildNext, { repositoryId: paper.repositoryId });
  },
});

// Decide how to report a finished automatic build, right before it is sent: by
// now a newer commit or another build may have made the result obsolete.
export const claimNotice = internalMutation({
  args: {
    paperId: v.id("papers"),
    attemptId: v.string(),
    status: v.union(v.literal("success"), v.literal("failure")),
  },
  handler: async (ctx, args): Promise<"result" | "changes" | null> => {
    const paper = await ctx.db.get(args.paperId);
    const repository = paper?.repositoryId ? await ctx.db.get(paper.repositoryId) : null;
    if (!paper || !repository || paper.currentBuildAttemptId !== args.attemptId) return null;
    // An outdated PDF is followed by another build, which then reports its result.
    if (args.status === "success" ? paper.needsSync === true : paper.buildStatus !== "error") return null;

    const preferences = await ctx.runQuery(internal.notifications.getPreferencesForUserInternal, {
      userId: repository.userId,
    });
    // Automatic builds replace the "changes available" notification, so they follow its settings.
    const settings = updateNoticeSettings(preferences);
    if (args.status === "success" && !settings.enabled) return null;
    if (args.status === "failure" && !(preferences.enabled && preferences.buildFailure)) {
      return await claimChangeNotice(ctx, paper, preferences) ? "changes" : null;
    }

    // Commits can arrive with every check, so repeat the same result at most
    // once per interval chosen by the user. A different result is news.
    const now = Date.now();
    const last = paper.autoBuildNotice;
    if (last?.status === args.status && now - last.sentAt < settings.cooldownMs) return null;
    await ctx.db.patch(args.paperId, { autoBuildNotice: { status: args.status, sentAt: now } });
    return "result";
  },
});

// Build the outdated papers of a repository, one after the other.
export const buildNext = internalAction({
  args: { repositoryId: v.id("repositories") },
  handler: async (ctx, args): Promise<void> => {
    const claim: Claim | null = await ctx.runMutation(internal.automaticBuilds.claimNext, args);
    if (!claim) return;

    try {
      const result = await buildPaperForUser(ctx, {
        paperId: claim.paperId,
        userId: claim.userId,
        automatic: { attemptId: claim.attemptId, isLastAttempt: claim.isLastAttempt },
      });
      // The LaTeX service or Git host is unavailable: the other papers wait too.
      if (result.postponed) return;
    } catch {
      // The error is stored on the paper and does not affect the others.
      console.log(`Automatic build of paper ${claim.paperId} failed`);
    }
    await ctx.scheduler.runAfter(0, internal.automaticBuilds.buildNext, args);
  },
});
