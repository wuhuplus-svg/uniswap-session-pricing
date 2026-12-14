/**
 * Uniswap #26297 Session-Aware Pricing Standard — Wallet & Aggregator SDK (Audited Zero-Custody V3.1)
 *
 * Features:
 *  - Zero-custody ERC-7751 `WrappedError` -> `SessionPolicyBlocked(uint8,bool,uint128,uint128,uint40)` decoder
 *    with strict hex & dynamic-bytes bounds verification (never throws on malformed RPC data).
 *  - Exact `BigInt` fixed-point WAD USD formatting (`uint128` bit-masked, `<+0.01%` / `<-0.01%` micro-delta display).
 *  - 64-byte opt-in `SwapHookData(bool enforceMaxFeeGuard, uint24 maxAcceptableFeePips)` encoder.
 *  - Client-side 2-Factor Woodbury-Kalman US-Exchange 30d ADV x On-Chain Depth peer return predictor (`predictPeerReturn2x2`)
 *    and C-infinity Softplus path-integrated Sigmoid continuous LP fee simulator (`previewContinuousPathFee`)
 *    with exact 0-pip parity against `ContinuousCurveMath.sol`.
 */

export const SituationCode = {
  NONE: 0,
  OFF_HOURS_MAX_FEE_EXCEEDED: 1,
  REOPEN_AWAITING_FIRST_PRINT: 2,
  ORACLE_FEED_STALE: 3,
  CORPORATE_ACTION_HALT: 4,
  LENDING_EQUITY_LEG_FROZEN: 5,
} as const;

export type SituationCodeValue = (typeof SituationCode)[keyof typeof SituationCode];

export const SITUATION_NAMES: Record<number, string> = {
  0: "NONE",
  1: "OFF_HOURS_MAX_FEE_EXCEEDED",
  2: "REOPEN_AWAITING_FIRST_PRINT",
  3: "ORACLE_FEED_STALE",
  4: "CORPORATE_ACTION_HALT",
  5: "LENDING_EQUITY_LEG_FROZEN",
};

const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const ROTC = [1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44];
const PILN = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1];
const MASK64 = 0xffffffffffffffffn;
const MASK128 = (1n << 128n) - 1n;
const MASK40 = 0xffffffffffn;
const WAD = 10n ** 18n;
const MAX_V4_FEE_PIPS = 999_900;

function rotl64(x: bigint, n: number): bigint {
  return ((x << BigInt(n)) | (x >> BigInt(64 - n))) & MASK64;
}

export function keccak256Utf8(text: string): string {
  const msg = new TextEncoder().encode(text);
  const rate = 136;
  const paddedLen = Math.ceil((msg.length + 1) / rate) * rate;
  const buf = new Uint8Array(paddedLen);
  buf.set(msg);
  buf[msg.length] = 0x01;
  buf[paddedLen - 1] |= 0x80;

  const st = new Array<bigint>(25).fill(0n);
  for (let off = 0; off < paddedLen; off += rate) {
    for (let i = 0; i < 17; i++) {
      let lane = 0n;
      for (let b = 0; b < 8; b++) {
        lane |= BigInt(buf[off + i * 8 + b]) << BigInt(8 * b);
      }
      st[i] ^= lane;
    }
    for (let round = 0; round < 24; round++) {
      const bc = new Array<bigint>(5);
      for (let i = 0; i < 5; i++) {
        bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
      }
      for (let i = 0; i < 5; i++) {
        const t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1);
        for (let j = 0; j < 25; j += 5) st[j + i] ^= t;
      }
      let t = st[1];
      for (let i = 0; i < 24; i++) {
        const j = PILN[i];
        const tmp = st[j];
        st[j] = rotl64(t, ROTC[i]);
        t = tmp;
      }
      for (let j = 0; j < 25; j += 5) {
        const row = [st[j], st[j + 1], st[j + 2], st[j + 3], st[j + 4]];
        for (let i = 0; i < 5; i++) {
          st[j + i] = row[i] ^ ((~row[(i + 1) % 5] & MASK64) & row[(i + 2) % 5]);
        }
      }
      st[0] ^= RC[round];
    }
  }

  let hex = "0x";
  for (let i = 0; i < 4; i++) {
    const lane = st[i];
    for (let b = 0; b < 8; b++) {
      hex += Number((lane >> BigInt(8 * b)) & 0xffn).toString(16).padStart(2, "0");
    }
  }
  return hex;
}

export function errorSelector(signature: string): string {
  return keccak256Utf8(signature).slice(0, 10).toLowerCase();
}

