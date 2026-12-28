// @vitest-environment edge-runtime
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { convexTest } from "convex-test";
import schema from "../schema";
import { internal } from "../_generated/api";
import type { Doc } from "../_generated/dataModel";
import { isTemporaryBuildFailure } from "./automaticBuilds";
import { commitSummary } from "./commitMessages";
import { gitBlobHash } from "./providers/gitHelpers";
import { FileNotFoundError } from "./providers/types";

const modules = import.meta.glob("../**/!(*.*.*)*.*s");
const MINUTE = 60_000;

// Keep scheduled functions queued for inspection instead of running them.
beforeEach(() => { vi.useFakeTimers(); vi.setSystemTime(new Date("2026-12-28T12:00:00Z")); });
afterEach(() => { vi.useRealTimers(); });

// Moves the clock without running scheduled functions.
const passTime = (ms: number) => { vi.setSystemTime(Date.now() + ms); };

type Fields = Partial<Doc<"papers">>;
const outdated: Fields = { needsSync: true, lastAffectedCommitHash: "c2" };

async function setup(papers: Fields[], repository: Partial<Doc<"repositories">> = { autoBuildEnabled: true }, preferences = {}) {
  const t = convexTest(schema, modules);
  const ids = await t.run(async ctx => {
    const userId = await ctx.db.insert("users", { name: "Reader" });
    await ctx.db.insert("notificationPreferences", {
      userId, enabled: true, buildSuccess: true, buildFailure: true, paperUpdated: true, backgroundSync: true,
      updateCooldownMinutes: 30, updatedAt: 1, ...preferences,
    });
    const repositoryId = await ctx.db.insert("repositories", {
      userId, name: "Test", gitUrl: "https://example.com/repo.git", provider: "generic",
      defaultBranch: "main", syncStatus: "idle", currentSyncAttemptId: "sync", ...repository,
    });
    const paperIds = [];
    for (const [index, paper] of papers.entries()) {
      const trackedFileId = await ctx.db.insert("trackedFiles", {
        repositoryId, filePath: `${index}.tex`, fileType: "tex", pdfSourceType: "compile", isActive: true,
      });
      paperIds.push(await ctx.db.insert("papers", {
        repositoryId, trackedFileId, title: `Paper ${index}`, isPublic: false, updatedAt: 1, needsSyncSetAt: index, ...paper,
      }));
    }
    return { userId, repositoryId, paperIds };
  });
  return {
    t, ...ids,
    claim: () => t.mutation(internal.automaticBuilds.claimNext, { repositoryId: ids.repositoryId }),
    paper: (index = 0) => t.run(async ctx => (await ctx.db.get(ids.paperIds[index]))!),
    // Every claim also schedules its own clean-up, which only one test is about.
    scheduled: () => t.run(async ctx => (await ctx.db.system.query("_scheduled_functions").collect())
      .map(job => job.name).filter(name => name !== "automaticBuilds:endUnfinished")),
    notice: (status: "success" | "failure", attemptId = "build") =>
      t.mutation(internal.automaticBuilds.claimNotice, { paperId: ids.paperIds[0], attemptId, status }),
    store: () => t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"]))),
  };
}

it("starts after a check only when the repository opted in and a paper is outdated", async () => {
  for (const [autoBuildEnabled, { pdf, ...paper }, isStarted] of [
    [true, outdated, true],
    [true, { pdf: true, needsSync: false }, false],
    // Never built, or stored before papers were flagged
    [true, {}, true],
    [true, { lastBuildError: "Compilation failed" }, false],
    [true, { pdf: true, cachedCommitHash: "c1" }, true],
    [true, { pdf: true, cachedCommitHash: "c2" }, false],
    // Given up on for this commit
    [true, { ...outdated, autoBuild: { commitHash: "c2", attempts: 3, attemptedAt: 1 } }, false],
    [undefined, outdated, false],
  ] as [boolean | undefined, Fields & { pdf?: boolean }, boolean][]) {
    const { t, repositoryId, paperIds, scheduled, store, claim } = await setup([paper], { autoBuildEnabled });
    if (pdf) {
      const pdfFileId = await store();
      await t.run(ctx => ctx.db.patch(paperIds[0], { pdfFileId }));
    }
    await t.mutation(internal.sync.updateRepositoryAfterSync, {
      id: repositoryId, lastCommitHash: "c2", lastSyncedAt: 2, syncStatus: "idle", attemptId: "sync",
    });
    expect(await scheduled(), JSON.stringify(paper)).toEqual(isStarted ? ["automaticBuilds:buildNext"] : []);
    expect(await claim() !== null).toBe(isStarted);
  }
});

