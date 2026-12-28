// @vitest-environment edge-runtime
import { expect, it } from "vitest";
import { convexTest } from "convex-test";
import schema from "../schema";
import { api } from "../_generated/api";

const modules = import.meta.glob("../**/!(*.*.*)*.*s");

async function setup() {
  const t = convexTest(schema, modules);
  const ids = await t.run(async ctx => {
    const userId = await ctx.db.insert("users", { name: "Reader" });
    const otherId = await ctx.db.insert("users", { name: "Other" });
    const pdfFileId = await ctx.storage.store(new Blob(["%PDF"]));
    const paperId = await ctx.db.insert("papers", { userId, title: "Paper", isPublic: false, updatedAt: 1 });
    const versionId = await ctx.db.insert("paperVersions", { paperId, commitHash: "abc", versionCreatedAt: 1, pdfFileId });
    return { userId, otherId, paperId, versionId };
  });
  const as = (userId: string) => t.withIdentity({ subject: `${userId}|session` });
  return { ...ids, owner: as(ids.userId), other: as(ids.otherId) };
}

it("sets the requested public state and still flips it for older clients", async () => {
  const { owner, other, paperId } = await setup();
  const first = await owner.mutation(api.papers.togglePublic, { id: paperId, isPublic: true });
  expect(first.isPublic).toBe(true);
  expect(first.shareSlug).toBeTruthy();
  // Repeating a request, for example from a device with an outdated view, changes nothing.
  expect(await owner.mutation(api.papers.togglePublic, { id: paperId, isPublic: true })).toEqual(first);
  expect((await owner.mutation(api.papers.togglePublic, { id: paperId, isPublic: false })).isPublic).toBe(false);
  expect((await owner.mutation(api.papers.togglePublic, { id: paperId, isPublic: false })).isPublic).toBe(false);
  expect((await owner.mutation(api.papers.togglePublic, { id: paperId })).isPublic).toBe(true);
  await expect(other.mutation(api.papers.togglePublic, { id: paperId, isPublic: false })).rejects.toThrow("Unauthorized");
});

it("sets the requested pin state and still flips it for older clients", async () => {
  const { owner, other, versionId } = await setup();
  expect(await owner.mutation(api.papers.toggleVersionPinned, { versionId, pinned: true })).toEqual({ pinned: true });
  expect(await owner.mutation(api.papers.toggleVersionPinned, { versionId, pinned: true })).toEqual({ pinned: true });
  expect(await owner.mutation(api.papers.toggleVersionPinned, { versionId })).toEqual({ pinned: false });
  await expect(other.mutation(api.papers.toggleVersionPinned, { versionId, pinned: true })).rejects.toThrow("Unauthorized");
});
