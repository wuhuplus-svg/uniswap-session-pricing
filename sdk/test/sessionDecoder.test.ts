import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  ERC7751_WRAPPED_ERROR_SELECTOR,
  IHOOKS_BEFORE_SWAP_SELECTOR,
  SESSION_POLICY_BLOCKED_SELECTOR,
  SituationCode,
  decodeSessionRevert,
  encodeSwapHookData,
  previewBuyerRegressiveProtection,
  previewSellerOffHoursExit,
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

describe("Uniswap v4 Session-Aware Pricing Wallet SDK (Audited V2.1)", () => {
  it("verifies exact v4-core selectors and unwraps ERC-7751 WrappedError accurately", () => {
    assert.equal(ERC7751_WRAPPED_ERROR_SELECTOR, "0x90bfb865");
    assert.equal(SESSION_POLICY_BLOCKED_SELECTOR, "0xbf5cf8ca");
    assert.equal(IHOOKS_BEFORE_SWAP_SELECTOR, "0x575e24b4");

    const monReopenUtc = 1791811800n; // Mon Oct 12, 2026 09:30 EDT
    const inner = buildInnerSessionBlockedHex({
      situation: SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM,
      emergency: false,
      currentPriceWad: 132_640000000000000000n,
      boundPriceWad: 31_724000000000000000n,
      resumeTs: monReopenUtc,
    });

    const hookAddr = "0x0000000000000000000000000000000000001ac4";
    const wrapped = wrapInErc7751(hookAddr, IHOOKS_BEFORE_SWAP_SELECTOR, inner);

    const decoded = decodeSessionRevert(wrapped);
    assert.ok(decoded);
    assert.equal(decoded.wasErc7751Wrapped, true);
    assert.equal(decoded.revertingHookAddress, hookAddr);
    assert.equal(decoded.hookCallbackSelector, IHOOKS_BEFORE_SWAP_SELECTOR);
    assert.equal(decoded.situationCode, SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM);
    assert.equal(decoded.canRetryWithOptIn, true);
    assert.ok(decoded.premiumOverBoundBps > 31000n);
    assert.ok(decoded.resumeFormattedET.includes("09:30 ET"));
  });

  it("handles malformed hex, truncated WrappedError, dirty uint40 bits, and micro-overages safely", () => {
    // Non-hex garbage & odd nibble lengths never throw
    assert.equal(decodeSessionRevert("0xbf5cf8caZZZZ"), null);
    assert.equal(decodeSessionRevert("0xbf5cf8ca0"), null);

    // Truncated WrappedError payload returns null instead of partial silent decode
    const inner = buildInnerSessionBlockedHex({
      situation: SituationCode.ORACLE_FEED_STALE,
      emergency: true,
      currentPriceWad: 31_501000000000000000n,
      boundPriceWad: 31_500000000000000000n,
      resumeTs: 0n,
    });
    const wrapped = wrapInErc7751(
      "0x0000000000000000000000000000000000001ac4",
      IHOOKS_BEFORE_SWAP_SELECTOR,
      inner
    );
    assert.equal(decodeSessionRevert(wrapped.slice(0, 340)), null);

    // Micro-overage ($31.501 vs $31.500) displays `<+0.01%` and 0 resumeTs displays `Pending announcement`
    const micro = buildInnerSessionBlockedHex({
      situation: SituationCode.OFF_HOURS_SOFT_GUARD_CONFIRM,
      emergency: false,
      currentPriceWad: 31_501000000000000000n,
      boundPriceWad: 31_500000000000000000n,
      resumeTs: 0n,
    });
    const decMicro = decodeSessionRevert(micro);
    assert.ok(decMicro);
    assert.equal(decMicro.premiumFormatted, "<+0.01%");
    assert.equal(decMicro.resumeFormattedET, "Pending announcement");

    // Dirty high bits in word 4 (`0xff..ff`) do not throw RangeError
    const dirtyTs = buildInnerSessionBlockedHex({
      situation: SituationCode.CORPORATE_ACTION_HALT,
      emergency: true,
      currentPriceWad: 28_840000000000000000n,
      boundPriceWad: 28_840000000000000000n,
      resumeTs: (1n << 200n) | 0xffffffffffn,
    });
    const decDirty = decodeSessionRevert(dirtyTs);
    assert.ok(decDirty);
    assert.equal(decDirty.isEmergencyOverride, true);
  });

  it("validates hex addresses in 96-byte SwapHookData and models 16-bracket seller & buyer previews", () => {
    assert.throws(() =>
      encodeSwapHookData({
        beneficiary: "0xGGGG111122223333444455556666777788889999",
        confirmOffHoursPremium: true,
      })
    );
    assert.throws(() =>
      encodeSwapHookData({
        beneficiary: "0x0000000000000000000000000000000000000000",
        confirmOffHoursPremium: true,
      })
    );

    const hookData = encodeSwapHookData({
      beneficiary: "0x111122223333444455556666777788889999aAaA",
      confirmOffHoursPremium: true,
      lockForBuyerProtection: true,
    });
    assert.equal(hookData.length, 2 + 192); // 96 bytes ABI

    const sellerPrev = previewSellerOffHoursExit({
      sharesSold: 100,
      executionPriceUsd: 100,
      safeCeilingUsd: 31.5,
      sellerEscrowRatioBps: 8000,
      lpFeePips: 100_000, // 10% dynamic surge LP fee -> $90 net post-fee
      expectedReopenPriceUsd: 55,
    });
    assert.equal(sellerPrev.lpFeeDeductedUsd, 1000);
    assert.equal(sellerPrev.netPostFeeQuoteUsd, 9000);
    assert.ok(sellerPrev.expectedMondayUnlockedUsd > 0);
    assert.ok(sellerPrev.expectedMondaySlashedUsd > 0);

    const mildBuyer = previewBuyerRegressiveProtection({
      sharesLocked: 100,
      executionPriceUsd: 34,
      anchorClosePriceUsd: 30,
      safeCeilingUsd: 31.5,
      expectedReopenPriceUsd: 30,
    });
    const fomoBuyer = previewBuyerRegressiveProtection({
      sharesLocked: 100,
      executionPriceUsd: 132.64,
      anchorClosePriceUsd: 28.84,
      safeCeilingUsd: 31.724,
      expectedReopenPriceUsd: 29.1,
    });
    assert.ok(mildBuyer.regressiveRecoveryRateBps > fomoBuyer.regressiveRecoveryRateBps);
    assert.equal(fomoBuyer.regressiveRecoveryRateBps, 1800); // B13 = 18%
  });
});
