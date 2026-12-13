// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title NYSECalendar
/// @notice Pure on-chain US Eastern Time (EST/EDT with automatic DST transition) and
///         year-aware NYSE trading session + holiday/early-close bitmap calculator.
/// @dev Remediates SC-M01 (multi-year rollover & New Year's Day default) and SC-I01 (13:00-17:00 ET early-close extended window).
library NYSECalendar {
    uint256 internal constant SECONDS_PER_DAY = 86_400;
    uint256 internal constant SECONDS_PER_HOUR = 3_600;
    uint256 internal constant SECONDS_PER_MINUTE = 60;

    // Minutes from midnight Eastern Time
    uint256 internal constant PRE_MARKET_OPEN_MIN = 4 * 60;              // 04:00 ET
    uint256 internal constant REGULAR_OPEN_MIN = 9 * 60 + 30;            // 09:30 ET
    uint256 internal constant EARLY_CLOSE_MIN = 13 * 60;                 // 13:00 ET (half-days)
    uint256 internal constant REGULAR_CLOSE_MIN = 16 * 60;               // 16:00 ET
    uint256 internal constant EARLY_POST_MARKET_CLOSE_MIN = 17 * 60;     // 17:00 ET (half-day post-market)
    uint256 internal constant POST_MARKET_CLOSE_MIN = 20 * 60;           // 20:00 ET

    struct YearBitmaps {
        bool configured;
        uint256 holidayLow;
        uint256 holidayHigh;
        uint256 earlyCloseLow;
        uint256 earlyCloseHigh;
    }

    enum CalendarWindow {
        REGULAR,
        EXTENDED,
        CLOSED
    }

    /// @notice Civil date conversion from days since 1970-01-01 (Howard Hinnant algorithm)
    function daysToDate(uint256 _days) internal pure returns (uint256 year, uint256 month, uint256 day) {
        uint256 z = _days + 719468;
        uint256 era = z / 146097;
        uint256 doe = z - era * 146097;
        uint256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        year = yoe + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        day = doy - (153 * mp + 2) / 5 + 1;
        month = mp < 10 ? mp + 3 : mp - 9;
        if (month <= 2) {
            year += 1;
        }
    }

    /// @notice Inverse civil date -> days since 1970-01-01
    function dateToDays(uint256 year, uint256 month, uint256 day) internal pure returns (uint256) {
        uint256 y = month <= 2 ? year - 1 : year;
        uint256 era = y / 400;
        uint256 yoe = y - era * 400;
        uint256 m = month > 2 ? month - 3 : month + 9;
        uint256 doy = (153 * m + 2) / 5 + day - 1;
        uint256 doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        return era * 146097 + doe - 719468;
    }

    /// @notice Day of week: 0 = Sunday, 1 = Monday, ..., 6 = Saturday
    function dayOfWeek(uint256 _days) internal pure returns (uint256) {
        return (_days + 4) % 7;
    }

    /// @notice Day of year (0-indexed: Jan 1 = 0 .. Dec 31 = 364/365)
    function dayOfYear(uint256 year, uint256 month, uint256 day) internal pure returns (uint256) {
        return dateToDays(year, month, day) - dateToDays(year, 1, 1);
    }

    /// @notice Returns true if UTC timestamp falls inside US Daylight Saving Time (EDT = UTC-4)
    function isEasternDST(uint256 utcTimestamp) internal pure returns (bool) {
        (uint256 year,,) = daysToDate(utcTimestamp / SECONDS_PER_DAY);

        // 2nd Sunday of March at 07:00 UTC (02:00 EST)
        uint256 mar1Days = dateToDays(year, 3, 1);
        uint256 mar1Dow = dayOfWeek(mar1Days);
        uint256 firstSunMarOffset = (7 - mar1Dow) % 7;
        uint256 dstStartUtc = (mar1Days + firstSunMarOffset + 7) * SECONDS_PER_DAY + 7 * SECONDS_PER_HOUR;

        // 1st Sunday of November at 06:00 UTC (02:00 EDT)
        uint256 nov1Days = dateToDays(year, 11, 1);
        uint256 nov1Dow = dayOfWeek(nov1Days);
        uint256 firstSunNovOffset = (7 - nov1Dow) % 7;
        uint256 dstEndUtc = (nov1Days + firstSunNovOffset) * SECONDS_PER_DAY + 6 * SECONDS_PER_HOUR;

        return utcTimestamp >= dstStartUtc && utcTimestamp < dstEndUtc;
    }

    /// @notice Returns offset in seconds from Eastern Time back to UTC (4h during EDT, 5h during EST)
    function easternOffsetSeconds(uint256 utcTimestamp) internal pure returns (uint256) {
        return (isEasternDST(utcTimestamp) ? 4 : 5) * SECONDS_PER_HOUR;
    }

    /// @notice Checks if a day-of-year (0..365) is flagged in a packed 384-bit bitmap
    function isDayFlagged(uint256 lowBitmap, uint256 highBitmap, uint256 doy) internal pure returns (bool) {
        if (doy < 256) {
            return (lowBitmap & (uint256(1) << doy)) != 0;
        }
        return (highBitmap & (uint256(1) << (doy - 256))) != 0;
    }

    /// @notice Checks whether `(year, doy, dow)` is an NYSE holiday using `YearBitmaps` + built-in Jan 1 fallback
    function isHolidayForYear(
        uint256 targetYear,
        uint256 doy,
        uint256 dow,
        uint256 curYear,
        YearBitmaps memory curBm,
        YearBitmaps memory nextBm
    ) internal pure returns (bool) {
        // Built-in universal NYSE rule: Jan 1 (or Monday Jan 2 if Jan 1 was Sunday) is ALWAYS closed
        if (doy == 0 && dow >= 1 && dow <= 5) return true;
        if (doy == 1 && dow == 1) return true;

        if (targetYear == curYear && curBm.configured) {
            return isDayFlagged(curBm.holidayLow, curBm.holidayHigh, doy);
        }
        if (targetYear == curYear + 1 && nextBm.configured) {
            return isDayFlagged(nextBm.holidayLow, nextBm.holidayHigh, doy);
        }
        return false;
    }

    /// @notice Evaluates NYSE calendar window at `utcTimestamp` with year-bound current & next-year bitmaps
    function classifyTimestamp(
        uint256 utcTimestamp,
        YearBitmaps memory curYearBm,
        YearBitmaps memory nextYearBm
    )
        internal
        pure
        returns (
            CalendarWindow window,
            uint40 currentDayRegularOpenUtc,
            uint40 nextRegularOpenUtc
        )
    {
        uint256 offset = easternOffsetSeconds(utcTimestamp);
        uint256 etShifted = utcTimestamp - offset;
        uint256 etDays = etShifted / SECONDS_PER_DAY;
        uint256 minuteOfDay = (etShifted % SECONDS_PER_DAY) / SECONDS_PER_MINUTE;

        (uint256 year, uint256 month, uint256 day) = daysToDate(etDays);
        uint256 dow = dayOfWeek(etDays);
        uint256 doy = dayOfYear(year, month, day);

        bool isWeekend = (dow == 0 || dow == 6);
        bool isHoliday = isHolidayForYear(year, doy, dow, year, curYearBm, nextYearBm);
        bool isEarlyClose =
            curYearBm.configured && isDayFlagged(curYearBm.earlyCloseLow, curYearBm.earlyCloseHigh, doy);

        uint256 regularCloseMin = isEarlyClose ? EARLY_CLOSE_MIN : REGULAR_CLOSE_MIN;
        uint256 postCloseMin = isEarlyClose ? EARLY_POST_MARKET_CLOSE_MIN : POST_MARKET_CLOSE_MIN;

        // Compute 09:30 ET in UTC for today accurately even on DST transition Sundays
        uint256 openProbeUtc = etDays * SECONDS_PER_DAY + REGULAR_OPEN_MIN * SECONDS_PER_MINUTE + 5 * SECONDS_PER_HOUR;
        uint256 openOffset = easternOffsetSeconds(openProbeUtc);
        currentDayRegularOpenUtc =
            uint40(etDays * SECONDS_PER_DAY + REGULAR_OPEN_MIN * SECONDS_PER_MINUTE + openOffset);

        if (isWeekend || isHoliday) {
            window = CalendarWindow.CLOSED;
        } else if (minuteOfDay >= REGULAR_OPEN_MIN && minuteOfDay < regularCloseMin) {
            window = CalendarWindow.REGULAR;
        } else if (
            (minuteOfDay >= PRE_MARKET_OPEN_MIN && minuteOfDay < REGULAR_OPEN_MIN)
                || (minuteOfDay >= regularCloseMin && minuteOfDay < postCloseMin)
        ) {
            window = CalendarWindow.EXTENDED;
        } else {
            window = CalendarWindow.CLOSED;
        }

        // Compute next regular session 09:30 ET timestamp across weekends & year boundaries
        if (!isWeekend && !isHoliday && minuteOfDay < REGULAR_OPEN_MIN) {
            nextRegularOpenUtc = currentDayRegularOpenUtc;
        } else {
            for (uint256 step = 1; step <= 10; step++) {
                uint256 candDays = etDays + step;
                uint256 candDow = dayOfWeek(candDays);
                if (candDow == 0 || candDow == 6) continue;
                (uint256 cy, uint256 cm, uint256 cd) = daysToDate(candDays);
                uint256 cdoy = dayOfYear(cy, cm, cd);
                if (isHolidayForYear(cy, cdoy, candDow, year, curYearBm, nextYearBm)) continue;

                uint256 candProbeUtc =
                    candDays * SECONDS_PER_DAY + REGULAR_OPEN_MIN * SECONDS_PER_MINUTE + 5 * SECONDS_PER_HOUR;
                uint256 candOffset = easternOffsetSeconds(candProbeUtc);
                nextRegularOpenUtc =
                    uint40(candDays * SECONDS_PER_DAY + REGULAR_OPEN_MIN * SECONDS_PER_MINUTE + candOffset);
                break;
            }
        }
    }
}
