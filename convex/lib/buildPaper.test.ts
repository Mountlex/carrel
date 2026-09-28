import { describe, expect, it, vi } from "vitest";
import { getFunctionName, type FunctionReference } from "convex/server";
import { ConvexError } from "convex/values";
import { buildPaper, buildPaperForMobile } from "../sync";

vi.mock("../auth", () => ({ auth: { getUserId: async () => "user" } }));

function fixture(compileError?: Error, paperOverrides: Record<string, unknown> = {}) {
  const runQuery = vi.fn(async (ref: FunctionReference<"query">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "git:getPaper": return { _id: "paper", trackedFileId: "file", repositoryId: "repo", ...paperOverrides };
      case "git:getRepository": return { _id: "repo", userId: "user", gitUrl: "https://example.com/repo", defaultBranch: "main" };
      case "git:getTrackedFile": return { repositoryId: "repo", pdfSourceType: "compile", filePath: "main.tex" };
      case "sync:validateBuildAttempt": return true;
      default: throw new Error(`Unexpected query ${getFunctionName(ref)}`);
    }
  });
  const runMutation = vi.fn(async (ref: FunctionReference<"mutation">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "sync:checkAndRecordRateLimit": return { allowed: true };
      case "sync:tryAcquireBuildLock": return { acquired: true, attemptId: "attempt" };
      case "sync:updatePaperPdfWithBuildLock": return { success: true };
      default: return null;
    }
  });
  const runAction = vi.fn(async (ref: FunctionReference<"action">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "git:fetchLatestCommitInternal": return { sha: "commit", date: "2026-09-12T00:00:00Z" };
      case "latex:compileLatexInternal":
        if (compileError) throw compileError;
        return { storageId: "pdf", size: 100, dependencies: [{ path: "main.tex", hash: "hash" }],
          dependencyPaths: ["main.tex", "section.tex"], dependenciesComplete: true };
      case "thumbnail:generateThumbnail": return null;
      default: throw new Error(`Unexpected action ${getFunctionName(ref)}`);
    }
  });
  return { runQuery, runMutation, runAction };
}

// Convex attaches _handler at runtime for invocation; its public action type
// deliberately omits that implementation detail.
type TestBuildHandler = (ctx: ReturnType<typeof fixture>, args: {
  paperId: string; userId?: string; force?: boolean;
}) => Promise<{ updated: boolean }>;
const mobileBuild = (buildPaperForMobile as unknown as { _handler: TestBuildHandler })._handler;
const publicBuild = (buildPaper as unknown as { _handler: TestBuildHandler })._handler;

describe("paper build completion", () => {
  it("stores the PDF and complete dependencies after a mobile compilation", async () => {
    const ctx = fixture();
    const result = await mobileBuild(ctx, {
      paperId: "paper", userId: "user", force: true,
    });
    expect(result.updated).toBe(true);
    const update = ctx.runMutation.mock.calls.find(([ref]) => getFunctionName(ref) === "sync:updatePaperPdfWithBuildLock");
    expect(update?.[1]).toMatchObject({
      pdfFileId: "pdf", cachedDependencyPaths: ["main.tex", "section.tex"], cachedDependenciesComplete: true,
    });
  });

  it("returns a client-visible error while retaining the log and releasing the lock", async () => {
    const ctx = fixture(new Error("Uncaught Error: Compilation failed\n\nLog:\nmissing section.tex"));
    const args = { paperId: "paper", force: true };
    const failure = await publicBuild(ctx, args).catch((error: unknown) => error);
    expect(failure).toBeInstanceOf(ConvexError);
    expect((failure as ConvexError<string>).data).toBe("Compilation failed. Open the paper's build log for details.");
    const calls = ctx.runMutation.mock.calls.map(([ref, ...args]) => [getFunctionName(ref), ...args]);
    expect(calls).toContainEqual(["sync:updatePaperBuildError", expect.objectContaining({ error: expect.stringContaining("missing section.tex") })]);
    expect(calls).toContainEqual(["sync:releaseBuildLock", expect.objectContaining({ status: "error", attemptId: "attempt" })]);
  });
});

for (const [client, build] of [["web", publicBuild], ["mobile", mobileBuild]] as const) {
  describe(`${client} clean build scheduling`, () => {
    it("builds a changed commit even with an existing dependency list", async () => {
      const ctx = fixture(undefined, {
        pdfFileId: "old-pdf", cachedCommitHash: "old-commit",
        cachedDependencies: [{ path: "main.tex", hash: "old-hash" }],
        cachedDependencyPaths: ["main.tex"],
      });
      expect((await build(ctx, { paperId: "paper", userId: "user" })).updated).toBe(true);
      const compilation = ctx.runAction.mock.calls.find(([ref]) => getFunctionName(ref) === "latex:compileLatexInternal");
      expect(compilation?.[1]).toMatchObject({ commitHash: "commit" });
      expect(compilation?.[1]).not.toHaveProperty("knownDependencies");
      expect(compilation?.[1]).not.toHaveProperty("previousDependencyHashes");
    });

    it("rebuilds when the old skip advanced the checked commit without building it", async () => {
      const ctx = fixture(undefined, { pdfFileId: "pdf", cachedCommitHash: "commit", builtFromCommitHash: "older" });
      expect((await build(ctx, { paperId: "paper", userId: "user" })).updated).toBe(true);
    });

    it("tells the build completion which last-change commit the build started from", async () => {
      const completion = (ctx: ReturnType<typeof fixture>) => ctx.runMutation.mock.calls
        .find(([ref]) => getFunctionName(ref) === "sync:updatePaperPdfWithBuildLock")?.[1];
      const first = fixture();
      await build(first, { paperId: "paper", userId: "user" });
      expect(completion(first)).toMatchObject({ lastAffectedCommitHash: "commit", affectedCommitAtStart: null });

      const rebuild = fixture(undefined, { pdfFileId: "pdf", cachedCommitHash: "old", lastAffectedCommitHash: "edit" });
      await build(rebuild, { paperId: "paper", userId: "user" });
      expect(completion(rebuild)).toMatchObject({ affectedCommitAtStart: "edit", builtFromCommitHash: "commit" });
    });

    it("avoids duplicate work for a successful unchanged commit", async () => {
      const ctx = fixture(undefined, { pdfFileId: "pdf", cachedCommitHash: "commit", builtFromCommitHash: "commit" });
      expect((await build(ctx, { paperId: "paper", userId: "user" })).updated).toBe(false);
      expect(ctx.runAction.mock.calls.map(([ref]) => getFunctionName(ref))).not.toContain("latex:compileLatexInternal");
    });

    it.each([{ force: true }, { needsSync: true }, { lastSyncError: "failed" }, { lastBuildError: "failed" }])(
      "rebuilds an unchanged commit when requested or invalidated: %j", async (state) => {
        const ctx = fixture(undefined, { pdfFileId: "pdf", cachedCommitHash: "commit", builtFromCommitHash: "commit", ...state });
        expect((await build(ctx, { paperId: "paper", userId: "user", force: "force" in state })).updated).toBe(true);
      }
    );
  });
}
