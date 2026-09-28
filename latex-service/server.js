const express = require("express");
const compression = require("compression");
const fs = require("fs/promises");
const path = require("path");
const { v4: uuidv4 } = require("uuid");

// Import utilities
const { logger, createRequestLogger } = require("./lib/logger");
const { spawnAsync, runLatexmk, runLatexmkWithProgress, runPdftoppm } = require("./lib/subprocess");
const { cloneRepository, BINARY_EXTENSIONS, formatGitError } = require("./lib/gitOperations");
const { metadataHeaders } = require("./lib/buildMetadata");
const { withCleanup, cleanupAllPendingWorkDirs } = require("./lib/cleanup");
const { rateLimit } = require("./lib/rateLimit");
const { compilationQueue, thumbnailQueue } = require("./lib/queue");
const { checkJob, getJobSignal } = require("./lib/jobContext");
const { runRequestJob, abortActiveJobs, activeJobCount,
  COMPILE_REQUEST_TIMEOUT_MS, THUMBNAIL_REQUEST_TIMEOUT_MS } = require("./lib/requestJob");
const { createShutdownHandler } = require("./lib/shutdown");
const {
  LIMITS,
  safePathAsync,
  validateTarget,
  validateCompiler,
  validateThumbnailOptions,
  validateGitUrl,
  validateFilePath,
} = require("./lib/validation");

const app = express();
const PORT = process.env.PORT || 3001;
const WORK_DIR = process.env.WORK_DIR || "/tmp";
const JOBS_ROOT = path.join(WORK_DIR, "jobs");
// Cache for git refs to speed up repeated "Check All" requests
const { LRUCache } = require("lru-cache");
const REFS_CACHE_TTL = 10000; // 10 seconds (matches MIN_SYNC_INTERVAL)
const refsCache = new LRUCache({ max: 200, ttl: REFS_CACHE_TTL });

// Graceful shutdown state
let shuttingDown = false;
async function pathExists(p) {
  try {
    await fs.access(p);
    return true;
  } catch {
    return false;
  }
}

// Existing connections may submit another request while the server drains.
function rejectDuringShutdown(req, res, next) {
  if (shuttingDown && req.path !== "/health") {
    return res.status(503).json({ error: "Server is shutting down" });
  }
  next();
}

app.use(rejectDuringShutdown);

// CORS configuration
const ALLOWED_ORIGINS = process.env.ALLOWED_ORIGINS
  ? process.env.ALLOWED_ORIGINS.split(",")
  : ["*"];

app.use((req, res, next) => {
  const origin = req.headers.origin;
  if (ALLOWED_ORIGINS.includes("*") || ALLOWED_ORIGINS.includes(origin)) {
    res.header("Access-Control-Allow-Origin", origin || "*");
  }
  res.header("Access-Control-Allow-Methods", "POST, GET, OPTIONS");
  res.header("Access-Control-Allow-Headers", "Content-Type, X-API-Key");
  if (req.method === "OPTIONS") {
    return res.sendStatus(200);
  }
  next();
});

// Request ID tracking and logging
app.use((req, res, next) => {
  const requestId = req.headers["x-request-id"] || uuidv4();
  req.requestId = requestId;
  req.log = createRequestLogger(requestId, req.path);
  res.setHeader("X-Request-Id", requestId);
  next();
});

// Response compression (skip for binary responses like PDFs and images)
app.use(compression({
  filter: (req, res) => {
    const contentType = res.getHeader("Content-Type");
    if (contentType && (
      contentType.includes("application/pdf") ||
      contentType.includes("image/")
    )) {
      return false;
    }
    return compression.filter(req, res);
  }
}));

// API Key authentication
const API_KEY = process.env.LATEX_SERVICE_API_KEY;

function apiKeyAuth(req, res, next) {
  if (req.path === "/health") {
    return next();
  }

  if (API_KEY) {
    // Prefer header, but allow query param with deprecation warning
    let providedKey = req.headers["x-api-key"];
    if (!providedKey && req.query.api_key) {
      req.log.warn("API key in query params is deprecated, use X-API-Key header instead");
      providedKey = req.query.api_key;
    }
    if (!providedKey || providedKey !== API_KEY) {
      return res.status(401).json({ error: "Unauthorized: Invalid or missing API key" });
    }
    req.apiKey = providedKey;
  }

  next();
}

app.use(apiKeyAuth);

// Parse JSON bodies
app.use(express.json({ limit: "50mb" }));

// Helper to check if a command is available
async function checkCommand(command, args = ["--version"]) {
  try {
    const result = await spawnAsync(command, args, { timeout: 5000 });
    return { ok: result.success, version: result.stdout.trim().split("\n")[0] };
  } catch {
    return { ok: false, version: null };
  }
}

