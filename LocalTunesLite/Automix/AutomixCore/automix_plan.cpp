// AutomixCore - planner (see automix_core.h). Chooses WHERE to leave the outgoing song, WHERE to enter the incoming one and WHICH
// transition to use, from the songs' analysis (beat grid, bars, sections, loudness / drum / vocal curves, key).
#include "automix_core.h"
#include "automix_internal.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <string>
#include <vector>

using namespace amc;

namespace {

template <class T> T clampv(T x, T lo, T hi) { return x < lo ? lo : (x > hi ? hi : x); }

const double kSearchWindow = 1.0e9;     // the exit is searched in the last kSearchWindow seconds of the music
const double kEarliestFrac = 0.0;     // never leave before 45 % of the song

// ---------------------------------------------------------------------------------------------
// Everything that decides WHICH style a pair gets. Costs of every style live on one scale (lower = better); the planner keeps the cheapest
// among the styles that are allowed. They are heuristics: tune them from the log ("PLAN WHY" prints every style's cost and the measurements).
// ---------------------------------------------------------------------------------------------
namespace tune {
const double kRejectCost = 6.0;
const double kMinBeatClarity = 1.3;

// ---- tempo: how a tempo gap is shared. The outgoing song leaves anyway, so it takes most of the change; the incoming song has to glide back
//      to its own tempo while it is the main song, so its share is smaller. cost = kStretchA * ln(vA)^2 + kStretchB * ln(rhoB)^2
const double kShareA = 0.66;              // share of the log tempo gap taken by the outgoing song (when it fits within the limits below)
const double kMaxStretchA = 0.14;         // |ln vA| limit (about 13 %)
const double kMaxStretchB = 0.08;         // |ln rhoB| limit (about 7 %)
const double kStretchA = 150.0, kStretchB = 330.0;
const double kRampMinStretch = 0.012;     // below this the outgoing song is not stretched at all

// ---- vocals
const double kVocalClash = 0.55;          // both songs' vocal level above this at once = vocals on top of each other

// ---- blend costs: base + vocal * v - perfect * match + key terms
const double kLongBase = -1.3, kLongVocal = 2.6,  kLongPerfect = 1.6, kLongKey = 0.9;
const double kBlendBase = -0.1, kBlendVocal = 1.2, kBlendKey = 0.45;
const double kShortBase = 0.6, kShortVocal = 0.15, kShortKey = 0.1;
const double kPerfectTempoSpan = 0.04;

// ---- when does a beat-matched pair get a bridge / show style INSTEAD of the plain blend?
const double kProblemVocal = 0.90;        // vocals on both sides no longer force a trick: the short blend and the vocal-aware costs handle them
const double kProblemClash = 3.5;         // a key clash is handled by EQ / filter in the blend; only a really hostile clash goes elsewhere
const double kProblemStretch = 0.20;      // total tempo gap above this goes to a bridge      // total tempo gap above this (about 9 %)

// ---- entry / exit
const double kMaxEntrySkip = 1.0e9;        // the new song is entered at most this many seconds after its music starts
const double kEntrySkipCost = 0.008;
const double kNoEntryLastSeconds = 40.0;   // the new song is never entered (or blended into) within its last 40 seconds
const double kFreeEndPull = 0.03, kFreeEndGrace = 40.0;
const double kEarlyExitPull = 0.008, kEarlyExitGrace = 30.0;   // cost per second the exit is earlier than kEarlyExitGrace before the end of the music (all styles)
const double kEnergyGap = 0.10;
const double kSectionBonus = 0.9;         // exit at a section end / entry at a section start
const double kEnergetic = 8.0;            // "energetic exit" on the 0...12 scale

// ---- bridge / show styles
const double kBridgeBase = 0.3, kBridgeGlide = 3.0, kBridgeMaxGlide = 0.20;   // |ln(tempo ratio)| the loop may glide through (about 22 %: a stretch the ear takes as a slow-down, not a wobble)
// The loop bridge is a promise: a build-up the listener hears as "a drop is coming". It is only built when the new song can keep that promise.
const double kBridgeMinEntryEnergy = 6.0;   // new song's first 4 s on the 0...12 scale: a quiet entry never gets a build-up
const double kBridgeMinRise = 3.0;          // dB the new song must rise at its cue (or start from nothing)
const double kBridgeMinExitEnergy = 6.0;    // the loop is a bar of a song that is still going
const double kBridgeMinBeatQ = 0.35;        // both songs' beat grids must be clearly better than the bare minimum
const double kBridgeMaxVocal = 0.50;        // a bar with a vocal line sounds chopped when it repeats
const double kBridgeMinPerc = -26.0;        // the loop must carry drums (dB, drum curve)
const double kBridgeImpactRise = 5.0;       // impact only when the new song really hits harder at the cue
// SLOW_FADE (loud / drum-heavy exit into a soft entry): the old song is stretched slower under a closing filter while the soft song rises
const double kSlowBase = -0.30, kSlowMinDrop = 2.5, kSlowMinPercDrop = 6.0, kSlowMinExit = 5.0;
const double kSlowProblemDrop = 4.5;        // a beat-matched blend from a loud song into a much softer one is treated as a problem pair
const double kStutterBase = -0.35, kStutterMinVocal = 0.40, kStutterMinPerc = -24.0;
const double kSpinBase = 0.30, kSpinMismatch = 0.7;
const double kRiserBase = -0.35, kRiserMismatch = 0.45;
const double kWashBase = 0.15, kWashMismatch = 0.9;
const double kTapeBase = 0.35, kTapeMismatch = 0.6;
const double kLoopBase = -0.45, kLoopVocal = 0.7;
const double kCutBase = 0.95, kCutExtra = 0.5;
const double kEchoBase = 0.75, kEchoMismatch = 0.55;
const double kFilterBase = 0.55, kSoftBase = 0.65, kSoftCalm = 1.8;
const double kMaxTempoGapCut = 0.06;
const double kVarietyPenalty = 0.45;      // same style as the previous transition
}  // namespace tune

// ---------------------------------------------------------------------------------------------
// Song model for the planner
// ---------------------------------------------------------------------------------------------
struct Curve {
    const uint8_t* d = nullptr;
    int n = 0;
    double step = AM_CURVE_STEP;
    double mean(double a, double b, double dflt) const {
        if (!d || n <= 0 || step <= 0 || b <= a) return dflt;
        int i0 = std::max(0, (int)std::floor(a / step));
        int i1 = std::min(n - 1, (int)std::ceil(b / step) - 1);
        if (i1 < i0) return dflt;
        double s = 0;
        for (int i = i0; i <= i1; i++) s += (double)d[i] - 64.0;
        return s / (i1 - i0 + 1);
    }
    // 0...255 curves (vocal) scaled to 0...1
    double mean01(double a, double b, double dflt) const {
        if (!d || n <= 0 || step <= 0 || b <= a) return dflt;
        int i0 = std::max(0, (int)std::floor(a / step));
        int i1 = std::min(n - 1, (int)std::ceil(b / step) - 1);
        if (i1 < i0) return dflt;
        double s = 0;
        for (int i = i0; i <= i1; i++) s += (double)d[i] / 255.0;
        return s / (i1 - i0 + 1);
    }
};

struct Sec { double t0, t1, e, v, p; int kind; };

struct Song {
    std::vector<double> t;
    std::vector<int> bars;
    std::vector<char> isBar;
    double dur = 0, mStart = 0, mEnd = 0, clarity = 0, keyConf = 0, tempoConf = 0;
    int key = -1;
    Curve full, low, mid, high, perc, vocal;
    std::vector<Sec> sec;
    int n() const { return (int)t.size(); }
    int nb() const { return (int)bars.size(); }
    double at(double x) const {
        int i = (int)std::floor(x);
        double f = x - i;
        if (i < 0) return t.front() + x * (t.size() > 1 ? (t[1] - t[0]) : 0.5);
        if (i >= n() - 1) return t.back();
        return t[(size_t)i] * (1 - f) + t[(size_t)i + 1] * f;
    }
    // seconds per bar around beat i
    double barLen(int i) const {
        int a = std::max(0, i - 2), b = std::min(n() - 1, i + 2);
        return b > a ? (t[(size_t)b] - t[(size_t)a]) / (b - a) * 4.0 : 2.0;
    }
    // distance (seconds) from time x to the nearest section boundary, and the kind of the section that starts / ends there
    double boundaryDist(double x, bool* startsHere = nullptr, int* kindAfter = nullptr) const {
        double best = 1e9;
        for (size_t i = 0; i < sec.size(); i++) {
            double d = std::fabs(x - sec[i].t0);
            if (d < best) { best = d; if (startsHere) *startsHere = true; if (kindAfter) *kindAfter = sec[i].kind; }
        }
        return best;
    }
    int barNo(int beatIdx) const {
        auto it = std::lower_bound(bars.begin(), bars.end(), beatIdx);
        return (it != bars.end() && *it == beatIdx) ? (int)(it - bars.begin()) : -1;
    }
};

bool buildSong(const AMSong* s, Song& o) {
    if (!s || !s->beats || s->nBeats < 40 || s->duration < 30 || !s->bars || s->nBars < 10) return false;
    for (int i = 1; i < s->nBeats; i++) if (!(s->beats[i] > s->beats[i - 1])) return false;
    o.t.assign(s->beats, s->beats + s->nBeats);
    o.bars.assign(s->bars, s->bars + s->nBars);
    o.isBar.assign((size_t)s->nBeats, 0);
    for (int b : o.bars) if (b >= 0 && b < s->nBeats) o.isBar[(size_t)b] = 1;
    o.dur = s->duration; o.mStart = s->musicStart; o.mEnd = std::min(s->musicEnd, s->duration);
    o.clarity = s->clarity; o.key = s->key; o.keyConf = s->keyConf; o.tempoConf = s->tempoConf;
    auto cv = [&](const uint8_t* p) { Curve c; c.d = p; c.n = s->nCurve; c.step = s->curveStep > 0 ? s->curveStep : AM_CURVE_STEP; return c; };
    o.full = cv(s->full); o.low = cv(s->low); o.mid = cv(s->mid); o.high = cv(s->high); o.perc = cv(s->perc); o.vocal = cv(s->vocal);
    for (int i = 0; i < s->nSections; i++) {
        const double* q = s->sections + 6 * i;
        o.sec.push_back({q[0], q[1], q[2], q[3], q[4], (int)q[5]});
    }
    return true;
}

// Beat gaps between positions p0 and p0 + f*L stay close to their median (no skipped / doubled beats).
bool regularSeq(const Song& s, double p0, double f, int L) {
    std::vector<double> d;
    for (int m = 0; m < L; m++) d.push_back(s.at(p0 + f * (m + 1)) - s.at(p0 + f * m));
    std::vector<double> sorted = d;
    std::sort(sorted.begin(), sorted.end());
    double med = sorted[sorted.size() / 2];
    if (med <= 0) return false;
    for (double x : d) if (x < 0.93 * med || x > 1.08 * med) return false;
    return true;
}

// Bars line up with the grid for L beats starting at beat i0: every 4th beat is a bar start.
bool barsAligned(const Song& s, int i0, int L) {
    if (i0 < 0 || i0 + L >= s.n()) return false;
    for (int m = 0; m <= L; m += 4) if (!s.isBar[(size_t)(i0 + m)]) return false;
    return true;
}

double keyClash(const Song& a, const Song& b) {
    if (a.key < 0 || b.key < 0) return 0;
    auto pos = [](int k) { int relMajor = k < 12 ? k : (k - 12 + 3) % 12; return (relMajor * 7) % 12; };
    int d = std::abs(pos(a.key) - pos(b.key));
    int dist = std::min(d, 12 - d);
    double sure = clampv((std::min(a.keyConf, b.keyConf) - 0.4) / 0.3, 0.0, 1.0);
    return (dist <= 1 ? 0.0 : (double)(dist - 1)) * sure;
}

double medianBeat(const Song& s, int i0, int n) {
    std::vector<double> d;
    for (int i = i0; i < std::min(s.n() - 1, i0 + n); i++) d.push_back(s.t[(size_t)i + 1] - s.t[(size_t)i]);
    if (d.empty()) return 0.5;
    std::sort(d.begin(), d.end());
    return d[d.size() / 2];
}

// How "finished" a place in the outgoing song feels as an exit, and how good a start the incoming song has at its cue. Both are costs (lower = better).
// A section boundary within about a bar is the best place; otherwise the position inside an 8-bar phrase counts.
double phraseCost(const Song& s, int beatIdx, double tm) {
    const double bl = s.barLen(beatIdx);
    const double d = s.boundaryDist(tm);
    if (d <= 0.6 * bl) return -tune::kSectionBonus;
    const int bar = s.barNo(beatIdx);
    if (bar < 0) return 0.9;
    // distance in bars to the nearest boundary that is a multiple of 8 bars from it
    double best = 1e9;
    for (const Sec& e : s.sec) best = std::min(best, std::fabs(tm - e.t0) / bl);
    const double r = std::fmod(best, 8.0);
    const double m = std::min(r, 8.0 - r);
    if (s.sec.empty()) return bar % 8 == 0 ? 0.0 : (bar % 4 == 0 ? 0.25 : 0.6);
    return m < 0.3 ? 0.0 : (std::fabs(m - 4.0) < 0.3 ? 0.25 : (std::fmod(m, 2.0) < 0.3 ? 0.5 : 0.85));
}

double earlyExit(const Song& s, double tOut) { return tune::kEarlyExitPull * std::max(0.0, (s.mEnd - tOut) - tune::kEarlyExitGrace); }

double vocalOverlap(double vA, double vB) { return clampv((std::min(vA, vB) - 0.25) / 0.55, 0.0, 1.0); }

struct Cand {
    double cost = 1e9;
    AMPlan p;
    Cand() { std::memset(&p, 0, sizeof(p)); }
};

}  // namespace

