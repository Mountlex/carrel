// @vitest-environment edge-runtime
import { describe, expect, it } from "vitest";
import { convexTest } from "convex-test";
import schema from "../schema";
import { api } from "../_generated/api";

const modules = import.meta.glob("../**/!(*.*.*)*.*s");

async function upload(contentType: string | undefined) {
  const t = convexTest(schema, modules);
  const { userId, pdfStorageId } = await t.run(async ctx => ({
    userId: await ctx.db.insert("users", { name: "Reader" }),
    pdfStorageId: await ctx.storage.store(new Blob(["content"], { type: contentType })),
  }));
  // convex-test does not record the content type that Convex storage keeps
  await t.run(async ctx => {
    const stored = await ctx.db.system.get(pdfStorageId);
    if (stored && stored.contentType !== contentType) await ctx.db.patch(pdfStorageId as never, { contentType } as never);
  });
  const result = t.withIdentity({ subject: `${userId}|web-session` })
    .mutation(api.papers.uploadPdf, { userId, title: "Paper", pdfStorageId });
  return { result, papers: () => t.run(ctx => ctx.db.query("papers").collect()) };
}

describe("uploading a paper", () => {
  it("accepts a stored PDF", async () => {
    const { result, papers } = await upload("application/pdf");
    await result;
    expect(await papers()).toHaveLength(1);
  });

  it.each(["text/html", "image/svg+xml", undefined])("rejects a file stored as %s", async (contentType) => {
    const { result, papers } = await upload(contentType);
    await expect(result).rejects.toThrow("Only PDF files can be uploaded");
    expect(await papers()).toHaveLength(0);
  });
});
