import { describe, expect, it, vi } from "vitest";
import { getFunctionName, type FunctionReference } from "convex/server";
import type { ConvexError } from "convex/values";
import { refreshRepository, refreshRepositoryInternal } from "../sync";

vi.mock("../auth", () => ({ auth: { getUserId: async () => "user" } }));

const repository = {
  _id: "repo", userId: "user", gitUrl: "https://example.com/repo", defaultBranch: "main",
  lastCommitHash: "old", lastCommitTime: 1, lastCommitAuthor: "Ada",
};
const trackedFiles = [
  { _id: "file-a", pdfSourceType: "compile", filePath: "a/main.tex" },
  { _id: "file-b", pdfSourceType: "compile", filePath: "b/main.tex" },
  { _id: "file-c", pdfSourceType: "committed", filePath: "c.pdf" },
];
const builtPaper = (id: string, trackedFileId: string, overrides: Record<string, unknown> = {}) => ({
  _id: id, trackedFileId, pdfFileId: "pdf", cachedCommitHash: "old", builtFromCommitHash: "old",
  needsSync: false, cachedDependenciesComplete: true, ...overrides,
});

function fixture(options: {
  papers: Record<string, unknown>[];
  changedFiles?: string[];
  blobHashes?: Record<string, string>;
  latestCommitError?: Error;
  retryAfter?: number;
}) {
  const runQuery = vi.fn(async (ref: FunctionReference<"query">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "git:getRepository": return repository;
      case "sync:validateSyncAttempt": return true;
      case "sync:getPapersForRepository": return options.papers;
      case "sync:getTrackedFilesByIds": return trackedFiles;
      case "notifications:getPreferencesForUserInternal":
        return { enabled: true, paperUpdated: true, backgroundSync: true, updateCooldownMinutes: 30 };
      default: throw new Error(`Unexpected query ${getFunctionName(ref)}`);
    }
  });
  const runMutation = vi.fn(async (ref: FunctionReference<"mutation">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "sync:checkAndRecordRateLimit":
        return options.retryAfter ? { allowed: false, retryAfter: options.retryAfter } : { allowed: true };
      case "sync:tryAcquireSyncLock": return { acquired: true, attemptId: "attempt" };
      case "sync:updateRepositoryAfterSync": return { success: true };
      default: return null;
    }
  });
  const runAction = vi.fn(async (ref: FunctionReference<"action">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "git:fetchLatestCommitInternal":
        if (options.latestCommitError) throw options.latestCommitError;
        return { sha: "new", date: "2026-09-28T00:00:00Z", message: "Edit paper A", authorName: "Ada" };
      case "git:fetchChangedFilesInternal": return options.changedFiles ?? [];
      case "git:fetchFileHashBatchInternal": return options.blobHashes ?? {};
      default: throw new Error(`Unexpected action ${getFunctionName(ref)}`);
    }
  });
  const ctx = { runQuery, runMutation, runAction };
  const mutations = (name: string) => runMutation.mock.calls
    .filter(([ref]) => getFunctionName(ref) === name)
    .map(([, args]) => args);
  return { ctx, mutations };
}

// Convex attaches _handler at runtime for invocation; its public action type
// deliberately omits that implementation detail.
type RefreshHandler = (ctx: ReturnType<typeof fixture>["ctx"], args: Record<string, unknown>) =>
  Promise<{ updated: boolean; failed?: boolean; reason?: string }>;
const internalRefresh = (refreshRepositoryInternal as unknown as { _handler: RefreshHandler })._handler;
const publicRefresh = (refreshRepository as unknown as { _handler: RefreshHandler })._handler;