extern "C" const char* am_style_name(int32_t style) {
    switch (style) {
        case AM_STYLE_LONG_BLEND: return "long blend";
        case AM_STYLE_BLEND: return "blend";
        case AM_STYLE_SHORT_BLEND: return "short blend";
        case AM_STYLE_FILTER_FADE: return "filter fade";
        case AM_STYLE_ECHO_OUT: return "echo out";
        case AM_STYLE_CUT: return "cut";
        case AM_STYLE_SOFT_BLEND: return "soft blend";
        case AM_STYLE_LOOP_ROLL: return "loop roll";
        case AM_STYLE_RISER: return "riser";
        case AM_STYLE_WASHOUT: return "washout";
        case AM_STYLE_TAPE_STOP: return "tape stop";
        case AM_STYLE_LOOP_BRIDGE: return "loop bridge";
        case AM_STYLE_STUTTER_DROP: return "stutter drop";
        case AM_STYLE_BACKSPIN: return "backspin";
        case AM_STYLE_SLOW_FADE: return "slow fade";
        default: return "?";
    }
}

extern "C" void am_fx_describe(int32_t mask, char* buf, int32_t cap) {
    if (!buf || cap <= 0) return;
    std::string s;
    auto add = [&](int bit, const char* n) { if (mask & bit) { if (!s.empty()) s += "+"; s += n; } };
    add(AM_FX_RISER, "riser sweep"); add(AM_FX_FILTER, "filter close"); add(AM_FX_ECHO, "echo throw");
    add(AM_FX_NOISE, "noise sweep"); add(AM_FX_IMPACT, "impact"); add(AM_FX_DUCK, "duck");
    if (s.empty()) s = "none";
    std::snprintf(buf, (size_t)cap, "%s", s.c_str());
}