// Health check with dependency verification
app.get("/health", async (req, res) => {
  if (shuttingDown) return res.status(503).json({ status: "stopping" });
  const checks = {
    latexmk: await checkCommand("latexmk", ["--version"]),
    git: await checkCommand("git", ["--version"]),
    pdftoppm: await checkCommand("pdftoppm", ["-v"]),
  };

  const healthy = Object.values(checks).every(c => c.ok);
  res.status(healthy ? 200 : 503).json({
    status: healthy ? "ok" : "degraded",
    checks,
    queue: compilationQueue.stats(),
    thumbnailQueue: thumbnailQueue.stats(),
  });
});

// Helper to build authenticated git URL
function buildAuthenticatedUrl(gitUrl, auth) {
  if (!auth || !auth.username || !auth.password) {
    return gitUrl;
  }
  const url = new URL(gitUrl);
  url.username = auth.username;
  url.password = auth.password;
  return url.toString();
}

// Compile from git - clone repo and compile directly
app.post("/compile-from-git", rateLimit, async (req, res) => {
    await runRequestJob(req, res, compilationQueue, async () => {
      const jobId = uuidv4();
      const jobDir = path.join(JOBS_ROOT, jobId);

      await withCleanup(jobDir, async () => {
        const {
          gitUrl,
          branch,
          target,
          auth,
          compiler = "pdflatex",
          progressCallback,
          commitHash,
        } = req.body;
        const workDir = path.join(jobDir, "repo");

        // Progress is best-effort, but must never hold a job open indefinitely.
        const sendProgress = async (message) => {
          checkJob();
          if (progressCallback && progressCallback.url && progressCallback.paperId) {
            try {
              const resp = await fetch(progressCallback.url, {
                signal: AbortSignal.any([getJobSignal(), AbortSignal.timeout(5000)]),
                method: "POST",
                headers: {
                  "Content-Type": "application/json",
                  "X-Compile-Secret": progressCallback.secret || "",
                },
                body: JSON.stringify({
                  paperId: progressCallback.paperId,
                  progress: message,
                }),
              });
              if (!resp.ok) {
                req.log.warn(`Progress callback failed: ${resp.status} ${resp.statusText}`);
              }
              await resp.body?.cancel();
            } catch (err) {
              checkJob();
              req.log.warn({ err }, "Failed to send progress callback");
            }
          }
        };

        const gitUrlValidation = validateGitUrl(gitUrl);
        if (!gitUrlValidation.valid) {
          return res.status(400).json({ error: gitUrlValidation.error });
        }

        const targetValidation = validateTarget(target);
        if (!targetValidation.valid) {
          return res.status(400).json({ error: targetValidation.error });
        }

        const compilerValidation = validateCompiler(compiler);
        if (!compilerValidation.valid) {
          return res.status(400).json({ error: compilerValidation.error });
        }

        if (commitHash !== undefined && !/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/i.test(commitHash)) {
          return res.status(400).json({ error: "Invalid commit hash" });
        }

        await sendProgress("Cloning repository...");
        const cloneResult = await cloneRepository({
          authenticatedUrl: buildAuthenticatedUrl(gitUrl, auth),
          workDir, branch, commitHash, timeout: 180000, logger: req.log,
        });
        if (!cloneResult.success) {
          return res.status(400).json({ error: cloneResult.error });
        }

        // Run latexmk with -recorder to track dependencies
        const targetPath = await safePathAsync(workDir, target);
        if (!targetPath) {
          return res.status(400).json({ error: "Invalid target path" });
        }
        const targetDir = path.dirname(targetPath);
        const targetName = path.basename(targetPath, ".tex");

        // Check if target file exists
        try {
          await fs.access(targetPath);
        } catch {
          return res.status(404).json({ error: `Target file not found: ${target}` });
        }

        const compilerFlag = compiler === "xelatex" ? "-xelatex"
                           : compiler === "lualatex" ? "-lualatex"
                           : "-pdf";
        // Each request gets empty output directories, including when the repo
        // contains committed PDFs or auxiliary files from a local build.
        const outputDir = path.join(jobDir, "out");
        const auxDir = outputDir;
        await fs.mkdir(outputDir, { recursive: true });

        await sendProgress("Starting compilation...");
        req.log.info(`Compiling ${target} with ${compiler}...`);

        // Use progress-enabled latexmk if callback is configured
        const latexOptions = {
          cwd: targetDir,
          timeout: 300000,
          recorder: true,
          logger: req.log,
          outdir: outputDir,
        };
        const runCompile = async () => {
          checkJob();
          const compileStartedAt = Date.now();
          const result = progressCallback
            ? await runLatexmkWithProgress(compilerFlag, targetPath, {
                ...latexOptions,
                onProgress: sendProgress,
              })
            : await runLatexmk(compilerFlag, targetPath, latexOptions);
          req.log.info({ compileMs: Date.now() - compileStartedAt,
            timedOut: result.timedOut, success: result.success }, "Compiler finished");
          checkJob();
          if (!result.success) return { success: false, log: result.log, timedOut: result.timedOut };

          const pdfPath = path.join(outputDir, `${targetName}.pdf`);
          try {
            await fs.access(pdfPath);
            return { success: true, pdfPath, log: result.log, timedOut: result.timedOut };
          } catch {
            const logPath = path.join(outputDir, `${targetName}.log`);
            let logContent = result.log;
            try {
              logContent = await fs.readFile(logPath, "utf-8");
            } catch {
              // No log file
            }
            return { success: false, pdfPath, log: logContent, timedOut: result.timedOut };
          }
        };

        const compileResult = await runCompile();

        if (!compileResult.success) {
          return res.status(400).json({
            error: compileResult.timedOut
              ? "Compilation exceeded its time limit"
              : "Compilation failed",
            log: compileResult.log,
            timedOut: compileResult.timedOut,
          });
        }

        // Compilation succeeded
        await sendProgress("Finalizing...");

        // Parse .fls file for dependencies
        const deps = new Set([target]);
        const flsCandidates = Array.from(new Set([
          path.join(outputDir, `${targetName}.fls`),
          path.join(auxDir, `${targetName}.fls`),
          path.join(targetDir, `${targetName}.fls`),
        ]));
        let flsPath = null;
        let flsParsed = false;
        for (const candidate of flsCandidates) {
          if (await pathExists(candidate)) {
            flsPath = candidate;
            break;
          }
        }
        try {
          if (!flsPath) {
            throw new Error("No .fls file found");
          }
          const flsContent = await fs.readFile(flsPath, "utf-8");
          const lines = flsContent.split("\n");

          let flsPwd = workDir;
          for (const line of lines) {
            if (line.startsWith("PWD ")) {
              flsPwd = line.substring(4).trim();
              break;
            }
          }

          for (const line of lines) {
            if (line.startsWith("INPUT ")) {
              const inputPath = line.substring(6).trim();
              let fullPath = null;
              let relativePath = null;

              // Resolve the full path based on how it's specified in .fls
              if (inputPath.startsWith("/")) {
                // Absolute path - use directly if it's within workDir
                if (inputPath.startsWith(workDir + "/")) {
                  fullPath = inputPath;
                  relativePath = path.relative(workDir, inputPath);
                }
                // Skip absolute paths outside workDir (system files)
              } else if (inputPath.startsWith("./")) {
                // Relative to flsPwd (compilation directory)
                fullPath = path.join(flsPwd, inputPath.substring(2));
                relativePath = path.relative(workDir, fullPath);
              } else {
                // Plain relative path - relative to flsPwd
                fullPath = path.join(flsPwd, inputPath);
                relativePath = path.relative(workDir, fullPath);
              }

              if (relativePath && !relativePath.startsWith("..") && !relativePath.match(/\.(aux|log|fls|fdb_latexmk|out|toc|lof|lot|bbl|blg|bcf|run\.xml)$/)) {
                // Check if file exists in repo (not a system file)
                try {
                  await fs.access(fullPath);
                  deps.add(relativePath);
                } catch {
                  // File doesn't exist in repo, skip
                }
              }
            }
          }
          flsParsed = true;
        } catch {
          // .fls file might not exist
          req.log.warn("No .fls file found; dependency list may be incomplete");
        }

        // Check for .bib files used
        const auxPath = path.join(auxDir, `${targetName}.aux`);
        try {
          const auxContent = await fs.readFile(auxPath, "utf-8");
          const bibdataMatches = auxContent.matchAll(/\\bibdata\{([^}]+)\}/g);
          for (const match of bibdataMatches) {
            const bibFiles = match[1].split(",").map(f => f.trim());
            for (const bibFile of bibFiles) {
              const bibWithExt = bibFile.endsWith(".bib") ? bibFile : `${bibFile}.bib`;
              const fullPath = path.join(workDir, bibWithExt);
              try {
                await fs.access(fullPath);
                deps.add(bibWithExt);
              } catch {
                // Try in target directory
                const altPath = path.join(targetDir, bibWithExt);
                try {
                  await fs.access(altPath);
                  const relPath = path.relative(workDir, altPath);
                  deps.add(relPath);
                } catch {
                  // File not found
                }
              }
            }
          }
        } catch {
          // No aux file
        }

        // Also check .bcf file for biblatex
        const bcfPaths = [
          path.join(auxDir, `${targetName}.bcf`),
          path.join(outputDir, `${targetName}.bcf`),
        ];
        try {
          let bcfContent = null;
          for (const bcfPath of bcfPaths) {
            try {
              bcfContent = await fs.readFile(bcfPath, "utf-8");
              break;
            } catch {
              // Try next path
            }
          }
          if (!bcfContent) {
            throw new Error("No bcf file");
          }
          const datasourcePattern = /<bcf:datasource[^>]*>([^<]+)<\/bcf:datasource>/g;
          let dsMatch;
          while ((dsMatch = datasourcePattern.exec(bcfContent)) !== null) {
            if (dsMatch[1]) {
              const bibFile = dsMatch[1];
              const bibWithExt = bibFile.endsWith(".bib") ? bibFile : `${bibFile}.bib`;
              const fullPath = path.join(workDir, bibWithExt);
              try {
                await fs.access(fullPath);
                deps.add(bibWithExt);
              } catch {
                // Try in target directory
                const altPath = path.join(targetDir, bibWithExt);
                try {
                  await fs.access(altPath);
                  const relPath = path.relative(workDir, altPath);
                  deps.add(relPath);
                } catch {
                  // File not found
                }
              }
            }
          }
        } catch {
          // No bcf file
        }

        // Read hashes from the exact checkout already used for compilation.
        // This is diagnostic metadata, never an input to future builds.
        const tree = await spawnAsync("git", ["-C", workDir, "ls-tree", "-rz", "HEAD"], {
          timeout: 20000, logger: req.log,
        });
        const dependencyHashes = [];
        if (tree.success) {
          for (const entry of tree.stdout.split("\0")) {
            const match = entry.match(/^\d+ blob ([a-f0-9]+)\t([\s\S]+)$/);
            if (match && deps.has(match[2])) dependencyHashes.push({ path: match[2], hash: match[1] });
          }
        }

        // Read and return PDF with dependencies in header
        const pdfBuffer = await fs.readFile(compileResult.pdfPath);
        if (pdfBuffer.subarray(0, 5).toString() !== "%PDF-") {
          return res.status(400).json({ error: "Compiler produced an invalid PDF", log: compileResult.log });
        }
        req.log.info(`Compilation successful, PDF size: ${pdfBuffer.length} bytes`);
        checkJob();
        res.setHeader("Content-Type", "application/pdf");
        res.setHeader("Content-Length", pdfBuffer.length);
        const headers = metadataHeaders(Array.from(deps), dependencyHashes, { complete: flsParsed });
        for (const [name, value] of Object.entries(headers)) res.setHeader(name, value);
        if (!headers["X-Dependency-Hashes"]) req.log.warn("Build metadata omitted to fit HTTP header limits");
        res.send(pdfBuffer);
      }, req.log);
    }, { timeoutMs: COMPILE_REQUEST_TIMEOUT_MS, maxWaitMs: 60000 });
});