describe("repository refresh", () => {
  it("flags only the papers whose inputs a commit changed", async () => {
    const { ctx, mutations } = fixture({
      changedFiles: ["a/main.tex"],
      papers: [
        builtPaper("paper-a", "file-a", { cachedDependencyPaths: ["a/main.tex", "shared.bib"] }),
        builtPaper("paper-b", "file-b", { cachedDependencyPaths: ["b/main.tex", "shared.bib"] }),
        // Built before the service vouched for input lists: stay conservative.
        builtPaper("paper-legacy", "file-b", { cachedDependencyPaths: ["b/main.tex"], cachedDependenciesComplete: undefined }),
        // Already outdated from an earlier commit: an unrelated commit must not clear that.
        builtPaper("paper-c", "file-c", { needsSync: true, cachedDependenciesComplete: undefined }),
      ],
    });
    expect((await internalRefresh(ctx, { repositoryId: "repo", userId: "user" })).updated).toBe(true);

    expect(mutations("sync:updatePaperNeedsSync")).toEqual([
      expect.objectContaining({ id: "paper-a", needsSync: true, lastAffectedCommitHash: "new" }),
      expect.objectContaining({ id: "paper-legacy", needsSync: true }),
    ]);
    expect(mutations("sync:updatePaperCommitOnly")).toEqual([
      expect.objectContaining({ id: "paper-b", cachedCommitHash: "new" }),
    ]);
    expect(mutations("sync:updateRepositoryAfterSync")).toEqual([expect.objectContaining({ lastCommitHash: "new" })]);
    expect(mutations("sync:clearPaperSyncErrors")).toHaveLength(1);
  });

  it("flags every compiled paper when the changed files are unknown", async () => {
    const { ctx, mutations } = fixture({
      changedFiles: [],
      papers: [
        builtPaper("paper-a", "file-a", { cachedDependencyPaths: ["a/main.tex"] }),
        builtPaper("paper-b", "file-b", { cachedDependencyPaths: ["b/main.tex"] }),
      ],
    });
    await internalRefresh(ctx, { repositoryId: "repo", userId: "user" });
    expect(mutations("sync:updatePaperNeedsSync").map(args => args.id)).toEqual(["paper-a", "paper-b"]);
    expect(mutations("sync:updatePaperCommitOnly")).toEqual([]);
  });

  it("records a change without flagging a paper already built from the new commit", async () => {
    const { ctx, mutations } = fixture({
      changedFiles: ["a/main.tex"],
      papers: [builtPaper("paper-a", "file-a", { builtFromCommitHash: "new", cachedDependencyPaths: ["a/main.tex"] })],
    });
    await internalRefresh(ctx, { repositoryId: "repo", userId: "user" });
    expect(mutations("sync:updatePaperNeedsSync")).toEqual([
      expect.objectContaining({ id: "paper-a", needsSync: false, lastAffectedCommitHash: "new" }),
    ]);
  });

  it.each([
    ["unchanged", "blob", "sync:updatePaperCommitOnly"],
    ["replaced", "other-blob", "sync:updatePaperNeedsSync"],
  ])("checks the blob of a committed PDF that was %s", async (_, currentBlob, expected) => {
    const { ctx, mutations } = fixture({
      changedFiles: ["c.pdf"],
      blobHashes: { "c.pdf": currentBlob },
      papers: [builtPaper("paper-c", "file-c", { cachedPdfBlobHash: "blob", cachedDependenciesComplete: undefined })],
    });
    await internalRefresh(ctx, { repositoryId: "repo", userId: "user" });
    expect(mutations(expected)).toEqual([expect.objectContaining({ id: "paper-c" })]);
  });

  it("records failures on the repository; the public action reports a safe summary", async () => {
    const failure = { papers: [], latestCommitError: new Error("Repository not found") };
    const internal = fixture(failure);
    const result = await internalRefresh(internal.ctx, { repositoryId: "repo", userId: "user" });
    expect(result).toMatchObject({ updated: false, failed: true });
    expect(internal.mutations("sync:markRepositorySyncFailure")).toEqual([
      expect.objectContaining({ repositoryId: "repo", error: result.reason, attemptId: "attempt" }),
    ]);

    const external = fixture(failure);
    const error = await publicRefresh(external.ctx, { repositoryId: "repo" }).catch((e: unknown) => e);
    // Only ConvexError data reaches clients in production.
    expect((error as ConvexError<string>).data).toContain("Repository not found or access denied.");
  });

  it("tells the user how long a rate limit lasts", async () => {
    const { ctx } = fixture({ papers: [], retryAfter: 5000 });
    const error = await publicRefresh(ctx, { repositoryId: "repo" }).catch((e: unknown) => e);
    expect((error as ConvexError<string>).data).toBe("Rate limit exceeded. Try again in 5 seconds.");
  });
});