// =============================================================================================
// Planner
// =============================================================================================
static int32_t planCore(const AMSong* sa, const AMSong* sb, double notBefore, int32_t forceStyle, uint32_t excludeMask, int32_t lastStyle, AMPlan* out) {
    if (!out) return 0;
    std::memset(out, 0, sizeof(AMPlan));
    Song A, B;
    if (!buildSong(sa, A) || !buildSong(sb, B)) return 0;
    const double clash = keyClash(A, B);

    auto gridRegular = [](const Song& S) {
        const int n = S.n();
        if (n < 32) return false;
        std::vector<double> d;
        for (int i = 0; i + 1 < n; i++) d.push_back(S.t[(size_t)i + 1] - S.t[(size_t)i]);
        std::vector<double> m = d; std::sort(m.begin(), m.end());
        const double med = m[m.size() / 2];
        if (!(med > 0)) return false;
        int ok = 0;
        for (double g : d) if (std::fabs(g / med - 1.0) < 0.08) ok++;
        return (double)ok / (double)d.size() >= 0.80;   // a song with a few phase shifts (hit-stops) still has long regular stretches: the windows are checked one by one
    };
    const bool beatsOk = A.clarity >= tune::kMinBeatClarity && B.clarity >= tune::kMinBeatClarity && gridRegular(A) && gridRegular(B);
    const double minClar = std::min(A.clarity, B.clarity);
    const double beatQ = clampv((minClar - tune::kMinBeatClarity) / 1.5, 0.0, 1.0);
    const double calm = 1.0 - clampv((minClar - 1.0) / 1.6, 0.0, 1.0);

    Cand cand[AM_STYLE_COUNT];
    auto commonFill = [&](AMPlan& p, int style, double cost, double vocal, double tempoGap) {
        p.ok = 1; p.style = style; p.cost = cost;
        p.mVocal = vocal; p.mClash = clash; p.mTempoGap = tempoGap; p.mBeatQ = beatQ; p.mCalm = calm;
        p.vA = 1.0; p.rhoB = 1.0; p.mSplit = 0;
    };
    auto exitOk = [&](double aStart, double aEnd) {
        if (aStart - kPre < notBefore) return false;
        if (aStart < kEarliestFrac * A.dur) return false;
        if (aEnd < A.mEnd - kSearchWindow) return false;
        if (aEnd > A.dur - 0.4 || aEnd > A.mEnd + 0.3) return false;
        return true;
    };
    // Last beat index of A whose time is <= x (for time-based lookups).
    auto energy01 = [&](double db) { return clampv(db + 12.0, 0.0, 12.0); };

    // =========================================================================================
    // 1. Beat-locked blends. Both songs are brought to a shared tempo: A glides into it before the overlap and keeps it, B starts at it and
    //    eases back to its own tempo. For every (exit bar, entry bar, overlap length, tempo relation) the tempo gap is split between the songs.
    // =========================================================================================
    if (beatsOk) {
        for (int L : {32, 16, 8}) {
            const int style = (L == 32) ? AM_STYLE_LONG_BLEND : (L == 16 ? AM_STYLE_BLEND : AM_STYLE_SHORT_BLEND);
            const int cp = L / 2;
            for (int bi = 0; bi < A.nb(); bi++) {
                const int iA = A.bars[(size_t)bi];
                const int i0 = iA - L;
                if (i0 < kRampBeats) continue;
                const double aStart = A.t[(size_t)i0], aEnd = A.t[(size_t)iA];
                if (!exitOk(A.t[(size_t)(i0 - kRampBeats)], aEnd)) continue;      // the file starts before the overlap (the tempo glide) - check the real file start
                if (!barsAligned(A, i0, L) || !regularSeq(A, i0 - kRampBeats, 1, L + kRampBeats)) continue;
                const double pa = (aEnd - aStart) / L;

                const double eBeforeA = A.full.mean(aEnd - 8, aEnd, -20);
                const double eAfterA = (aEnd >= A.mEnd - 1.5) ? -30.0 : A.full.mean(aEnd, aEnd + 8, -30);
                const double dropA = clampv(eBeforeA - eAfterA, 0.0, 15.0);
                const double costA = -0.02 * dropA + phraseCost(A, iA, aEnd) + earlyExit(A, aEnd);
                const double vA = A.vocal.mean01(A.at(i0 + cp - L / 4.0), A.at(i0 + cp), 0.0);
                const double eA = A.full.mean(aEnd - 10, aEnd, -20);

                for (int bj = 0; bj < B.nb(); bj++) {
                    const int jc = B.bars[(size_t)bj];
                    const double tCue = B.t[(size_t)jc];
                    if (tCue > std::min(0.45 * B.dur, 110.0)) break;
                    if (tCue - B.mStart > tune::kMaxEntrySkip || tCue > B.mEnd - tune::kNoEntryLastSeconds - 8.0) break;
                    if (jc + 9 >= B.n()) break;
                    const double pbRaw = (B.t[(size_t)jc + 8] - B.t[(size_t)jc]) / 8;
                    if (pbRaw <= 0) continue;
                    // Half- or double-time counts as a match: use whichever relation puts the tempos closest together.
                    double f = 1, bestLog = std::fabs(std::log(pbRaw / pa));
                    for (double c2 : {0.5, 2.0}) {
                        double lg = std::fabs(std::log(pbRaw * c2 / pa));
                        if (lg < bestLog - 1e-9) { bestLog = lg; f = c2; }
                    }
                    if (bestLog > 0.17) continue;                                // more than ~18 % apart even after half / double: not a lock
                    const double j0 = jc - f * cp;
                    if (j0 < 0 || std::fabs(j0 - std::round(j0)) > 1e-9) continue;
                    if (j0 + f * L + 2 >= B.n()) continue;
                    if (f == 1.0 && !barsAligned(B, (int)std::lround(j0), L)) continue;
                    if (!regularSeq(B, j0, f, L)) continue;
                    const double bStart = B.at(j0), bEnd = B.at(j0 + f * L);
                    const double pbm = (bEnd - bStart) / L;
                    const double g = std::log(pa / pbm);                         // + : outgoing beats are longer (it is slower)

                    // ---- share the tempo change: A takes kShareA, B the rest, then move more to A when B would exceed its limit
                    double x = tune::kShareA;
                    if (std::fabs((1 - x) * g) > tune::kMaxStretchB) x = 1.0 - tune::kMaxStretchB / std::max(1e-9, std::fabs(g));
                    x = clampv(x, 0.0, 1.0);
                    if (std::fabs(x * g) > tune::kMaxStretchA) continue;
                    double lnA = x * g;
                    if (std::fabs(lnA) < tune::kRampMinStretch) { lnA = 0; x = 0; }         // too small to be worth a second stretch
                    const double lnB = lnA - g;                                           // ln of rho (B source seconds per output second)
                    if (std::fabs(lnB) > tune::kMaxStretchB + 1e-9) continue;
                    const double vAx = std::exp(lnA), rho = std::exp(lnB);
                    const double bTo = bEnd / std::max(0.5, rho) + kRelease * 1.5 + kTailSeconds + 0.5;   // generous: the stretched B consumes less source than output
                    if (bEnd + kRelease * 1.5 + kTailSeconds + 0.5 > B.dur - 0.1) continue;
                    if (bEnd > B.mEnd - tune::kNoEntryLastSeconds) continue;   // never blend into the last 40 s of the new song

                    const double eBpre = B.full.mean(tCue - 6, tCue, -20);
                    const double eBpost = B.full.mean(tCue, tCue + 6, -20);
                    const double rise = clampv(eBpost - eBpre, 0.0, 15.0);
                    const double vB = B.vocal.mean01(tCue, tCue + 6, 0.0);

                    const double eAov = A.full.mean(aStart, aEnd, -20);
                    const double lvl = std::min(eAov, eBpost);
                    const double activeBonus = 0.18 * clampv(lvl + 14.0, 0.0, 14.0);
                    const double energyGap = std::fabs(eAov - eBpost);
                    double cost = costA + phraseCost(B, jc, tCue) - 0.03 * rise - activeBonus + 0.15 * energyGap;
                    cost += tune::kEntrySkipCost * (tCue - B.mStart);
                    cost += tune::kStretchA * lnA * lnA + tune::kStretchB * lnB * lnB;
                    cost += 0.08 * std::max(0.0, eBpre - eA);
                    cost += 0.5 * clash * (L / 16.0);
                    cost += (f != 1.0) ? 0.4 : 0.0;
                    cost += (lnA != 0 ? 0.15 : 0.0);                                      // the outgoing glide is one more thing that can be heard

                    const double v = vocalOverlap(vA, vB);
                    const double tempoMatch = clampv(1.0 - std::fabs(g) / tune::kPerfectTempoSpan, 0.0, 1.0);
                    const double keyOk = 1.0 - clampv(clash / 2.0, 0.0, 1.0);
                    const double perfect = tempoMatch * keyOk * beatQ * (f == 1.0 ? 1.0 : 0.5);
                    const double keyBad = std::max(0.0, clash - 1.0);
                    if (L == 32) cost += tune::kLongBase + tune::kLongVocal * v - tune::kLongPerfect * perfect + tune::kLongKey * keyBad + (std::fabs(g) > 0.08 ? 0.6 : 0.0) + 0.4 * clash;
                    else if (L == 16) cost += tune::kBlendBase + tune::kBlendVocal * v + tune::kBlendKey * keyBad;
                    else cost += tune::kShortBase + tune::kShortVocal * v + tune::kShortKey * keyBad;

                    if (cost < cand[style].cost) {
                        AMPlan p; std::memset(&p, 0, sizeof(p));
                        commonFill(p, style, cost, v, bestLog);
                        p.L = L; p.cuePulse = cp; p.aIdx0 = i0; p.bIdx0 = j0; p.bStep = f;
                        p.aStart = aStart; p.aEnd = aEnd; p.bStart = bStart; p.bEnd = bEnd; p.bCue = tCue;
                        p.vA = vAx; p.rhoB = rho; p.ratio = rho; p.mSplit = (std::fabs(g) > 1e-9) ? lnA / g : 0.0;
                        p.aRamp = (lnA != 0) ? kRampBeats : 0;
                        p.aIdxExit = iA;
                        p.period = pa;
                        p.fileStart = A.t[(size_t)(i0 - p.aRamp)] - kPre;
                        p.aFrom = p.fileStart; p.aTo = aEnd + 0.4;
                        p.bFrom = std::max(0.0, bStart - 0.08); p.bTo = bTo;   // a little before the first pinned beat: the grid refinement may move that beat earlier
                        p.mExitEnergy = energy01(eAov); p.mEntryEnergy = energy01(eBpost); p.mEntryRise = rise;
                        p.mExitVocal = vA; p.mEntryVocal = vB;
                        for (int m = 0; m <= L; m++) { p.aBeats[m] = A.t[(size_t)(i0 + m)]; p.bBeats[m] = B.at(j0 + f * m); }
                        for (int m = 0; m < 8; m++) p.aPre[m] = A.t[(size_t)(i0 - 8 + m)];
                        cand[style].cost = cost;
                        cand[style].p = p;
                    }
                }
            }
        }
    }

    // =========================================================================================
    // 2. Styles where the new song lands on its own bar line, unstretched. The old song leaves on bar line tOut.
    //    (cut, echo out, loop roll, riser, washout, tape stop, backspin, stutter drop, loop bridge) + tempo-free blends (filter fade, soft blend)
    // =========================================================================================
    const double periodA = clampv(medianBeat(A, std::max(0, A.n() / 2), 64), 0.25, 1.5);
    for (int bi = 0; bi < A.nb(); bi++) {
        const int iA = A.bars[(size_t)bi];
        const double tOut = A.t[(size_t)iA];
        if (tOut < A.mEnd - kSearchWindow || tOut < kEarliestFrac * A.dur) continue;
        const double costExit = phraseCost(A, iA, tOut) + earlyExit(A, tOut);
        const bool atBoundary = A.boundaryDist(tOut) <= 0.6 * A.barLen(iA);
        const double eAfterExit = (tOut >= A.mEnd - 1.5) ? -30.0 : A.full.mean(tOut, tOut + 8, -30);
        const double dropExit = A.full.mean(tOut - 8, tOut, -20) - eAfterExit;
        const double toEnd = A.mEnd - tOut;
        const bool natural = atBoundary || dropExit >= 2.0 || toEnd <= 60.0;
        const double eExit = A.full.mean(tOut - 6, tOut, -20);
        const double energetic = energy01(eExit);
        const double vExit = A.vocal.mean01(tOut - 2.0 * periodA, tOut, 0.0);
        const double vExit4 = A.vocal.mean01(tOut - 4.0 * periodA, tOut, 0.0);

        for (int bj = 0; bj < B.nb(); bj++) {
            const int jc = B.bars[(size_t)bj];
            const double tCue = B.t[(size_t)jc];
            if (tCue > std::min(0.45 * B.dur, 110.0)) break;
            if (tCue - B.mStart > tune::kMaxEntrySkip || tCue > B.mEnd - tune::kNoEntryLastSeconds - 8.0) break;
            if (jc + 17 >= B.n()) break;
            const double pbRaw = (B.t[(size_t)jc + 8] - B.t[(size_t)jc]) / 8;
            if (pbRaw <= 0) continue;
            double tempoGap = std::fabs(std::log(pbRaw / periodA)), fRel = 1.0;
            for (double c2 : {0.5, 2.0}) { double gg = std::fabs(std::log(pbRaw * c2 / periodA)); if (gg < tempoGap) { tempoGap = gg; fRel = c2; } }
            const double tempoMis = clampv((tempoGap - 0.08) / 0.12, 0.0, 1.0);
            const double keyMis = clampv(clash / 2.0, 0.0, 1.0);
            const double mismatch = std::max(tempoMis, keyMis);

            const double eBpre = B.full.mean(tCue - 6, tCue, -20);
            const double eBpost = B.full.mean(tCue, tCue + 6, -20);
            const double rise = clampv(eBpost - eBpre, 0.0, 15.0);
            const double skipB = tune::kEntrySkipCost * (tCue - B.mStart);
            const double costEntry = phraseCost(B, jc, tCue);
            const double eBin = B.full.mean(tCue, tCue + 4, -20);
            const double gap = std::fabs(energy01(eExit) - energy01(eBin));
            const double vEntry = B.vocal.mean01(tCue, tCue + 4.0 * pbRaw * fRel, 0.0);
            const double percEntry = B.perc.mean(tCue, tCue + 4, -40);
            const double lowEntry = B.low.mean(tCue, tCue + 4, -40);
            const bool atSongStart = (tCue - B.mStart) <= 1.0;
            const bool sectionEntry = atSongStart || rise >= 3.0 || B.boundaryDist(tCue) <= 0.6 * B.barLen(jc);
            const bool entryFull = atSongStart || B.mid.mean(tCue, tCue + 4.0, -30) >= -12.0;
            const bool entryDrums = percEntry >= tune::kStutterMinPerc || lowEntry >= -14.0;
            const double common = costExit + costEntry + skipB + tune::kEnergyGap * gap * 12.0 / 12.0 - 0.03 * rise;
            const double vOv = vocalOverlap(vExit, vEntry);
            const bool baseOk = beatsOk && natural && sectionEntry && entryFull && gap <= 8.0 && iA >= 16 && tCue + 17.0 < B.dur - 0.1;

            auto fillBeats = [&](AMPlan& p) {
                // outgoing: the 16 beats before the exit bar line (entry 16 = the exit line itself), incoming: the first 17 beats from the cue
                for (int m = 0; m <= 16; m++) { int ia = std::max(0, iA - 16 + m); p.aBeats[m] = A.t[(size_t)ia]; }
                for (int m = 0; m <= 16; m++) { int jb = std::min(B.n() - 1, jc + m); p.bBeats[m] = B.t[(size_t)jb]; }
                p.aIdx0 = iA - 16; p.aIdxExit = iA;
                p.bPeriod = pbRaw * fRel;
                p.mExitEnergy = energetic; p.mEntryEnergy = energy01(eBin); p.mEntryRise = rise;
                p.mExitVocal = vExit4; p.mEntryVocal = vEntry; p.mEntryPerc = percEntry;
            };
            auto addLanding = [&](int style, double cost, double aStart, double bFromPre, double bAfter) {
                if (!(cost < cand[style].cost)) return;
                AMPlan p; std::memset(&p, 0, sizeof(p));
                commonFill(p, style, cost, vOv, tempoGap);
                p.ratio = 1; p.bStep = 1; p.period = periodA;
                p.aStart = aStart; p.aEnd = tOut; p.bStart = tCue; p.bEnd = tCue; p.bCue = tCue;
                p.fileStart = aStart - kPre; p.aFrom = std::min(aStart - kPre, A.t[(size_t)std::max(0, iA - 16)] - 0.3); p.aTo = tOut + 0.4;
                p.bFrom = std::max(0.0, tCue - bFromPre); p.bTo = tCue + bAfter;
                fillBeats(p);
                cand[style].cost = cost; cand[style].p = p;
            };

            // ---- CUT / ECHO_OUT
            if (baseOk && iA >= 8) {
                const bool cutFits = tempoGap <= tune::kMaxTempoGapCut && clash <= 1.0 && gap <= 6.0 && vExit <= 0.8;
                if (cutFits && exitOk(tOut - 0.5, tOut))
                    addLanding(AM_STYLE_CUT, common + tune::kCutBase - 0.5 * beatQ + 0.5 * vOv + tune::kCutExtra + 1.6 * vExit, tOut - 0.5, 0.5, 11.0);
                if (exitOk(tOut - 2.0 * periodA, tOut))
                    addLanding(AM_STYLE_ECHO_OUT, common + tune::kEchoBase - tune::kEchoMismatch * mismatch - 0.04 * energetic - 0.05 * rise, tOut - 2.0 * periodA, 0.5, 15.0);
            }
            // ---- show styles / bridges
            if (baseOk && iA >= 16) {
                // LOOP_ROLL: last bar looped and rolled under a rising filter. A vocal / hook in the bar, energetic exit, close tempos.
                {
                    const double aStart = A.t[(size_t)(iA - 4)], D = tOut - aStart;
                    const double vSlice = A.vocal.mean01(aStart, aStart + D / 4.0, 0.0);
                    if (tempoGap <= 0.045 && clash <= 1.5 && D > 1.0 && D < 4.0 && exitOk(aStart, tOut) && vSlice >= 0.5 && energetic >= tune::kEnergetic)
                        addLanding(AM_STYLE_LOOP_ROLL, common + tune::kLoopBase - tune::kLoopVocal * vSlice - 0.05 * energetic - 0.3 * beatQ, aStart, 2.5, 15.0);
                }
                // RISER
                {
                    const double aStart = A.t[(size_t)(iA - 8)];
                    if (tOut - aStart > 2.0 && tOut - aStart < 8.0 && exitOk(aStart, tOut) && tempoGap <= 0.25 && energetic >= tune::kEnergetic)
                        addLanding(AM_STYLE_RISER, common + tune::kRiserBase - 0.05 * energetic + tune::kRiserMismatch * mismatch - 0.3 * beatQ, aStart, 2.5, 15.0);
                }
                // WASHOUT
                {
                    const double aStart = tOut - periodA;
                    if (clash <= 2.0 && exitOk(aStart, tOut) && energetic <= 7.0)
                        addLanding(AM_STYLE_WASHOUT, common + tune::kWashBase - tune::kWashMismatch * mismatch + 0.4 * vOv, aStart, 0.5, 15.0);
                }
                // TAPE_STOP
                {
                    const double ts = clampv(1.5 * periodA, 0.6, 1.2), aStart = tOut - ts;
                    if (exitOk(aStart, tOut) && energetic >= 10.0)
                        addLanding(AM_STYLE_TAPE_STOP, common + tune::kTapeBase - tune::kTapeMismatch * mismatch - 0.05 * energetic, aStart, 0.5, 15.0);
                }
                // BACKSPIN: the record is rewound; good for hard energetic exits, strongest when the tempos do not fit (the spin hides it)
                {
                    const double aStart = tOut - 0.5;
                    if (exitOk(aStart, tOut) && energetic >= tune::kEnergetic && entryDrums)
                        addLanding(AM_STYLE_BACKSPIN, common + tune::kSpinBase - tune::kSpinMismatch * mismatch - 0.04 * energetic - 0.04 * rise + 0.3 * vExit, aStart, 0.5, 15.0);
                }
                // STUTTER_DROP: a vocal hit of the old song is chopped and repeated with the new song's drum hits between, then the drop.
                // Needs something worth repeating (vocal / hook in the last 2 bars), an energetic exit and a new song that really has drums at the cue.
                {
                    const double bridge = 8.0 * pbRaw * fRel;
                    const double aStart = tOut - 0.0;
                    const double vHook = A.vocal.mean01(A.t[(size_t)(iA - 8)], tOut, 0.0);
                    if (exitOk(tOut - 4.0 * periodA, tOut) && vHook >= tune::kStutterMinVocal && energetic >= 6.0 && entryDrums && (rise >= 2.0 || atSongStart || lowEntry >= -9.0) && bridge > 2.0 && tCue + 17.0 < B.dur - 0.1)
                        addLanding(AM_STYLE_STUTTER_DROP, common + tune::kStutterBase - 0.9 * vHook - 0.05 * energetic - 0.04 * rise + 0.3 * mismatch * 0.0, aStart - 4.0 * periodA, 0.5, 17.0);
                }
                // LOOP_BRIDGE: the last bars of the old song are looped while the tempo glides to the new song's tempo. Needs bar lines that really
                // are bars, a tempo gap the glide can cover, and drums in the loop.
                {
                    const double glide = std::log((pbRaw * fRel) / periodA);                    // + : the new song is slower -> the loop slows down
                    const int Lb = (std::fabs(glide) > 0.06 || tempoGap > 0.03) ? 16 : 8;
                    const int iS = iA;                                                           // the loop starts at the exit bar line and repeats the bar(s) after it
                    const bool bridgeEntryOk = entryDrums && energy01(eBin) >= tune::kBridgeMinEntryEnergy && (rise >= tune::kBridgeMinRise || atSongStart)
                                            && energetic >= tune::kBridgeMinExitEnergy && beatQ >= tune::kBridgeMinBeatQ
                                            && regularSeq(B, jc, 1, 16) && barsAligned(B, jc, 16);   // the drop lands on a bar line that really is one
                    if (bridgeEntryOk && std::fabs(glide) <= tune::kBridgeMaxGlide && iS - 16 >= 0 && regularSeq(A, iS - 16, 1, 16) && barsAligned(A, iS - 16, 16)) {
                        const double aStart = A.t[(size_t)(iS - 4)];
                        const double vLoop = A.vocal.mean01(tOut - 4.0 * periodA, tOut, 0.0);       // the bar that gets looped is the last bar before the exit line
                        const double percLoop = A.perc.mean(tOut - 4.0 * periodA, tOut, -30);
                        if (exitOk(aStart, tOut) && Lb <= 16 && vLoop <= tune::kBridgeMaxVocal && percLoop >= tune::kBridgeMinPerc) {
                            const double cost = common + tune::kBridgeBase + tune::kBridgeGlide * std::fabs(glide) * std::fabs(glide) * 4.0
                                              + 1.2 * vLoop - 0.03 * clampv(percLoop + 24.0, 0.0, 14.0) - 0.3 * beatQ + (fRel != 1.0 ? 0.3 : 0.0);
                            if (cost < cand[AM_STYLE_LOOP_BRIDGE].cost) {
                                addLanding(AM_STYLE_LOOP_BRIDGE, cost, aStart, 4.0 * pbRaw * fRel + 0.6, 17.0 + 8.0 * pbRaw);
                                if (cand[AM_STYLE_LOOP_BRIDGE].cost == cost) { cand[AM_STYLE_LOOP_BRIDGE].p.bridgeBeats = Lb; cand[AM_STYLE_LOOP_BRIDGE].p.loopBeats = 4; cand[AM_STYLE_LOOP_BRIDGE].p.bridgeGlide = glide; }
                            }
                        }
                    }
                }
            }

            // ---- SLOW_FADE: a loud / drum-heavy exit into a soft entry. Needs only the OUTGOING song's grid (the soft song is never beat-matched, and a
            //      heavy beat is never laid over its quiet intro). The last 8 beats of the old song slow down by 13...49 % while its highs and bass fall away.
            {
                const double dropE = energetic - energy01(eBin);
                const double percExit = A.perc.mean(tOut - 6.0, tOut, -40);
                const double percDrop = percExit - percEntry;
                const bool softIn = !entryDrums || dropE >= tune::kSlowMinDrop || percDrop >= tune::kSlowMinPercDrop;
                const double aStart = A.t[(size_t)std::max(0, iA - 8)], Dd = tOut - aStart;
                const bool aGrid = iA >= 16 && A.clarity >= tune::kMinBeatClarity && regularSeq(A, iA - 8, 1, 8);
                if (softIn && aGrid && natural && sectionEntry && entryFull && energetic >= tune::kSlowMinExit && Dd > 2.0 && Dd < 8.0 && exitOk(aStart, tOut)
                    && tCue + 14.0 < B.dur - 0.1 && jc + 17 < B.n()) {
                    const double lnT = std::log((pbRaw * fRel) / periodA);
                    const double lnR = clampv(std::max(0.12, lnT), 0.12, 0.40);
                    const double cost = common + tune::kSlowBase - 0.22 * clampv(std::max(dropE, 0.5 * percDrop), 0.0, 8.0) + 0.4 * vExit4;
                    if (cost < cand[AM_STYLE_SLOW_FADE].cost) {
                        addLanding(AM_STYLE_SLOW_FADE, cost, aStart, 6.0, 14.0);
                        if (cand[AM_STYLE_SLOW_FADE].cost == cost) { cand[AM_STYLE_SLOW_FADE].p.bridgeBeats = 8; cand[AM_STYLE_SLOW_FADE].p.bridgeGlide = lnR; }
                    }
                }
            }

            // ---- FILTER_FADE and SOFT_BLEND: tempo-free overlap of nb beats with the new song's cue in the middle.
            for (int styleIdx = 0; styleIdx < 2; styleIdx++) {
                const int style = styleIdx == 0 ? AM_STYLE_FILTER_FADE : AM_STYLE_SOFT_BLEND;
                if (style == AM_STYLE_FILTER_FADE && !beatsOk) continue;
                int nb = 16;
                if (style == AM_STYLE_SOFT_BLEND) nb = (int)clampv(std::round(12.0 / (periodA * 4.0)) * 4.0, 8.0, 32.0);
                const int i0 = iA - nb;
                if (i0 < 0) continue;
                const double aStart = A.t[(size_t)i0], aEnd = tOut, D = aEnd - aStart;
                if (D < 4.0 || D > 40.0) continue;
                if (!exitOk(aStart, aEnd)) continue;
                const double bStart = tCue - 0.5 * D, bEnd = bStart + D;
                if (bStart < 0.0 || bEnd + 3.0 > B.dur - 0.1) continue;
                const double vA2 = A.vocal.mean01(aStart + 0.25 * D, aStart + 0.5 * D, 0.0), vB2 = B.vocal.mean01(tCue, tCue + 0.25 * D, 0.0);
                const double v = vocalOverlap(vA2, vB2);
                const double eAov = A.full.mean(aStart, aEnd, -20), eBov = B.full.mean(tCue, tCue + 0.5 * D, -20);
                double cost = costExit + costEntry + skipB - 0.03 * rise + 0.12 * std::fabs(eAov - eBov) - 0.02 * clampv(dropExit, 0.0, 15.0)
                            + tune::kFreeEndPull * std::max(0.0, (A.mEnd - aEnd) - tune::kFreeEndGrace);
                if (style == AM_STYLE_FILTER_FADE) cost += tune::kFilterBase - 0.9 * keyMis - 0.35 * tempoMis + 0.5 * v;
                else cost += tune::kSoftBase - tune::kSoftCalm * calm + 0.6 * v * (1.0 - calm);
                if (cost < cand[style].cost) {
                    AMPlan p; std::memset(&p, 0, sizeof(p));
                    commonFill(p, style, cost, v, tempoGap);
                    p.L = nb; p.ratio = 1; p.bStep = 1; p.period = periodA;
                    p.aIdx0 = i0; p.aIdxExit = iA;
                    p.aStart = aStart; p.aEnd = aEnd; p.bStart = bStart; p.bEnd = bEnd; p.bCue = tCue;
                    p.fileStart = aStart - kPre; p.aFrom = aStart - kPre; p.aTo = aEnd + 0.4;
                    p.bFrom = bStart; p.bTo = bEnd + 3.0;
                    p.bPeriod = pbRaw * fRel;
                    cand[style].cost = cost; cand[style].p = p;
                }
            }
        }
    }

    // =========================================================================================
    // 3. Choose. A clean beat-matched blend when the pair really fits; otherwise the DJ trick the audio calls for; a plain crossfade only
    //    when nothing is possible at all (the player does that when there is no plan).
    // =========================================================================================
    auto usable = [&](int s) { return cand[s].p.ok && !(excludeMask & (1u << (unsigned)s)); };
    auto adj = [&](int s) { return cand[s].cost + ((int)s == lastStyle ? tune::kVarietyPenalty : 0.0); };
    int best = -1;
    if (forceStyle >= 0) {
        if (cand[forceStyle].p.ok) best = forceStyle;
    } else {
        int bestBlend = -1;
        for (int s : {AM_STYLE_LONG_BLEND, AM_STYLE_BLEND, AM_STYLE_SHORT_BLEND})
            if (usable(s) && (bestBlend < 0 || adj(s) < adj(bestBlend))) bestBlend = s;
        bool problem = true;
        if (bestBlend >= 0 && cand[bestBlend].cost < tune::kRejectCost) {
            const AMPlan& bp = cand[bestBlend].p;
            const double totalGap = std::fabs(std::log(bp.vA)) + std::fabs(std::log(bp.rhoB));
            problem = bp.mVocal >= tune::kProblemVocal || bp.mClash > tune::kProblemClash || totalGap > tune::kProblemStretch
                   || (bp.mExitEnergy - bp.mEntryEnergy >= tune::kSlowProblemDrop);   // loud song into a much softer one: a heavy beat over a quiet intro never works
            best = bestBlend;
        }
        if (problem) {
            // every style that does not need the blend: lowest cost wins (all costs are on one scale)
            int bestOther = -1;
            // only the smooth ones: a bridge that rebuilds the old song's end, a bar-aligned cut for songs that really fit, an echo tail. The show styles
            // (stutter, backspin, tape stop, riser, washout, loop roll) are jumpy: they stay available for forcing (am_plan_style) but are never chosen
            for (int s : {AM_STYLE_LOOP_BRIDGE, AM_STYLE_CUT, AM_STYLE_ECHO_OUT, AM_STYLE_SLOW_FADE})
                if (usable(s) && cand[s].cost < tune::kRejectCost && (bestOther < 0 || adj(s) < adj(bestOther))) bestOther = s;
            // the bridge has no head start any more: it has to win on its own cost, and it only exists when the new song can deliver the drop
            if (bestOther >= 0 && (best < 0 || adj(bestOther) < adj(best) + 0.3)) best = bestOther;   // the blend has a problem: the trick must be a little better, not a lot
            if (best < 0) {
                for (int s : {AM_STYLE_FILTER_FADE, AM_STYLE_SOFT_BLEND})
                    if (usable(s) && cand[s].cost < tune::kRejectCost && (best < 0 || adj(s) < adj(best))) best = s;
            }
        }
    }
    if (best < 0 || !(cand[best].cost < tune::kRejectCost + (forceStyle >= 0 ? 100.0 : 0.0))) return 0;
    *out = cand[best].p;
    for (int s = 0; s < AM_STYLE_COUNT; s++) out->styleCost[s] = cand[s].p.ok ? cand[s].cost : 1e9;

    // ---- effects, chosen from what the pair needs (never from a coin flip)
    out->fx = AM_FX_NONE;
    const int st = out->style;
    const double rise = out->mEntryRise, energeticExit = out->mExitEnergy;
    if (st == AM_STYLE_LONG_BLEND || st == AM_STYLE_BLEND || st == AM_STYLE_SHORT_BLEND) {
        const double tC = out->bCue;
        const double eAov = A.full.mean(out->aStart, out->aEnd, -20);
        const double eBpre = B.full.mean(tC - 6, tC, -20), eBpost = B.full.mean(tC, tC + 6, -20);
        if (out->mVocal >= tune::kProblemVocal || out->mClash > tune::kProblemClash) out->fx = AM_FX_FILTER;
        // a plain blend of two songs that fit stays clean: a riser is only a build-up when the new song really hits much harder (7 dB+), never a default
        else if (eBpost - eBpre >= 7.0 && eAov >= -8.0) out->fx = AM_FX_RISER | AM_FX_NOISE | (eBpost - eBpre >= 10.0 ? AM_FX_IMPACT : 0);
        // (no echo throw on a blend: two songs that fit do not need an effect to hide the join)
        else if (out->mVocal >= 0.25) out->fx = AM_FX_DUCK;
    } else if (st == AM_STYLE_RISER) {
        out->fx = AM_FX_NOISE | (rise >= 4.0 ? AM_FX_IMPACT : 0);
    } else if (st == AM_STYLE_LOOP_BRIDGE) {
        out->fx = AM_FX_NOISE | (rise >= tune::kBridgeImpactRise ? AM_FX_IMPACT : 0);   // the sweep builds a drop that is really coming; the hit only when it is big
    } else if (st == AM_STYLE_STUTTER_DROP) {
        out->fx = AM_FX_NOISE | AM_FX_IMPACT;
    } else if (st == AM_STYLE_BACKSPIN || st == AM_STYLE_TAPE_STOP) {
        out->fx = (rise >= 3.0 && energeticExit >= 8.0) ? AM_FX_IMPACT : AM_FX_NONE;
    } else if (st == AM_STYLE_CUT) {
        out->fx = rise >= 5.0 ? AM_FX_IMPACT : AM_FX_NONE;
    }
    return 1;
}

