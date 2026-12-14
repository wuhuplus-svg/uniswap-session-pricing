import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  ERC7751_WRAPPED_ERROR_SELECTOR,
  IHOOKS_BEFORE_SWAP_SELECTOR,
  SESSION_POLICY_BLOCKED_SELECTOR,
  SituationCode,
  decodeSessionRevert,
  encodeSwapHookData,
  predictPeerReturn2x2,
  previewContinuousPathFee,
  type PeerMemberSpec,
} from "../src/sessionDecoder.ts";

function padWordHex(val: bigint | string): string {
  if (typeof val === "bigint") {
    return val.toString(16).padStart(64, "0");
  }
  return val.replace(/^0x/, "").padStart(64, "0");
}

function buildInnerSessionBlockedHex(params: {
  situation: number;
  emergency: boolean;
  currentPriceWad: bigint;
  boundPriceWad: bigint;
  resumeTs: bigint;
}): string {
  return (
    SESSION_POLICY_BLOCKED_SELECTOR +
    padWordHex(BigInt(params.situation)) +
    padWordHex(params.emergency ? 1n : 0n) +
    padWordHex(params.currentPriceWad) +
    padWordHex(params.boundPriceWad) +
    padWordHex(params.resumeTs)
  );
}

function wrapInErc7751(
  targetHook: string,
  hookCallbackSelector: string,
  innerErrorHex: string
): string {
  const innerClean = innerErrorHex.replace(/^0x/, "");
  const innerByteLen = innerClean.length / 2;
  const paddedInnerLenChars = Math.ceil(innerClean.length / 64) * 64;
  const innerPadded = innerClean.padEnd(paddedInnerLenChars, "0");

  const targetWord = targetHook.replace(/^0x/, "").toLowerCase().padStart(64, "0");
  const selectorWord = hookCallbackSelector.replace(/^0x/, "").toLowerCase().padEnd(64, "0");
  const offsetReasonWord = padWordHex(0x80n);
  const offsetDetailsWord = padWordHex(BigInt(0xa0 + paddedInnerLenChars / 2));
  const reasonLenWord = padWordHex(BigInt(innerByteLen));
  const detailsLenWord = padWordHex(4n);
  const detailsDataWord = "e65af6a0".padEnd(64, "0");

  return (
    ERC7751_WRAPPED_ERROR_SELECTOR +
    targetWord +
    selectorWord +
    offsetReasonWord +
    offsetDetailsWord +
    reasonLenWord +
    innerPadded +
    detailsLenWord +
    detailsDataWord
  );
}