it("flags a change silently when the PDF is about to be built", async () => {
  const { t, repositoryId, paperIds, paper, scheduled } = await setup([{ needsSync: false }]);
  await t.mutation(internal.sync.updatePaperNeedsSync, {
    id: paperIds[0], needsSync: true, repositoryId, attemptId: "sync", lastAffectedCommitHash: "c2",
  });
  expect((await paper()).needsSync).toBe(true);
  expect(await scheduled()).toEqual([]);
});

it("claims one paper at a time and leaves manual builds alone", async () => {
  const { t, paperIds, claim, paper } = await setup([
    { ...outdated, buildStatus: "building", buildLockAcquiredAt: Date.now(), currentBuildAttemptId: "manual" },
    outdated, outdated, { needsSync: false },
  ]);
  const first = await claim();
  expect(first).toMatchObject({ paperId: paperIds[1], isLastAttempt: false });
  expect(await paper(1)).toMatchObject({ buildStatus: "building", currentBuildAttemptId: first!.attemptId });
  expect(await claim()).toBeNull();

  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperIds[1], pdfFileId: await t.run(ctx => ctx.storage.store(new Blob(["%PDF-1.4"]))),
    cachedCommitHash: "c2", fileSize: 8, attemptId: first!.attemptId, automatic: true,
  });
  expect((await claim())?.paperId).toBe(paperIds[2]);
  expect((await paper(0)).currentBuildAttemptId).toBe("manual");
});

it("announces waiting changes instead of building them once the setting is off", async () => {
  const { claim, scheduled } = await setup([outdated, { ...outdated, announcedCommitHash: "c2" }], { autoBuildEnabled: false });
  expect(await claim()).toBeNull();
  expect(await scheduled()).toEqual(["notifications:notifyPaperUpdated"]);
  passTime(60 * MINUTE);
  expect(await claim()).toBeNull();
  expect(await scheduled()).toHaveLength(1);
});

it("does not start a manual build while an automatic one can still finish", async () => {
  const { t, paperIds, claim } = await setup([outdated]);
  const acquire = () => t.mutation(internal.sync.tryAcquireBuildLock, { id: paperIds[0] });
  await claim();
  passTime(6 * MINUTE);
  expect(await acquire()).toMatchObject({ acquired: false });
  passTime(6 * MINUTE);
  expect(await acquire()).toMatchObject({ acquired: true });
});

it("retries a postponed paper three times, spaced out, and starts over for a new commit", async () => {
  const { t, paperIds, claim } = await setup([outdated]);
  for (const isLastAttempt of [false, false, true]) {
    const attempt = await claim();
    expect(attempt).toMatchObject({ isLastAttempt });
    await t.mutation(internal.automaticBuilds.postpone, { paperId: paperIds[0], attemptId: attempt!.attemptId });
    expect(await claim()).toBeNull();
    passTime(11 * MINUTE);
  }
  expect(await claim()).toBeNull();
  await t.run(ctx => ctx.db.patch(paperIds[0], { lastAffectedCommitHash: "c3" }));
  expect(await claim()).toMatchObject({ isLastAttempt: false });
});

it("does not repeat a build that failed for this commit", async () => {
  const { t, paperIds, claim, paper } = await setup([outdated]);
  const attempt = await claim();
  const failure = { id: paperIds[0], attemptId: attempt!.attemptId };
  await t.mutation(internal.sync.updatePaperBuildError, { ...failure, error: "Compilation failed", automatic: true });
  expect((await paper()).buildStatus).toBe("error");
  passTime(60 * MINUTE);
  expect(await claim()).toBeNull();
});

it("announces the change once when a build is postponed", async () => {
  const { t, paperIds, claim, paper, scheduled } = await setup([outdated, outdated]);
  const attempt = await claim();
  await t.mutation(internal.automaticBuilds.postpone, { paperId: paperIds[0], attemptId: "older" });
  expect((await paper()).buildStatus).toBe("building");

  await t.mutation(internal.automaticBuilds.postpone, { paperId: paperIds[0], attemptId: attempt!.attemptId });
  expect((await paper()).buildStatus).toBe("idle");
  // The other paper waits as well, so its change is announced too.
  expect(await scheduled()).toEqual(["notifications:notifyPaperUpdated", "notifications:notifyPaperUpdated"]);

  passTime(60 * MINUTE);
  const second = await claim();
  await t.mutation(internal.automaticBuilds.postpone, { paperId: second!.paperId, attemptId: second!.attemptId });
  expect(await scheduled()).toHaveLength(2);
});