// Git refs endpoint
app.post("/git/refs", rateLimit, async (req, res) => {
  const { gitUrl, branch, auth, knownSha } = req.body;

  const gitUrlValidation = validateGitUrl(gitUrl);
  if (!gitUrlValidation.valid) {
    return res.status(400).json({ error: gitUrlValidation.error });
  }

  // Check cache first (LRU cache handles TTL automatically)
  const cacheKey = `${gitUrl}:${branch || "default"}`;
  const cached = refsCache.get(cacheKey);
  if (cached) {
    if (knownSha && cached.sha === knownSha) {
      return res.json({ sha: cached.sha, defaultBranch: cached.defaultBranch, unchanged: true });
    }
    return res.json({
      sha: cached.sha,
      defaultBranch: cached.defaultBranch,
      ...cached.details,
    });
  }

  const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

  // Resolve default branch and HEAD SHA via symref (more accurate than main/master heuristics)
  let headSha = null;
  let defaultBranch = null;

  const symrefResult = await spawnAsync(
    "git",
    ["ls-remote", "--symref", authenticatedUrl, "HEAD"],
    { timeout: 30000, logger: req.log }
  );

  if (symrefResult.success && symrefResult.stdout.trim()) {
    const symrefLines = symrefResult.stdout.trim().split("\n");
    for (const line of symrefLines) {
      if (line.startsWith("ref:")) {
        const [refPart, refName] = line.split("\t");
        if (refName === "HEAD") {
          const ref = refPart.replace("ref:", "").trim();
          if (ref.startsWith("refs/heads/")) {
            defaultBranch = ref.replace("refs/heads/", "");
          }
        }
        continue;
      }
      const [sha, ref] = line.split("\t");
      if (ref === "HEAD") {
        headSha = sha;
      }
    }
  }

  let targetBranch = branch || defaultBranch || "master";
  let requestedSha = null;

  const branchResult = await spawnAsync(
    "git",
    ["ls-remote", authenticatedUrl, `refs/heads/${targetBranch}`],
    { timeout: 30000, logger: req.log }
  );

  if (branchResult.success && branchResult.stdout.trim()) {
    const branchLines = branchResult.stdout.trim().split("\n");
    for (const line of branchLines) {
      const [sha, ref] = line.split("\t");
      if (ref === `refs/heads/${targetBranch}`) {
        requestedSha = sha;
        break;
      }
    }
  }

  // Fall back to a full refs scan if symref or branch lookup failed
  if (!requestedSha || !headSha || !defaultBranch) {
    const result = await spawnAsync("git", ["ls-remote", authenticatedUrl], {
      timeout: 30000,
      logger: req.log,
    });

    if (!result.success) {
      return res.status(400).json({
        error: formatGitError(result, "Failed to access repository", 30000),
      });
    }

    const lines = result.stdout.trim().split("\n");
    const refMap = new Map();
    for (const line of lines) {
      const [sha, ref] = line.split("\t");
      refMap.set(ref, sha);
      if (ref === "HEAD" && !headSha) {
        headSha = sha;
      }
      if (!defaultBranch && (ref === "refs/heads/master" || ref === "refs/heads/main")) {
        defaultBranch = ref.replace("refs/heads/", "");
      }
    }
    if (!branch && defaultBranch) {
      targetBranch = defaultBranch;
      requestedSha = refMap.get(`refs/heads/${targetBranch}`) || requestedSha;
    } else if (!requestedSha) {
      requestedSha = refMap.get(`refs/heads/${targetBranch}`) || null;
    }
  }

  let resolvedSha = requestedSha || headSha;
  const resolvedDefaultBranch = defaultBranch || targetBranch;

  // If SHA hasn't changed, skip the expensive commit date fetch
  // The client already has the date from the previous sync
  if (knownSha && resolvedSha === knownSha) {
    return res.json({
      sha: resolvedSha,
      defaultBranch: resolvedDefaultBranch,
      unchanged: true,
    });
  }

  // SHA changed or no knownSha provided - fetch commit details
  const jobId = uuidv4();
  const workDir = `/tmp/git-refs-${jobId}`;

  await withCleanup(workDir, async () => {
    let commitDate = null;
    let commitMessage = "Latest commit";
    let authorName = null;
    let authorEmail = null;

    if (resolvedSha) {
      try {
        await fs.mkdir(workDir, { recursive: true });

        // Initialize bare repo and fetch just the commit we need
        await spawnAsync("git", ["init", "--bare"], { cwd: workDir, logger: req.log });

        const fetchResult = await spawnAsync(
          "git",
          ["fetch", "--depth=1", authenticatedUrl, `refs/heads/${targetBranch}:refs/heads/${targetBranch}`],
          { cwd: workDir, timeout: 30000, logger: req.log }
        );

        if (fetchResult.success) {
          // Get commit hash, date, message, and author from the fetched ref
          // Format: sha, date, author name, author email, subject
          const logResult = await spawnAsync(
            "git",
            ["log", "-1", "--format=%H%n%cI%n%an%n%ae%n%s", `refs/heads/${targetBranch}`],
            { cwd: workDir, logger: req.log }
          );

          if (logResult.success && logResult.stdout.trim()) {
            const lines = logResult.stdout.trim().split("\n");
            const loggedSha = lines[0];
            if (loggedSha) {
              resolvedSha = loggedSha;
            }
            commitDate = lines[1];
            authorName = lines[2] || null;
            authorEmail = lines[3] || null;
            commitMessage = lines.slice(4).join("\n") || "Latest commit";
          }
        }
      } catch (err) {
        req.log.warn({ err }, "Failed to fetch commit date, using current time");
      }
    }

    const dateIsFallback = !commitDate;
    const responseData = {
      sha: resolvedSha,
      defaultBranch: resolvedDefaultBranch,
      message: commitMessage,
      date: commitDate || new Date().toISOString(),
      dateIsFallback,
      authorName,
      authorEmail,
    };

    // Cache the result for future requests
    refsCache.set(cacheKey, {
      sha: resolvedSha,
      defaultBranch: resolvedDefaultBranch,
      details: {
        message: commitMessage,
        date: responseData.date,
        dateIsFallback,
        authorName,
        authorEmail,
      },
    });

    res.json(responseData);
  }, req.log);
});

