import fs from "node:fs";
import path from "node:path";
import { stripTypeScriptTypes } from "node:module";

const root = path.resolve(import.meta.dirname, "..");
const srcPath = path.join(root, "src", "sessionDecoder.ts");
const distDir = path.join(root, "dist");
fs.mkdirSync(distDir, { recursive: true });

const tsSource = fs.readFileSync(srcPath, "utf8");
const jsOutput = stripTypeScriptTypes(tsSource, { mode: "transform" });
fs.writeFileSync(path.join(distDir, "sessionDecoder.mjs"), jsOutput, "utf8");