extern "C" int32_t am_plan(const AMSong* sa, const AMSong* sb, double notBefore, AMPlan* out) { return planCore(sa, sb, notBefore, -1, 0u, -1, out); }
extern "C" int32_t am_plan_ex(const AMSong* sa, const AMSong* sb, double notBefore, uint32_t excludeMask, int32_t lastStyle, AMPlan* out) { return planCore(sa, sb, notBefore, -1, excludeMask, lastStyle, out); }
extern "C" int32_t am_plan_excluding(const AMSong* sa, const AMSong* sb, double notBefore, uint32_t excludeMask, AMPlan* out) { return planCore(sa, sb, notBefore, -1, excludeMask, -1, out); }
extern "C" int32_t am_plan_style(const AMSong* sa, const AMSong* sb, double notBefore, int32_t style, AMPlan* out) {
    if (style < 0 || style >= AM_STYLE_COUNT) return 0;
    return planCore(sa, sb, notBefore, style, 0u, -1, out);
}

extern "C" void am_plan_describe(const AMPlan* p, char* buf, int32_t cap) {
    if (!buf || cap <= 0) return;
    buf[0] = 0;
    if (!p) return;
    std::string s = std::string("chose ") + am_style_name(p->style) + " | costs:";
    char tmp[160];
    for (int i = 0; i < AM_STYLE_COUNT; i++) {
        if (p->styleCost[i] > 1e8) continue;
        std::snprintf(tmp, sizeof(tmp), " %s %.2f;", am_style_name(i), p->styleCost[i]);
        s += tmp;
    }
    char fxb[96];
    am_fx_describe(p->fx, fxb, sizeof(fxb));
    std::snprintf(tmp, sizeof(tmp), " | effects: %s", fxb);
    s += tmp;
    std::snprintf(tmp, sizeof(tmp), " | tempo gap %.1f%%, outgoing takes %.0f%% (x%.3f), incoming x%.3f", 100.0 * (std::exp(p->mTempoGap) - 1.0), 100.0 * p->mSplit, 1.0 / p->vA, p->rhoB);
    s += tmp;
    std::snprintf(tmp, sizeof(tmp), " | vocals both %.2f (exit %.2f, entry %.2f), key clash %.1f, beat quality %.2f, exit energy %.1f/12, entry rise %.1f dB, entry drums %.0f dB",
                  p->mVocal, p->mExitVocal, p->mEntryVocal, p->mClash, p->mBeatQ, p->mExitEnergy, p->mEntryRise, p->mEntryPerc);
    s += tmp;
    std::snprintf(buf, (size_t)cap, "%s", s.c_str());
}
