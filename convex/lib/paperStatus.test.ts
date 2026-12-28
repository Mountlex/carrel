// @vitest-environment edge-runtime
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { convexTest } from "convex-test";
import schema from "../schema";
import { internal } from "../_generated/api";

const modules = import.meta.glob("../**/!(*.*.*)*.*s");

// Keep scheduled notifications queued for inspection instead of running them.
beforeEach(() => { vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); });

async function setup(paper: Record<string, unknown> = {}) {
  const t = convexTest(schema, modules);
  const ids = await t.run(async ctx => {
    const userId = await ctx.db.insert("users", { name: "Reader" });
    const repositoryId = await ctx.db.insert("repositories", {
      userId, name: "Test", gitUrl: "https://example.com/repo.git", provider: "generic",
      defaultBranch: "main", syncStatus: "idle", currentSyncAttemptId: "sync",
    });
    const trackedFileId = await ctx.db.insert("trackedFiles", {
      repositoryId, filePath: "main.tex", fileType: "tex", pdfSourceType: "compile", isActive: true,
    });
    const paperId = await ctx.db.insert("papers", {
      repositoryId, trackedFileId, title: "Paper", isPublic: false, updatedAt: 1,
      currentBuildAttemptId: "build", ...paper,
    });
    return { repositoryId, paperId };
  });
  const scheduled = () => t.run(ctx => ctx.db.system.query("_scheduled_functions").collect());
  const getPaper = () => t.run(ctx => ctx.db.get(ids.paperId));
  return { t, ...ids, scheduled, getPaper };
}

it("keeps a paper's build error when its repository refreshes successfully", async () => {
  const { t, repositoryId, getPaper } = await setup({ lastBuildError: "Compilation failed", lastSyncError: "Network error" });
  await t.mutation(internal.sync.clearPaperSyncErrors, { repositoryId });
  const paper = await getPaper();
  expect(paper?.lastSyncError).toBeUndefined();
  expect(paper?.lastBuildError).toBe("Compilation failed");
});

it("notifies only about build failures, not the error reset when a build starts", async () => {
  const { t, paperId, scheduled, getPaper } = await setup({ lastBuildError: "Compilation failed" });
  await t.mutation(internal.sync.updatePaperBuildError, { id: paperId, error: undefined, attemptId: "build" });
  expect((await getPaper())?.lastBuildError).toBeUndefined();
  expect(await scheduled()).toEqual([]);

  await t.mutation(internal.sync.updatePaperBuildError, { id: paperId, error: "Undefined control sequence", attemptId: "build" });
  expect(await getPaper()).toMatchObject({ lastBuildError: "Undefined control sequence", buildStatus: "error" });
  expect((await scheduled()).map(job => job.name)).toEqual(["notifications:notifyBuildCompleted"]);
});

it("clears both errors and stores the input list on a successful build", async () => {
  const { t, paperId, getPaper } = await setup({ lastBuildError: "Compilation failed", lastSyncError: "Network error" });
  const pdfFileId = await t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"])));
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperId, pdfFileId, cachedCommitHash: "c1", fileSize: 8, attemptId: "build",
    cachedDependencyPaths: ["main.tex"], cachedDependenciesComplete: true, builtFromCommitHash: "c1",
  });
  const paper = await getPaper();
  expect(paper).toMatchObject({ cachedDependencyPaths: ["main.tex"], cachedDependenciesComplete: true, needsSync: false });
  expect(paper?.lastBuildError).toBeUndefined();
  expect(paper?.lastSyncError).toBeUndefined();
});

it("sends an update notification only when a paper becomes outdated", async () => {
  const { t, repositoryId, paperId, scheduled, getPaper } = await setup({ needsSync: false });
  const commit = {
    repositoryId, attemptId: "sync", lastAffectedCommitHash: "c2", lastAffectedCommitMessage: "Edit intro",
    cachedNotificationsEnabled: true, cachedNotificationCooldownMs: 0,
  };
  // Already built from the new commit: record the change silently.
  await t.mutation(internal.sync.updatePaperNeedsSync, { id: paperId, needsSync: false, ...commit });
  expect(await getPaper()).toMatchObject({ needsSync: false, lastAffectedCommitHash: "c2" });
  expect(await scheduled()).toEqual([]);

  await t.mutation(internal.sync.updatePaperNeedsSync, { id: paperId, needsSync: true, ...commit, lastAffectedCommitHash: "c3" });
  expect(await getPaper()).toMatchObject({ needsSync: true, lastAffectedCommitHash: "c3" });
  expect((await scheduled()).map(job => job.name)).toEqual(["notifications:notifyPaperUpdated"]);
});

it("clears the outdated flag a build was started for without moving the last change", async () => {
  const { t, paperId, getPaper } = await setup({ needsSync: true, lastAffectedCommitHash: "edit" });
  const pdfFileId = await t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"])));
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperId, pdfFileId, cachedCommitHash: "head", fileSize: 8, attemptId: "build",
    lastAffectedCommitHash: "head", affectedCommitAtStart: "edit", builtFromCommitHash: "head",
  });
  expect(await getPaper()).toMatchObject({ needsSync: false, lastAffectedCommitHash: "edit", builtFromCommitHash: "head" });
});