describe("Uniswap v4 Session-Aware Continuous Peer-Fee SDK (Zero-Custody V3.1)", () => {
  it("verifies exact v4-core selectors and unwraps ERC-7751 WrappedError accurately", () => {
    assert.equal(ERC7751_WRAPPED_ERROR_SELECTOR, "0x90bfb865");
    assert.equal(SESSION_POLICY_BLOCKED_SELECTOR, "0xbf5cf8ca");
    assert.equal(IHOOKS_BEFORE_SWAP_SELECTOR, "0x575e24b4");

    const monReopenUtc = 1791811800n; // Mon Oct 12, 2026 09:30 EDT
    const inner = buildInnerSessionBlockedHex({
      situation: SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED,
      emergency: false,
      currentPriceWad: 105_360000000000000000n, // NBIS $105.36 (+25%)
      boundPriceWad: 85_070000000000000000n,    // Sector predicted fair $85.07
      resumeTs: monReopenUtc,
    });

    const hookAddr = "0x00000000000000000000000000000000000015c0";
    const wrapped = wrapInErc7751(hookAddr, IHOOKS_BEFORE_SWAP_SELECTOR, inner);

    const decoded = decodeSessionRevert(wrapped);
    assert.ok(decoded);
    assert.equal(decoded.wasErc7751Wrapped, true);
    assert.equal(decoded.revertingHookAddress, hookAddr);
    assert.equal(decoded.hookCallbackSelector, IHOOKS_BEFORE_SWAP_SELECTOR);
    assert.equal(decoded.situationCode, SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED);
    assert.equal(decoded.canRetryWithoutFeeCap, true);
    assert.ok(decoded.premiumOverBoundBps > 2300n);
    assert.ok(decoded.resumeFormattedET.includes("09:30 ET"));
  });

  it("handles malformed hex, truncated WrappedError, dirty uint40 bits, and +/- micro-deltas safely", () => {
    assert.equal(decodeSessionRevert("0xbf5cf8caZZZZ"), null);
    assert.equal(decodeSessionRevert("0xbf5cf8ca0"), null);

    const inner = buildInnerSessionBlockedHex({
      situation: SituationCode.ORACLE_FEED_STALE,
      emergency: true,
      currentPriceWad: 84_301000000000000000n,
      boundPriceWad: 84_300000000000000000n,
      resumeTs: 0n,
    });
    const wrapped = wrapInErc7751(
      "0x00000000000000000000000000000000000015c0",
      IHOOKS_BEFORE_SWAP_SELECTOR,
      inner
    );
    assert.equal(decodeSessionRevert(wrapped.slice(0, 340)), null);

    const microPos = buildInnerSessionBlockedHex({
      situation: SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED,
      emergency: false,
      currentPriceWad: 84_301000000000000000n,
      boundPriceWad: 84_300000000000000000n,
      resumeTs: 0n,
    });
    const decMicroPos = decodeSessionRevert(microPos);
    assert.ok(decMicroPos);
    assert.equal(decMicroPos.premiumFormatted, "<+0.01%");
    assert.equal(decMicroPos.resumeFormattedET, "Pending announcement");

    const microNeg = buildInnerSessionBlockedHex({
      situation: SituationCode.OFF_HOURS_MAX_FEE_EXCEEDED,
      emergency: false,
      currentPriceWad: 84_299000000000000000n,
      boundPriceWad: 84_300000000000000000n,
      resumeTs: 0n,
    });
    const decMicroNeg = decodeSessionRevert(microNeg);
    assert.ok(decMicroNeg);
    assert.equal(decMicroNeg.premiumFormatted, "<-0.01%");

    const dirtyTs = buildInnerSessionBlockedHex({
      situation: SituationCode.CORPORATE_ACTION_HALT,
      emergency: true,
      currentPriceWad: 84_290000000000000000n,
      boundPriceWad: 84_290000000000000000n,
      resumeTs: (1n << 200n) | 0xffffffffffn,
    });
    const decDirty = decodeSessionRevert(dirtyTs);
    assert.ok(decDirty);
    assert.equal(decDirty.isEmergencyOverride, true);
  });

  it("encodes 64-byte SwapHookData, guards NaN/bounds, and verifies Softplus log-price additivity", () => {
    assert.throws(() => encodeSwapHookData({ enforceMaxFeeGuard: true, maxAcceptableFeePips: -1 }));
    assert.throws(() => encodeSwapHookData({ enforceMaxFeeGuard: true, maxAcceptableFeePips: 1_500_000 }));

    const hookData = encodeSwapHookData({ enforceMaxFeeGuard: true, maxAcceptableFeePips: 25_000 });
    assert.equal(hookData.length, 2 + 128); // 64 bytes ABI

    const curve = {
      minFeePips: 100,
      normalFeePips: 500,
      maxSurgeFeePips: 500_000,
      slopeK: 1.35,
      sectorDriftGammaPips: 3500,
      driftScale: 0.2,
    };

    assert.throws(() => previewContinuousPathFee(curve, Number.NaN, 1.0, 0));
    assert.throws(() => previewContinuousPathFee({ ...curve, maxSurgeFeePips: 1_000_000 }, 0, 1.0, 0));

    // Exact equilibrium identity at u = 0, peerHat = 0 -> 500 pips (5.00 bps)
    const eq = previewContinuousPathFee(curve, 0, 0, 0);
    assert.equal(eq.pathAvgFeePips, 500);
    assert.equal(eq.endMarginalFeePips, 500);

    // Log-price antiderivative additivity across [0, 5.58]: 1 swap vs weighted sum of [0, 2.5] + [2.5, 5.58]
    const full = previewContinuousPathFee(curve, 0, 5.58, 0.01);
    const leg1 = previewContinuousPathFee(curve, 0, 2.5, 0.01);
    const leg2 = previewContinuousPathFee(curve, 2.5, 5.58, 0.01);
    const weighted = Math.round((leg1.pathAvgFeePips * 2.5 + leg2.pathAvgFeePips * 3.08) / 5.58);
    assert.ok(Math.abs(full.pathAvgFeePips - weighted) <= 1);

    // Mean-reversion discount when selling back toward equilibrium (u < 0)
    const arb = previewContinuousPathFee(curve, -5.0, -2.5, 0);
    assert.ok(arb.pathAvgFeePips < 150);
  });

  it("mirrors 2x2 Woodbury-Kalman peer predictor and excludeSelf lending isolation", () => {
    const members: PeerMemberSpec[] = [
      {
        advWeight: 0.0328653,
        factor1Loading: 0.040783,
        factor2Loading: 0.0245919,
        totalVar: 0.0030645,
        idioVar: 0.0007965,
        residScaleSigma: 0.0398783,
        effectiveDepthUsd: 450_000,
      },
      {
        advWeight: 0.4960827,
        factor1Loading: 0.0399997,
        factor2Loading: -0.0053559,
        totalVar: 0.0018679,
        idioVar: 0.0003736,
        residScaleSigma: 0.029943,
        effectiveDepthUsd: 8_000_000,
      },
      {
        advWeight: 0.1839386,
        factor1Loading: 0.0224642,
        factor2Loading: 0.0108567,
        totalVar: 0.0009369,
        idioVar: 0.0003144,
        residScaleSigma: 0.0230718,
        effectiveDepthUsd: 4_000_000,
      },
    ];

    const r25 = Math.log(1.25);
    // 1. NBIS solo +25% pump: excludeSelf peerOnlyHat is strictly 0, and posterior hat is tiny (< 1%)
    assert.equal(predictPeerReturn2x2(members, [r25, 0, 0], 0, 1_000_000, 0.12, true), 0);
    const nbisSoloHat = predictPeerReturn2x2(members, [r25, 0, 0], 0, 1_000_000, 0.12, false);
    assert.ok(nbisSoloHat > 0 && nbisSoloHat < 0.01);

    // 2. NVDA +25% & AMD +15% bellwether rally strongly lifts NBIS predicted fair return (> +14%)
    const nbisPeerLifted = predictPeerReturn2x2(members, [0, r25, Math.log(1.15)], 0, 1_000_000, 0.12, true);
    assert.ok(nbisPeerLifted > 0.14);

    // 3. Rejects NaN in PeerMemberSpec or returnsVec (fixes R2-LOW-02)
    assert.throws(() => predictPeerReturn2x2(members, [Number.NaN, 0, 0], 0));
    assert.throws(() =>
      predictPeerReturn2x2([{ ...members[0], advWeight: Number.NaN }, members[1], members[2]], [0, 0, 0], 0)
    );
  });
});