export const ERC7751_WRAPPED_ERROR_SELECTOR = errorSelector(
  "WrappedError(address,bytes4,bytes,bytes)"
);

export const SESSION_POLICY_BLOCKED_SELECTOR = errorSelector(
  "SessionPolicyBlocked(uint8,bool,uint128,uint128,uint40)"
);

export const IHOOKS_BEFORE_SWAP_SELECTOR = errorSelector(
  "beforeSwap(address,(address,address,uint24,int24,address),(bool,int256,uint160),bytes)"
);

export interface DecodedSessionBlock {
  isSessionBlocked: boolean;
  wasErc7751Wrapped: boolean;
  revertingHookAddress: string | null;
  hookCallbackSelector: string | null;
  situationCode: number;
  situationName: string;
  isEmergencyOverride: boolean;
  currentPriceWad: bigint;
  boundPriceWad: bigint;
  currentPriceFormattedUsd: string;
  boundPriceFormattedUsd: string;
  premiumOverBoundBps: bigint;
  premiumFormatted: string;
  resumeTimestamp: number;
  resumeFormattedET: string;
  canRetryWithoutFeeCap: boolean;
  messageEn: string;
  messageZh: string;
}

function strip0x(hex: string): string {
  return hex.startsWith("0x") || hex.startsWith("0X") ? hex.slice(2) : hex;
}

function readWord(bodyHex: string, byteOffset: number): bigint {
  const slice = bodyHex.slice(byteOffset * 2, byteOffset * 2 + 64);
  return slice.length === 64 ? BigInt("0x" + slice) : 0n;
}

export function formatWadUsd(wad: bigint): string {
  const whole = wad / WAD;
  const frac4 = ((wad % WAD) * 10000n + WAD / 2n) / WAD;
  if (frac4 === 10000n) {
    return `${(whole + 1n).toString()}.00`;
  }
  const cents = (frac4 + 50n) / 100n;
  if (cents < 100n && (frac4 % 100n === 0n || whole >= 1000n)) {
    return `${whole.toString()}.${cents.toString().padStart(2, "0")}`;
  }
  const s4 = frac4.toString().padStart(4, "0").replace(/00$/, "");
  return `${whole.toString()}.${s4}`;
}

export function formatPremiumFromWad(currentWad: bigint, boundWad: bigint): {
  bps: bigint;
  formatted: string;
} {
  if (boundWad <= 0n) return { bps: 0n, formatted: "0.00%" };
  const diff = currentWad - boundWad;
  const bps = (diff * 10000n) / boundWad;
  if (diff > 0n && bps === 0n) {
    return { bps: 1n, formatted: "<+0.01%" };
  }
  if (diff < 0n && bps === 0n) {
    return { bps: -1n, formatted: "<-0.01%" };
  }
  const sign = diff > 0n ? "+" : diff < 0n ? "-" : "";
  const absBps = bps < 0n ? -bps : bps;
  const intPct = absBps / 100n;
  const decPct = (absBps % 100n).toString().padStart(2, "0");
  return { bps, formatted: `${sign}${intPct.toString()}.${decPct}%` };
}

export function formatEasternResumeTime(unixSeconds: number): string {
  if (!Number.isFinite(unixSeconds) || unixSeconds <= 0 || unixSeconds > 32503680000) {
    return "Pending announcement";
  }
  const d = new Date(unixSeconds * 1000);
  if (Number.isNaN(d.getTime())) {
    return "Pending announcement";
  }
  try {
    const fmt = new Intl.DateTimeFormat("en-US", {
      timeZone: "America/New_York",
      weekday: "short",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      hour12: false,
    });
    return `${fmt.format(d)} ET`;
  } catch {
    return `${d.toISOString()} UTC`;
  }
}

