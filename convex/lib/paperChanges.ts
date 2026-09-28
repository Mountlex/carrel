import type { Doc } from "../_generated/dataModel";

type PaperState = Pick<
  Doc<"papers">,
  | "pdfFileId"
  | "cachedCommitHash"
  | "builtFromCommitHash"
  | "needsSync"
  | "cachedPdfBlobHash"
  | "cachedDependencyPaths"
  | "cachedDependenciesComplete"
>;
type TrackedFileState = Pick<Doc<"trackedFiles">, "pdfSourceType" | "filePath">;

export type InputChange = "changed" | "unchanged" | "unknown";

/**
 * Whether the files changed between two commits touch the inputs of a paper's
 * current PDF. `changedFiles` is null when the provider cannot list them
 * (Overleaf, truncated or failed comparisons); an empty diff is also treated
 * as unknown because providers report failures that way.
 */
export function classifyInputChange(
  paper: PaperState,
  trackedFile: TrackedFileState | undefined,
  changedFiles: ReadonlySet<string> | null
): InputChange {
  if (!trackedFile || !changedFiles || changedFiles.size === 0) return "unknown";

  if (trackedFile.pdfSourceType === "committed") {
    return changedFiles.has(trackedFile.filePath) ? "changed" : "unchanged";
  }

  // Only a list the LaTeX service vouched for can rule out a change: a missing
  // .fls or an oversized header leaves just the main file recorded.
  const inputs = paper.cachedDependencyPaths;
  if (paper.cachedDependenciesComplete !== true || !inputs || inputs.length === 0) {
    return "unknown";
  }
  return inputs.some((path) => changedFiles.has(path)) ? "changed" : "unchanged";
}

export type PaperRefreshAction =
  /** Inputs changed or may have: flag for rebuild and notify. */
  | "markOutdated"
  /** Inputs changed, but the current PDF was already built from the new commit. */
  | "recordChange"
  /** Inputs unchanged and the PDF is current: advance the checked commit. */
  | "advance"
  /** Inputs unchanged, but the PDF is still outdated from an earlier commit. */
  | "keep"
  /** A committed PDF may have changed: compare its blob hash before flagging. */
  | "checkPdfBlob";

/**
 * Decides how a repository refresh that found a new commit updates one paper.
 * The diff runs from the repository's previously checked commit, so an
 * unrelated commit must never clear an outdated flag set by an earlier one.
 */
export function decidePaperRefresh(
  paper: PaperState,
  trackedFile: TrackedFileState | undefined,
  changedFiles: ReadonlySet<string> | null,
  headCommit: string
): PaperRefreshAction {
  if (!paper.pdfFileId || !paper.cachedCommitHash) return "markOutdated";

  const change = classifyInputChange(paper, trackedFile, changedFiles);
  if (change === "unchanged") {
    return paper.needsSync === true ? "keep" : "advance";
  }

  // A manual build may already have compiled this revision before the
  // repository refresh noticed it. Do not request the same work again.
  if (paper.builtFromCommitHash === headCommit && paper.needsSync !== true) {
    return "recordChange";
  }

  if (trackedFile?.pdfSourceType === "committed" && paper.cachedPdfBlobHash) {
    return "checkPdfBlob";
  }
  return "markOutdated";
}
