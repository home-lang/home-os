// HomeOS host repository audit tool written in Sound TypeScript (`home.sound`).
//
// Validates:
//   1. Root `pantry.jsonc` declares required build/gate scripts and registry env.
//   2. `docs/MASTER_PLAN.md` Appendix A paths all exist on disk.
//   3. Zero forbidden `.zig` files exist under `kernel/`, `apps/`, `libs/`, `userland/`.
//   4. Ratchet floor files (`mvk-floor.txt`, `typecheck-floor.txt`, `verify-floor.txt`) parse cleanly.
//
// Typecheck strictly with Home Sound Mode:
//   home tsc --noEmit --home-sound --strict tools/audit-homeos.ts

import * as fs from "node:fs";
import * as path from "node:path";

interface AuditIssue {
  readonly code: string;
  readonly message: string;
}

interface AuditReport {
  readonly ok: boolean;
  readonly appendixAFiles: number;
  readonly kernelHomeFiles: number;
  readonly userlandHomeFiles: number;
  readonly appsHomeFiles: number;
  readonly libcHomeFiles: number;
  readonly installerHomeFiles: number;
  readonly toolsHomeFiles: number;
  readonly packagesZigFiles: number;
  readonly mvkFloor: number;
  readonly mvkFloorAarch64: number;
  readonly typecheckFloor: number;
  readonly verifyFloor: number;
  readonly verifyAllFloor: number;
  readonly kernelCleanFloor: number;
  readonly kernelCodegenFloor: number;
  readonly issues: readonly AuditIssue[];
}

function walkHomeFiles(dir: string, suffix: string): string[] {
  const results: string[] = [];
  if (!fs.existsSync(dir)) {
    return results;
  }
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  for (const entry of entries) {
    if (
      entry.name === ".git" ||
      entry.name === "node_modules" ||
      entry.name === "build" ||
      entry.name === "zig-cache" ||
      entry.name === ".zig-cache" ||
      entry.name === "zig-out"
    ) {
      continue;
    }
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      for (const child of walkHomeFiles(full, suffix)) {
        results.push(child);
      }
    } else if (entry.name.endsWith(suffix)) {
      results.push(full);
    }
  }
  return results;
}

function readFloor(filePath: string, issues: AuditIssue[]): number {
  if (!fs.existsSync(filePath)) {
    issues.push({ code: "FLOOR_MISSING", message: `Missing floor file: ${filePath}` });
    return 0;
  }
  const lines = fs.readFileSync(filePath, "utf8").split("\n");
  for (const raw of lines) {
    const hashIdx = raw.indexOf("#");
    const line = (hashIdx >= 0 ? raw.slice(0, hashIdx) : raw).trim();
    if (line.length === 0) {
      continue;
    }
    if (!/^\d+$/.test(line)) {
      issues.push({ code: "FLOOR_INVALID", message: `Non-numeric floor in ${filePath}: ${line}` });
      return 0;
    }
    return Number.parseInt(line, 10);
  }
  issues.push({ code: "FLOOR_EMPTY", message: `No floor value found in ${filePath}` });
  return 0;
}

function parseAppendixA(planPath: string, issues: AuditIssue[]): string[] {
  const lines = fs.readFileSync(planPath, "utf8").split("\n");
  let inAppendix = false;
  const seen = new Set<string>();
  for (let idx = 0; idx < lines.length; idx += 1) {
    const line = lines[idx] ?? "";
    if (line.startsWith("## Appendix A")) {
      inAppendix = true;
    }
    if (!inAppendix || !line.startsWith("- `kernel/")) {
      continue;
    }
    const endTick = line.indexOf("`", 3);
    if (endTick > 3) {
      const rel = line.slice(3, endTick);
      if (rel.endsWith(".home")) {
        if (seen.has(rel)) {
          issues.push({
            code: "APPENDIX_A_DUPLICATE",
            message: `Duplicate Appendix A bullet in docs/MASTER_PLAN.md:${idx + 1}: ${rel}`,
          });
        }
        seen.add(rel);
      }
    }
  }
  return Array.from(seen).sort();
}