export function decodeSessionRevert(revertHex: string): DecodedSessionBlock | null {
  if (typeof revertHex !== "string") return null;
  let clean = strip0x(revertHex.trim()).toLowerCase();
  if (clean.length < 8 || clean.length % 2 !== 0 || !/^[0-9a-f]+$/.test(clean)) {
    return null;
  }

  let wasWrapped = false;
  let hookAddr: string | null = null;
  let callbackSel: string | null = null;

  for (let depth = 0; depth < 4; depth++) {
    const sel = "0x" + clean.slice(0, 8);
    if (sel !== ERC7751_WRAPPED_ERROR_SELECTOR) break;

    const argsHex = clean.slice(8);
    if (argsHex.length < 64 * 5) return null;

    const addrWord = argsHex.slice(0, 64);
    if (!/^0{24}[0-9a-f]{40}$/.test(addrWord)) return null;

    const reasonOffsetBig = readWord(argsHex, 64);
    if (reasonOffsetBig < 128n || reasonOffsetBig > BigInt(argsHex.length / 2 - 32)) {
      return null;
    }
    const reasonOffsetBytes = Number(reasonOffsetBig);
    const reasonLenBig = readWord(argsHex, reasonOffsetBytes);
    const totalNeededChars = (reasonOffsetBig + 32n + reasonLenBig) * 2n;
    if (reasonLenBig < 4n || totalNeededChars > BigInt(argsHex.length)) {
      return null;
    }

    wasWrapped = true;
    hookAddr = "0x" + addrWord.slice(24);
    callbackSel = "0x" + argsHex.slice(64, 72);

    const reasonStartChar = (reasonOffsetBytes + 32) * 2;
    const reasonCharLen = Number(reasonLenBig) * 2;
    clean = argsHex.slice(reasonStartChar, reasonStartChar + reasonCharLen);
    if (clean.length !== reasonCharLen || clean.length < 8) return null;
  }

  const finalSel = "0x" + clean.slice(0, 8);
  if (finalSel !== SESSION_POLICY_BLOCKED_SELECTOR) {
    return null;
  }

  const args = clean.slice(8);
  if (args.length < 64 * 5) return null;

  const situationCode = Number(readWord(args, 0) & 0xffn);
  const isEmergencyOverride = (readWord(args, 32) & 1n) !== 0n;
  const currentPriceWad = readWord(args, 64) & MASK128;
  const boundPriceWad = readWord(args, 96) & MASK128;
  const resumeTimestamp = Number(readWord(args, 128) & MASK40);

  const currentPriceFormattedUsd = formatWadUsd(currentPriceWad);
  const boundPriceFormattedUsd = formatWadUsd(boundPriceWad);
  const prem = formatPremiumFromWad(currentPriceWad, boundPriceWad);
  const resumeFormattedET = formatEasternResumeTime(resumeTimestamp);
  const situationName = SITUATION_NAMES[situationCode] ?? `UNKNOWN_${situationCode}`;
  const canRetryWithoutFeeCap = situationCode === SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED;

  const govTagEn = isEmergencyOverride ? " [Emergency Risk Ratchet Active]" : "";
  const govTagZh = isEmergencyOverride ? "【紧急风控收紧状态】" : "";

  let messageEn = "";
  let messageZh = "";

  switch (situationCode) {
    case SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED:
      messageEn = `Dynamic LP fee cap exceeded.${govTagEn} Post-swap price ($${currentPriceFormattedUsd}) deviates from predicted fair value ($${boundPriceFormattedUsd}, ${prem.formatted}), pushing the continuous LP fee above your wallet's max-fee limit. Raise maxAcceptableFeePips (or pass empty hookData) to execute immediately with zero escrow, or wait until ${resumeFormattedET}.`;
      messageZh = `动态 LP 费率超过钱包保护上限${govTagZh}：交易后价格（$${currentPriceFormattedUsd}）偏离预测公允价（$${boundPriceFormattedUsd}，偏离 ${prem.formatted}）。可调高费率上限（或传空 hookData）立即当场成交（零资金冻结），或等待 ${resumeFormattedET}。`;
      break;
    case SituationCode.REOPEN_AWAITING_FIRST_PRINT:
      messageEn = `Market reopen window reached (${resumeFormattedET}). Swaps and borrows are paused briefly awaiting the first verified live NYSE/Nasdaq print.`;
      messageZh = `已到达美股开盘时间窗口（${resumeFormattedET}），正在等待纽交所/纳斯达克首笔真实成交价上链锚定，预计数秒后自动恢复。`;
      break;
    case SituationCode.ORACLE_FEED_STALE:
      messageEn = `Reference equity oracle feed is stale or uninitialized.${govTagEn} Operation paused for safety (${resumeFormattedET}).`;
      messageZh = `底层股票预言机心跳超时或未初始化${govTagZh}，已临时暂停操作（${resumeFormattedET}）。`;
      break;
    case SituationCode.CORPORATE_ACTION_HALT:
      messageEn = `Asset trading temporarily halted due to exchange LULD / corporate action or guardian circuit breaker.${govTagEn} Status: ${resumeFormattedET}.`;
      messageZh = `该股票代币因交易所停牌、公司行动或风控熔断暂停操作${govTagZh}（状态：${resumeFormattedET}）。`;
      break;
    case SituationCode.LENDING_EQUITY_LEG_FROZEN:
      messageEn = `Liquidation paused while underlying equity market is closed until ${resumeFormattedET}.`;
      messageZh = `底层美股休市期间冻结单一股票腿微小误差清算，将于 ${resumeFormattedET} 恢复。`;
      break;
    default:
      messageEn = `Session policy restriction active (${resumeFormattedET}).`;
      messageZh = `时段感知风控限制生效中（${resumeFormattedET}）。`;
  }

  return {
    isSessionBlocked: true,
    wasErc7751Wrapped: wasWrapped,
    revertingHookAddress: hookAddr,
    hookCallbackSelector: callbackSel,
    situationCode,
    situationName,
    isEmergencyOverride,
    currentPriceWad,
    boundPriceWad,
    currentPriceFormattedUsd,
    boundPriceFormattedUsd,
    premiumOverBoundBps: prem.bps,
    premiumFormatted: prem.formatted,
    resumeTimestamp,
    resumeFormattedET,
    canRetryWithoutFeeCap,
    messageEn,
    messageZh,
  };
}

