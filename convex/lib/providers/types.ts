/**
 * Shared types for Git provider abstraction layer.
 */

import { ConvexError } from "convex/values";

type FileNotFoundData = { code: "FILE_NOT_FOUND"; filePath: string; provider: string };

/**
 * Error thrown when a file is not found in the repository.
 * This indicates the file was deleted or renamed. Only the data of a ConvexError
 * reaches the caller of another action; its class and other fields are lost.
 */
export class FileNotFoundError extends ConvexError<FileNotFoundData> {
  constructor(filePath: string, provider: string) {
    super({ code: "FILE_NOT_FOUND", filePath, provider });
    this.message = `File not found in repository: ${filePath}`;
  }
}

/**
 * Error thrown when a GitLab API request fails.
 */
export class GitLabApiError extends Error {
  constructor(
    status: number,
    message: string,
    providerName: string,
    instanceName?: string
  ) {
    super(message);
    this.name = "GitLabApiError";
    this.status = status;
    this.providerName = providerName;
    this.instanceName = instanceName;
  }

  readonly status: number;
  readonly providerName: string;
  readonly instanceName?: string;
}

/**
 * Check if an error is a GitLabApiError.
 */
export function isGitLabApiError(error: unknown): error is GitLabApiError {
  return error instanceof Error && error.name === "GitLabApiError";
}

/**
 * Check if an error is a FileNotFoundError, also one thrown by another action.
 */
export function isFileNotFoundError(error: unknown): error is ConvexError<FileNotFoundData> {
  if (!(error instanceof ConvexError)) return false;
  const data: unknown = error.data;
  return typeof data === "object" && data !== null && "code" in data && data.code === "FILE_NOT_FOUND";
}

/**
 * Information about a commit.
 */
export interface CommitInfo {
  sha: string;
  message: string;
  date?: string;
  /** Author name (e.g., "John Doe"). */
  authorName?: string;
  /** Author email (e.g., "john@example.com"). */
  authorEmail?: string;
  /** If true, the SHA matches the known SHA (Overleaf optimization). */
  unchanged?: boolean;
  /** If true, the date is a fallback (current time) because the actual commit date couldn't be fetched. */
  dateIsFallback?: boolean;
}

/**
 * Information about a repository.
 */
export interface RepositoryInfo {
  name: string;
  fullName?: string;
  defaultBranch: string;
  description?: string;
  isPrivate: boolean;
}

/**
 * A file or directory entry in a repository.
 */
export interface FileEntry {
  name: string;
  path: string;
  type: "file" | "dir";
  size?: number;
}

/**
 * File content result with byte array and size.
 */
export interface FileContentResult {
  content: number[];
  size: number;
}

/**
 * Result of storing a file to Convex storage.
 */
export interface StoredFileResult {
  storageId: string;
  size: number;
}

/**
 * Git provider interface that all providers must implement.
 */
export interface GitProvider {
  /** Human-readable provider name (e.g., "github", "gitlab", "gitlab:myinstance"). */
  readonly providerName: string;
  /** Base URL for API requests. */
  readonly baseUrl: string;

  /**
   * Fetch basic information about a repository.
   */
  fetchRepositoryInfo(owner: string, repo: string): Promise<RepositoryInfo>;

  /**
   * Fetch the latest commit on a branch.
   * @param knownSha - Optional SHA to compare against (for Overleaf "unchanged" optimization).
   */
  fetchLatestCommit(
    owner: string,
    repo: string,
    branch: string,
    knownSha?: string
  ): Promise<CommitInfo>;

  /**
   * Fetch raw file content as bytes.
   */
  fetchFileContent(
    owner: string,
    repo: string,
    branch: string,
    filePath: string
  ): Promise<ArrayBuffer>;

  /**
   * List files in a directory.
   * @param path - Optional path within the repository (default: root).
   */
  listFiles(
    owner: string,
    repo: string,
    branch: string,
    path?: string
  ): Promise<FileEntry[]>;

  /**
   * Get list of files changed between two commits.
   * Returns empty array if not supported or on error.
   */
  fetchChangedFiles(
    owner: string,
    repo: string,
    baseCommit: string,
    headCommit: string
  ): Promise<string[]>;

  /**
   * Fetch the git blob hash for a single file.
   */
  fetchFileHash(
    owner: string,
    repo: string,
    branch: string,
    filePath: string
  ): Promise<string | null>;

  /**
   * Fetch git blob hashes for multiple files in batch.
   */
  fetchFileHashBatch(
    owner: string,
    repo: string,
    branch: string,
    filePaths: string[]
  ): Promise<Record<string, string | null>>;
}