export function runAudit(repoRoot: string): AuditReport {
  const issues: AuditIssue[] = [];

  const pantryPath = path.join(repoRoot, "pantry.jsonc");
  let verifyAllFloor = 0;
  if (!fs.existsSync(pantryPath)) {
    issues.push({ code: "PANTRY_MISSING", message: "Root pantry.jsonc is missing" });
  } else {
    const pantryText = fs.readFileSync(pantryPath, "utf8");
    for (const key of ["\"qemu.org\"", "\"scripts\"", "\"PANTRY_REGISTRY\""]) {
      if (!pantryText.includes(key)) {
        issues.push({ code: "PANTRY_FIELD", message: `pantry.jsonc is missing ${key}` });
      }
    }
    const requiredScripts = [
      "gate:boot",
      "gate:arm64",
      "gate:parse",
      "gate:typecheck",
      "gate:corpus",
      "gate:apps",
      "gate:libc",
      "gate:tools",
      "gate:userland",
      "gate:verify",
      "gate:verify-all",
      "gate:mvk",
      "gate:mvk-arm64",
      "gate:mvk-links",
      "gate:kernel-codegen",
      "gate:stubs",
      "gate:pi-serial",
      "audit",
      "audit:sound",
    ];
    for (const scriptName of requiredScripts) {
      if (!pantryText.includes(`"${scriptName}"`)) {
        issues.push({
          code: "PANTRY_REQUIRED_SCRIPT",
          message: `pantry.jsonc is missing required gate script "${scriptName}"`,
        });
      }
    }
    const verifyAllMatch = /"gate:verify-all"\s*:\s*"[^"]*--floor\s+(\d+)/.exec(pantryText);
    if (verifyAllMatch === null || verifyAllMatch[1] === undefined) {
      issues.push({ code: "PANTRY_VERIFY_ALL_FLOOR", message: "pantry.jsonc gate:verify-all is missing --floor <N>" });
    } else {
      verifyAllFloor = Number.parseInt(verifyAllMatch[1], 10);
    }
    const scriptRefRegex = /(?:\.\/)?((?:scripts|tools)\/[a-zA-Z0-9_./-]+\.(?:sh|py|ts))/g;
    let refMatch = scriptRefRegex.exec(pantryText);
    while (refMatch !== null) {
      const refPath = refMatch[1];
      if (refPath !== undefined && !fs.existsSync(path.join(repoRoot, refPath))) {
        issues.push({
          code: "PANTRY_SCRIPT_REF",
          message: `pantry.jsonc references missing script: ${refPath}`,
        });
      }
      refMatch = scriptRefRegex.exec(pantryText);
    }
  }

  const planPath = path.join(repoRoot, "docs", "MASTER_PLAN.md");
  const appendixA = fs.existsSync(planPath) ? parseAppendixA(planPath, issues) : [];
  for (const rel of appendixA) {
    if (!fs.existsSync(path.join(repoRoot, rel))) {
      issues.push({ code: "APPENDIX_A_MISSING", message: `Appendix A file missing: ${rel}` });
    }
  }

  for (const forbiddenDir of ["kernel", "apps", "libs", "userland"]) {
    const zigFiles = walkHomeFiles(path.join(repoRoot, forbiddenDir), ".zig");
    for (const zigFile of zigFiles) {
      issues.push({
        code: "NON_HOME_SOURCE",
        message: `CLAUDE.md policy violation: Zig source under ${forbiddenDir}/: ${path.relative(repoRoot, zigFile)}`,
      });
    }
  }

  // Sunset ratchet for legacy packages/ Zig files (must not grow above 143)
  const packagesZigCeiling = 143;
  const packagesZigPaths = walkHomeFiles(path.join(repoRoot, "packages"), ".zig");
  if (packagesZigPaths.length > packagesZigCeiling) {
    issues.push({
      code: "PACKAGES_ZIG_GROWTH",
      message: `packages/ .zig count (${packagesZigPaths.length}) exceeds sunset ceiling (${packagesZigCeiling})`,
    });
  }

  // Forbid committed private keys (.key / .pem) anywhere in the repository
  for (const ext of [".key", ".pem"]) {
    const keyFiles = walkHomeFiles(repoRoot, ext);
    for (const kf of keyFiles) {
      issues.push({
        code: "COMMITTED_PRIVATE_KEY",
        message: `Private signing key/certificate file committed in repository: ${path.relative(repoRoot, kf)}`,
      });
    }
  }

  const kernelHomePaths = walkHomeFiles(path.join(repoRoot, "kernel", "src"), ".home");
  const userlandHomePaths = walkHomeFiles(path.join(repoRoot, "userland"), ".home");
  const appsHomePaths = walkHomeFiles(path.join(repoRoot, "apps"), ".home");
  const libcHomePaths = walkHomeFiles(path.join(repoRoot, "libs", "libc"), ".home");
  const allLibsHomePaths = walkHomeFiles(path.join(repoRoot, "libs"), ".home");
  const installerHomePaths = walkHomeFiles(path.join(repoRoot, "installer"), ".home");
  const toolsHomePaths = walkHomeFiles(path.join(repoRoot, "tools"), ".home");
  const staticChecksHomePaths = walkHomeFiles(path.join(repoRoot, "static-checks"), ".home");

  const allHomePaths: string[] = [];
  for (const group of [kernelHomePaths, userlandHomePaths, appsHomePaths, allLibsHomePaths, installerHomePaths, toolsHomePaths, staticChecksHomePaths]) {
    for (const p of group) {
      allHomePaths.push(p);
    }
  }

  function stripBlockCommentsPreserveLines(src: string): string {
    let out = "";
    let i = 0;
    const len = src.length;
    let inBlockComment = false;
    let inLineComment = false;
    let inString = false;
    let inChar = false;
    while (i < len) {
      const ch = src[i] ?? "";
      const next = i + 1 < len ? (src[i + 1] ?? "") : "";
      if (inBlockComment) {
        if (ch === "*" && next === "/") {
          inBlockComment = false;
          i += 2;
          continue;
        }
        if (ch === "\n") {
          out += "\n";
        }
        i += 1;
        continue;
      }
      if (inLineComment) {
        out += ch;
        if (ch === "\n") {
          inLineComment = false;
        }
        i += 1;
        continue;
      }
      if (inChar) {
        out += ch;
        if (ch === "\\" && i + 1 < len) {
          out += next;
          i += 2;
          continue;
        }
        if (ch === "'") {
          inChar = false;
        }
        i += 1;
        continue;
      }
      if (inString) {
        out += ch;
        if (ch === "\\" && i + 1 < len) {
          out += next;
          i += 2;
          continue;
        }
        if (ch === "\"") {
          inString = false;
        }
        i += 1;
        continue;
      }
      if (ch === "'") {
        inChar = true;
        out += ch;
        i += 1;
        continue;
      }
      if (ch === "\"") {
        inString = true;
        out += ch;
        i += 1;
        continue;
      }
      if (ch === "/" && next === "/") {
        inLineComment = true;
        out += "//";
        i += 2;
        continue;
      }
      if (ch === "/" && next === "*") {
        inBlockComment = true;
        i += 2;
        continue;
      }
      out += ch;
      i += 1;
    }
    return out;
  }

  for (const kf of allHomePaths) {
    const seenImports = new Set<string>();
    const seenExports = new Set<string>();
    const isKernelFile = kf.startsWith(path.join(repoRoot, "kernel", "src") + path.sep);
    const lines = stripBlockCommentsPreserveLines(fs.readFileSync(kf, "utf8")).split("\n");
    for (let idx = 0; idx < lines.length; idx += 1) {
      const trimmed = (lines[idx] ?? "").trim();
      if (trimmed.startsWith("import ")) {
        if (seenImports.has(trimmed)) {
          issues.push({
            code: "DUPLICATE_IMPORT",
            message: `Duplicate import in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
          });
        }
        seenImports.add(trimmed);
      }
      if (isKernelFile) {
        const expMatch = /^export\s+fn\s+([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/.exec(trimmed);
        if (expMatch !== null) {
          const fnName = expMatch[1] ?? "";
          if (seenExports.has(fnName)) {
            issues.push({
              code: "DUPLICATE_KERNEL_EXPORT",
              message: `Duplicate export fn '${fnName}' in ${path.relative(repoRoot, kf)}:${idx + 1}`,
            });
          }
          seenExports.add(fnName);
        }
        if (/^const\s+std\s*=\s*@import\("std"\)/.test(trimmed)) {
          issues.push({
            code: "LEGACY_ZIG_STD_IMPORT",
            message: `Legacy Zig std import in ${path.relative(repoRoot, kf)}:${idx + 1}`,
          });
        }
      }
      if (!trimmed.startsWith("//") && /\]\s*\*\*\s*\d+/.test(trimmed)) {
        issues.push({
          code: "REMOVED_ARRAY_REPEAT",
          message: `Removed '**' array repetition in ${path.relative(repoRoot, kf)}:${idx + 1}`,
        });
      }
      const oobMatch = /^while\s+\(?[a-zA-Z0-9_.]+\[([a-zA-Z0-9_]+)\]\s*!=\s*0\s*(?:and|&&)\s*([a-zA-Z0-9_]+)\s*</.exec(trimmed);
      if (oobMatch !== null && oobMatch[1] === oobMatch[2]) {
        issues.push({
          code: "INVERTED_OOB_LOOP",
          message: `Indexes array before bound check in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      const codeOnly = trimmed.replace(/"(?:\\.|[^"\\])*"/g, "\"\"").replace(/\/\/.*$/, "");
      if (!trimmed.startsWith("//") && /:\s*\[\[[^\]]+;[^\]]+\];/.test(codeOnly)) {
        issues.push({
          code: "NESTED_2D_ARRAY_SYNTAX",
          message: `Legacy '[[T; N]; M]' array syntax (use '[M][N]T') in ${path.relative(repoRoot, kf)}:${idx + 1}`,
        });
      }
      if (!trimmed.startsWith("//") && /(?:==|!=)\s*undefined\b/.test(codeOnly)) {
        issues.push({
          code: "UNDEFINED_COMPARISON",
          message: `Invalid comparison against 'undefined' (use null or @ptrFromInt(0)) in ${path.relative(repoRoot, kf)}:${idx + 1}`,
        });
      }
      if (!trimmed.startsWith("//") && /@atomic(?:CmpXchg|FetchAdd|FetchSub)\b/.test(codeOnly)) {
        issues.push({
          code: "LEGACY_ATOMIC_BUILTIN",
          message: `Legacy '@atomic*' builtin (use spinlock.atomic_* / arch_atomic_*) in ${path.relative(repoRoot, kf)}:${idx + 1}`,
        });
      }
      if (!trimmed.startsWith("//") && /(?<!&)(?:&=|&(?!&))\s*!(?:\(|(?:[A-Z][A-Z0-9_]+|0x[0-9a-fA-F]+|[0-9]+|mask|bit)\b)/.test(codeOnly)) {
        issues.push({
          code: "BITWISE_NOT_MASK",
          message: `Logical '!' used on bitmask (use bitwise '~') in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /\|=\s*!/.test(codeOnly)) {
        issues.push({
          code: "BITWISE_OR_NOT",
          message: `Logical '!' used in bitwise-OR assignment (use bitwise '~') in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /@intFromPtr\(\s*0\s*\)/.test(codeOnly)) {
        issues.push({
          code: "INT_FROM_PTR_ZERO",
          message: `Invalid '@intFromPtr(0)' (use '@ptrFromInt(0)' or literal 0) in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /@ptrFromInt\(\s*(?:"|&)/.test(codeOnly)) {
        issues.push({
          code: "INVERTED_PTR_FROM_INT",
          message: `Inverted '@ptrFromInt(...)' on string literal or address-of (use '@intFromPtr(...)') in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /(?:<<|>>)\s*64\b/.test(codeOnly)) {
        issues.push({
          code: "SHIFT_BY_64",
          message: `Undefined shift by 64 bits in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /\*b""/.test(codeOnly)) {
        issues.push({
          code: "RUST_BYTE_STRING",
          message: `Legacy Rust byte-string literal '*b"..."' in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (/^#\[repr\(/.test(trimmed)) {
        issues.push({
          code: "RUST_REPR_ATTR",
          message: `Legacy Rust '#[repr(...)]' attribute (use 'packed struct') in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      if (!trimmed.startsWith("//") && /@intToPtr\s*\(/.test(codeOnly)) {
        issues.push({
          code: "LEGACY_INT_TO_PTR",
          message: `Legacy '@intToPtr' builtin (use '@ptrFromInt') in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
        });
      }
      const isLibcOrInstaller =
        kf.startsWith(path.join(repoRoot, "libs", "libc") + path.sep) ||
        kf.startsWith(path.join(repoRoot, "installer") + path.sep);
      if (isLibcOrInstaller && !trimmed.startsWith("//")) {
        if (/@va_(?:start|arg|end|list)\b/.test(codeOnly) || /export\s+fn\s+[a-zA-Z0-9_]+\s*\([^)]*,\s*\.\.\.\s*\)/.test(codeOnly)) {
          issues.push({
            code: "LEGACY_C_VARARGS",
            message: `Legacy C variadic syntax (use typed VaList) in ${path.relative(repoRoot, kf)}:${idx + 1}: ${trimmed}`,
          });
        }
      }
    }
  }

  // Every standalone binary under userland/bin/*.home must export `_start`.
  const userlandBinDir = path.join(repoRoot, "userland", "bin");
  if (fs.existsSync(userlandBinDir)) {
    for (const binFile of walkHomeFiles(userlandBinDir, ".home")) {
      const binSrc = fs.readFileSync(binFile, "utf8")
        .replace(/\/\*[\s\S]*?\*\//g, "")
        .replace(/\/\/.*$/gm, "");
      if (!/^\s*export\s+fn\s+_start\s*\(/m.test(binSrc)) {
        issues.push({
          code: "USERLAND_MISSING_START",
          message: `Userland binary missing 'export fn _start': ${path.relative(repoRoot, binFile)}`,
        });
      }
    }
  }

  for (const gateScript of [
    "scripts/lib/home-compiler.sh",
    "scripts/build.sh",
    "scripts/boot-gate.sh",
    "scripts/boot-gate-aarch64.sh",
    "scripts/boot-test.sh",
    "scripts/crash-gate.sh",
    "scripts/den-conform.sh",
    "scripts/parse-rate.sh",
    "scripts/typecheck.sh",
    "scripts/stub-check.sh",
    "scripts/check-userland.sh",
    "scripts/check-apps.sh",
    "scripts/check-libc.sh",
    "scripts/check-tools.sh",
    "scripts/verify-kernel.sh",
    "scripts/check-kernel-corpus.sh",
    "scripts/check-kernel-codegen.sh",
    "scripts/mvk-compiles.sh",
    "scripts/mvk-links.sh",
  ]) {
    const fullGate = path.join(repoRoot, gateScript);
    if (!fs.existsSync(fullGate)) {
      issues.push({ code: "GATE_MISSING", message: `Missing gate script: ${gateScript}` });
    } else if ((fs.statSync(fullGate).mode & 0o111) === 0) {
      issues.push({ code: "GATE_NOT_EXECUTABLE", message: `Gate script is not executable: ${gateScript}` });
    }
  }

  const mvkFloor = readFloor(path.join(repoRoot, "scripts", "mvk-floor.txt"), issues);
  const mvkFloorAarch64 = readFloor(path.join(repoRoot, "scripts", "mvk-floor-aarch64.txt"), issues);
  const mvkLinksCeiling = readFloor(path.join(repoRoot, "scripts", "mvk-links-ceiling.txt"), issues);
  const typecheckFloor = readFloor(path.join(repoRoot, "scripts", "typecheck-floor.txt"), issues);
  const verifyFloor = readFloor(path.join(repoRoot, "scripts", "verify-floor.txt"), issues);
  const kernelCleanFloor = readFloor(path.join(repoRoot, "scripts", "kernel-clean-floor.txt"), issues);
  const kernelCodegenFloor = readFloor(path.join(repoRoot, "scripts", "kernel-codegen-floor.txt"), issues);

  if (mvkFloor <= 0 || mvkFloor > appendixA.length) {
    issues.push({ code: "FLOOR_BOUNDS", message: `mvkFloor (${mvkFloor}) out of range 1..${appendixA.length}` });
  }
  if (mvkFloorAarch64 <= 0 || mvkFloorAarch64 > appendixA.length) {
    issues.push({ code: "FLOOR_BOUNDS", message: `mvkFloorAarch64 (${mvkFloorAarch64}) out of range 1..${appendixA.length}` });
  }
  if (mvkLinksCeiling < 0) {
    issues.push({ code: "FLOOR_BOUNDS", message: `mvkLinksCeiling must be non-negative (got ${mvkLinksCeiling})` });
  }
  if (typecheckFloor !== appendixA.length) {
    issues.push({
      code: "FLOOR_BOUNDS",
      message: `typecheckFloor (${typecheckFloor}) must equal Appendix A count (${appendixA.length})`,
    });
  }
  if (verifyFloor < 1 || verifyFloor > appendixA.length) {
    issues.push({
      code: "FLOOR_BOUNDS",
      message: `verifyFloor (${verifyFloor}) out of range 1..${appendixA.length}`,
    });
  }
  if (verifyAllFloor < verifyFloor || verifyAllFloor > kernelHomePaths.length) {
    issues.push({
      code: "FLOOR_BOUNDS",
      message: `verifyAllFloor (${verifyAllFloor}) must be within ${verifyFloor}..${kernelHomePaths.length}`,
    });
  }
  if (kernelCleanFloor < 1 || kernelCleanFloor > kernelHomePaths.length) {
    issues.push({
      code: "FLOOR_BOUNDS",
      message: `kernelCleanFloor (${kernelCleanFloor}) out of range 1..${kernelHomePaths.length}`,
    });
  }
  if (kernelCodegenFloor < 1 || kernelCodegenFloor > kernelHomePaths.length) {
    issues.push({
      code: "FLOOR_BOUNDS",
      message: `kernelCodegenFloor (${kernelCodegenFloor}) out of range 1..${kernelHomePaths.length}`,
    });
  }

  const kernelHomeFiles = kernelHomePaths.length;
  const userlandHomeFiles = userlandHomePaths.length;
  const appsHomeFiles = appsHomePaths.length;
  const libcHomeFiles = libcHomePaths.length;
  const installerHomeFiles = installerHomePaths.length;
  const toolsHomeFiles = toolsHomePaths.length;
  const packagesZigFiles = packagesZigPaths.length;

  return {
    ok: issues.length === 0,
    appendixAFiles: appendixA.length,
    kernelHomeFiles,
    userlandHomeFiles,
    appsHomeFiles,
    libcHomeFiles,
    installerHomeFiles,
    toolsHomeFiles,
    packagesZigFiles,
    mvkFloor,
    mvkFloorAarch64,
    typecheckFloor,
    verifyFloor,
    verifyAllFloor,
    kernelCleanFloor,
    kernelCodegenFloor,
    issues,
  };
}

const entryArg = process.argv[1];
if (entryArg !== undefined && path.basename(entryArg) === "audit-homeos.ts") {
  const repoRoot = path.resolve(path.dirname(path.resolve(entryArg)), "..");
  const report = runAudit(repoRoot);
  process.stdout.write(`${JSON.stringify(report, undefined, 2)}\n`);
  if (!report.ok) {
    process.exit(1);
  }
}