// Git tree endpoint
app.post("/git/tree", rateLimit, async (req, res) => {
  const jobId = uuidv4();
  const workDir = `/tmp/git-tree-${jobId}`;

  await withCleanup(workDir, async () => {
    const { gitUrl, path: requestedPath, branch, auth } = req.body;

    const gitUrlValidation = validateGitUrl(gitUrl);
    if (!gitUrlValidation.valid) {
      return res.status(400).json({ error: gitUrlValidation.error });
    }

    const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

    // Clone with depth 1
    const cloneResult = await cloneRepository({
      authenticatedUrl,
      workDir,
      branch,
      timeout: 60000,
      logger: req.log,
    });

    if (!cloneResult.success) {
      return res.status(400).json({ error: cloneResult.error });
    }

    // List files with path traversal protection
    let targetDir = workDir;
    if (requestedPath) {
      targetDir = await safePathAsync(workDir, requestedPath);
      if (!targetDir) {
        return res.status(400).json({ error: "Invalid path" });
      }
    }

    const files = [];
    try {
      const entries = await fs.readdir(targetDir, { withFileTypes: true });

      for (const entry of entries) {
        if (entry.name === ".git") continue;

        const filePath = requestedPath ? `${requestedPath}/${entry.name}` : entry.name;
        files.push({
          name: entry.name,
          path: filePath,
          type: entry.isDirectory() ? "dir" : "file",
        });
      }
    } catch {
      return res.status(404).json({ error: `Path not found: ${requestedPath}` });
    }

    res.json({ files });
  }, req.log);
});