export function encodeSwapHookData(params: {
  enforceMaxFeeGuard: boolean;
  maxAcceptableFeePips: number;
}): string {
  if (
    !Number.isInteger(params.maxAcceptableFeePips) ||
    params.maxAcceptableFeePips < 0 ||
    params.maxAcceptableFeePips > 1_000_000
  ) {
    throw new Error(`Invalid maxAcceptableFeePips (must be integer 0..1000000): ${params.maxAcceptableFeePips}`);
  }
  const word0 = (params.enforceMaxFeeGuard ? "1" : "0").padStart(64, "0");
  const word1 = BigInt(params.maxAcceptableFeePips).toString(16).padStart(64, "0");
  return "0x" + word0 + word1;
}

export interface PeerMemberSpec {
  advWeight: number;          // u_j in (0, 1]
  factor1Loading: number;     // b_{j,1} > 0
  factor2Loading: number;     // b_{j,2}
  totalVar: number;           // Sigma_{jj} > 0
  idioVar: number;            // sigma_{id,j}^2 > 0
  residScaleSigma: number;    // sigma_{scale,j} >= 0.001
  effectiveDepthUsd: number;  // L_j >= 0
}

/**
 * Exact client-side mirror of `SectorCorrelationRegistry.evaluatePeerPrediction` (2x2 Woodbury-Kalman solver).
 */
export function predictPeerReturn2x2(
  members: PeerMemberSpec[],
  returnsVec: number[],
  targetIdx: number,
  depthRefL0Usd = 1_000_000,
  kappa = 0.12,
  excludeSelf = false
): number {
  if (
    !Array.isArray(members) ||
    members.length === 0 ||
    members.length > 8 ||
    returnsVec.length !== members.length ||
    !Number.isInteger(targetIdx) ||
    targetIdx < 0 ||
    targetIdx >= members.length ||
    !Number.isFinite(depthRefL0Usd) ||
    depthRefL0Usd <= 0 ||
    !Number.isFinite(kappa) ||
    kappa <= 0
  ) {
    throw new Error("Invalid peer prediction inputs");
  }

  let m11 = 1;
  let m12 = 0;
  let m22 = 1;
  let rhs1 = 0;
  let rhs2 = 0;

  for (let j = 0; j < members.length; j++) {
    const mj = members[j];
    const rRaw = returnsVec[j];
    if (
      !mj ||
      !Number.isFinite(rRaw) ||
      !Number.isFinite(mj.advWeight) ||
      !Number.isFinite(mj.factor1Loading) ||
      !Number.isFinite(mj.factor2Loading) ||
      !Number.isFinite(mj.totalVar) ||
      !Number.isFinite(mj.idioVar) ||
      !Number.isFinite(mj.residScaleSigma) ||
      !Number.isFinite(mj.effectiveDepthUsd) ||
      mj.advWeight <= 0 ||
      mj.factor1Loading <= 0 ||
      mj.idioVar <= 0 ||
      mj.totalVar < mj.idioVar ||
      mj.residScaleSigma <= 0 ||
      mj.effectiveDepthUsd < 0
    ) {
      throw new Error(`Invalid PeerMemberSpec or return at index ${j}`);
    }
    if (excludeSelf && j === targetIdx) continue;
    if (mj.effectiveDepthUsd === 0) continue;

    const wt = mj.advWeight * (mj.effectiveDepthUsd / (mj.effectiveDepthUsd + depthRefL0Usd));
    if (wt <= 0) continue;
    const denom = wt * mj.idioVar + kappa * mj.totalVar;
    if (denom <= 0) continue;

    m11 += (wt * mj.factor1Loading * mj.factor1Loading) / denom;
    m12 += (wt * mj.factor1Loading * mj.factor2Loading) / denom;
    m22 += (wt * mj.factor2Loading * mj.factor2Loading) / denom;

    const rClamped = Math.max(-20, Math.min(20, rRaw));
    rhs1 += (wt * mj.factor1Loading * rClamped) / denom;
    rhs2 += (wt * mj.factor2Loading * rClamped) / denom;
  }

  const det = Math.max(1, m11 * m22 - m12 * m12);
  const f1 = (m22 * rhs1 - m12 * rhs2) / det;
  const f2 = (-m12 * rhs1 + m11 * rhs2) / det;
  const mi = members[targetIdx];
  return mi.factor1Loading * f1 + mi.factor2Loading * f2;
}

