import { describe, expect, it, vi } from "vitest";
import { getFunctionName, type FunctionReference } from "convex/server";
import { ConvexError } from "convex/values";
import type { Id } from "../_generated/dataModel";
import { buildPaper, buildPaperForMobile, buildPaperForUser } from "../sync";
import { FileNotFoundError } from "./providers/types";

vi.mock("../auth", () => ({ auth: { getUserId: async () => "user" } }));

function fixture(compileError?: Error, paperOverrides: Record<string, unknown> = {}, pdfSourceType = "compile", repositoryOverrides: Record<string, unknown> = {}) {
  const runQuery = vi.fn(async (ref: FunctionReference<"query">, _args: Record<string, unknown>) => {
    void _args;
    switch (getFunctionName(ref)) {
      case "git:getPaper": return { _id: "paper", trackedFileId: "file", repositoryId: "repo", ...paperOverrides };
      case "git:getRepository": return { _id: "repo", userId: "user", gitUrl: "https://example.com/repo", defaultBranch: "main", ...repositoryOverrides };
      case "git:getTrackedFile": return { repositoryId: "repo", pdfSourceType, filePath: "main.tex" };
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
      case "git:fetchAndStoreFileInternal": return { storageId: "pdf", size: 100, blobHash: "stored-hash" };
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

  it("stores a committed PDF of one commit with the hash of its own bytes", async () => {
    const ctx = fixture(undefined, {}, "committed");
    await mobileBuild(ctx, { paperId: "paper", userId: "user" });
    const args = (calls: [never, unknown][], name: string) => calls.find(([ref]) => getFunctionName(ref) === name)?.[1];
    expect(args(ctx.runAction.mock.calls as never, "git:fetchAndStoreFileInternal")).toMatchObject({ commitHash: "commit" });
    expect(args(ctx.runMutation.mock.calls as never, "sync:updatePaperPdfWithBuildLock")).toMatchObject({
      cachedCommitHash: "commit", cachedPdfBlobHash: "stored-hash",
    });
  });

  it("returns a client-visible error while retaining the log", async () => {
    const ctx = fixture(new Error("Uncaught Error: Compilation failed\n\nLog:\nmissing section.tex"));
    const args = { paperId: "paper", force: true };
    const failure = await publicBuild(ctx, args).catch((error: unknown) => error);
    expect(failure).toBeInstanceOf(ConvexError);
    expect((failure as ConvexError<string>).data).toBe("Compilation failed. Open the paper's build log for details.");
    const calls = ctx.runMutation.mock.calls.map(([ref, ...args]) => [getFunctionName(ref), ...args]);
    expect(calls).toContainEqual(["sync:updatePaperBuildError", expect.objectContaining({ error: expect.stringContaining("missing section.tex") })]);
  });
});

describe("automatic builds", () => {
  const build = (ctx: ReturnType<typeof fixture>, isLastAttempt = false) => buildPaperForUser(
    ctx as unknown as Parameters<typeof buildPaperForUser>[0],
    { paperId: "paper" as Id<"papers">, userId: "user" as Id<"users">, automatic: { attemptId: "claimed", isLastAttempt } }
  );
  const mutations = (ctx: ReturnType<typeof fixture>) =>
    Object.fromEntries(ctx.runMutation.mock.calls.map(([ref, args]) => [getFunctionName(ref), args]));

  it("uses the claimed lock and marks the result as automatic", async () => {
    const ctx = fixture(undefined, { needsSync: true, lastAffectedCommitHash: "commit", lastAffectedCommitMessage: "Fix proof\n\nDetails" });
    expect((await build(ctx)).updated).toBe(true);
    const calls = mutations(ctx);
    expect(calls).not.toHaveProperty("sync:tryAcquireBuildLock");
    expect(calls).not.toHaveProperty("sync:checkAndRecordRateLimit");
    expect(calls["sync:updatePaperPdfWithBuildLock"]).toMatchObject({
      attemptId: "claimed", automatic: true, builtFromCommitMessage: "Fix proof",
    });
  });

  it("postpones a temporary failure without an error, unless it was the last attempt", async () => {
    const busy = new Error("Uncaught Error: Server is busy; queue wait limit reached");
    const first = fixture(busy);
    expect(await build(first)).toMatchObject({ updated: false, postponed: true });
    expect(mutations(first)).toMatchObject({ "automaticBuilds:postpone": { paperId: "paper", attemptId: "claimed" } });
    expect(mutations(first)["sync:updatePaperBuildError"]).toMatchObject({ error: undefined });

    const last = fixture(busy);
    await expect(build(last, true)).rejects.toThrow(ConvexError);
    expect(mutations(last)["sync:updatePaperBuildError"]).toMatchObject({ error: busy.message, automatic: true });
  });

  it("stores a compilation failure at the first attempt", async () => {
    const ctx = fixture(new Error("Uncaught Error: Compilation failed\n\nLog:\nServer is busy"));
    await expect(build(ctx)).rejects.toThrow(ConvexError);
    expect(mutations(ctx)).not.toHaveProperty("automaticBuilds:postpone");
    expect(mutations(ctx)["sync:updatePaperBuildError"]).toMatchObject({ attemptId: "claimed", automatic: true });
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

    it("continues with commits found meanwhile when the repository is built automatically", async () => {
      const followUp = (ctx: ReturnType<typeof fixture>) => ctx.runMutation.mock.calls
        .find(([ref]) => getFunctionName(ref) === "automaticBuilds:continueAfterManualBuild")?.[1];
      const manual = fixture();
      await build(manual, { paperId: "paper", userId: "user" });
      expect(followUp(manual)).toBeUndefined();

      for (const error of [undefined, new Error("Compilation failed")]) {
        const automatic = fixture(error, { lastAffectedCommitHash: "edit" }, undefined, { autoBuildEnabled: true });
        await build(automatic, { paperId: "paper", userId: "user" }).catch(() => undefined);
        expect(followUp(automatic)).toEqual({ paperId: "paper", affectedCommitAtStart: "edit" });
      }
    });

    it("retries once when a source file is briefly missing, keeping its lock", async () => {
      vi.useFakeTimers();
      try {
        // The Convex SDK keeps only the data of an error thrown by another action.
        const { data } = new FileNotFoundError("main.tex", "latex-service");
        const ctx = fixture(Object.assign(new ConvexError("Uncaught ConvexError"), { data: { ...data } }));
        const result = build(ctx, { paperId: "paper", userId: "user" });
        await vi.runAllTimersAsync();
        expect(await result).toMatchObject({ updated: false, fileNotFound: true, filePath: "main.tex" });
        const actions = ctx.runAction.mock.calls.map(([ref]) => getFunctionName(ref));
        expect(actions.filter(name => name === "latex:compileLatexInternal")).toHaveLength(2);
        const locks = ctx.runMutation.mock.calls.filter(([ref]) => /BuildLock$/.test(getFunctionName(ref)));
        expect(locks.map(([ref]) => getFunctionName(ref))).toEqual(["sync:tryAcquireBuildLock"]);
      } finally {
        vi.useRealTimers();
      }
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