// Git file endpoint
app.post("/git/file", rateLimit, async (req, res) => {
  const jobId = uuidv4();
  const workDir = `/tmp/git-file-${jobId}`;

  await withCleanup(workDir, async () => {
    const { gitUrl, filePath, branch, auth } = req.body;

    const gitUrlValidation = validateGitUrl(gitUrl);
    if (!gitUrlValidation.valid) {
      return res.status(400).json({ error: gitUrlValidation.error });
    }

    const filePathValidation = validateFilePath(filePath);
    if (!filePathValidation.valid) {
      return res.status(400).json({ error: filePathValidation.error });
    }

    const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

    const cloneResult = await cloneRepository({
      authenticatedUrl,
      workDir,
      branch,
      timeout: 60000,
      logger: req.log,
    });

    if (!cloneResult.success) {
      return res.status(400).json({ error: cloneResult.error });
    }

    const targetPath = await safePathAsync(workDir, filePath);
    if (!targetPath) {
      return res.status(400).json({ error: "Invalid file path" });
    }

    try {
      const content = await fs.readFile(targetPath);
      const ext = path.extname(filePath).toLowerCase();

      if (BINARY_EXTENSIONS.has(ext)) {
        res.json({
          content: content.toString("base64"),
          encoding: "base64",
        });
      } else {
        res.json({
          content: content.toString("utf-8"),
          encoding: "utf-8",
        });
      }
    } catch {
      return res.status(404).json({ error: `File not found: ${filePath}` });
    }
  }, req.log);
});

