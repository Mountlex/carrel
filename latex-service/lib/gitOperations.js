/**
 * Git operations helpers for repository cloning.
 */

const fs = require("fs/promises");
const { spawnAsync } = require("./subprocess");

function redactCredentials(text) {
  return text.replace(/(https?:\/\/)(?:[^@\s/]+@)/g, "$1[redacted]@");
}

function formatGitError(result, fallback, timeout) {
  const details = redactCredentials((result.stderr || result.stdout || "").trim());

  if (result.timedOut) {
    return details
      ? `${fallback} timed out after ${Math.round(timeout / 1000)}s: ${details}`
      : `${fallback} timed out after ${Math.round(timeout / 1000)}s`;
  }

  if (details.includes("terminal prompts disabled")) {
    return `${fallback}: authentication failed. Check that the GitLab token has read_repository access. ${details}`;
  }

  return details || fallback;
}

/**
 * Clone a git repository to a work directory.
 *
 * @param {Object} options - Clone options
 * @param {string} options.authenticatedUrl - Git URL with credentials embedded
 * @param {string} options.workDir - Target directory for clone
 * @param {string} [options.branch] - Branch to clone (optional)
 * @param {number} [options.timeout=60000] - Clone timeout in milliseconds
 * @param {Object} [options.logger] - Logger instance
 * @returns {Promise<{success: boolean, error?: string}>}
 */
async function cloneRepository({ authenticatedUrl, workDir, branch, commitHash, timeout = 60000, logger }) {
  await fs.mkdir(workDir, { recursive: true });

  const cloneArgs = ["clone", "--depth", "1", "--no-tags"];
  if (branch) {
    cloneArgs.push("--branch", branch);
  }
  cloneArgs.push(authenticatedUrl, workDir);

  const result = await spawnAsync("git", cloneArgs, {
    timeout,
    logger,
  });

  if (!result.success) {
    return {
      success: false,
      error: formatGitError(result, "Failed to clone repository", timeout),
    };
  }

  if (commitHash) {
    const head = await spawnAsync("git", ["-C", workDir, "rev-parse", "HEAD"], { timeout, logger });
    if (!head.success) return { success: false, error: "Could not verify repository commit" };
    if (head.stdout.trim().toLowerCase() !== commitHash.toLowerCase()) {
      // The branch can advance between the update check and clone. Fetch only
      // the requested revision, never label a newer PDF with an older commit.
      const fetch = await spawnAsync("git", ["-C", workDir, "fetch", "--depth", "1", "origin", commitHash], { timeout, logger });
      if (!fetch.success) return { success: false, error: formatGitError(fetch, "Failed to fetch requested commit", timeout) };
      const checkout = await spawnAsync("git", ["-C", workDir, "checkout", "--detach", commitHash], { timeout, logger });
      if (!checkout.success) return { success: false, error: formatGitError(checkout, "Failed to check out requested commit", timeout) };
    }
  }

  return { success: true };
}

/**
 * Binary file extensions that should be skipped when reading repository content.
 */
const BINARY_EXTENSIONS = new Set([
  ".pdf", ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tiff", ".ico",
  ".zip", ".tar", ".gz", ".7z", ".rar",
  ".exe", ".dll", ".so", ".dylib",
  ".mp3", ".mp4", ".avi", ".mov", ".wav",
  ".ttf", ".otf", ".woff", ".woff2", ".eot",
]);

/**
 * Check if a file path has a binary extension.
 *
 * @param {string} filePath - File path to check
 * @returns {boolean} True if the file is likely binary
 */
function isBinaryFile(filePath) {
  const ext = filePath.slice(filePath.lastIndexOf(".")).toLowerCase();
  return BINARY_EXTENSIONS.has(ext);
}

module.exports = {
  cloneRepository,
  formatGitError,
  redactCredentials,
  BINARY_EXTENSIONS,
  isBinaryFile,
};