it("keeps a paper outdated when a refresh flagged a newer commit during its build", async () => {
  // The build started when the last change was "edit"; a refresh then flagged "newer".
  const { t, paperId, getPaper } = await setup({ needsSync: true, lastAffectedCommitHash: "newer" });
  const pdfFileId = await t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"])));
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperId, pdfFileId, cachedCommitHash: "head", fileSize: 8, attemptId: "build",
    lastAffectedCommitHash: "head", affectedCommitAtStart: "edit", builtFromCommitHash: "head",
  });
  expect(await getPaper()).toMatchObject({ needsSync: true, lastAffectedCommitHash: "newer", builtFromCommitHash: "head" });
});

it("keeps a change that was flagged while a build found nothing to do", async () => {
  const { t, paperId, getPaper } = await setup({ needsSync: true, lastAffectedCommitHash: "newer", cachedCommitHash: "old" });
  await t.mutation(internal.sync.updatePaperCommitOnly, { id: paperId, cachedCommitHash: "old", buildAttemptId: "build" });
  expect((await getPaper())?.needsSync).toBe(true);
});

it("does not keep the message of an earlier commit", async () => {
  const { t, repositoryId, paperId, getPaper } = await setup({ lastAffectedCommitHash: "c1", lastAffectedCommitMessage: "Edit intro" });
  await t.mutation(internal.sync.updatePaperNeedsSync, {
    id: paperId, needsSync: true, repositoryId, attemptId: "sync", lastAffectedCommitHash: "c2", lastAffectedCommitMessage: "",
    cachedNotificationsEnabled: true, cachedNotificationCooldownMs: 0,
  });
  expect(await getPaper()).toMatchObject({ lastAffectedCommitHash: "c2", announcedCommitHash: "c2" });
  expect((await getPaper())?.lastAffectedCommitMessage).toBeUndefined();
});

it("records the first build's commit as the last change", async () => {
  const { t, paperId, getPaper } = await setup({ needsSync: true });
  const pdfFileId = await t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"])));
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperId, pdfFileId, cachedCommitHash: "head", fileSize: 8, attemptId: "build",
    lastAffectedCommitHash: "head", affectedCommitAtStart: null, builtFromCommitHash: "head",
  });
  expect(await getPaper()).toMatchObject({ needsSync: false, lastAffectedCommitHash: "head" });
});

it("stores why a repository check failed and clears it after a successful one", async () => {
  const { t, repositoryId } = await setup();
  const getRepository = () => t.run(ctx => ctx.db.get(repositoryId));
  await t.mutation(internal.sync.markRepositorySyncFailure, {
    repositoryId, error: "Repository not found: owner/repo. private detail", attemptId: "sync",
  });
  const failed = await getRepository();
  expect(failed?.syncStatus).toBe("error");
  expect(failed?.lastSyncError).toMatch(/^Repository not found or access denied\./);
  expect(failed?.lastSyncError).not.toContain("private detail");

  await t.mutation(internal.sync.updateRepositoryAfterSync, {
    id: repositoryId, lastCommitHash: "c2", lastSyncedAt: 2, syncStatus: "idle", attemptId: "sync",
  });
  const recovered = await getRepository();
  expect(recovered?.syncStatus).toBe("idle");
  expect(recovered?.lastSyncError).toBeUndefined();
});

it("archives a replaced PDF with its own commit, message and date", async () => {
  const { t, paperId, getPaper } = await setup();
  const store = () => t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"])));
  const build = { id: paperId, fileSize: 8, attemptId: "build" };
  const hour = 3_600_000;
  const firstBuild = Date.now() + hour;
  vi.setSystemTime(firstBuild);
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    ...build, pdfFileId: await store(), cachedCommitHash: "c1", builtFromCommitHash: "c1", builtFromCommitMessage: "Fix proof",
  });
  // An unrelated commit advances the checked commit, and starting a build moves updatedAt.
  await t.mutation(internal.sync.updatePaperCommitOnly, { id: paperId, cachedCommitHash: "c2" });
  vi.setSystemTime(firstBuild + 8 * hour);
  await t.mutation(internal.sync.updatePaperBuildError, { id: paperId, error: undefined, attemptId: "build" });
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    ...build, pdfFileId: await store(), cachedCommitHash: "c3", builtFromCommitHash: "c3",
  });

  const versions = await t.run(ctx => ctx.db.query("paperVersions").collect());
  expect(versions).toHaveLength(1);
  expect(versions[0]).toMatchObject({ commitHash: "c1", commitMessage: "Fix proof" });
  expect(versions[0].versionCreatedAt).toBeLessThan(firstBuild + hour);
  expect((await getPaper())?.builtFromCommitMessage).toBeUndefined();
});

it("keeps the previous version of a paper that was not rebuilt for a long time", async () => {
  const { t, paperId } = await setup();
  const day = 86_400_000;
  const addVersion = (age: number) => t.run(async ctx => ctx.db.insert("paperVersions", {
    paperId, commitHash: "c1", versionCreatedAt: Date.now() - age, pdfFileId: await ctx.storage.store(new Blob(["%PDF-1.4"])),
  }));
  const versions = () => t.run(ctx => ctx.db.query("paperVersions").collect());
  await addVersion(200 * day);
  await t.mutation(internal.papers.cleanupOldVersions, { paperId });
  expect(await versions()).toHaveLength(1);

  vi.setSystemTime(Date.now() + 91 * day);
  await addVersion(0);
  await t.mutation(internal.papers.cleanupOldVersions, { paperId });
  expect(await versions()).toHaveLength(1);
});
