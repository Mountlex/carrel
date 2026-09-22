import { v } from "convex/values";
import { internalMutation } from "./_generated/server";

// Run each table to completion before dropping the legacy schema fields.
// Bounded and restartable so large deployments do not exceed mutation limits.
export const removeCompilationCacheSettings = internalMutation({
  args: {
    table: v.union(v.literal("users"), v.literal("repositories"), v.literal("papers")),
    cursor: v.optional(v.string()),
  },
  handler: async (ctx, { table, cursor }) => {
    const options = { numItems: 100, cursor: cursor ?? null };
    if (table === "users") {
      const page = await ctx.db.query("users").paginate(options);
      for (const user of page.page) {
        await ctx.db.patch(user._id, { latexCacheMode: undefined, latexCacheAllowed: undefined });
      }
      return { cursor: page.continueCursor, done: page.isDone };
    }
    if (table === "repositories") {
      const page = await ctx.db.query("repositories").paginate(options);
      for (const repo of page.page) {
        await ctx.db.patch(repo._id, { latexCacheMode: undefined });
      }
      return { cursor: page.continueCursor, done: page.isDone };
    }
    const page = await ctx.db.query("papers").paginate(options);
    for (const paper of page.page) {
      const trackedFile = paper.trackedFileId ? await ctx.db.get(paper.trackedFileId) : null;
      if (trackedFile?.pdfSourceType === "compile") {
        // The old dependency-based skip may have advanced the recorded commit
        // without compiling. Require one clean rebuild, retaining the last PDF.
        await ctx.db.patch(paper._id, { needsSync: true });
      }
    }
    return { cursor: page.continueCursor, done: page.isDone };
  },
});
