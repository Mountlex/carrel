// @vitest-environment edge-runtime
import { expect, it } from "vitest";
import { convexTest } from "convex-test";
import schema from "../schema";
import { internal } from "../_generated/api";

const modules = import.meta.glob("../**/!(*.*.*)*.*s");

it("removes legacy preferences in pages and invalidates only compiled papers", async () => {
  const t = convexTest(schema, modules);
  const ids = await t.run(async ctx => {
    const users = [];
    for (let i = 0; i < 102; i++) {
      users.push(await ctx.db.insert("users", { name: `Reader ${i}`, latexCacheMode: "aux", latexCacheAllowed: true }));
    }
    const repositoryId = await ctx.db.insert("repositories", {
      userId: users[0], name: "Test", gitUrl: "https://example.com/repo.git", provider: "generic",
      defaultBranch: "main", syncStatus: "idle", latexCacheMode: "aux", backgroundRefreshEnabled: true,
    });
    const compiledFile = await ctx.db.insert("trackedFiles", {
      repositoryId, filePath: "main.tex", fileType: "tex", pdfSourceType: "compile", isActive: true,
    });
    const committedFile = await ctx.db.insert("trackedFiles", {
      repositoryId, filePath: "main.pdf", fileType: "pdf", pdfSourceType: "committed", isActive: true,
    });
    const compiled = await ctx.db.insert("papers", {
      repositoryId, trackedFileId: compiledFile, title: "Compiled", isPublic: false, updatedAt: 1, needsSync: false,
    });
    const committed = await ctx.db.insert("papers", {
      repositoryId, trackedFileId: committedFile, title: "Committed", isPublic: false, updatedAt: 1, needsSync: false,
    });
    return { users, repositoryId, compiled, committed };
  });
  const first = await t.mutation(internal.migrations.removeCompilationCacheSettings, { table: "users" });
  expect(first.done).toBe(false);
  const last = await t.mutation(internal.migrations.removeCompilationCacheSettings, { table: "users", cursor: first.cursor });
  expect(last.done).toBe(true);
  await t.mutation(internal.migrations.removeCompilationCacheSettings, { table: "repositories" });
  await t.mutation(internal.migrations.removeCompilationCacheSettings, { table: "papers" });
  await t.run(async ctx => {
    for (const id of ids.users) {
      const user = await ctx.db.get(id);
      expect(user).not.toHaveProperty("latexCacheMode");
      expect(user).not.toHaveProperty("latexCacheAllowed");
      expect(user?.name).toBeDefined();
    }
    const repo = await ctx.db.get(ids.repositoryId);
    expect(repo).not.toHaveProperty("latexCacheMode");
    expect(repo?.backgroundRefreshEnabled).toBe(true);
    expect((await ctx.db.get(ids.compiled))?.needsSync).toBe(true);
    expect((await ctx.db.get(ids.committed))?.needsSync).toBe(false);
  });
});
