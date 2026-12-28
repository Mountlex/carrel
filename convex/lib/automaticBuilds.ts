import type { Doc } from "../_generated/dataModel";
import { isFileNotFoundError } from "./providers/types";
import { normalizeRepositorySyncError } from "./syncErrors";

export const MAX_AUTOMATIC_ATTEMPTS = 3;
const RETRY_INTERVAL_MS = 10 * 60 * 1000;
// Longer than an action may run, so a live build is never mistaken for a dead one.
export const ATTEMPT_TIMEOUT_MS = 12 * 60 * 1000;

type AutomaticBuildState = Pick<
  Doc<"papers">,
  | "trackedFileId"
  | "needsSync"
  | "lastAffectedCommitHash"
  | "lastBuildError"
  | "buildStatus"
  | "buildLockAcquiredAt"
  | "currentBuildAttemptId"
  | "autoBuild"
>;

/** The commit of the paper's latest change; empty for a paper that was never built. */
export function affectedCommit(paper: Pick<AutomaticBuildState, "lastAffectedCommitHash">): string {
  return paper.lastAffectedCommitHash ?? "";
}

/** The automatic attempts for the paper's latest change; none after a newer commit. */
export function currentAutomaticBuild(paper: AutomaticBuildState) {
  return paper.autoBuild?.commitHash === affectedCommit(paper) ? paper.autoBuild : undefined;
}

/** Outdated, and neither built nor given up on for its latest change. */
export function awaitsAutomaticBuild(paper: AutomaticBuildState): boolean {
  if (!paper.trackedFileId || paper.needsSync !== true) return false;
  const record = currentAutomaticBuild(paper);
  if (!record) return true;
  // A stored error means the build itself failed, so repeating it is pointless.
  return record.attempts < MAX_AUTOMATIC_ATTEMPTS && !paper.lastBuildError;
}

export function isBuilding(paper: AutomaticBuildState, now: number): boolean {
  return paper.buildStatus === "building" && now - (paper.buildLockAcquiredAt ?? 0) < ATTEMPT_TIMEOUT_MS;
}

export function isBuildingAutomatically(paper: AutomaticBuildState, now: number): boolean {
  return isBuilding(paper, now)
    && paper.autoBuild?.attemptId !== undefined
    && paper.autoBuild.attemptId === paper.currentBuildAttemptId;
}

export function canStartAutomaticBuild(paper: AutomaticBuildState, now: number): boolean {
  if (!awaitsAutomaticBuild(paper) || isBuilding(paper, now)) return false;
  const record = currentAutomaticBuild(paper);
  return !record || now - record.attemptedAt >= RETRY_INTERVAL_MS;
}

const FINAL_FAILURES = [
  "Compilation failed",
  "Compilation exceeded its time limit",
  "Job exceeded its total time limit",
  "Compiler produced an invalid PDF",
];

/** Whether building the same commit again may work, e.g. after a busy LaTeX service. */
export function isTemporaryBuildFailure(error: unknown): boolean {
  if (isFileNotFoundError(error)) return false;
  const failure = normalizeRepositorySyncError(error);
  if (failure.isAuthenticationError || failure.isConfigurationError) return false;
  if (failure.message.includes("access denied")) return false;
  return !FINAL_FAILURES.some((reason) => failure.message.startsWith(reason));
}
