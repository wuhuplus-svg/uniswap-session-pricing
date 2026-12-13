/**
 * Uniswap #26297 Session-Aware Pricing Standard — Wallet & Aggregator SDK (Audited V2.1)
 *
 * Security & Precision Hardening (Remediates XL-M03, XL-L01, XL-L02, XL-L03, XL-I01):
 *  - Strict hex validation & `bigint` dynamic-bytes bounds verification on ERC-7751 `WrappedError` (never throws on malformed RPC data).
 *  - Exact `BigInt` fixed-point WAD formatting (`uint128` bit-masked, `<+0.01%` micro-overage display, clean sign formatting).
 *  - Safe `uint40` timestamp masking & `Invalid Date` protection.
 *  - Strict 40-hex-char EVM address validation on 96-byte `SwapHookData(address,bool,bool)` encoding.
 *  - Full 16-bracket seller settlement & locked-buyer regressive relief preview with `lpFeePips` deduction.
 */

export const SituationCode = {
  NONE: 0,
  OFF_HOURS_SOFT_GUARD_CONFIRM: 1,
  REOPEN_AWAITING_FIRST_PRINT: 2,
  ORACLE_FEED_STALE: 3,
  CORPORATE_ACTION_HALT: 4,
  EXACT_OUTPUT_IN_ESCROW_ZONE: 5,
  LENDING_EQUITY_LEG_FROZEN: 6,
  OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED: 7,
  CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED: 8,
  SAME_BLOCK_JIT_LIQUIDITY_BLOCKED: 9,
} as const;

export type SituationCodeValue = (typeof SituationCode)[keyof typeof SituationCode];

export const SITUATION_NAMES: Record<number, string> = {
  0: "NONE",
  1: "OFF_HOURS_SOFT_GUARD_CONFIRM",
  2: "REOPEN_AWAITING_FIRST_PRINT",
  3: "ORACLE_FEED_STALE",
  4: "CORPORATE_ACTION_HALT",
  5: "EXACT_OUTPUT_IN_ESCROW_ZONE",
  6: "LENDING_EQUITY_LEG_FROZEN",
  7: "OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED",
  8: "CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED",
  9: "SAME_BLOCK_JIT_LIQUIDITY_BLOCKED",
};

export const VAULT_16_BRACKETS_UPPER_OFFSET_BPS = [
  500, 1000, 1500, 2500, 4000, 6000, 8000, 10000,
  13000, 16000, 20000, 25000, 30000, 40000, 60000, 250000,
] as const;

export const REGRESSIVE_BUYER_RECOVERY_BPS = [
  5000, 4800, 4500, 4200, 3800, 3500, 3300, 3000,
  2800, 2600, 2400, 2200, 2000, 1800, 1600, 1500,
] as const;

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
  canRetryWithOptIn: boolean;
  requiresExplicitBeneficiary: boolean;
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

/**
 * Exact BigInt fixed-point WAD -> USD string formatter (zero IEEE-754 float precision loss).
 */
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