it("announces the change when the hourly limit is reached", async () => {
  const { t, userId, claim, paper, scheduled } = await setup([outdated]);
  await t.run(async ctx => {
    for (let i = 0; i < 30; i++) {
      await ctx.db.insert("userRateLimitAttempts", { userId, action: "automatic_build", attemptedAt: Date.now() });
    }
  });
  expect(await claim()).toBeNull();
  expect(await scheduled()).toEqual(["notifications:notifyPaperUpdated"]);
  expect((await paper()).buildStatus).toBeUndefined();
  passTime(61 * MINUTE);
  expect(await claim()).not.toBeNull();
});

it("keeps building after the lockout of the hourly limit", async () => {
  const { t, userId, claim } = await setup([outdated, outdated]);
  await t.run(async ctx => {
    for (let i = 0; i < 30; i++) {
      await ctx.db.insert("userRateLimitAttempts", { userId, action: "automatic_build", attemptedAt: Date.now() });
    }
  });
  expect(await claim()).toBeNull();
  // The lockout is over, but the builds of the last hour still count.
  passTime(16 * MINUTE);
  expect(await claim()).toBeNull();
  passTime(46 * MINUTE);
  expect(await claim()).not.toBeNull();
});

it("releases the lock of an attempt that never finished", async () => {
  const { t, paperIds, claim, paper, scheduled } = await setup([{ ...outdated, lastBuildError: "Failed for an earlier commit" }]);
  const end = (attemptId: string) => t.mutation(internal.automaticBuilds.endUnfinished, { paperId: paperIds[0], attemptId });
  for (const isLastAttempt of [false, false, true]) {
    const attempt = await claim();
    expect(attempt).toMatchObject({ isLastAttempt });
    expect((await paper()).lastBuildError).toBeUndefined();
    await end("older");
    expect((await paper()).buildStatus).toBe("building");
    passTime(12 * MINUTE);
    await end(attempt!.attemptId);
    expect((await paper()).buildStatus).toBe(isLastAttempt ? "error" : "idle");
  }
  expect((await paper()).lastBuildError).toContain("did not finish");
  expect(await claim()).toBeNull();
  // The next attempt follows at once, so the change is not announced in between.
  expect((await scheduled()).slice(0, 2)).toEqual(["automaticBuilds:buildNext", "automaticBuilds:buildNext"]);
  expect((await scheduled()).filter(name => name === "automaticBuilds:buildNext")).toHaveLength(3);
});

it("continues after a manual build only with a commit that arrived meanwhile", async () => {
  for (const [paper, isStarted] of [
    [{ needsSync: true, lastAffectedCommitHash: "c3" }, true],
    // The manual build failed for its own commit, or built the new one as well.
    [{ needsSync: true, lastAffectedCommitHash: "c2", lastBuildError: "Compilation failed" }, false],
    [{ needsSync: false, lastAffectedCommitHash: "c3" }, false],
  ] as [Fields, boolean][]) {
    const { t, paperIds, scheduled } = await setup([paper]);
    await t.mutation(internal.automaticBuilds.continueAfterManualBuild, { paperId: paperIds[0], affectedCommitAtStart: "c2" });
    expect(await scheduled(), JSON.stringify(paper)).toEqual(isStarted ? ["automaticBuilds:buildNext"] : []);
  }
});

it("does not repeat a failure for every commit when update notifications are off", async () => {
  const { t, paperIds, notice } = await setup([{ currentBuildAttemptId: "build", buildStatus: "error" }], undefined, { updateCooldownMinutes: -1 });
  expect(await notice("failure")).toBe("result");
  passTime(5 * MINUTE);
  expect(await notice("failure")).toBeNull();
  passTime(30 * MINUTE);
  expect(await notice("failure")).toBe("result");
  await t.run(ctx => ctx.db.patch(paperIds[0], { buildStatus: "idle", needsSync: false }));
  expect(await notice("success")).toBeNull();
});

it("reports automatic results at most once per interval, but every change of result", async () => {
  const { t, paperIds, notice } = await setup([{ needsSync: false, currentBuildAttemptId: "build" }]);
  const finish = (buildStatus: "idle" | "error") => t.run(ctx => ctx.db.patch(paperIds[0], { buildStatus }));
  await finish("idle");
  expect(await notice("success")).toBe("result");
  expect(await notice("success")).toBeNull();
  await finish("error");
  expect(await notice("failure")).toBe("result");
  await finish("idle");
  expect(await notice("success")).toBe("result");
  passTime(31 * MINUTE);
  expect(await notice("success")).toBe("result");
});

