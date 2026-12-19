#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <math.h>

// Keep the clock that scheduled this card, even in the outro where there is
// no next wake. A later report can be a seek, including while paused.
typedef struct {
    long positionMs;
    double sampledAt;
    double rate;
} SGPortCueClock;

static inline bool SGPortCueMoved(SGPortCueClock clock, double now, long positionMs) {
    if (clock.positionMs < 0 || positionMs < 0) return (clock.positionMs < 0) != (positionMs < 0);
    if (clock.rate == 0) return positionMs != clock.positionMs;
    double expected = clock.positionMs + (now - clock.sampledAt) * clock.rate * 1000.;
    double drift = positionMs - expected;
    return drift <= -50. || drift >= 50.;
}

// Do not leave sung text on an instrumental. A short tail lets the last
// syllable settle unless another voice takes over first.
static inline long SGPortTraceEnd(long wordEnd, long nextLead) {
    long tail = wordEnd + 240;
    return nextLead >= 0 && nextLead < tail ? nextLead : tail;
}

static inline double SGPortTraceProgress(double ms, double start, double end) {
    if (ms <= start || end <= start) return 0;
    return ms >= end ? 1 : (ms - start) / (end - start);
}

// Allow half a second of clean tail before iOS could replay a finished
// line. Split sustained vocals evenly to avoid a tiny last clip. A slice
// boundary changes the artwork ID, never the word clock or the fade.
static inline long SGPortTraceSliceEnd(long start, long end, long position, double rate) {
    if (position < start || position >= end || !isfinite(rate) || rate <= 0) return -1;
    int64_t length = end - start;
    if (length <= 7500. * rate) return end;
    if (7500. * rate < 1) return -1;
    // Use integer milliseconds. Floating division at an exact boundary can
    // round back into the previous slice and return the same wake twice.
    int64_t slices = 1 + (length - 1) / (int64_t)(7500. * rate);
    int64_t next = 1 + (position - start) * slices / length;
    return start + (long)((next * length + slices - 1) / slices);
}

// iOS may wait before requesting the movie. Avoid offering a burst of
// text if the request or encoder has already missed the phrase.
static inline bool SGPortTraceFresh(SGPortCueClock clock, double now, long endMs) {
    double age = now - clock.sampledAt;
    if (!isfinite(clock.rate) || clock.rate <= 0 || !(age >= 0 && age <= .55)) return false;
    return (endMs - clock.positionMs) / (1000. * clock.rate) - age >= .85;
}

static inline double SGPortTraceWake(long position, double rate, long nextLead, long sliceEnd) {
    if (!isfinite(rate) || rate <= 0) return -1;
    long next = nextLead;
    if (sliceEnd >= 0 && sliceEnd > position && (next < 0 || sliceEnd < next)) next = sliceEnd;
    return next >= 0 && next > position ? (next - position) / (rate * 1000.) : -1;
}

// 0.0.2 per-cue cards. The caller supplies the lead chosen by SGKaraokeLeadLine.
// A still card changes only when the lead changes or a gap or outro begins.
typedef struct {
    bool resting;
    long delayMs;
} SGPortCue;

static inline SGPortCue SGPortCueAt(long position, bool hasLine, long sungEnd,
                                    bool hasNext, long nextStart, long breakMs) {
    long change = hasNext ? nextStart : position;
    bool resting = !hasLine;
    if (hasLine && (!hasNext || nextStart - sungEnd > 2 * breakMs)) {
        // Use the whole gap so the previous line stays hidden until the next one.
        long restAt = sungEnd + breakMs + 1;
        resting = position >= restAt;
        if (!resting) change = restAt;
    } else if (hasLine && nextStart < sungEnd) {
        // The earlier voice keeps the lead throughout an overlap.
        change = sungEnd;
    }
    return (SGPortCue){resting, change > position ? change - position : -1};
}