/**
 * Safely unwraps up to 4 nested layers of Uniswap v4 ERC-7751 `WrappedError(address,bytes4,bytes,bytes)`
 * and decodes `SessionPolicyBlocked(uint8,bool,uint128,uint128,uint40)`. Never throws on malformed input.
 */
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
    // Static head of `(address, bytes4, bytes, bytes)` is 4 * 32 = 128 bytes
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
  const canRetryWithOptIn = situationCode === SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM;
  const requiresExplicitBeneficiary =
    situationCode === SituationCode.OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED;

  const govTagEn = isEmergencyOverride ? " [Emergency Risk Ratchet Active]" : "";
  const govTagZh = isEmergencyOverride ? "【紧急风控收紧状态】" : "";

  let messageEn = "";
  let messageZh = "";

  switch (situationCode) {
    case SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM:
      messageEn = `U.S. stock market closed.${govTagEn} On-chain price ($${currentPriceFormattedUsd}) exceeds the safe off-hours threshold ($${boundPriceFormattedUsd}, ${prem.formatted}). Confirm off-hours premium to trade now, or wait until reopen (${resumeFormattedET}).`;
      messageZh = `美股当前休市${govTagZh}：链上价格（$${currentPriceFormattedUsd}）已超出休市免冻安全线（$${boundPriceFormattedUsd}，溢价 ${prem.formatted}）。如确认接受休市高溢价与波动风险可勾选确认继续，或等待开盘恢复（${resumeFormattedET}）。`;
      break;
    case SituationCode.REOPEN_AWAITING_FIRST_PRINT:
      messageEn = `Market reopen window reached (${resumeFormattedET}). Swaps are paused briefly awaiting the first verified live NYSE/Nasdaq print to protect LPs from stale-price sniping.`;
      messageZh = `已到达美股开盘时间窗口（${resumeFormattedET}），正在等待纽交所/纳斯达克首笔真实成交价上链锚定，预计数秒后自动恢复。`;
      break;
    case SituationCode.ORACLE_FEED_STALE:
      messageEn = `Reference equity oracle feed is stale during active market hours.${govTagEn} Trading paused for safety (${resumeFormattedET}).`;
      messageZh = `交易时段底层股票预言机心跳超时${govTagZh}，为防止故障报价受损已临时暂停交易（${resumeFormattedET}）。`;
      break;
    case SituationCode.CORPORATE_ACTION_HALT:
      messageEn = `Asset trading temporarily halted due to exchange LULD / corporate action or guardian circuit breaker.${govTagEn} Status: ${resumeFormattedET}.`;
      messageZh = `该股票代币因交易所停牌、拆合股公司行动或风控熔断暂停交易${govTagZh}（恢复时间：${resumeFormattedET}）。`;
      break;
    case SituationCode.EXACT_OUTPUT_IN_ESCROW_ZONE:
      messageEn = `Trading in the off-hours escrow/protection zone requires an Exact-Input swap until ${resumeFormattedET}.`;
      messageZh = `休市超额溢价区间交易请切换为“固定输入数量（Exact Input）”模式，以便执行托管或保护锁仓（${resumeFormattedET}）。`;
      break;
    case SituationCode.LENDING_EQUITY_LEG_FROZEN:
      messageEn = `Liquidation paused while underlying equity market is closed until ${resumeFormattedET}.`;
      messageZh = `底层美股休市期间冻结单一股票腿微小误差清算，将于 ${resumeFormattedET} 恢复。`;
      break;
    case SituationCode.OFF_HOURS_ESCROW_BENEFICIARY_REQUIRED:
      messageEn = `Off-hours escrow or buyer protection requires an explicit wallet beneficiary address in SwapHookData so proceeds are never trapped in a router.`;
      messageZh = `休市超额卖出托管或买方锁仓保护需在 SwapHookData 中填入真实收款钱包地址，防止托管凭证落入公共路由合约。`;
      break;
    case SituationCode.CROSS_THRESHOLD_OVERSELL_SPLIT_REQUIRED:
      messageEn = `Single sell order spans from above to below the off-hours safe ceiling ($${boundPriceFormattedUsd}). Set sqrtPriceLimitX96 at $${boundPriceFormattedUsd} or split into two swaps.`;
      messageZh = `单笔卖单从休市免冻线（$${boundPriceFormattedUsd}）上方直接砸穿至下方，请将价格下限设在 $${boundPriceFormattedUsd} 或拆分为两笔交易。`;
      break;
    case SituationCode.SAME_BLOCK_JIT_LIQUIDITY_BLOCKED:
      messageEn = `Same-block JIT liquidity add/remove or LP reserve flush is blocked to protect passive LPs.`;
      messageZh = `禁止同一区块内闪电增减流动性（JIT LP）或抢跑提取捐赠储备金，以保护真实做市商收益。`;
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
    canRetryWithOptIn,
    requiresExplicitBeneficiary,
    messageEn,
    messageZh,
  };
}

/**
 * Encodes `SwapHookData(address beneficiary, bool confirmOffHoursPremium, bool lockForBuyerProtection)` (96 bytes ABI).
 * Note: `beneficiary` must be a non-zero wallet/vault address distinct from the immediate `PoolManager.swap` caller
 * (`sender` / Router / `IUnlockCallback` contract) so escrow receipts never get trapped in a stateless router.
 */
export function encodeSwapHookData(params: {
  beneficiary: string;
  confirmOffHoursPremium: boolean;
  lockForBuyerProtection?: boolean;
}): string {
  if (typeof params.beneficiary !== "string") {
    throw new Error("Beneficiary must be a hex address string");
  }
  const addrClean = strip0x(params.beneficiary.trim()).toLowerCase();
  if (!/^[0-9a-f]{40}$/.test(addrClean) || /^0{40}$/.test(addrClean)) {
    throw new Error(`Invalid non-zero EVM hex address: ${params.beneficiary}`);
  }
  const word0 = addrClean.padStart(64, "0");
  const word1 = (params.confirmOffHoursPremium ? "1" : "0").padStart(64, "0");
  const word2 = (params.lockForBuyerProtection ? "1" : "0").padStart(64, "0");
  return "0x" + word0 + word1 + word2;
}

/**
 * Previews immediate cash, escrowed proceeds, and expected Monday 16-bracket unlock/slash for an off-hours seller.
 */