export interface ContinuousCurveParams {
  minFeePips: number;            // e.g. 100 (1 bp)
  normalFeePips: number;         // e.g. 500 (5 bps)
  maxSurgeFeePips: number;       // e.g. 500000 (50.00%, <= 999900)
  slopeK: number;                // e.g. 1.35 per sigma
  sectorDriftGammaPips?: number; // e.g. 3500 (35 bps)
  driftScale?: number;           // e.g. 0.20 (20%)
}

function softplus(w: number): number {
  return Math.max(0, w) + Math.log1p(Math.exp(-Math.abs(w)));
}

/**
 * Exact 0-pip client-side mirror of `ContinuousCurveMath.computeContinuousPathFeePips`.
 */
export function previewContinuousPathFee(
  curve: ContinuousCurveParams,
  uPre: number,
  uPost: number,
  peerOnlyHatReturn = 0
): {
  pathAvgFeePips: number;
  endMarginalFeePips: number;
  centerShiftW0: number;
} {
  if (
    !Number.isFinite(curve.minFeePips) ||
    !Number.isFinite(curve.normalFeePips) ||
    !Number.isFinite(curve.maxSurgeFeePips) ||
    !Number.isFinite(curve.slopeK) ||
    !Number.isFinite(uPre) ||
    !Number.isFinite(uPost) ||
    !Number.isFinite(peerOnlyHatReturn) ||
    curve.minFeePips <= 0 ||
    curve.normalFeePips <= curve.minFeePips ||
    curve.maxSurgeFeePips <= curve.normalFeePips ||
    curve.maxSurgeFeePips > MAX_V4_FEE_PIPS ||
    curve.slopeK <= 0
  ) {
    throw new Error("Invalid continuous curve parameters");
  }

  const w0 = Math.log(
    (curve.maxSurgeFeePips - curve.normalFeePips) / (curve.normalFeePips - curve.minFeePips)
  );
  const uPreClamped = Math.max(-1000, Math.min(1000, uPre));
  const uPostClamped = Math.max(-1000, Math.min(1000, uPost));

  const wPre = curve.slopeK * uPreClamped - w0;
  const wPost = curve.slopeK * uPostClamped - w0;
  const dw = Math.abs(wPost - wPre);

  let avgSig: number;
  if (dw < 1e-4) {
    const wMid = 0.5 * (wPre + wPost);
    avgSig = 1 / (1 + Math.exp(-wMid));
  } else {
    avgSig = Math.min(1, Math.abs(softplus(wPost) - softplus(wPre)) / dw);
  }
  const endSig = 1 / (1 + Math.exp(-wPost));

  const gamma = curve.sectorDriftGammaPips ?? 0;
  const dScale = curve.driftScale ?? 0.2;
  if (!Number.isFinite(gamma) || gamma < 0 || !Number.isFinite(dScale) || (gamma > 0 && dScale <= 0)) {
    throw new Error("Invalid sector drift parameters");
  }
  const clampedHat = Math.max(-20, Math.min(20, peerOnlyHatReturn));
  const driftPips =
    gamma > 0 && dScale > 0 && clampedHat !== 0
      ? Math.floor(gamma * Math.pow(Math.tanh(clampedHat / dScale), 2))
      : 0;

  const span = curve.maxSurgeFeePips - curve.minFeePips;
  const pathAvgFeePips = Math.min(
    MAX_V4_FEE_PIPS,
    Math.max(curve.minFeePips, curve.minFeePips + Math.floor(span * avgSig + 0.5) + driftPips)
  );
  const endMarginalFeePips = Math.min(
    MAX_V4_FEE_PIPS,
    Math.max(curve.minFeePips, curve.minFeePips + Math.floor(span * endSig + 0.5) + driftPips)
  );

  return { pathAvgFeePips, endMarginalFeePips, centerShiftW0: w0 };
}
