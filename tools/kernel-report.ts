// HomeOS kernel subsystem metrics & export sanity reporter in Sound TypeScript (`home.sound`).
//
// Typecheck strictly with Home Sound Mode:
//   home tsc --noEmit --home-sound --strict --skipLibCheck tools/kernel-report.ts
// Run:
//   home run tools/kernel-report.ts

import * as fs from "node:fs";
import * as path from "node:path";

interface SubsystemMetrics {
  readonly subsystem: string;
  readonly files: number;
  readonly lines: number;
  readonly exportedFns: number;
  readonly unsafeBlocks: number;
}

interface DuplicateExport {
  readonly file: string;
  readonly fnName: string;
  readonly line: number;
}

interface KernelReport {
  readonly ok: boolean;
  readonly totalFiles: number;
  readonly totalLines: number;
  readonly totalExportedFns: number;
  readonly subsystems: readonly SubsystemMetrics[];
  readonly duplicateExports: readonly DuplicateExport[];
}

function walkHomeFiles(dir: string): string[] {
  const out: string[] = [];
  if (!fs.existsSync(dir)) {
    return out;
  }
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      for (const child of walkHomeFiles(full)) {
        out.push(child);
      }
    } else if (entry.name.endsWith(".home")) {
      out.push(full);
    }
  }
  return out;
}

interface MutableMetrics {
  files: number;
  lines: number;
  exportedFns: number;
  unsafeBlocks: number;
}

export function buildKernelReport(repoRoot: string): KernelReport {
  const kernelSrc = path.join(repoRoot, "kernel", "src");
  const allFiles = walkHomeFiles(kernelSrc).sort();

  const bySub = new Map<string, MutableMetrics>();
  const duplicateExports: DuplicateExport[] = [];
  let totalLines = 0;
  let totalExportedFns = 0;

  for (const filePath of allFiles) {
    const rel = path.relative(kernelSrc, filePath);
    const slashIdx = rel.indexOf(path.sep);
    const subsystem = slashIdx >= 0 ? rel.slice(0, slashIdx) : "(root)";

    const existing = bySub.get(subsystem);
    let bucket: MutableMetrics;
    if (existing === undefined) {
      const fresh: MutableMetrics = { files: 0, lines: 0, exportedFns: 0, unsafeBlocks: 0 };
      bySub.set(subsystem, fresh);
      bucket = fresh;
    } else {
      bucket = existing;
    }

    const content = fs.readFileSync(filePath, "utf8");
    const rawLines = content.split("\n");
    bucket.files += 1;
    bucket.lines += rawLines.length;
    totalLines += rawLines.length;

    // Strip /* ... */ block comments while preserving line numbers and string/char literals.
    let stripped = "";
    let inBlock = false;
    let inLine = false;
    let inStr = false;
    let inChr = false;
    for (let pos = 0; pos < content.length; ) {
      const ch = content[pos] ?? "";
      const nxt = pos + 1 < content.length ? (content[pos + 1] ?? "") : "";
      if (inBlock) {
        if (ch === "*" && nxt === "/") {
          inBlock = false;
          pos += 2;
          continue;
        }
        if (ch === "\n") {
          stripped += "\n";
        }
        pos += 1;
        continue;
      }
      if (inLine) {
        stripped += ch;
        if (ch === "\n") {
          inLine = false;
        }
        pos += 1;
        continue;
      }
      if (inChr) {
        stripped += ch;
        if (ch === "\\" && pos + 1 < content.length) {
          stripped += nxt;
          pos += 2;
          continue;
        }
        if (ch === "'") {
          inChr = false;
        }
        pos += 1;
        continue;
      }
      if (inStr) {
        stripped += ch;
        if (ch === "\\" && pos + 1 < content.length) {
          stripped += nxt;
          pos += 2;
          continue;
        }
        if (ch === "\"") {
          inStr = false;
        }
        pos += 1;
        continue;
      }
      if (ch === "'") {
        inChr = true;
        stripped += ch;
        pos += 1;
        continue;
      }
      if (ch === "\"") {
        inStr = true;
        stripped += ch;
        pos += 1;
        continue;
      }
      if (ch === "/" && nxt === "/") {
        inLine = true;
        stripped += "//";
        pos += 2;
        continue;
      }
      if (ch === "/" && nxt === "*") {
        inBlock = true;
        pos += 2;
        continue;
      }
      stripped += ch;
      pos += 1;
    }

    const lines = stripped.split("\n");
    const seenInFile = new Set<string>();
    for (let i = 0; i < lines.length; i += 1) {
      const rawLine = lines[i] ?? "";
      const trimmed = rawLine.trim();
      if (trimmed.startsWith("//")) {
        continue;
      }
      const expMatch = /^export\s+fn\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/.exec(rawLine);
      if (expMatch !== null && expMatch[1] !== undefined) {
        const fnName = expMatch[1];
        bucket.exportedFns += 1;
        totalExportedFns += 1;
        if (seenInFile.has(fnName)) {
          duplicateExports.push({
            file: path.relative(repoRoot, filePath),
            fnName,
            line: i + 1,
          });
        }
        seenInFile.add(fnName);
      }
      const codeOnly = trimmed.replace(/"(?:\\.|[^"\\])*"/g, "\"\"").replace(/\/\/.*$/, "");
      if (/\bunsafe\s*\{/.test(codeOnly)) {
        bucket.unsafeBlocks += 1;
      }
    }
  }

  const subsystems: SubsystemMetrics[] = [];
  const sortedKeys = Array.from(bySub.keys()).sort();
  for (const key of sortedKeys) {
    const m = bySub.get(key);
    if (m !== undefined) {
      subsystems.push({
        subsystem: key,
        files: m.files,
        lines: m.lines,
        exportedFns: m.exportedFns,
        unsafeBlocks: m.unsafeBlocks,
      });
    }
  }

  return {
    ok: duplicateExports.length === 0,
    totalFiles: allFiles.length,
    totalLines,
    totalExportedFns,
    subsystems,
    duplicateExports,
  };
}

const entryArg = process.argv[1];
if (entryArg !== undefined && path.basename(entryArg) === "kernel-report.ts") {
  const repoRoot = path.resolve(path.dirname(path.resolve(entryArg)), "..");
  const report = buildKernelReport(repoRoot);
  process.stdout.write(`${JSON.stringify(report, undefined, 2)}\n`);
  if (!report.ok) {
    process.exit(1);
  }
}