export function previewSellerOffHoursExit(params: {
  sharesSold: number;
  executionPriceUsd: number;
  safeCeilingUsd: number;
  sellerEscrowRatioBps: number;
  lpFeePips?: number;
  expectedReopenPriceUsd?: number;
}) {
  if (
    params.sharesSold <= 0 ||
    params.executionPriceUsd <= 0 ||
    params.safeCeilingUsd <= 0 ||
    params.sellerEscrowRatioBps < 0 ||
    params.sellerEscrowRatioBps > 10_000
  ) {
    throw new Error("Invalid seller preview parameters");
  }
  const feePips = params.lpFeePips ?? 0;
  if (feePips < 0 || feePips > 1_000_000) {
    throw new Error("Invalid lpFeePips");
  }

  const grossCurveUsd = params.sharesSold * params.executionPriceUsd;
  const lpFeeDeductedUsd = (grossCurveUsd * feePips) / 1_000_000;
  const netPostFeeQuoteUsd = grossCurveUsd - lpFeeDeductedUsd;
  const netExecPriceUsd = netPostFeeQuoteUsd / params.sharesSold;

  if (netExecPriceUsd <= params.safeCeilingUsd) {
    return {
      grossQuoteUsd: Number(grossCurveUsd.toFixed(4)),
      lpFeeDeductedUsd: Number(lpFeeDeductedUsd.toFixed(4)),
      netPostFeeQuoteUsd: Number(netPostFeeQuoteUsd.toFixed(4)),
      immediateCashUsd: Number(netPostFeeQuoteUsd.toFixed(4)),
      escrowedUntilReopenUsd: 0,
      stabilizerBonusImmediateUsd: 0,
      expectedMondayUnlockedUsd: 0,
      expectedMondaySlashedUsd: 0,
    };
  }

  const safePortionUsd = params.sharesSold * params.safeCeilingUsd;
  const excessUsd = netPostFeeQuoteUsd - safePortionUsd;
  const escrowedUntilReopenUsd = (excessUsd * params.sellerEscrowRatioBps) / 10_000;
  const stabilizerBonusImmediateUsd = excessUsd - escrowedUntilReopenUsd;
  const immediateCashUsd = safePortionUsd + stabilizerBonusImmediateUsd;

  let expectedMondayUnlockedUsd = escrowedUntilReopenUsd;
  let expectedMondaySlashedUsd = 0;
  if (typeof params.expectedReopenPriceUsd === "number" && params.expectedReopenPriceUsd > 0) {
    const reopen = params.expectedReopenPriceUsd;
    if (reopen <= params.safeCeilingUsd) {
      expectedMondayUnlockedUsd = 0;
      expectedMondaySlashedUsd = escrowedUntilReopenUsd;
    } else if (reopen < netExecPriceUsd) {
      const verifiedFrac = (reopen - params.safeCeilingUsd) / (netExecPriceUsd - params.safeCeilingUsd);
      expectedMondayUnlockedUsd = escrowedUntilReopenUsd * verifiedFrac;
      expectedMondaySlashedUsd = escrowedUntilReopenUsd - expectedMondayUnlockedUsd;
    }
  }

  return {
    grossQuoteUsd: Number(grossCurveUsd.toFixed(4)),
    lpFeeDeductedUsd: Number(lpFeeDeductedUsd.toFixed(4)),
    netPostFeeQuoteUsd: Number(netPostFeeQuoteUsd.toFixed(4)),
    immediateCashUsd: Number(immediateCashUsd.toFixed(4)),
    escrowedUntilReopenUsd: Number(escrowedUntilReopenUsd.toFixed(4)),
    stabilizerBonusImmediateUsd: Number(stabilizerBonusImmediateUsd.toFixed(4)),
    expectedMondayUnlockedUsd: Number(expectedMondayUnlockedUsd.toFixed(4)),
    expectedMondaySlashedUsd: Number(expectedMondaySlashedUsd.toFixed(4)),
  };
}

/**
 * Previews a locked-share buyer's 16-bracket regressive recovery cap for an off-hours purchase.
 */
export function previewBuyerRegressiveProtection(params: {
  sharesLocked: number;
  executionPriceUsd: number;
  anchorClosePriceUsd: number;
  safeCeilingUsd: number;
  expectedReopenPriceUsd: number;
}) {
  if (params.sharesLocked <= 0 || params.anchorClosePriceUsd <= 0 || params.executionPriceUsd <= params.safeCeilingUsd) {
    return { bracketIndex: 0, regressiveRecoveryRateBps: 0, maxTargetReliefUsd: 0 };
  }
  let topBracket = 0;
  for (let b = 0; b < VAULT_16_BRACKETS_UPPER_OFFSET_BPS.length; b++) {
    const loBps = b === 0 ? 0 : VAULT_16_BRACKETS_UPPER_OFFSET_BPS[b - 1];
    const loUsd = params.anchorClosePriceUsd * (1 + loBps / 10_000);
    if (params.executionPriceUsd > loUsd) {
      topBracket = b;
    } else {
      break;
    }
  }
  const rateBps = REGRESSIVE_BUYER_RECOVERY_BPS[topBracket];
  const floorUsd = Math.max(params.safeCeilingUsd, params.expectedReopenPriceUsd);
  const bubblePerShare = Math.max(0, params.executionPriceUsd - floorUsd);
  const maxTargetReliefUsd = (params.sharesLocked * bubblePerShare * rateBps) / 10_000;

  return {
    bracketIndex: topBracket,
    regressiveRecoveryRateBps: rateBps,
    maxTargetReliefUsd: Number(maxTargetReliefUsd.toFixed(4)),
  };
}