// Git archive endpoint
app.post("/git/archive", rateLimit, async (req, res) => {
  const jobId = uuidv4();
  const workDir = `/tmp/git-archive-${jobId}`;

  await withCleanup(workDir, async () => {
    const { gitUrl, branch, auth } = req.body;

    const gitUrlValidation = validateGitUrl(gitUrl);
    if (!gitUrlValidation.valid) {
      return res.status(400).json({ error: gitUrlValidation.error });
    }

    const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

    const cloneResult = await cloneRepository({
      authenticatedUrl,
      workDir,
      branch,
      timeout: 180000,
      logger: req.log,
    });

    if (!cloneResult.success) {
      return res.status(400).json({ error: cloneResult.error });
    }

    // Recursively read all files with depth limit and size/count tracking
    const files = [];
    const MAX_DEPTH = 20; // Prevent stack overflow on deeply nested repos

    // Track totals for repository limits
    let totalSize = 0;
    let fileCount = 0;
    let limitExceeded = null; // Will hold error info if limits exceeded

    async function readDir(dirPath, relativePath = "", depth = 0) {
      if (limitExceeded) return; // Stop if limits already exceeded

      if (depth > MAX_DEPTH) {
        req.log.warn(`Max directory depth (${MAX_DEPTH}) exceeded at ${relativePath}`);
        return;
      }

      const entries = await fs.readdir(dirPath, { withFileTypes: true });

      for (const entry of entries) {
        if (limitExceeded) return; // Stop if limits exceeded
        if (entry.name === ".git") continue;
        if (entry.isSymbolicLink()) {
          req.log.warn(`Skipping symlink: ${relativePath ? `${relativePath}/${entry.name}` : entry.name}`);
          continue;
        }

        const fullPath = path.join(dirPath, entry.name);
        const relPath = relativePath ? `${relativePath}/${entry.name}` : entry.name;

        if (entry.isDirectory()) {
          await readDir(fullPath, relPath, depth + 1);
        } else {
          try {
            const content = await fs.readFile(fullPath);
            const ext = path.extname(entry.name).toLowerCase();

            // Skip very large files
            if (content.length > LIMITS.MAX_RESOURCE_SIZE) {
              req.log.info(`Skipping large file: ${relPath} (${content.length} bytes)`);
              continue;
            }

            // Check repository size limit
            totalSize += content.length;
            if (totalSize > LIMITS.MAX_REPO_SIZE) {
              limitExceeded = {
                error: "Repository content too large",
                totalSize,
                limit: LIMITS.MAX_REPO_SIZE,
              };
              return;
            }

            // Check repository file count limit
            fileCount++;
            if (fileCount > LIMITS.MAX_REPO_FILES) {
              limitExceeded = {
                error: "Too many files in repository",
                fileCount,
                limit: LIMITS.MAX_REPO_FILES,
              };
              return;
            }

            if (BINARY_EXTENSIONS.has(ext)) {
              files.push({
                path: relPath,
                content: content.toString("base64"),
                encoding: "base64",
              });
            } else {
              files.push({
                path: relPath,
                content: content.toString("utf-8"),
              });
            }
          } catch (e) {
            req.log.error({ err: e }, `Error reading file ${relPath}`);
          }
        }
      }
    }

    await readDir(workDir);

    // Return 413 if limits were exceeded
    if (limitExceeded) {
      return res.status(413).json(limitExceeded);
    }

    res.json({ files });
  }, req.log);
});

