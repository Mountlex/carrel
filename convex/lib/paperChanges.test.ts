import { describe, expect, it } from "vitest";
import type { Id } from "../_generated/dataModel";
import { classifyInputChange, decidePaperRefresh } from "./paperChanges";

const compiled = { pdfSourceType: "compile" as const, filePath: "paper-a/main.tex" };
const committed = { pdfSourceType: "committed" as const, filePath: "paper.pdf" };
const built = {
  pdfFileId: "pdf" as Id<"_storage">,
  cachedCommitHash: "old",
  builtFromCommitHash: "old",
  needsSync: false,
  cachedDependencyPaths: ["paper-a/main.tex", "paper-a/intro.tex", "refs.bib"],
  cachedDependenciesComplete: true,
};
const changed = (...paths: string[]) => new Set(paths);

describe("classifyInputChange", () => {
  it("compares a complete input list with the changed files", () => {
    expect(classifyInputChange(built, compiled, changed("paper-b/main.tex"))).toBe("unchanged");
    expect(classifyInputChange(built, compiled, changed("refs.bib", "README.md"))).toBe("changed");
  });

  it.each([
    ["an unvouched list", { cachedDependenciesComplete: undefined }],
    ["an empty list", { cachedDependencyPaths: [] }],
    ["no list", { cachedDependencyPaths: undefined }],
  ])("cannot rule out a change with %s", (_, overrides) => {
    expect(classifyInputChange({ ...built, ...overrides }, compiled, changed("paper-b/main.tex"))).toBe("unknown");
  });

  it("treats a missing or empty diff as unknown", () => {
    expect(classifyInputChange(built, compiled, null)).toBe("unknown");
    expect(classifyInputChange(built, compiled, changed())).toBe("unknown");
    expect(classifyInputChange(built, undefined, changed("paper-b/main.tex"))).toBe("unknown");
  });

  it("checks only the file itself for committed PDFs", () => {
    const paper = { ...built, cachedDependenciesComplete: undefined };
    expect(classifyInputChange(paper, committed, changed("paper.pdf"))).toBe("changed");
    expect(classifyInputChange(paper, committed, changed("main.tex"))).toBe("unchanged");
  });
});

describe("decidePaperRefresh", () => {
  it("leaves a paper alone when a commit only touches another paper", () => {
    expect(decidePaperRefresh(built, compiled, changed("paper-b/main.tex"), "new")).toBe("advance");
  });

  it("flags a paper whose inputs changed or may have changed", () => {
    expect(decidePaperRefresh(built, compiled, changed("paper-a/intro.tex"), "new")).toBe("markOutdated");
    expect(decidePaperRefresh(built, compiled, null, "new")).toBe("markOutdated");
  });

  it("keeps an earlier outdated flag through unrelated commits", () => {
    const outdated = { ...built, needsSync: true };
    expect(decidePaperRefresh(outdated, compiled, changed("paper-b/main.tex"), "new")).toBe("keep");
    expect(decidePaperRefresh(outdated, committed, changed("main.tex"), "new")).toBe("keep");
  });

  it("only records the change when the PDF was already built from the new commit", () => {
    const current = { ...built, builtFromCommitHash: "new" };
    expect(decidePaperRefresh(current, compiled, changed("paper-a/intro.tex"), "new")).toBe("recordChange");
    expect(decidePaperRefresh(current, compiled, changed("paper-b/main.tex"), "new")).toBe("advance");
    // An explicit rebuild request (e.g. after the v0.8.0 migration) stays.
    expect(decidePaperRefresh({ ...current, needsSync: true }, compiled, null, "new")).toBe("markOutdated");
  });

  it("compares blob hashes before flagging a committed PDF", () => {
    const paper = { ...built, cachedPdfBlobHash: "blob" };
    expect(decidePaperRefresh(paper, committed, changed("paper.pdf"), "new")).toBe("checkPdfBlob");
    expect(decidePaperRefresh(paper, committed, null, "new")).toBe("checkPdfBlob");
    expect(decidePaperRefresh({ ...paper, cachedPdfBlobHash: undefined }, committed, null, "new")).toBe("markOutdated");
  });

  it("flags a paper that was never built", () => {
    expect(decidePaperRefresh({ ...built, pdfFileId: undefined }, compiled, changed("x"), "new")).toBe("markOutdated");
    expect(decidePaperRefresh({ ...built, cachedCommitHash: undefined }, compiled, changed("x"), "new")).toBe("markOutdated");
  });
});