it("does not report a result that is obsolete when it is sent, and reports the next one", async () => {
  const { t, paperIds, notice } = await setup([{ needsSync: false, buildStatus: "idle", currentBuildAttemptId: "build" }]);
  const flag = (needsSync: boolean) => t.run(ctx => ctx.db.patch(paperIds[0], { needsSync }));
  expect(await notice("success", "older")).toBeNull();
  await flag(true);
  expect(await notice("success")).toBeNull();
  await flag(false);
  expect(await notice("success")).toBe("result");
});

it("announces a change once when failures are not wanted", async () => {
  const { t, paperIds, claim, notice, scheduled } = await setup([outdated], undefined, { buildFailure: false });
  const first = await claim();
  await t.mutation(internal.automaticBuilds.postpone, { paperId: paperIds[0], attemptId: first!.attemptId });
  expect(await scheduled()).toEqual(["notifications:notifyPaperUpdated"]);
  passTime(60 * MINUTE);
  const fail = async (attemptId: string) => {
    await t.mutation(internal.sync.updatePaperBuildError, { id: paperIds[0], error: "Compilation failed", attemptId, automatic: true });
    return notice("failure", attemptId);
  };
  expect(await fail((await claim())!.attemptId)).toBeNull();
  await t.run(ctx => ctx.db.patch(paperIds[0], { lastAffectedCommitHash: "c3" }));
  expect(await fail((await claim())!.attemptId)).toBe("changes");
});

it("does not call a PDF ready when a newer commit arrived during the build", async () => {
  const { t, paperIds, paper, store, claim, notice } = await setup([outdated]);
  const attempt = await claim();
  await t.run(ctx => ctx.db.patch(paperIds[0], { lastAffectedCommitHash: "c3" }));
  await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperIds[0], pdfFileId: await store(), cachedCommitHash: "c2", fileSize: 8, attemptId: attempt!.attemptId,
    affectedCommitAtStart: "c2", builtFromCommitHash: "c2", automatic: true,
  });
  expect((await paper()).needsSync).toBe(true);
  expect(await notice("success", attempt!.attemptId)).toBeNull();
  expect(await claim()).toMatchObject({ paperId: paperIds[0], isLastAttempt: false });
});

it("ends quietly when the paper was deleted during its build", async () => {
  const { t, paperIds, claim, store } = await setup([outdated]);
  const { attemptId } = (await claim())!;
  await t.run(ctx => ctx.db.delete(paperIds[0]));
  expect(await t.mutation(internal.sync.updatePaperPdfWithBuildLock, {
    id: paperIds[0], pdfFileId: await store(), cachedCommitHash: "c2", fileSize: 8, attemptId, automatic: true,
  })).toEqual({ success: false, reason: "deleted" });
  await t.mutation(internal.sync.updatePaperBuildError, { id: paperIds[0], error: "Compilation failed", attemptId });
  await t.mutation(internal.sync.releaseBuildLock, { id: paperIds[0], status: "idle", attemptId });
  await t.mutation(internal.automaticBuilds.endUnfinished, { paperId: paperIds[0], attemptId });
  expect(await claim()).toBeNull();
});

it("retries only failures that may go away", () => {
  for (const message of ["Server is busy; queue wait limit reached", "fetch failed", "LaTeX compilation failed with HTTP 502",
    "LaTeX service returned an HTML error page (HTTP 503)."]) {
    expect(isTemporaryBuildFailure(new Error(`Uncaught Error: ${message}`)), message).toBe(true);
  }
  for (const message of ["Compilation failed\n\nLog:\nServer is busy", "Compilation exceeded its time limit", "GitLab token expired",
    "Repository not found or access denied. Make sure the repository exists.", "Overleaf credentials not configured."]) {
    expect(isTemporaryBuildFailure(new Error(message)), message).toBe(false);
  }
  expect(isTemporaryBuildFailure(new FileNotFoundError("main.tex", "github"))).toBe(false);
});

it("summarizes commit messages", () => {
  expect(commitSummary("  Fix proof of Lemma 3 \r\n\r\nLong text")).toBe("Fix proof of Lemma 3");
  expect(Array.from(commitSummary("🙂".repeat(300))!)).toHaveLength(201);
  for (const empty of [undefined, "", " \n", "Overleaf commit", "Update on Overleaf."]) expect(commitSummary(empty)).toBeUndefined();
});

it("hashes a file like Git does", async () => {
  // printf 'hello\n' | git hash-object --stdin
  expect(await gitBlobHash(new TextEncoder().encode("hello\n").buffer)).toBe("ce013625030ba8dba906f756967f9e9ca394464a");
});