// Git selective archive endpoint - fetches only files matching extensions or specific paths
app.post("/git/selective-archive", rateLimit, async (req, res) => {
  const jobId = uuidv4();
  const workDir = `/tmp/git-selective-${jobId}`;

  await withCleanup(workDir, async () => {
    const { gitUrl, branch, auth, extensions, paths } = req.body;

    const gitUrlValidation = validateGitUrl(gitUrl);
    if (!gitUrlValidation.valid) {
      return res.status(400).json({ error: gitUrlValidation.error });
    }

    // Must provide either extensions or paths
    if ((!extensions || extensions.length === 0) && (!paths || paths.length === 0)) {
      return res.status(400).json({ error: "Must provide either 'extensions' or 'paths' array" });
    }

    const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

    const cloneResult = await cloneRepository({
      authenticatedUrl,
      workDir,
      branch,
      timeout: 180000,
      logger: req.log,
    });

    if (!cloneResult.success) {
      return res.status(400).json({ error: cloneResult.error });
    }

    const files = [];
    const MAX_DEPTH = 20;

    // Track totals for repository limits
    let totalSize = 0;
    let fileCount = 0;
    let limitExceeded = null; // Will hold error info if limits exceeded

    // Normalize extensions to lowercase with leading dot
    const normalizedExtensions = extensions
      ? new Set(extensions.map(ext => ext.startsWith(".") ? ext.toLowerCase() : `.${ext.toLowerCase()}`))
      : null;

    // Normalize paths for lookup
    const normalizedPaths = paths
      ? new Set(paths.map(p => p.replace(/^\//, ""))) // Remove leading slash if present
      : null;

    async function readDir(dirPath, relativePath = "", depth = 0) {
      if (limitExceeded) return; // Stop if limits already exceeded

      if (depth > MAX_DEPTH) {
        req.log.warn(`Max directory depth (${MAX_DEPTH}) exceeded at ${relativePath}`);
        return;
      }

      const entries = await fs.readdir(dirPath, { withFileTypes: true });

      for (const entry of entries) {
        if (limitExceeded) return; // Stop if limits exceeded
        if (entry.name === ".git") continue;
        if (entry.isSymbolicLink()) {
          req.log.warn(`Skipping symlink: ${relativePath ? `${relativePath}/${entry.name}` : entry.name}`);
          continue;
        }

        const fullPath = path.join(dirPath, entry.name);
        const relPath = relativePath ? `${relativePath}/${entry.name}` : entry.name;

        if (entry.isDirectory()) {
          await readDir(fullPath, relPath, depth + 1);
        } else {
          const ext = path.extname(entry.name).toLowerCase();

          // Check if file matches our filter criteria
          const matchesExtension = normalizedExtensions && normalizedExtensions.has(ext);
          const matchesPath = normalizedPaths && normalizedPaths.has(relPath);

          if (!matchesExtension && !matchesPath) {
            continue; // Skip files that don't match
          }

          try {
            const content = await fs.readFile(fullPath);

            // Skip very large files
            if (content.length > LIMITS.MAX_RESOURCE_SIZE) {
              req.log.info(`Skipping large file: ${relPath} (${content.length} bytes)`);
              continue;
            }

            // Check repository size limit
            totalSize += content.length;
            if (totalSize > LIMITS.MAX_REPO_SIZE) {
              limitExceeded = {
                error: "Repository content too large",
                totalSize,
                limit: LIMITS.MAX_REPO_SIZE,
              };
              return;
            }

            // Check repository file count limit
            fileCount++;
            if (fileCount > LIMITS.MAX_REPO_FILES) {
              limitExceeded = {
                error: "Too many files in repository",
                fileCount,
                limit: LIMITS.MAX_REPO_FILES,
              };
              return;
            }

            if (BINARY_EXTENSIONS.has(ext)) {
              files.push({
                path: relPath,
                content: content.toString("base64"),
                encoding: "base64",
              });
            } else {
              files.push({
                path: relPath,
                content: content.toString("utf-8"),
              });
            }
          } catch (e) {
            req.log.error({ err: e }, `Error reading file ${relPath}`);
          }
        }
      }
    }

    await readDir(workDir);

    // Return 413 if limits were exceeded
    if (limitExceeded) {
      return res.status(413).json(limitExceeded);
    }

    // Report which requested paths were not found (useful for debugging)
    const foundPaths = new Set(files.map(f => f.path));
    const missingPaths = normalizedPaths
      ? Array.from(normalizedPaths).filter(p => !foundPaths.has(p))
      : [];

    res.json({ files, missingPaths });
  }, req.log);
});

// Git file-hash endpoint
app.post("/git/file-hash", rateLimit, async (req, res) => {
  const jobId = uuidv4();
  const workDir = `/tmp/git-hash-${jobId}`;

  await withCleanup(workDir, async () => {
    const { gitUrl, filePath, filePaths, branch, auth } = req.body;

    // Determine if batch request
    const isBatch = Array.isArray(filePaths) && filePaths.length > 0;
    const pathsToProcess = isBatch ? filePaths : (filePath ? [filePath] : []);

    const gitUrlValidation = validateGitUrl(gitUrl);
    if (!gitUrlValidation.valid) {
      return res.status(400).json({ error: gitUrlValidation.error });
    }

    if (pathsToProcess.length === 0) {
      return res.status(400).json({ error: "Missing filePath or filePaths" });
    }

    const authenticatedUrl = buildAuthenticatedUrl(gitUrl, auth);

    const cloneResult = await cloneRepository({
      authenticatedUrl,
      workDir,
      branch,
      timeout: 60000,
      logger: req.log,
    });

    if (!cloneResult.success) {
      return res.status(400).json({ error: cloneResult.error });
    }

    // Process all file paths
    const hashes = {};
    for (const fp of pathsToProcess) {
      const targetPath = await safePathAsync(workDir, fp);
      if (!targetPath) {
        hashes[fp] = null;
        continue;
      }

      try {
        await fs.access(targetPath);
      } catch {
        hashes[fp] = null;
        continue;
      }

      const hashResult = await spawnAsync("git", ["hash-object", fp], {
        cwd: workDir,
        timeout: 10000,
        logger: req.log,
      });

      hashes[fp] = hashResult.success ? hashResult.stdout.trim() : null;
    }

    if (isBatch) {
      res.json({ hashes });
    } else {
      const hash = hashes[filePath];
      if (hash === null) {
        return res.status(404).json({ error: `File not found or invalid: ${filePath}` });
      }
      res.json({ hash });
    }
  }, req.log);
});

// Thumbnail endpoint
app.post("/thumbnail", rateLimit, async (req, res) => {
  await runRequestJob(req, res, thumbnailQueue, async () => {
    const jobId = uuidv4();
    const workDir = `/tmp/thumbnail-${jobId}`;

    await withCleanup(workDir, async () => {
      const { pdfBase64, width = 800, format = "png" } = req.body;

      if (!pdfBase64) {
        return res.status(400).json({ error: "Missing pdfBase64" });
      }

      const optionsValidation = validateThumbnailOptions({ width, format });
      if (!optionsValidation.valid) {
        return res.status(400).json({ error: optionsValidation.error });
      }

      await fs.mkdir(workDir, { recursive: true });

      // Decode and write PDF
      const pdfBuffer = Buffer.from(pdfBase64, "base64");
      const pdfPath = path.join(workDir, "input.pdf");
      await fs.writeFile(pdfPath, pdfBuffer);

      const outputPrefix = path.join(workDir, "thumb");

      const result = await runPdftoppm(pdfPath, outputPrefix, {
        format,
        width,
        timeout: 30000,
        logger: req.log,
      });

      if (!result.success) {
        return res.status(400).json({
          error: `Thumbnail generation failed: ${result.stderr}`,
          timedOut: result.timedOut,
        });
      }

      const ext = format === "png" ? "png" : "jpg";
      const thumbPath = path.join(workDir, `thumb.${ext}`);

      try {
        const thumbBuffer = await fs.readFile(thumbPath);
        const contentType = format === "png" ? "image/png" : "image/jpeg";

        checkJob();
        res.setHeader("Content-Type", contentType);
        res.setHeader("Content-Length", thumbBuffer.length);
        res.send(thumbBuffer);
      } catch {
        checkJob();
        return res.status(500).json({ error: "Failed to read generated thumbnail" });
      }
    }, req.log);
  }, { timeoutMs: THUMBNAIL_REQUEST_TIMEOUT_MS, maxWaitMs: 5000 });
});

// Return JSON for unhandled route errors so callers can surface the useful cause.
app.use((err, req, res, _next) => {
  const requestLogger = req.log || logger;
  requestLogger.error({ err }, "Unhandled request error");

  if (res.headersSent) {
    return;
  }

  res.status(500).json({
    error: err && err.message ? err.message : "Internal server error",
    requestId: req.requestId,
  });
});

// Start server with proper configuration
const server = app.listen(PORT, "0.0.0.0", () => {
  logger.info(`LaTeX compilation service running on port ${PORT}`);
});

// Set server-level timeouts
// Job deadlines include queueing + cloning + compiling. Leave room for a
// structured timeout response after subprocess termination and cleanup.
server.timeout = 610000; // Above Convex's 10-minute compilation request timeout
server.keepAliveTimeout = 65000; // Slightly higher than common load balancer timeouts
server.headersTimeout = 66000; // Slightly higher than keepAliveTimeout

const drainAndExit = createShutdownHandler({
  server,
  queues: [compilationQueue, thumbnailQueue],
  abortJobs: abortActiveJobs,
  activeJobCount,
  cleanup: cleanupAllPendingWorkDirs,
  logger,
});
function shutdown(signal) {
  shuttingDown = true;
  return drainAndExit(signal);
}
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));
