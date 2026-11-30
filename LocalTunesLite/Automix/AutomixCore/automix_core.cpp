// AutomixCore - renderer (see automix_core.h). Turns a plan into a short audio file: it starts with the outgoing song (identical audio),
// builds the transition, and ends inside the plain incoming song so the player can hand over invisibly.
// The planner lives in automix_plan.cpp, the analyzer in automix_analyze.cpp.
#include "automix_core.h"
#include "automix_internal.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <limits>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "rubberband/RubberBandStretcher.h"

using namespace amc;

namespace {

const double kPi = 3.14159265358979323846;

// Failure codes in AMRenderInfo::status
enum {
    kOk = 0,
    kBadInput = 1,
    kStretchFailed = 2,
    kBeatsDisagree = 3,   // the two songs' beats could not be brought together
};

// Short tempo-synced tail used by the cut and the show styles.
namespace tune {
const double kCutTailLevel = 0.30, kCutTailFeedback = 0.45;
}

template <class T> T clampv(T x, T lo, T hi) { return x < lo ? lo : (x > hi ? hi : x); }
double smooth01(double x) { x = clampv(x, 0.0, 1.0); return x * x * (3 - 2 * x); }

}  // namespace

// ---------------------------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------------------------

namespace {

struct Stereo {
    std::vector<float> l, r;
    size_t size() const { return l.size(); }
};

struct Biquad {
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1 = 0, z2 = 0;
    static Biquad lowpass(double fc, double sr, double q = 0.70710678) {
        Biquad f;
        double w0 = 2 * kPi * fc / sr, c = std::cos(w0), al = std::sin(w0) / (2 * q);
        double a0 = 1 + al;
        f.b0 = (1 - c) / 2 / a0; f.b1 = (1 - c) / a0; f.b2 = (1 - c) / 2 / a0;
        f.a1 = -2 * c / a0; f.a2 = (1 - al) / a0;
        return f;
    }
    double run(double x) {
        double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
};

// Windowed-sinc resampler (table based). Only used when the two songs' sample rates differ.
Stereo resample(const float* L, const float* R, int64_t n, double srIn, double srOut) {
    Stereo o;
    if (n <= 0) return o;
    if (std::fabs(srIn - srOut) < 1e-6) {
        o.l.assign(L, L + n);
        o.r.assign(R, R + n);
        return o;
    }
    const double ratio = srIn / srOut;                    // input samples per output sample
    const int64_t m = (int64_t)std::floor((double)n / ratio);
    const double fc = std::min(1.0, srOut / srIn) * 0.96;
    const int hw = (int)std::ceil(16.0 / fc);             // half width in input samples
    const int phases = 512;
    const int taps = 2 * hw + 1;
    std::vector<float> table((size_t)phases * taps);
    for (int p = 0; p < phases; p++) {
        double frac = (double)p / phases;                 // position of the output sample after the centre input sample
        double sum = 0;
        for (int k = 0; k < taps; k++) {
            double x = (k - hw) - frac;
            double sinc = std::fabs(x) < 1e-9 ? 1.0 : std::sin(kPi * fc * x) / (kPi * fc * x);
            double w = 0.5 + 0.5 * std::cos(kPi * x / (hw + 1));
            double v = fc * sinc * w;
            table[(size_t)p * taps + k] = (float)v;
            sum += v;
        }
        for (int k = 0; k < taps; k++) table[(size_t)p * taps + k] = (float)(table[(size_t)p * taps + k] / sum);
    }
    o.l.assign((size_t)m, 0.f);
    o.r.assign((size_t)m, 0.f);
    for (int64_t i = 0; i < m; i++) {
        double pos = (double)i * ratio;
        int64_t c = (int64_t)std::floor(pos);
        int p = (int)std::lround((pos - c) * phases);
        if (p >= phases) { p = 0; c += 1; }
        const float* tp = &table[(size_t)p * taps];
        double sl = 0, sr2 = 0;
        for (int k = 0; k < taps; k++) {
            int64_t j = c + k - hw;
            if (j < 0 || j >= n) continue;
            sl += tp[k] * (double)L[j];
            sr2 += tp[k] * (double)R[j];
        }
        o.l[(size_t)i] = (float)sl;
        o.r[(size_t)i] = (float)sr2;
    }
    return o;
}

bool stretchWithMap(const Stereo& src, double sr, const std::map<size_t, size_t>& keys, size_t outLen, Stereo& out) {
    using RB = RubberBand::RubberBandStretcher;
    const size_t n = src.size();
    if (n < 4096 || outLen < 4096) return false;
    RB rb((size_t)std::lround(sr), 2, RB::OptionProcessOffline | RB::OptionEngineFiner | RB::OptionThreadingNever);
    rb.setTimeRatio((double)outLen / (double)n);
    rb.setPitchScale(1.0);
    rb.setExpectedInputDuration(n);
    rb.setKeyFrameMap(keys);
    const size_t block = 4096;
    for (size_t pos = 0; pos < n; pos += block) {
        size_t cnt = std::min(block, n - pos);
        const float* in[2] = {&src.l[pos], &src.r[pos]};
        rb.study(in, cnt, pos + cnt >= n);
    }
    out.l.clear(); out.r.clear();
    out.l.reserve(outLen + 8192); out.r.reserve(outLen + 8192);
    std::vector<float> bl, br;
    auto drain = [&]() {
        for (;;) {
            int av = rb.available();
            if (av <= 0) break;
            bl.resize((size_t)av); br.resize((size_t)av);
            float* o[2] = {bl.data(), br.data()};
            size_t got = rb.retrieve(o, (size_t)av);
            out.l.insert(out.l.end(), bl.begin(), bl.begin() + got);
            out.r.insert(out.r.end(), br.begin(), br.begin() + got);
            if (got == 0) break;
        }
    };
    for (size_t pos = 0; pos < n; pos += block) {
        size_t cnt = std::min(block, n - pos);
        const float* in[2] = {&src.l[pos], &src.r[pos]};
        rb.process(in, cnt, pos + cnt >= n);
        drain();
    }
    for (int guard = 0; guard < 2000 && rb.available() >= 0 && out.l.size() < outLen; guard++) drain();
    drain();
    out.l.resize(outLen, 0.f);
    out.r.resize(outLen, 0.f);
    return true;
}

// Onset strength at 1 kHz from the bass band plus the top band.
std::vector<double> onsetEnv(const std::vector<float>& l, const std::vector<float>& r, int64_t f0, int64_t f1, double sr) {
    std::vector<double> o;
    f0 = std::max<int64_t>(0, f0);
    f1 = std::min<int64_t>((int64_t)l.size(), f1);
    if (f1 - f0 < (int64_t)sr) return o;
    const int hop = std::max(1, (int)(sr / 1000.0));
    const int64_t nb = (f1 - f0) / hop;
    Biquad lp1 = Biquad::lowpass(180, sr), lp2 = Biquad::lowpass(180, sr), hp = Biquad::lowpass(2500, sr), hp2 = Biquad::lowpass(2500, sr);
    std::vector<double> eL((size_t)nb), eH((size_t)nb);
    for (int64_t b = 0; b < nb; b++) {
        double sl = 0, sh = 0;
        for (int k = 0; k < hop; k++) {
            int64_t i = f0 + b * hop + k;
            double x = 0.5 * ((double)l[(size_t)i] + (double)r[(size_t)i]);
            double lo = lp2.run(lp1.run(x));
            double hi = x - hp2.run(hp.run(x));
            sl += lo * lo; sh += hi * hi;
        }
        eL[(size_t)b] = std::sqrt(sl / hop);
        eH[(size_t)b] = std::sqrt(sh / hop);
    }
    o.assign((size_t)nb, 0.0);
    for (int64_t b = 1; b < nb; b++) {
        double dl = std::log(1 + 200 * eL[(size_t)b]) - std::log(1 + 200 * eL[(size_t)b - 1]);
        double dh = std::log(1 + 200 * eH[(size_t)b]) - std::log(1 + 200 * eH[(size_t)b - 1]);
        o[(size_t)b] = std::max(0.0, dl) + 0.3 * std::max(0.0, dh);
    }
    return o;
}

// Offset (ms) to delay B by so its onsets line up with A's. `conf` is a z-score: how far the best correlation stands
// above the typical correlation over all tried offsets (around 3 for noise, 8+ for a real match).
bool estimateLag(const std::vector<double>& a0, const std::vector<double>& b0, int maxLag, double& lagMs, double& conf, double* sharpOut = nullptr) {
    if (a0.size() < 1500 || a0.size() != b0.size()) return false;
    std::vector<double> a = a0, b = b0;
    double ma = 0, mb = 0;
    for (double v : a) ma += v;
    for (double v : b) mb += v;
    ma /= a.size(); mb /= b.size();
    for (double& v : a) v -= ma;
    for (double& v : b) v -= mb;
    const int W = 2 * maxLag + 1;
    std::vector<double> c((size_t)W, 0.0);
    for (int s = -maxLag; s <= maxLag; s++) {
        double sum = 0;
        for (size_t i = (size_t)maxLag; i + (size_t)maxLag < a.size(); i++) sum += a[i] * b[(size_t)((int64_t)i - s)];
        c[(size_t)(s + maxLag)] = sum;
    }
    int best = 0;
    for (int i = 1; i < W; i++) if (c[(size_t)i] > c[(size_t)best]) best = i;
    double mean = 0, var = 0;
    for (double v : c) mean += v;
    mean /= W;
    for (double v : c) var += (v - mean) * (v - mean);
    double sd = std::sqrt(var / W);
    if (sd <= 1e-12) return false;
    double off = 0;
    if (best > 0 && best < W - 1) {
        double ym = c[(size_t)best - 1], y0 = c[(size_t)best], yp = c[(size_t)best + 1];
        double dd = ym - 2 * y0 + yp;
        if (dd < 0) off = clampv(0.5 * (ym - yp) / dd, -0.5, 0.5);
    }
    lagMs = (best - maxLag) + off;
    conf = (c[(size_t)best] - mean) / sd;
    // How unique is the peak? The z-score above saturates near 3 for a clean, sharp match (one narrow spike among ~100 lags), so it cannot tell
    // "perfect" from "noise". Compare the peak with the best competing lag at least 25 ms away instead: >= 1.3 means one clear winner.
    if (sharpOut) {
        double second = -1e300;
        for (int i = 0; i < W; i++) if (std::abs(i - best) > 25 && c[(size_t)i] > second) second = c[(size_t)i];
        const double num = c[(size_t)best] - mean, den = second - mean;
        *sharpOut = den > 1e-12 ? num / den : (num > 0 ? 10.0 : 0.0);
    }
    return true;
}

// Where in the plain incoming song does the stretched audio at `outFrame` really sit? Rubber Band follows a changing
// stretch map to within a few ms but not exactly, so measure it: returns the offset (frames) to add to `srcFrame`,
// and the normalised correlation in `quality`.
int64_t findSpliceOffset(const std::vector<float>& out, int64_t outFrame, const std::vector<float>& src, int64_t srcFrame,
                         int64_t len, int64_t maxLag, double& quality) {
    quality = 0;
    const int64_t no = (int64_t)out.size(), ns = (int64_t)src.size();
    if (outFrame < 0 || outFrame + len > no || srcFrame - maxLag < 0 || srcFrame + len + maxLag > ns) return 0;
    double eo = 0;
    for (int64_t i = 0; i < len; i++) eo += (double)out[(size_t)(outFrame + i)] * out[(size_t)(outFrame + i)];
    if (eo < 1e-9) return 0;
    std::vector<double> ps((size_t)ns + 1, 0.0);
    for (int64_t i = 0; i < ns; i++) ps[(size_t)i + 1] = ps[(size_t)i] + (double)src[(size_t)i] * src[(size_t)i];
    auto corr = [&](int64_t lag, int64_t stride) {
        double c = 0;
        for (int64_t i = 0; i < len; i += stride) c += (double)out[(size_t)(outFrame + i)] * src[(size_t)(srcFrame + i + lag)];
        return c;
    };
    auto score = [&](int64_t lag, int64_t stride) {
        double c = corr(lag, stride);
        double es = ps[(size_t)(srcFrame + lag + len)] - ps[(size_t)(srcFrame + lag)];
        return stride == 1 ? c / std::sqrt(std::max(1e-12, eo * es)) : c;
    };
    int64_t best = 0;
    double bestV = -1e300;
    for (int64_t lag = -maxLag; lag <= maxLag; lag++) {
        double v = score(lag, 4);
        if (v > bestV) { bestV = v; best = lag; }
    }
    int64_t fine = best;
    bestV = -1e300;
    for (int64_t lag = best - 6; lag <= best + 6; lag++) {
        if (srcFrame + lag < 0 || srcFrame + lag + len > ns) continue;
        double v = score(lag, 1);
        if (v > bestV) { bestV = v; fine = lag; }
    }
    quality = bestV;
    return fine;
}

struct Render {
    Stereo mix;
    double sr = 44100;
    std::vector<std::pair<double, double>> knots;     // file time -> incoming song time
};

// Limiter that only acts where the two songs sum past 0 dBFS (the pure ends stay untouched).
// One look-ahead gain-reduction stage: windows of +-wSec, anything above `ceil` is brought down to it, the gain is smoothed so it never clicks.
static void limitStage(Stereo& mix, double sr, double wSec, float ceil) {
    const int W = std::max(1, (int)(wSec * sr));
    const size_t n = mix.size();
    std::vector<float> req(n, 1.f);
    bool any = false;
    for (size_t i = 0; i < n; i++) {
        float pk = std::max(std::fabs(mix.l[i]), std::fabs(mix.r[i]));
        if (pk > ceil) { req[i] = ceil / pk; any = true; }
    }
    if (!any) return;
    std::vector<float> mn(n, 1.f);
    std::deque<size_t> dq;
    for (size_t i = 0; i < n + (size_t)W; i++) {          // sliding minimum over [i-2W, i]
        if (i < n) {
            while (!dq.empty() && req[dq.back()] >= req[i]) dq.pop_back();
            dq.push_back(i);
        }
        while (!dq.empty() && dq.front() + 2 * (size_t)W < i) dq.pop_front();
        if (i >= (size_t)W) { size_t c = i - (size_t)W; if (c < n) mn[c] = req[dq.front()]; }
    }
    // box average over +-W (never above the minimum at the over itself, because mn is already a +-W minimum)
    std::vector<double> cs2(n + 1, 0.0);
    for (size_t i = 0; i < n; i++) cs2[i + 1] = cs2[i] + mn[i];
    for (size_t i = 0; i < n; i++) {
        size_t lo = i > (size_t)W ? i - (size_t)W : 0, hi = std::min(n, i + (size_t)W + 1);
        float g = (float)((cs2[hi] - cs2[lo]) / (double)(hi - lo));
        g = std::min(g, req[i]);
        mix.l[i] *= g; mix.r[i] *= g;
    }
}

// Two stages. A transition of two loud, modern masters can sum to twice full scale; a single fast (12 ms) limiter then bites every kick, which is the
// pumping heard in a mix. The slow stage first rides the overlap down smoothly (a DJ turning the channel down), the fast stage only catches what is left.
void limitSum(Stereo& mix, double sr) {
    limitStage(mix, sr, 0.140, 1.30f);
    limitStage(mix, sr, 0.012, 1.0f);
}

// How many dB the new song may be boosted before its own peaks pass 0.98 of full scale (capped between -6 and +3 dB). A loud master has no headroom:
// the +3 dB loudness match then makes every kick a limiter hit for the first seconds of the new song.
static double boostCapDb(const Stereo& B, double sr, double t0, double t1) {
    const int64_t i0 = std::max<int64_t>(0, (int64_t)std::llround(t0 * sr)), i1 = std::min<int64_t>((int64_t)B.size(), (int64_t)std::llround(t1 * sr));
    float pk = 0.f;
    for (int64_t i = i0; i < i1; i++) pk = std::max(pk, std::max(std::fabs(B.l[(size_t)i]), std::fabs(B.r[(size_t)i])));
    if (pk < 1e-3f) return 3.0;
    return clampv(20.0 * std::log10(0.98 / (double)pk), -6.0, 3.0);
}

// Delays (or advances) a stereo signal by a whole number of frames.
void shiftFrames(Stereo& s, int64_t by) {
    if (by == 0) return;
    const int64_t n = (int64_t)s.size();
    Stereo o;
    o.l.assign((size_t)n, 0.f);
    o.r.assign((size_t)n, 0.f);
    for (int64_t i = 0; i < n; i++) {
        int64_t j = i - by;
        if (j >= 0 && j < n) { o.l[(size_t)i] = s.l[(size_t)j]; o.r[(size_t)i] = s.r[(size_t)j]; }
    }
    s = std::move(o);
}

double rmsDb(const std::vector<float>& l, const std::vector<float>& r, int64_t f0, int64_t f1) {
    f0 = std::max<int64_t>(0, f0);
    f1 = std::min<int64_t>((int64_t)l.size(), f1);
    if (f1 <= f0) return -120;
    double s = 0;
    for (int64_t i = f0; i < f1; i++) s += 0.5 * ((double)l[(size_t)i] * l[(size_t)i] + (double)r[(size_t)i] * r[(size_t)i]);
    return 10 * std::log10(std::max(1e-12, s / (double)(f1 - f0)));
}

}  // namespace

// ---------------------------------------------------------------------------------------------
// Renderer for the styles without tempo lock: filter fade, soft blend, echo out, cut.
// The incoming song is NOT stretched, so after the transition it matches the plain song exactly (a trivial splice).
// ---------------------------------------------------------------------------------------------
namespace {

// Time-varying low-/high-pass (RBJ biquad, Q = 0.707). It runs on every sample and is blended in and out with a wet amount,
// so engaging it never clicks and a wet amount of 0 is bit-exact bypass.
struct Sweep {
    bool hp = false;
    double b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0, z1 = 0, z2 = 0;
    void set(double fc, double sr) {
        fc = clampv(fc, 20.0, 0.45 * sr);
        const double w0 = 2 * kPi * fc / sr, c = std::cos(w0), al = std::sin(w0) / (2 * 0.70710678), a0 = 1 + al;
        if (hp) { b0 = (1 + c) / 2 / a0; b1 = -(1 + c) / a0; b2 = b0; }
        else    { b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0;  b2 = b0; }
        a1 = -2 * c / a0; a2 = (1 - al) / a0;
    }
    double run(double x) {
        double y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
};

double lerpExp(double f0, double f1, double s) { return f0 * std::pow(f1 / f0, s); }

// Where the real kicks / hats sit relative to a beat grid: onsets happen at grid + d (seconds, |d| <= 50 ms).
// For every beat the strongest (5 ms smoothed) onset within +-50 ms is found; d is the median of those offsets and `conf` is
// how many of the beats agree with it to within 7 ms (so 5 or more out of 8 is a trustworthy measurement).
// `x0` is the song time of x's first frame.
bool gridOffset(const Stereo& x, double x0, double sr, const double* beats, int nBeats, double& dOut, double& conf) {
    dOut = 0; conf = 0;
    if (nBeats < 4) return false;
    const double t0 = beats[0] - 0.15, t1 = beats[nBeats - 1] + 0.15;
    const int64_t f0 = std::max<int64_t>(0, (int64_t)std::llround((t0 - x0) * sr));
    const int64_t f1 = std::min<int64_t>((int64_t)x.size(), (int64_t)std::llround((t1 - x0) * sr));
    std::vector<double> oe = onsetEnv(x.l, x.r, f0, f1, sr);
    if (oe.size() < 400) return false;
    const int hop = std::max(1, (int)(sr / 1000.0));
    const double dt = (double)hop / sr, tBin0 = x0 + (double)f0 / sr;
    std::vector<double> sm(oe.size(), 0.0);                                  // 5 ms box smoothing
    for (size_t i = 0; i < oe.size(); i++) {
        double s = 0; int n = 0;
        for (int k = -2; k <= 2; k++) { long j = (long)i + k; if (j >= 0 && j < (long)oe.size()) { s += oe[(size_t)j]; n++; } }
        sm[i] = s / n;
    }
    std::vector<double> offs;
    for (int b = 0; b < nBeats; b++) {
        const long c0 = std::lround((beats[b] - tBin0) / dt);
        const long lo = c0 - 50, hi = c0 + 50;
        if (lo < 0 || hi >= (long)sm.size()) continue;
        long bi = lo;
        for (long i = lo; i <= hi; i++) if (sm[(size_t)i] > sm[(size_t)bi]) bi = i;
        if (sm[(size_t)bi] < 1e-6) continue;
        offs.push_back((double)(bi - c0) * dt);
    }
    if (offs.size() < 4) return false;
    std::vector<double> so = offs;
    std::sort(so.begin(), so.end());
    const double med = so[so.size() / 2];
    int agree = 0;
    for (double o : offs) if (std::fabs(o - med) <= 0.007) agree++;
    dOut = med;
    conf = (double)agree;
    return true;
}

// Where does the kick (onset peak within +-50 ms) of EACH expected beat actually sit? offs[b] = measured - expected (seconds); found[b] = 0 when there is no
// clear peak. Used to see how faithfully a time-stretched loop follows its beat map, beat by beat.
static void beatOffsets(const Stereo& x, double x0, double sr, const double* beats, int nBeats, std::vector<double>& offs, std::vector<char>& found) {
    offs.assign((size_t)nBeats, 0.0); found.assign((size_t)nBeats, 0);
    if (nBeats < 2) return;
    const double t0 = beats[0] - 0.15, t1 = beats[nBeats - 1] + 0.15;
    const int64_t f0 = std::max<int64_t>(0, (int64_t)std::llround((t0 - x0) * sr));
    const int64_t f1 = std::min<int64_t>((int64_t)x.size(), (int64_t)std::llround((t1 - x0) * sr));
    std::vector<double> oe = onsetEnv(x.l, x.r, f0, f1, sr);
    if (oe.size() < 400) return;
    const int hop = std::max(1, (int)(sr / 1000.0));
    const double dt = (double)hop / sr, tBin0 = x0 + (double)f0 / sr;
    std::vector<double> sm(oe.size(), 0.0);
    for (size_t i = 0; i < oe.size(); i++) {
        double sum = 0; int n = 0;
        for (int k = -2; k <= 2; k++) { long j = (long)i + k; if (j >= 0 && j < (long)oe.size()) { sum += oe[(size_t)j]; n++; } }
        sm[i] = sum / n;
    }
    for (int b = 0; b < nBeats; b++) {
        const long c0 = std::lround((beats[b] - tBin0) / dt);
        const long lo = c0 - 50, hi = c0 + 50;
        if (lo < 0 || hi >= (long)sm.size()) continue;
        long bi = lo;
        for (long i = lo; i <= hi; i++) if (sm[(size_t)i] > sm[(size_t)bi]) bi = i;
        if (sm[(size_t)bi] < 1e-6) continue;
        offs[(size_t)b] = (double)(bi - c0) * dt; found[(size_t)b] = 1;
    }
}

// Robust straight line through (x, y): Theil-Sen (median of pairwise slopes, median intercept). mad = median absolute deviation from the line.
static bool robustLine(const std::vector<double>& xs, const std::vector<double>& ys, double& a, double& b, double& mad) {
    const size_t n = xs.size();
    if (n < 12) return false;
    std::vector<double> sl;
    for (size_t i = 0; i < n; i++) for (size_t j = i + 4; j < n; j++) sl.push_back((ys[j] - ys[i]) / (xs[j] - xs[i]));
    if (sl.empty()) return false;
    std::sort(sl.begin(), sl.end()); b = sl[sl.size() / 2];
    std::vector<double> ic; for (size_t i = 0; i < n; i++) ic.push_back(ys[i] - b * xs[i]);
    std::sort(ic.begin(), ic.end()); a = ic[ic.size() / 2];
    std::vector<double> rs; for (size_t i = 0; i < n; i++) rs.push_back(std::fabs(ys[i] - (a + b * xs[i])));
    std::sort(rs.begin(), rs.end()); mad = rs[rs.size() / 2];
    return true;
}

// 4th-order 180 Hz low-pass (low + (x - low) = x exactly), the same crossover the beat-locked renderer uses.
void splitLow(const std::vector<float>& x, std::vector<float>& low, double sr) {
    Biquad f1 = Biquad::lowpass(180, sr), f2 = Biquad::lowpass(180, sr);
    low.resize(x.size());
    for (size_t i = 0; i < x.size(); i++) low[i] = (float)f2.run(f1.run((double)x[i]));
}

// Shape of a filter-based overlap. u = 0 at the start of the overlap, 1 at its end, the new song's cue sits at u = 0.5.
struct FreeShape {
    double aG0, aG1;                           // outgoing highs: full level before aG0, silent from aG1 (equal power)
    double bG0, bG1;                           // incoming highs: silent before bG0, full level from bG1
    bool aHP; double aF0, aF1, aW0, aW1;       // outgoing filter sweeps aF0 -> aF1 over u in [aW0, aW1]
    double bF0, bF1, bW0, bW1;                 // incoming low-pass opens bF0 -> bF1 over u in [bW0, bW1], then bypassed
    double swapU, swapW;                       // bass swap (180 Hz and below) centred at swapU, this wide (in u)
};

FreeShape shapeFor(int32_t style) {
    if (style == AM_STYLE_FILTER_FADE) {
        //        aG0   aG1   bG0   bG1   aHP   aF0  aF1   aW0   aW1   bF0  bF1    bW0   bW1   swapU swapW
        return {0.55, 1.00, 0.00, 0.50, true, 40, 5000, 0.15, 0.95, 400, 16000, 0.30, 0.70, 0.50, 0.06};
    }
    // soft blend: gentle low-pass on the old song, the new one fades in from dark
    return {0.20, 0.95, 0.05, 0.60, false, 16000, 1800, 0.20, 0.95, 1200, 16000, 0.10, 0.75, 0.50, 0.25};
}

}  // namespace

namespace {

// Flanger: a short delay whose time is swept by a low-frequency oscillator, with feedback. `mix` is blended in by the caller.
struct Flanger {
    std::vector<double> buf;
    size_t idx = 0;
    double phase = 0;
    explicit Flanger(double sr) : buf((size_t)(0.012 * sr) + 8, 0.0) {}
    // rateHz / depth (0...1) / feedback are updated by the caller every sample or block.
    double run(double x, double sr, double rateHz, double depth, double feedback) {
        const double n = (double)buf.size();
        phase += 2 * kPi * rateHz / sr; if (phase > 2 * kPi) phase -= 2 * kPi;
        const double d = (0.0015 + 0.0045 * depth * (0.5 + 0.5 * std::sin(phase))) * sr;   // 1.5 ms ... 6 ms
        double rp = (double)idx - d; while (rp < 0) rp += n;
        const size_t i0 = (size_t)rp % buf.size(), i1 = (i0 + 1) % buf.size();
        const double fr = rp - std::floor(rp);
        const double delayed = buf[i0] * (1 - fr) + buf[i1] * fr;
        buf[idx] = x + feedback * delayed;
        idx = (idx + 1) % buf.size();
        return delayed;
    }
};

// Small stereo reverb (8 damped combs + 4 allpasses per channel, the classic Schroeder/Freeverb layout).
struct Reverb {
    struct Comb {
        std::vector<double> b; size_t i = 0; double lp = 0;
        double run(double x, double fb, double damp) {
            const double y = b[i];
            lp = y * (1 - damp) + lp * damp;
            b[i] = x + lp * fb;
            if (++i >= b.size()) i = 0;
            return y;
        }
    };
    struct AP {
        std::vector<double> b; size_t i = 0;
        double run(double x) {
            const double y = b[i];
            const double o = -x + y;
            b[i] = x + 0.5 * y;
            if (++i >= b.size()) i = 0;
            return o;
        }
    };
    Comb cL[8], cR[8];
    AP aL[4], aR[4];
    double fb = 0.90, damp = 0.30;
    explicit Reverb(double sr) {
        static const int ct[8] = {1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617};
        static const int at[4] = {556, 441, 341, 225};
        const double k = sr / 44100.0;
        for (int i = 0; i < 8; i++) { cL[i].b.assign((size_t)(ct[i] * k) + 1, 0.0); cR[i].b.assign((size_t)((ct[i] + 23) * k) + 1, 0.0); }
        for (int i = 0; i < 4; i++) { aL[i].b.assign((size_t)(at[i] * k) + 1, 0.0); aR[i].b.assign((size_t)((at[i] + 23) * k) + 1, 0.0); }
    }
    void run(double in, double& outL, double& outR) {
        double l = 0, r = 0;
        const double x = in * 0.06;
        for (int i = 0; i < 8; i++) { l += cL[i].run(x, fb, damp); r += cR[i].run(x, fb, damp); }
        for (int i = 0; i < 4; i++) { l = aL[i].run(l); r = aR[i].run(r); }
        outL = l; outR = r;
    }
};

}  // namespace

namespace {
double rmsLinRange(const Stereo& m, double sr, double t0, double t1);
void addNoiseSweep(Stereo& mix, double sr, double t0, double t1, double level);
void addImpact(Stereo& mix, double sr, double t, double level);
}  // namespace

static void* renderFree(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    const float* aR = aa->right ? aa->right : aa->left;
    const float* bR = ab->right ? ab->right : ab->left;
    const int style = p->style;
    const bool echo = style == AM_STYLE_ECHO_OUT, cut = style == AM_STYLE_CUT;
    const bool loopRoll = style == AM_STYLE_LOOP_ROLL, riser = style == AM_STYLE_RISER;
    const bool wash = style == AM_STYLE_WASHOUT, tape = style == AM_STYLE_TAPE_STOP;
    const bool landing = cut || echo || loopRoll || riser || wash || tape;   // the old song leaves on a bar line, the new one lands on its bar line
    const double per = clampv(p->period, 0.25, 1.5);

    // ---- timeline (file time 0 = p->fileStart)
    const double D = p->aEnd - p->aStart;                          // overlap length (cut / echo: the lead-in before the cut)
    if (!(D > 0.2) || !(sr > 8000)) { info->status = kBadInput; return nullptr; }
    const double tS = kPre;                                        // overlap starts after kPre seconds of pure outgoing song
    const double tM = landing ? tS + D : tS + 0.5 * D;             // the incoming cue lands here
    const double tE = tS + D;                                      // end of the overlap
    const double echoEnd = tE + 8.0 * per;
    const double washEnd = tE + 3.6;                               // the reverb tail is gone by then
    const double blendEnd = echo ? echoEnd : (wash ? washEnd : tE);
    const double spliceFile = (echo ? std::max(echoEnd, tE + 4.0) : (landing ? tE + 4.0 : tE)) + 0.6;
    const double trimRamp = landing ? 4.0 : std::max(0.5, tE - tM);
    const int64_t usedFrames = (int64_t)std::llround((spliceFile + kSpliceBack) * sr);
    const int64_t total = usedFrames + 64;

    // ---- outgoing audio on the file timeline
    Stereo A;
    A.l.assign((size_t)total, 0.f); A.r.assign((size_t)total, 0.f);
    const int64_t aOffset = (int64_t)std::llround((aa->startTime - p->fileStart) * sr);
    for (int64_t i = 0; i < aa->frames; i++) {
        int64_t j = i + aOffset;
        if (j < 0 || j >= total) continue;
        A.l[(size_t)j] = aa->left[i];
        A.r[(size_t)j] = aR[i];
    }

    // ---- incoming audio at the outgoing rate, placed so that song time bCue sits at file time tM
    Stereo bAll = resample(ab->left, bR, ab->frames, ab->sampleRate, sr);
    // Cut / echo: B's first kick must land exactly one beat after A's last kick. Trackers are typically 10-30 ms off the real
    // kicks and differently so for each song, so measure both and move B by the difference (the same job the lag
    // measurement does for the beat-locked styles).
    double shiftB = 0, dA = 0, dB = 0, cA = 0, cB = 0;
    bool haveGrid = false;
    if (landing) {
        Stereo aRaw;
        aRaw.l.assign(aa->left, aa->left + aa->frames);
        aRaw.r.assign(aR, aR + aa->frames);
        const bool okA = gridOffset(aRaw, aa->startTime, sr, &p->aBeats[8], 8, dA, cA);
        const bool okB = gridOffset(bAll, ab->startTime, sr, p->bBeats, 8, dB, cB);
        if (okA && okB && cA >= 5 && cB >= 5) { shiftB = clampv(dA - dB, -0.045, 0.045); haveGrid = true; }
    }
    const int64_t jOff = (int64_t)std::llround((tM + shiftB) * sr) - (int64_t)std::llround((p->bCue - ab->startTime) * sr);
    const double delta = ab->startTime - (double)jOff / sr;       // song time = file time + delta (no stretching)
    if (jOff + (int64_t)bAll.size() < usedFrames) { info->status = kBadInput; return nullptr; }   // not enough incoming audio
    Stereo B;
    B.l.assign((size_t)total, 0.f); B.r.assign((size_t)total, 0.f);
    for (int64_t i = 0; i < (int64_t)bAll.size(); i++) {
        int64_t j = jOff + i;
        if (j < 0 || j >= total) continue;
        B.l[(size_t)j] = bAll.l[(size_t)i];
        B.r[(size_t)j] = bAll.r[(size_t)i];
    }

    // ---- loudness match around the cue
    double trimDb = 0;
    {
        const double wa = cut ? 0.5 : (landing ? 2.0 * per : 0.25 * D), wb = landing ? 2.0 : 0.25 * D;
        double da = rmsDb(A.l, A.r, (int64_t)((tM - wa) * sr), (int64_t)(tM * sr));
        double db = rmsDb(B.l, B.r, (int64_t)(tM * sr), (int64_t)((tM + wb) * sr));
        if (da > -60 && db > -60) trimDb = clampv(da - db, -4.0, 3.0);
    }
    trimDb = std::min(trimDb, boostCapDb(B, sr, tM, tM + 6.0));
    const double trimLin = std::pow(10.0, trimDb / 20.0);
    // File time of B's real first kick (cut / echo). The old song is gone just before it.
    const double tK = tM + (haveGrid ? dA : 0.0);
    auto trimAt = [&](double t) {
        if (t < tM) return trimLin;
        if (t >= tM + trimRamp) return 1.0;
        return std::pow(trimLin, 1.0 - smooth01((t - tM) / trimRamp));
    };

    Stereo mix;
    mix.l.assign((size_t)usedFrames, 0.f); mix.r.assign((size_t)usedFrames, 0.f);
    double peak = 0;
    auto put = [&](int64_t i, double ol, double orr) {
        mix.l[(size_t)i] = (float)ol; mix.r[(size_t)i] = (float)orr;
        peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
    };

    if (cut) {
        // A few milliseconds of equal-power crossfade centred on the bar line: a clean DJ-style cut.
        // The old song's last half beat also feeds a short half-beat delay (high-passed, darkened) so it rings out under the
        // new song instead of stopping dead. The tail is gone ~3 beats later, long before the splice back to the plain song.
        const size_t dl = std::max<size_t>(64, (size_t)std::llround(0.5 * per * sr));
        std::vector<double> bufL(dl, 0.0), bufR(dl, 0.0);
        Sweep hpL, hpR, lpL, lpR;
        hpL.hp = hpR.hp = true;
        hpL.set(180, sr); hpR.set(180, sr); lpL.set(3500, sr); lpR.set(3500, sr);
        size_t idx = 0;
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr;
            const double send = smooth01((t - (tM - 0.5 * per)) / 0.005) * (1.0 - smooth01((t - (tM - 0.007)) / 0.005));
            const double rl = bufL[idx], rr = bufR[idx];
            bufL[idx] = send * A.l[(size_t)i] + tune::kCutTailFeedback * lpL.run(hpL.run(rl));
            bufR[idx] = send * A.r[(size_t)i] + tune::kCutTailFeedback * lpR.run(hpR.run(rr));
            idx = (idx + 1) % dl;
            const double wet = tune::kCutTailLevel * (1.0 - smooth01((t - (tM + 1.5 * per)) / (1.5 * per)));
            const double x = smooth01((t - (tK - 0.027)) / 0.024);
            const double gA = std::cos(x * kPi / 2), gB = std::sin(x * kPi / 2), tr = trimAt(t);
            put(i, gA * A.l[(size_t)i] + wet * rl + tr * gB * B.l[(size_t)i],
                   gA * A.r[(size_t)i] + wet * rr + tr * gB * B.r[(size_t)i]);
        }
    } else if (echo) {
        // The old song's last two beats feed a one-beat delay (high-passed and darkened in the loop, like a DJ echo unit).
        // The dry old song is cut on the bar line, the echo rings under the new song and is gone after 8 beats.
        const size_t dl = std::max<size_t>(64, (size_t)std::llround(per * sr));
        std::vector<double> bufL(dl, 0.0), bufR(dl, 0.0);
        Sweep hpL, hpR, lpL, lpR;
        hpL.hp = hpR.hp = true;
        hpL.set(150, sr); hpR.set(150, sr); lpL.set(4000, sr); lpR.set(4000, sr);
        size_t idx = 0;
        const double fb = 0.55, level = 0.65;
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr;
            const double send = smooth01((t - (tM - 2.0 * per)) / 0.005) * (1.0 - smooth01((t - (tM - 0.007)) / 0.005));
            const double rl = bufL[idx], rr = bufR[idx];
            bufL[idx] = send * A.l[(size_t)i] + fb * lpL.run(hpL.run(rl));
            bufR[idx] = send * A.r[(size_t)i] + fb * lpR.run(hpR.run(rr));
            idx = (idx + 1) % dl;
            const double wet = level * (1.0 - smooth01((t - (tM + 6.0 * per)) / (2.0 * per)));
            const double xa = smooth01((t - (tK - 0.016)) / 0.010), xb = smooth01((t - (tK - 0.014)) / 0.010);
            const double gA = std::cos(xa * kPi / 2), gB = std::sin(xb * kPi / 2), tr = trimAt(t);
            put(i, gA * A.l[(size_t)i] + wet * rl + tr * gB * B.l[(size_t)i],
                   gA * A.r[(size_t)i] + wet * rr + tr * gB * B.r[(size_t)i]);
        }
    } else if (loopRoll || riser) {
        // Build-ups. The old song is processed on its own timeline first:
        //  loop roll: the last bar is a loop of its first beat's audio: beat 1 plays, beat 2 repeats it, beat 3 = two repeats of a half beat,
        //             beat 4 = four repeats of a quarter beat (every repeat starts with the bar's downbeat, so the hit / word is what is repeated)
        //  riser:     the last 2 bars play normally
        // Both then get a rising high-pass, a flanger that speeds up and gets deeper, and a little echo, and are cut on the bar line (with a
        // short tail) while the new song lands. In the last 2 beats the new song's highs (hats / air) are layered in under the build.
        std::vector<float> Wl((size_t)usedFrames, 0.f), Wr((size_t)usedFrames, 0.f);
        const int64_t i0 = (int64_t)std::llround(tS * sr), i1 = (int64_t)std::llround(tM * sr);
        for (int64_t i = 0; i < usedFrames; i++) { Wl[(size_t)i] = A.l[(size_t)i]; Wr[(size_t)i] = A.r[(size_t)i]; }
        if (loopRoll) {
            const double beatLen = (double)(i1 - i0) / 4.0;
            const int fadeN = std::max<int>(8, (int)(0.003 * sr));
            for (int64_t i = i0; i < i1; i++) {
                const double pos = (double)(i - i0);
                const int beat = (int)std::min(3.0, std::floor(pos / beatLen));
                if (beat == 0) continue;                                         // beat 1 plays as it is
                const int reps = beat == 1 ? 1 : (beat == 2 ? 2 : 4);              // repeats of the loop inside this beat
                const double loopLen = beatLen / (beat == 1 ? 1.0 : (double)reps);   // 1 beat, 1/2 beat, 1/4 beat
                const double within = pos - beat * beatLen;
                const double k = std::fmod(within, loopLen);                       // position inside the loop
                const double src = (double)i0 + k;
                const int64_t s0 = (int64_t)src; const double fr = src - (double)s0;
                double gl = (1 - fr) * A.l[(size_t)s0] + fr * A.l[(size_t)s0 + 1];
                double gr = (1 - fr) * A.r[(size_t)s0] + fr * A.r[(size_t)s0 + 1];
                const double e = std::min(1.0, std::min(k / fadeN, (loopLen - k) / fadeN));   // 3 ms fades: no clicks at the loop points
                const double g = smooth01(e);
                Wl[(size_t)i] = (float)(g * gl); Wr[(size_t)i] = (float)(g * gr);
            }
        }
        Sweep hpL, hpR; hpL.hp = hpR.hp = true;
        Flanger flL(sr), flR(sr);
        const size_t dl = std::max<size_t>(64, (size_t)std::llround(0.5 * per * sr));
        std::vector<double> eL(dl, 0.0), eR(dl, 0.0); size_t ei = 0;
        Sweep bHpL, bHpR; bHpL.hp = bHpR.hp = true; bHpL.set(3500, sr); bHpR.set(3500, sr);
        Sweep tHpL, tHpR, tLpL, tLpR; tHpL.hp = tHpR.hp = true;
        tHpL.set(180, sr); tHpR.set(180, sr); tLpL.set(3500, sr); tLpR.set(3500, sr);
        double wet = 0;
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr;
            const double u = clampv((t - tS) / D, 0.0, 1.0);
            const bool on = t >= tS - 0.02 && t < tM + 0.02;
            if ((i & 31) == 0) {
                const double fc = lerpExp(40.0, loopRoll ? 1600.0 : 1400.0, smooth01(u * u));
                hpL.set(fc, sr); hpR.b0 = hpL.b0; hpR.b1 = hpL.b1; hpR.b2 = hpL.b2; hpR.a1 = hpL.a1; hpR.a2 = hpL.a2;
                wet = 0.8 * smooth01((u - 0.05) / 0.9);                // never fully thin: some low end stays until the drop
            }
            double xl = Wl[(size_t)i], xr = Wr[(size_t)i];
            if (on) {
                const double hl = hpL.run(xl), hr = hpR.run(xr);
                xl += wet * (hl - xl); xr += wet * (hr - xr);                              // rising high-pass
                const double rate = 0.35 + 3.2 * u * u, depth = 0.25 + 0.75 * u, fbk = 0.35 + 0.35 * u;
                const double fx = flL.run(xl, sr, rate, depth, fbk), fy = flR.run(xr, sr, rate * 1.03, depth, fbk);
                const double mixF = (loopRoll ? 0.55 : 0.65) * smooth01(u * 1.3);
                xl = xl * (1 - 0.35 * mixF) + mixF * fx; xr = xr * (1 - 0.35 * mixF) + mixF * fy;
            }
            // a gentle echo send over the second half of the build, plus the tail after the cut
            const double sendAmt = smooth01((t - (tS + 0.5 * D)) / (0.5 * D)) * 0.35 * (1.0 - smooth01((t - (tM - 0.007)) / 0.005));
            const double rl = eL[ei], rr = eR[ei];
            eL[ei] = sendAmt * xl + tune::kCutTailFeedback * tLpL.run(tHpL.run(rl));
            eR[ei] = sendAmt * xr + tune::kCutTailFeedback * tLpR.run(tHpR.run(rr));
            ei = (ei + 1) % dl;
            const double tail = 0.55 * (1.0 - smooth01((t - (tM + 1.5 * per)) / (1.5 * per)));
            const double xc = smooth01((t - (tK - 0.027)) / 0.024);
            const double gA = std::cos(xc * kPi / 2), gB = std::sin(xc * kPi / 2), tr = trimAt(t);
            // the new song's highs under the last 2 beats (they step out as the full song arrives)
            const double preAmt = (p->mTempoGap <= 0.05 ? 0.45 : 0.0) * smooth01((t - (tK - 2.0 * per)) / (1.6 * per)) * (1.0 - gB);
            const size_t k = (size_t)i;
            const double blL = (double)B.l[k], blR = (double)B.r[k];
            const double pl = preAmt * bHpL.run(blL), pr = preAmt * bHpR.run(blR);
            put(i, gA * xl + tail * rl + tr * (gB * blL + pl), gA * xr + tail * rr + tr * (gB * blR + pr));
        }
    } else if (wash) {
        // The old song's last beat goes into a long reverb (high-passed so the tail is airy, not boomy). The dry song is cut on the bar line,
        // the tail rings for ~3.5 s under the new song and is faded out smoothly. Hides tempo / key differences between the songs.
        Reverb rv(sr);
        Sweep hpS, lpS; hpS.hp = true; hpS.set(220, sr); lpS.set(5000, sr);
        Sweep hpR2; hpR2.hp = true; hpR2.set(220, sr);
        Sweep lpR2; lpR2.set(5000, sr);
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr;
            const double send = smooth01((t - (tM - 1.0 * per)) / (0.4 * per)) * (1.0 - smooth01((t - (tM - 0.007)) / 0.005));
            const double mono = 0.5 * ((double)A.l[(size_t)i] + (double)A.r[(size_t)i]);
            const double in = send * lpS.run(hpS.run(mono));
            double wl = 0, wr = 0;
            rv.run(in, wl, wr);
            const double wetG = 2.2 * (1.0 - smooth01((t - (tM + 1.2)) / 2.2));
            const double xc = smooth01((t - (tK - 0.027)) / 0.024);
            const double gA = std::cos(xc * kPi / 2), gB = std::sin(xc * kPi / 2), tr = trimAt(t);
            put(i, gA * A.l[(size_t)i] + wetG * wl + tr * gB * B.l[(size_t)i],
                   gA * A.r[(size_t)i] + wetG * wr + tr * gB * B.r[(size_t)i]);
        }
        (void)hpR2; (void)lpR2;
    } else if (tape) {
        // Turntable brake: the old song's playback speed falls to zero over the lead-in (a little pitch drop and slow-down), and the new song
        // drops in on the bar line.
        const double kExp = 1.6;
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr;
            double xl, xr;
            if (t < tS) { xl = A.l[(size_t)i]; xr = A.r[(size_t)i]; }
            else if (t >= tM) { xl = 0; xr = 0; }
            else {
                const double u = (t - tS) / D;
                const double readT = tS + D * (1.0 - std::pow(1.0 - u, kExp + 1.0)) / (kExp + 1.0);   // integral of the falling speed
                const double src = readT * sr;
                const int64_t s0 = (int64_t)src; const double fr = src - (double)s0;
                xl = (1 - fr) * A.l[(size_t)s0] + fr * A.l[(size_t)s0 + 1];
                xr = (1 - fr) * A.r[(size_t)s0] + fr * A.r[(size_t)s0 + 1];
                const double g = 1.0 - 0.85 * smooth01((u - 0.55) / 0.45);                            // fades over the last bit of the stop
                xl *= g; xr *= g;
            }
            const double xc = smooth01((t - (tK - 0.020)) / 0.016);
            const double gA = (t >= tS) ? std::cos(xc * kPi / 2) : 1.0, gB = std::sin(xc * kPi / 2), tr = trimAt(t);
            put(i, gA * xl + tr * gB * B.l[(size_t)i], gA * xr + tr * gB * B.r[(size_t)i]);
        }
    } else {
        // Filter fade / soft blend: bass swap at the cue, a sweeping filter on the highs of each song.
        const FreeShape S = shapeFor(style);
        std::vector<float> aLl, aLr, bLl, bLr;
        splitLow(A.l, aLl, sr); splitLow(A.r, aLr, sr); splitLow(B.l, bLl, sr); splitLow(B.r, bLr, sr);
        Sweep fAl, fAr, fBl, fBr;
        fAl.hp = fAr.hp = S.aHP;
        double wetA = 0, wetB = 0;
        const double sw0 = S.swapU - 0.5 * S.swapW;
        for (int64_t i = 0; i < usedFrames; i++) {
            const double t = (double)i / sr, u = (t - tS) / D;
            if ((i & 31) == 0) {
                const double sA = smooth01((u - S.aW0) / (S.aW1 - S.aW0));
                const double sB = smooth01((u - S.bW0) / (S.bW1 - S.bW0));
                fAl.set(lerpExp(S.aF0, S.aF1, sA), sr); fAr.b0 = fAl.b0; fAr.b1 = fAl.b1; fAr.b2 = fAl.b2; fAr.a1 = fAl.a1; fAr.a2 = fAl.a2;
                fBl.set(lerpExp(S.bF0, S.bF1, sB), sr); fBr.b0 = fBl.b0; fBr.b1 = fBl.b1; fBr.b2 = fBl.b2; fBr.a1 = fBl.a1; fBr.a2 = fBl.a2;
                wetA = sA; wetB = 1.0 - sB;
            }
            const double swap = smooth01((u - sw0) / S.swapW);
            const double gAl = std::cos(swap * kPi / 2), gBl = std::sin(swap * kPi / 2);
            const double gAh = std::cos(smooth01((u - S.aG0) / (S.aG1 - S.aG0)) * kPi / 2);
            const double gBh = std::sin(smooth01((u - S.bG0) / (S.bG1 - S.bG0)) * kPi / 2);
            const double tr = trimAt(t);
            const size_t k = (size_t)i;
            const double ahl = (double)A.l[k] - (double)aLl[k], ahr = (double)A.r[k] - (double)aLr[k];
            const double bhl = (double)B.l[k] - (double)bLl[k], bhr = (double)B.r[k] - (double)bLr[k];
            const double aHl = ahl + wetA * (fAl.run(ahl) - ahl), aHr = ahr + wetA * (fAr.run(ahr) - ahr);
            const double bHl = bhl + wetB * (fBl.run(bhl) - bhl), bHr = bhr + wetB * (fBr.run(bhr) - bhr);
            put(i, gAl * aLl[k] + gAh * aHl + tr * (gBl * bLl[k] + gBh * bHl),
                   gAl * aLr[k] + gAh * aHr + tr * (gBl * bLr[k] + gBh * bHr));
        }
    }

    {   // effects chosen by the planner on top of the style: a synthesized noise build and the impact on the drop
        const double prog = std::max(0.02, rmsLinRange(A, sr, tM - 2.0 * per, tM));
        if ((p->fx & AM_FX_NOISE) && landing) addNoiseSweep(mix, sr, std::max(0.0, tM - 4.0 * per), tM - 0.01, 0.40 * prog);
        if ((p->fx & AM_FX_IMPACT) && landing) addImpact(mix, sr, tM + (haveGrid ? dA : 0.0), std::min(0.4, 1.6 * prog));
    }
    limitSum(mix, sr);

    auto* rr = new Render();
    rr->sr = sr;
    rr->mix = std::move(mix);
    // File time -> incoming-song time: the song is not stretched, so it is a straight line.
    rr->knots.push_back({tM - 1.0, tM - 1.0 + delta});
    rr->knots.push_back({tM + 1000.0, tM + 1000.0 + delta});
    info->status = kOk;
    info->sampleRate = sr;
    info->frames = (int64_t)rr->mix.size();
    info->fileStart = p->fileStart;
    info->cueTime = tM;
    info->blendEnd = blendEnd;
    info->spliceTime = spliceFile;
    info->spliceSong = spliceFile + delta;
    info->trimDb = trimDb;
    info->peak = peak;
    info->knots = (int32_t)rr->knots.size();
    if (haveGrid) { info->lagMs = 1000.0 * shiftB; info->lagConf = std::min(cA, cB); }   // how far B was moved
    return rr;
}


// =============================================================================================
// DJ toolbox: synthesized effects, a beat-keyed time warp, and the new transitions (loop bridge, stutter drop, backspin)
// =============================================================================================
namespace {

struct Rng {
    uint32_t s = 0x9E3779B9u;
    double next() { s ^= s << 13; s ^= s >> 17; s ^= s << 5; return (double)s / 2147483648.0 - 1.0; }   // -1 ... 1
};

double rmsLinRange(const Stereo& m, double sr, double t0, double t1) {
    const int64_t a = std::max<int64_t>(0, (int64_t)std::llround(t0 * sr)), b = std::min<int64_t>((int64_t)m.size(), (int64_t)std::llround(t1 * sr));
    if (b <= a) return 0;
    double s = 0;
    for (int64_t i = a; i < b; i++) s += 0.5 * ((double)m.l[(size_t)i] * m.l[(size_t)i] + (double)m.r[(size_t)i] * m.r[(size_t)i]);
    return std::sqrt(s / (double)(b - a));
}

// White-noise sweep that builds up to `level` (linear RMS at its end): a high-pass whose cut-off rises from 500 Hz to 9 kHz, amplitude ~ u^2.2.
void addNoiseSweep(Stereo& mix, double sr, double t0, double t1, double level) {
    if (!(t1 > t0 + 0.2) || !(level > 0)) return;
    Rng rl, rr; rr.s = 0x2545F491u;
    Sweep hl, hr; hl.hp = hr.hp = true;
    const int64_t i0 = std::max<int64_t>(0, (int64_t)std::llround(t0 * sr)), i1 = std::min<int64_t>((int64_t)mix.size(), (int64_t)std::llround(t1 * sr));
    for (int64_t i = i0; i < i1; i++) {
        const double u = ((double)i / sr - t0) / (t1 - t0);
        if (((i - i0) & 31) == 0) { const double fc = lerpExp(500.0, 9000.0, u); hl.set(fc, sr); hr.set(fc, sr); }
        const double env = std::pow(clampv(u, 0.0, 1.0), 2.2) * (1.0 - smooth01((u - 0.985) / 0.015));
        mix.l[(size_t)i] += (float)(level * env * hl.run(rl.next() * 1.732));
        mix.r[(size_t)i] += (float)(level * env * hr.run(rr.next() * 1.732));
    }
}

// The "drop": a sub-bass sine falling from ~70 to ~36 Hz (0.3 s decay) and a short low-passed noise burst.
void addImpact(Stereo& mix, double sr, double t, double level) {
    if (!(level > 0)) return;
    const int64_t i0 = (int64_t)std::llround(t * sr);
    const int n = (int)(1.1 * sr);
    Rng rg; Biquad lp = Biquad::lowpass(3500, sr);
    double ph = 0;
    for (int k = 0; k < n; k++) {
        const int64_t i = i0 + k;
        if (i < 0 || i >= (int64_t)mix.size()) continue;
        const double tau = (double)k / sr;
        ph += 2 * kPi * (36.0 + 34.0 * std::exp(-tau / 0.045)) / sr;
        const double env = std::exp(-tau / 0.30) * smooth01((double)k / (0.002 * sr));
        const double v = level * (std::sin(ph) * env + 0.6 * lp.run(rg.next()) * std::exp(-tau / 0.07));
        mix.l[(size_t)i] += (float)v; mix.r[(size_t)i] += (float)v;
    }
}

// Warps a source buffer so that source second keysSec[k].first lands at output second keysSec[k].second (piecewise linear), with Rubber Band.
bool warpKeys(const Stereo& src, double sr, const std::vector<std::pair<double, double>>& keysSec, double outSeconds, Stereo& out) {
    const size_t outLen = (size_t)std::llround(outSeconds * sr);
    std::map<size_t, size_t> keys;
    size_t lastS = 0, lastT = 0;
    for (const auto& k : keysSec) {
        const size_t s = (size_t)std::llround(std::max(0.0, k.first) * sr), t = (size_t)std::llround(std::max(0.0, k.second) * sr);
        if (s > lastS && t > lastT && s < src.size() && t < outLen) { keys[s] = t; lastS = s; lastT = t; }
    }
    return stretchWithMap(src, sr, keys, outLen, out);
}

// Replaces the plain audio in `dst` (file timeline) from file time tJoin on with `warped` (whose first frame sits at file frame `at`). Rubber Band's
// output can be a few ms off the plain audio, so the offset is measured first and removed; the two are cross-faded (equal power, `xf` seconds).
void joinWarped(Stereo& dst, const Stereo& warped, int64_t at, double tJoin, double xf, double sr) {
    const int64_t n = (int64_t)dst.size(), nw = (int64_t)warped.size();
    int64_t lag = 0;
    {
        const int64_t len = (int64_t)(0.4 * sr), maxLag = (int64_t)(0.06 * sr);
        const int64_t of = (int64_t)std::llround(tJoin * sr) - len / 2, sf = of - at;
        if (of >= 0 && of + len <= n && sf - maxLag >= 0 && sf + len + maxLag <= nw) {
            std::vector<float> dm((size_t)n), wm((size_t)nw);
            for (int64_t i = 0; i < n; i++) dm[(size_t)i] = 0.5f * (dst.l[(size_t)i] + dst.r[(size_t)i]);
            for (int64_t i = 0; i < nw; i++) wm[(size_t)i] = 0.5f * (warped.l[(size_t)i] + warped.r[(size_t)i]);
            double q = 0;
            const int64_t l = findSpliceOffset(dm, of, wm, sf, len, maxLag, q);
            if (q >= 0.5) lag = l;
        }
    }
    const int64_t x0 = (int64_t)std::llround((tJoin - 0.5 * xf) * sr), x1 = (int64_t)std::llround((tJoin + 0.5 * xf) * sr);
    for (int64_t i = std::max<int64_t>(0, x0); i < n; i++) {
        const int64_t w = i - at + lag;
        const double gN = i >= x1 ? 1.0 : smooth01((double)(i - x0) / (double)std::max<int64_t>(1, x1 - x0));
        const double gO = std::cos(gN * kPi / 2), gW = std::sin(gN * kPi / 2);
        const double wl = (w >= 0 && w < nw) ? warped.l[(size_t)w] : 0.0, wr = (w >= 0 && w < nw) ? warped.r[(size_t)w] : 0.0;
        dst.l[(size_t)i] = (float)(gO * dst.l[(size_t)i] + gW * wl);
        dst.r[(size_t)i] = (float)(gO * dst.r[(size_t)i] + gW * wr);
    }
}

// ---- landing set-up shared by the new styles: the outgoing audio and the incoming audio (unstretched, cue at file time tM) on one timeline
struct Landing {
    Stereo A, B;
    double sr = 44100, delta = 0, shiftB = 0, dA = 0, dB = 0, cA = 0, cB = 0;
    bool haveGrid = false, haveB = false;
    int64_t total = 0;
};

bool setupLanding(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, double tM, int64_t usedFrames, bool alignToA, Landing& Ld, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    Ld.sr = sr; Ld.total = usedFrames + 64;
    const float* aR = aa->right ? aa->right : aa->left;
    const float* bR = ab->right ? ab->right : ab->left;
    Ld.A.l.assign((size_t)Ld.total, 0.f); Ld.A.r.assign((size_t)Ld.total, 0.f);
    const int64_t aOffset = (int64_t)std::llround((aa->startTime - p->fileStart) * sr);
    for (int64_t i = 0; i < aa->frames; i++) {
        const int64_t j = i + aOffset;
        if (j < 0 || j >= Ld.total) continue;
        Ld.A.l[(size_t)j] = aa->left[i]; Ld.A.r[(size_t)j] = aR[i];
    }
    Stereo bAll = resample(ab->left, bR, ab->frames, ab->sampleRate, sr);
    {   // where do the real kicks sit relative to the grids? (alignToA: move B so its kick lands on the outgoing loop's kick)
        Stereo aRaw; aRaw.l.assign(aa->left, aa->left + aa->frames); aRaw.r.assign(aR, aR + aa->frames);
        const bool okA = gridOffset(aRaw, aa->startTime, sr, &p->aBeats[8], 8, Ld.dA, Ld.cA);
        const bool okB = gridOffset(bAll, ab->startTime, sr, p->bBeats, 8, Ld.dB, Ld.cB);
        Ld.haveB = okB && Ld.cB >= 5;
        if (okA && okB && Ld.cA >= 5 && Ld.cB >= 5) { Ld.haveGrid = true; if (alignToA) Ld.shiftB = clampv(Ld.dA - Ld.dB, -0.045, 0.045); }
    }
    const int64_t jOff = (int64_t)std::llround((tM + Ld.shiftB) * sr) - (int64_t)std::llround((p->bCue - ab->startTime) * sr);
    Ld.delta = ab->startTime - (double)jOff / sr;
    if (jOff + (int64_t)bAll.size() < usedFrames) { info->status = kBadInput; return false; }
    Ld.B.l.assign((size_t)Ld.total, 0.f); Ld.B.r.assign((size_t)Ld.total, 0.f);
    for (int64_t i = 0; i < (int64_t)bAll.size(); i++) {
        const int64_t j = jOff + i;
        if (j < 0 || j >= Ld.total) continue;
        Ld.B.l[(size_t)j] = bAll.l[(size_t)i]; Ld.B.r[(size_t)j] = bAll.r[(size_t)i];
    }
    return true;
}

void* finishLanding(Stereo& mix, const Landing& Ld, const AMPlan* p, double tM, double blendEnd, double spliceFile, double trimDb, double peak, AMRenderInfo* info) {
    limitSum(mix, Ld.sr);
    auto* rr = new Render();
    rr->sr = Ld.sr;
    rr->mix = std::move(mix);
    rr->knots.push_back({tM - 1.0, tM - 1.0 + Ld.delta});
    rr->knots.push_back({tM + 1000.0, tM + 1000.0 + Ld.delta});
    info->status = kOk;
    info->sampleRate = Ld.sr;
    info->frames = (int64_t)rr->mix.size();
    info->fileStart = p->fileStart;
    info->cueTime = tM;
    info->blendEnd = blendEnd;
    info->spliceTime = spliceFile;
    info->spliceSong = spliceFile + Ld.delta;
    info->trimDb = trimDb;
    info->peak = peak;
    info->knots = (int32_t)rr->knots.size();
    if (Ld.haveGrid) { info->lagMs = 1000.0 * Ld.shiftB; info->lagConf = std::min(Ld.cA, Ld.cB); }
    return rr;
}

// A drum hit taken from the incoming song: its first beat low-passed (kick) or high-passed (hat). Falls back to a synthesized hit when the incoming
// song has nothing there (an intro without drums), so "the new song's drum" is always something you can hear.
void makeKick(const Stereo& B, double sr, double tK, double prog, std::vector<float>& hl, std::vector<float>& hr) {
    const int n = (int)(0.26 * sr);
    hl.assign((size_t)n, 0.f); hr.assign((size_t)n, 0.f);
    Biquad l1 = Biquad::lowpass(200, sr), l2 = Biquad::lowpass(200, sr), r1 = Biquad::lowpass(200, sr), r2 = Biquad::lowpass(200, sr);
    const int64_t i0 = (int64_t)std::llround(tK * sr);
    double e = 0;
    for (int k = 0; k < n; k++) {
        const int64_t i = i0 + k;
        const double env = std::exp(-(double)k / sr / 0.09) * smooth01((double)k / (0.001 * sr));
        const double xl = (i >= 0 && i < (int64_t)B.size()) ? B.l[(size_t)i] : 0.0, xr = (i >= 0 && i < (int64_t)B.size()) ? B.r[(size_t)i] : 0.0;
        hl[(size_t)k] = (float)(env * l2.run(l1.run(xl))); hr[(size_t)k] = (float)(env * r2.run(r1.run(xr)));
        e += (double)hl[(size_t)k] * hl[(size_t)k];
    }
    if (std::sqrt(e / n) < 0.12 * prog) {     // too weak: synthesize (a sine sweep, like the test kick)
        double ph = 0;
        for (int k = 0; k < n; k++) {
            const double tt = (double)k / sr;
            ph += 2 * kPi * (46.0 + 90.0 * std::exp(-tt / 0.03)) / sr;
            const float v = (float)(2.4 * prog * std::sin(ph) * std::exp(-tt / 0.08) * smooth01((double)k / (0.001 * sr)));
            hl[(size_t)k] = v; hr[(size_t)k] = v;
        }
    }
}

void makeHat(const Stereo& B, double sr, double tH, double prog, std::vector<float>& hl, std::vector<float>& hr) {
    const int n = (int)(0.09 * sr);
    hl.assign((size_t)n, 0.f); hr.assign((size_t)n, 0.f);
    Biquad l1 = Biquad::lowpass(6000, sr), l2 = Biquad::lowpass(6000, sr), r1 = Biquad::lowpass(6000, sr), r2 = Biquad::lowpass(6000, sr);
    const int64_t i0 = (int64_t)std::llround(tH * sr);
    double e = 0;
    for (int k = 0; k < n; k++) {
        const int64_t i = i0 + k;
        const double env = std::exp(-(double)k / sr / 0.025);
        const double xl = (i >= 0 && i < (int64_t)B.size()) ? B.l[(size_t)i] : 0.0, xr = (i >= 0 && i < (int64_t)B.size()) ? B.r[(size_t)i] : 0.0;
        hl[(size_t)k] = (float)(env * (xl - l2.run(l1.run(xl)))); hr[(size_t)k] = (float)(env * (xr - r2.run(r1.run(xr))));
        e += (double)hl[(size_t)k] * hl[(size_t)k];
    }
    if (std::sqrt(e / n) < 0.02 * prog) {
        Rng rg; double prev = 0;
        for (int k = 0; k < n; k++) { const double w = rg.next(), hp = w - prev; prev = w; const float v = (float)(0.9 * prog * hp * std::exp(-(double)k / sr / 0.02)); hl[(size_t)k] = v; hr[(size_t)k] = v; }
    }
}

void addHit(Stereo& dst, const std::vector<float>& hl, const std::vector<float>& hr, double sr, double t, double gain, double maxLen = 1e9) {
    const int64_t i0 = (int64_t)std::llround(t * sr);
    const int64_t n = std::min<int64_t>((int64_t)hl.size(), (int64_t)(maxLen * sr));
    const int64_t fade = std::max<int64_t>(8, (int64_t)(0.006 * sr));
    for (int64_t k = 0; k < n; k++) {
        const int64_t i = i0 + k;
        if (i < 0 || i >= (int64_t)dst.size()) continue;
        const double g = gain * std::min(1.0, (double)(n - k) / (double)fade);
        dst.l[(size_t)i] += (float)(g * hl[(size_t)k]); dst.r[(size_t)i] += (float)(g * hr[(size_t)k]);
    }
}

// The best vocal-ish hit in the outgoing song between file times t0 and t1: the sharpest rise of the 300 Hz - 3.4 kHz band where that band
// carries more than the bass (so a kick is not mistaken for a word). Returns the start time (file seconds), or -1.
double pickSlice(const Stereo& A, double sr, double t0, double t1, double minLen) {
    const int hop = std::max(1, (int)(sr / 690.0));
    const double dt = (double)hop / sr;
    const int64_t i0 = std::max<int64_t>(0, (int64_t)(t0 * sr)), i1 = std::min<int64_t>((int64_t)A.size(), (int64_t)(t1 * sr));
    if (i1 - i0 < (int64_t)(0.5 * sr)) return -1;
    const int64_t nb = (i1 - i0) / hop;
    Biquad m1 = Biquad::lowpass(3400, sr), m2 = Biquad::lowpass(3400, sr), h1 = Biquad::lowpass(300, sr), h2 = Biquad::lowpass(300, sr), b1 = Biquad::lowpass(150, sr), b2 = Biquad::lowpass(150, sr);
    std::vector<double> em((size_t)nb), eb((size_t)nb);
    double am = 0, ab = 0;
    for (int64_t b = 0; b < nb; b++) {
        double sm = 0, sb = 0;
        for (int k = 0; k < hop; k++) {
            const double x = 0.5 * ((double)A.l[(size_t)(i0 + b * hop + k)] + (double)A.r[(size_t)(i0 + b * hop + k)]);
            const double lo = m2.run(m1.run(x)), hi = h2.run(h1.run(x)), bs = b2.run(b1.run(x));
            sm += (lo - hi) * (lo - hi); sb += bs * bs;
        }
        am = 0.7 * am + 0.3 * sm / hop; ab = 0.7 * ab + 0.3 * sb / hop;
        em[(size_t)b] = std::sqrt(am); eb[(size_t)b] = std::sqrt(ab);
    }
    const int R = std::max(1, (int)(0.12 / dt));
    double best = 0; int64_t bi = -1;
    for (int64_t b = 2 + R; b + R < nb; b++) {
        const double rise = std::log(1e-4 + em[(size_t)b]) - std::log(1e-4 + em[(size_t)(b - 2)]);
        double later = 0, lowLater = 0;
        for (int64_t j = b; j < b + R; j++) { later += em[(size_t)j]; lowLater += eb[(size_t)j]; }
        if (later < 0.8 * lowLater) continue;                  // bass-heavy: a kick, not a vocal
        const double score = rise * std::sqrt(later / R);
        if (score > best) { best = score; bi = b; }
    }
    if (bi < 0) return -1;
    return t0 + (double)bi * dt - 0.004;
}

}  // namespace

// ---------------------------------------------------------------------------------------------
// BACKSPIN: the outgoing song is rewound like a record spun backwards (speed falls from fast to a stop), the new song drops on the bar line.
// ---------------------------------------------------------------------------------------------
static void* renderBackspin(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    const double D = p->aEnd - p->aStart;
    if (!(D > 0.2 && D < 1.5)) { info->status = kBadInput; return nullptr; }
    const double tS = kPre, tM = tS + D;
    const double spliceFile = tM + 4.0 + 0.6;
    const int64_t usedFrames = (int64_t)std::llround((spliceFile + kSpliceBack) * sr);
    Landing Ld;
    if (!setupLanding(p, aa, ab, tM, usedFrames, false, Ld, info)) return nullptr;
    Stereo& A = Ld.A; Stereo& B = Ld.B;
    const double prog = std::max(0.02, rmsLinRange(A, sr, tS - 0.8, tS));
    // speed profile s(u) = s0 (1-u)^1.3 + 0.25, distance travelled back = D (s0 (1 - (1-u)^2.3) / 2.3 + 0.25 u); the record may travel back 0.9 * tS
    const double reach = 0.9 * tS;
    const double s0 = std::max(1.0, (reach / D - 0.25) * 2.3);
    const double tK = tM + (Ld.haveB ? Ld.dB * 0.0 : 0.0);
    double da = rmsLinRange(A, sr, tS - 0.5, tS) , db = rmsLinRange(B, sr, tM, tM + 1.0);
    double trimDb = 0;
    if (da > 1e-4 && db > 1e-4) trimDb = clampv(20 * std::log10(da / db), -4.0, 3.0);
    trimDb = std::min(trimDb, boostCapDb(B, sr, tM, tM + 6.0));
    const double trimLin = std::pow(10.0, trimDb / 20.0);
    Stereo mix;
    mix.l.assign((size_t)usedFrames, 0.f); mix.r.assign((size_t)usedFrames, 0.f);
    double peak = 0;
    Biquad lpL = Biquad::lowpass(9000, sr), lpR = Biquad::lowpass(9000, sr);
    for (int64_t i = 0; i < usedFrames; i++) {
        const double t = (double)i / sr;
        double xl, xr;
        if (t < tS) { xl = A.l[(size_t)i]; xr = A.r[(size_t)i]; }
        else if (t >= tM) { xl = 0; xr = 0; }
        else {
            const double u = (t - tS) / D;
            const double dist = D * (s0 * (1.0 - std::pow(1.0 - u, 2.3)) / 2.3 + 0.25 * u);
            const double src = (tS - dist) * sr;
            const int64_t s = (int64_t)std::floor(src);
            const double fr = src - (double)s;
            if (s >= 0 && s + 1 < (int64_t)A.size()) { xl = (1 - fr) * A.l[(size_t)s] + fr * A.l[(size_t)s + 1]; xr = (1 - fr) * A.r[(size_t)s] + fr * A.r[(size_t)s + 1]; }
            else { xl = 0; xr = 0; }
            const double g = 1.0 - smooth01((u - 0.55) / 0.45);
            xl = lpL.run(xl) * g; xr = lpR.run(xr) * g;
        }
        const double xc = smooth01((t - (tK - 0.020)) / 0.016);
        const double gA = (t >= tS) ? std::cos(xc * kPi / 2) : 1.0, gB = std::sin(xc * kPi / 2);
        const double tr = t < tM ? trimLin : (t >= tM + 4.0 ? 1.0 : std::pow(trimLin, 1.0 - smooth01((t - tM) / 4.0)));
        const double ol = gA * xl + tr * gB * B.l[(size_t)i], orr = gA * xr + tr * gB * B.r[(size_t)i];
        mix.l[(size_t)i] = (float)ol; mix.r[(size_t)i] = (float)orr;
        peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
    }
    if (p->fx & AM_FX_IMPACT) addImpact(mix, sr, tM, std::min(0.4, 1.8 * prog));
    return finishLanding(mix, Ld, p, tM, tM, spliceFile, trimDb, peak, info);
}

// ---------------------------------------------------------------------------------------------
// STUTTER_DROP: a vocal hit of the outgoing song is chopped out and repeated on the NEW song's grid: on the quarters, then eighths, then sixteenths,
// with the new song's kick and hats between the repeats, a noise riser underneath, a gap of silence just before the bar line, then the drop.
//   bar 1: slice on every beat, new song's kick on the off-eighths
//   bar 2, first half: slice on eighths, kick / hat between;  second half: slice on every sixteenth, rising high-pass
// ---------------------------------------------------------------------------------------------
static void* renderStutter(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    const double pb = clampv(p->bPeriod, 0.25, 1.5), per = clampv(p->period, 0.25, 1.5);
    const double tE = p->aBeats[16] - p->fileStart;                       // file time of the exit bar line
    const double tM = tE + 8.0 * pb;
    const double slot = pb / 4.0;
    const double spliceFile = tM + 4.0 + 0.6;
    const int64_t usedFrames = (int64_t)std::llround((spliceFile + kSpliceBack) * sr);
    if (!(tE > 2.0)) { info->status = kBadInput; return nullptr; }
    Landing Ld;
    if (!setupLanding(p, aa, ab, tM, usedFrames, false, Ld, info)) return nullptr;
    Stereo& A = Ld.A; Stereo& B = Ld.B;
    const double prog = std::max(0.02, rmsLinRange(A, sr, tE - 2.0, tE));
    const double dB = Ld.haveB ? Ld.dB : 0.0;

    // ---- the slice: the strongest vocal-ish hit in the last 2 bars before the exit
    double ts = pickSlice(A, sr, p->aBeats[8] - p->fileStart, tE - 0.20, 0.1);
    if (ts < 0) ts = p->aBeats[12] - p->fileStart;                        // nothing found: the last bar's first beat
    const double sliceLen = clampv(0.62 * pb, 0.12, 0.42);
    const int64_t s0 = (int64_t)std::llround(ts * sr), sn = (int64_t)std::llround(sliceLen * sr);
    std::vector<float> sl((size_t)sn, 0.f), sr_((size_t)sn, 0.f);
    for (int64_t k = 0; k < sn; k++) {
        const int64_t i = s0 + k;
        if (i < 0 || i >= (int64_t)A.size()) continue;
        const double fin = std::min(1.0, (double)k / (0.003 * sr)), fout = std::min(1.0, (double)(sn - k) / (0.025 * sr));
        sl[(size_t)k] = (float)(A.l[(size_t)i] * smooth01(fin) * smooth01(fout)); sr_[(size_t)k] = (float)(A.r[(size_t)i] * smooth01(fin) * smooth01(fout));
    }
    std::vector<float> kl, kr, hl, hr;
    makeKick(B, sr, tM + dB, prog, kl, kr);
    makeHat(B, sr, tM + dB + 0.5 * pb, prog, hl, hr);

    // ---- the pattern (32 sixteenth slots from the exit line)
    Stereo vox, drums;
    vox.l.assign((size_t)usedFrames, 0.f); vox.r = vox.l; drums.l = vox.l; drums.r = vox.l;
    for (int s = 0; s < 31; s++) {
        const double t = tE + s * slot;
        double nextSlice = 1e9;                                           // how long this slice may sound before the next one
        bool slice = false, kick = false, hat = false;
        double sg = 1.0;
        if (s < 16) { slice = (s % 4 == 0); kick = (s % 4 == 2); sg = 1.0; nextSlice = 4 * slot; }
        else if (s < 24) { slice = (s % 2 == 0); kick = (s % 4 == 1); hat = (s % 4 == 3); sg = 0.95; nextSlice = 2 * slot; }
        else { slice = true; kick = (s == 28); hat = (s == 26 || s == 30); sg = 0.8 + 0.25 * (double)(s - 24) / 6.0; nextSlice = slot; }
        if (slice) addHit(vox, sl, sr_, sr, t, sg, nextSlice * 0.96);
        if (kick) addHit(drums, kl, kr, sr, t, 0.55 + 0.015 * s);
        if (hat) addHit(drums, hl, hr, sr, t, 0.6);
    }
    // ---- vocal layer: rising high-pass, a 1/8 echo for glue, a reverb send that rings out under the drop
    Sweep hpL, hpR; hpL.hp = hpR.hp = true;
    const size_t dl = std::max<size_t>(64, (size_t)std::llround(0.5 * pb * sr));
    std::vector<double> eL(dl, 0.0), eR(dl, 0.0); size_t ei = 0;
    Sweep eHL, eHR, eLL, eLR; eHL.hp = eHR.hp = true; eHL.set(250, sr); eHR.set(250, sr); eLL.set(4500, sr); eLR.set(4500, sr);
    Reverb rv(sr);
    Sweep rHp; rHp.hp = true; rHp.set(300, sr); Sweep rLp; rLp.set(6000, sr);
    Stereo tail; tail.l.assign((size_t)usedFrames, 0.f); tail.r = tail.l;
    const double gapA = tM - 0.075, gapB = tM - 0.004;
    for (int64_t i = 0; i < usedFrames; i++) {
        const double t = (double)i / sr;
        if (t < tE - 0.05 || t > tM + 3.8) continue;
        const double u = clampv((t - tE) / (tM - tE), 0.0, 1.0);
        if ((i & 31) == 0) { hpL.set(lerpExp(150.0, 2600.0, u * u), sr); hpR.b0 = hpL.b0; hpR.b1 = hpL.b1; hpR.b2 = hpL.b2; hpR.a1 = hpL.a1; hpR.a2 = hpL.a2; }
        const double wet = 0.85 * smooth01((u - 0.3) / 0.6);
        double xl = vox.l[(size_t)i], xr = vox.r[(size_t)i];
        if (t < tM) { xl += wet * (hpL.run(xl) - xl); xr += wet * (hpR.run(xr) - xr); }
        const double rl = eL[ei], rr2 = eR[ei];
        const double send = (t < tM - 0.075) ? 0.30 : 0.0;
        eL[ei] = send * xl + 0.38 * eLL.run(eHL.run(rl)); eR[ei] = send * xr + 0.38 * eLR.run(eHR.run(rr2));
        ei = (ei + 1) % dl;
        double wl = 0, wr = 0;
        rv.run(rHp.run(rLp.run(0.5 * (xl + xr))) * ((t > tM - 0.6 && t < tM - 0.075) ? 1.0 : 0.0), wl, wr);
        const double tailG = 1.6 * (1.0 - smooth01((t - (tM + 0.8)) / 2.6));
        tail.l[(size_t)i] = (float)(tailG * wl); tail.r[(size_t)i] = (float)(tailG * wr);
        vox.l[(size_t)i] = (float)(xl + 0.35 * rl); vox.r[(size_t)i] = (float)(xr + 0.35 * rr2);
    }

    // ---- the new song, the loudness match and the final mix
    const double dbB = rmsLinRange(B, sr, tM, tM + 1.0);
    double trimDb = 0;
    if (prog > 1e-4 && dbB > 1e-4) trimDb = clampv(20 * std::log10(prog / dbB), -4.0, 3.0);
    trimDb = std::min(trimDb, boostCapDb(B, sr, tM, tM + 6.0));
    const double trimLin = std::pow(10.0, trimDb / 20.0);
    Stereo mix;
    mix.l.assign((size_t)usedFrames, 0.f); mix.r = mix.l;
    double peak = 0;
    const double tK = tM + std::min(0.0, dB);
    if (p->fx & AM_FX_NOISE) {
        Stereo nz; nz.l.assign((size_t)usedFrames, 0.f); nz.r = nz.l;
        addNoiseSweep(nz, sr, tE, tM - 0.01, 0.45 * prog);
        for (int64_t i = 0; i < usedFrames; i++) { drums.l[(size_t)i] += nz.l[(size_t)i]; drums.r[(size_t)i] += nz.r[(size_t)i]; }
    }
    for (int64_t i = 0; i < usedFrames; i++) {
        const double t = (double)i / sr;
        const double gNat = t < tE - 0.004 ? 1.0 : (t > tE + 0.004 ? 0.0 : std::cos(smooth01((t - (tE - 0.004)) / 0.008) * kPi / 2));
        const double gap = 1.0 - (smooth01((t - gapA) / 0.004) - smooth01((t - gapB) / 0.004));
        const double xb = smooth01((t - (tK - 0.016)) / 0.010);
        const double gB = std::sin(xb * kPi / 2);
        const double tr = t < tM ? trimLin : (t >= tM + 4.0 ? 1.0 : std::pow(trimLin, 1.0 - smooth01((t - tM) / 4.0)));
        // makeup gain: a chopped word is short, so the layer alone would sag about 3 dB below the music around it
        const double ol = gNat * A.l[(size_t)i] + gap * (1.45 * vox.l[(size_t)i] + 1.3 * drums.l[(size_t)i]) + tail.l[(size_t)i] + tr * gB * B.l[(size_t)i];
        const double orr = gNat * A.r[(size_t)i] + gap * (1.45 * vox.r[(size_t)i] + 1.3 * drums.r[(size_t)i]) + tail.r[(size_t)i] + tr * gB * B.r[(size_t)i];
        mix.l[(size_t)i] = (float)ol; mix.r[(size_t)i] = (float)orr;
        peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
    }
    if (p->fx & AM_FX_IMPACT) addImpact(mix, sr, tM + std::min(0.0, dB), std::min(0.4, 1.6 * prog));
    return finishLanding(mix, Ld, p, tM, tM + 2.0, spliceFile, trimDb, peak, info);
}

// ---------------------------------------------------------------------------------------------
// LOOP_BRIDGE (what Apple / Spotify automix do): the last bar of the outgoing song is looped, every repeat a little faster / slower than the one
// before, so its tempo glides to the NEW song's tempo; a rising high-pass, an echo and a noise riser build; the new song's hats (from the bars just
// before its cue) are teased in on the grid the loop has just reached; then the new song drops on its bar line, unstretched.
// ---------------------------------------------------------------------------------------------
static void* renderBridge(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    const int Lb = (p->bridgeBeats == 8 || p->bridgeBeats == 16) ? p->bridgeBeats : 16;
    const int R = Lb / 4;
    const double bpp = clampv(p->bPeriod, 0.25, 1.5);
    const double aLoop0 = p->aBeats[12], aLoop1 = p->aBeats[16];
    const double D = aLoop1 - aLoop0;
    if (!(D > 1.0 && D < 4.0)) { info->status = kBadInput; return nullptr; }
    const double perMean = D / 4.0;
    const double glideRaw = std::log(bpp / perMean);
    // a glide the planner would never ask for (a stale or hand-made plan) is refused: the stretch would smear the loop and the landing would drift
    if (std::fabs(glideRaw) > 0.22) { info->status = kBeatsDisagree; return nullptr; }
    const double glide = clampv(glideRaw, -0.22, 0.22);
    const double tE = aLoop1 - p->fileStart;                            // file time of the exit bar line (= where the looped bar's first repeat begins)
    // ---- output beat times of the repeats: the glide runs over all but the last 4 beats, which sit exactly on the new song's tempo
    const int ramp = std::max(1, Lb - 4);
    std::vector<double> tb((size_t)Lb + 1);
    tb[0] = tE;
    for (int m = 0; m < Lb; m++) {
        const double g = p->aBeats[13 + (m % 4)] - p->aBeats[12 + (m % 4)];
        const double s = (m < ramp) ? smooth01((double)(m + 1) / ramp) : 1.0;
        tb[(size_t)m + 1] = tb[(size_t)m] + g * std::exp(glide * s);
    }
    const double tM = tb[(size_t)Lb];
    const double spliceFile = tM + 4.0 + 0.6;
    const int64_t usedFrames = (int64_t)std::llround((spliceFile + kSpliceBack) * sr);
    Landing Ld;
    if (!setupLanding(p, aa, ab, tM, usedFrames, true, Ld, info)) return nullptr;
    Stereo& A = Ld.A; Stereo& B = Ld.B;
    const double prog = std::max(0.02, rmsLinRange(A, sr, tE - 2.0, tE));

    // ---- source: R copies of the loop bar, each starting 25 ms before its first beat (before the attack), with 2.5 ms fades so the joins are silent
    const double dly = 0.025;
    const int64_t c0 = (int64_t)std::llround((aLoop0 - p->fileStart - dly) * sr), cn = (int64_t)std::llround((D) * sr);
    if (c0 < 0 || c0 + cn >= (int64_t)A.size()) { info->status = kBadInput; return nullptr; }
    Stereo src;
    const int64_t srcLen = cn * R + (int64_t)(0.2 * sr);
    src.l.assign((size_t)srcLen, 0.f); src.r = src.l;
    const int64_t fd = std::max<int64_t>(8, (int64_t)(0.0025 * sr));
    for (int r = 0; r < R; r++) for (int64_t k = 0; k < cn; k++) {
        const double g = smooth01((double)std::min(k, cn - 1 - k) / (double)fd);
        src.l[(size_t)(r * cn + k)] = (float)(A.l[(size_t)(c0 + k)] * g); src.r[(size_t)(r * cn + k)] = (float)(A.r[(size_t)(c0 + k)] * g);
    }
    // keys: source position of every repeated beat -> its output time (relative to the output start tE - dly)
    std::vector<std::pair<double, double>> keys;
    const double outBase = tE - dly;
    keys.push_back({0.0, 0.0});
    for (int m = 0; m <= Lb; m++) {
        const int c = m / 4, k = m % 4;
        const double srcPos = (double)c * (double)cn / sr + dly + (k < 4 ? (p->aBeats[12 + k] - aLoop0) : D);
        keys.push_back({srcPos, tb[(size_t)m] - outBase});
    }
    const double outSeconds = (tM - outBase) + 0.08;
    Stereo loop;
    if (!warpKeys(src, sr, keys, outSeconds, loop)) { info->status = kStretchFailed; return nullptr; }
    // the stretcher follows the beat map only roughly (a few ms, more near the end of a long glide). Measure where every repeated kick really landed and
    // nudge the map by the error, twice at most, so the loop's beats sit on the glide it was meant to follow and its last beats on the new song's tempo.
    for (int pass = 0; pass < 2; pass++) {
        std::vector<double> offs; std::vector<char> found;
        std::vector<double> want((size_t)Lb + 1);
        for (int m = 0; m <= Lb; m++) want[(size_t)m] = tb[(size_t)m];
        beatOffsets(loop, outBase, sr, &want[1], Lb - 1, offs, found);     // beats 1 ... Lb-1 (the ends are covered by the joins)
        std::vector<double> got;
        for (size_t b = 0; b < offs.size(); b++) if (found[b]) got.push_back(offs[b]);
        if (got.size() < (size_t)std::max(4, (Lb - 1) / 2)) break;
        std::sort(got.begin(), got.end());
        const double med = got[got.size() / 2];
        double worst = 0;
        for (size_t b = 0; b < offs.size(); b++) if (found[b]) worst = std::max(worst, std::fabs(offs[b] - med));
        if (worst < 0.003) break;
        for (size_t b = 0; b < offs.size(); b++) {
            if (!found[b]) continue;
            const double e = clampv(offs[b] - med, -0.03, 0.03);
            keys[b + 2].second -= e;                                        // keys[m + 1] belongs to beat m; offs[b] is beat b + 1
        }
        for (size_t k = 1; k < keys.size(); k++) if (keys[k].second < keys[k - 1].second + 0.05) keys[k].second = keys[k - 1].second + 0.05;
        Stereo again;
        if (!warpKeys(src, sr, keys, outSeconds, again)) break;
        loop = std::move(again);
    }
    // plain A up to the join, then the loop
    Stereo Aj = A;
    joinWarped(Aj, loop, (int64_t)std::llround(outBase * sr), outBase + 0.002, 0.006, sr);
    // the loop is only needed until tM: silence A after the bridge so nothing of the plain song leaks past the drop
    {
        const int64_t e = (int64_t)std::llround((tM + 0.05) * sr);
        for (int64_t i = std::max<int64_t>(0, e); i < (int64_t)Aj.size(); i++) { Aj.l[(size_t)i] = 0.f; Aj.r[(size_t)i] = 0.f; }
    }

    // ---- trust nothing from the plan: measure the FINISHED loop and the new song. Where do the loop's last kicks sit on its beat grid, and where do the
    //      new song's first kicks sit on its own? The new song is then moved so that its first kick lands exactly where the loop's next kick would
    //      be. If either side has no clear, steady kicks (or the correction would be large), there is no bridge: a bridge that is not locked to the
    //      next song's beat is worse than none, and the planner picks another style.
    double dLoop = 0.0;
    {
        double cLoop = 0.0, dB2 = 0.0, cB2 = 0.0;
        double bb[8];
        for (int m = 0; m < 8; m++) bb[m] = tM + Ld.shiftB + (p->bBeats[m] - p->bCue);
        const bool okL = gridOffset(Aj, 0.0, sr, &tb[(size_t)(Lb - 6)], 6, dLoop, cLoop);
        const bool okB2 = gridOffset(B, 0.0, sr, bb, 8, dB2, cB2);
        info->lagConf = std::min(cLoop, cB2);
        if (getenv("AM_DEBUG")) fprintf(stderr, "BRIDGE okL %d dLoop %.1f ms cLoop %.0f | okB %d dB2 %.1f ms cB2 %.0f | shiftB %.1f ms\n", (int)okL, 1000.0 * dLoop, cLoop, (int)okB2, 1000.0 * dB2, cB2, 1000.0 * Ld.shiftB);
        if (!okL || !okB2 || cLoop < 4.0 || cB2 < 5.0) { info->status = kBeatsDisagree; return nullptr; }
        const double newShift = dLoop - dB2;
        const double extra = newShift - Ld.shiftB;
        info->residualMs = 1000.0 * extra;
        // A big correction is only believed when the measurement is clear (the kicks of the loop and of the new song agree beat after beat). The loop
        // itself can sit a few tens of ms off its grid after the time-stretch; moving the new song by the measured amount is what makes the drop land.
        const double maxExtra = (cLoop >= 5.0 && cB2 >= 6.0) ? 0.030 : 0.012;
        if (std::fabs(extra) > maxExtra || std::fabs(newShift) > 0.060) { info->status = kBeatsDisagree; return nullptr; }
        const int64_t sh = (int64_t)std::llround(extra * sr);
        if (sh != 0) {
            Stereo nb; nb.l.assign(B.size(), 0.f); nb.r = nb.l;
            for (int64_t i = 0; i < (int64_t)B.size(); i++) {
                const int64_t j = i + sh;
                if (j < 0 || j >= (int64_t)B.size()) continue;
                nb.l[(size_t)j] = B.l[(size_t)i]; nb.r[(size_t)j] = B.r[(size_t)i];
            }
            B = std::move(nb);
            Ld.shiftB += (double)sh / sr;
            Ld.delta -= (double)sh / sr;      // B sits later in the file, so its song time at any file time is smaller by the same amount
        }
        Ld.haveGrid = true;
    }

    // ---- the new song's hats from the bars before its cue (or the first bar, shifted earlier, when the intro is silent)
    const double pre = rmsLinRange(B, sr, tM - 4.0 * bpp, tM - 0.05);
    const double shiftT = (pre > 0.05 * prog) ? 0.0 : 4.0 * bpp;
    std::vector<float> teL((size_t)usedFrames, 0.f), teR((size_t)usedFrames, 0.f);
    {
        Biquad l1 = Biquad::lowpass(4500, sr), l2 = Biquad::lowpass(4500, sr), r1 = Biquad::lowpass(4500, sr), r2 = Biquad::lowpass(4500, sr);
        const int64_t i0 = std::max<int64_t>(0, (int64_t)std::llround((tM - 4.0 * bpp - 0.3) * sr)), i1 = std::min<int64_t>(usedFrames, (int64_t)std::llround(tM * sr));
        const int64_t shift = (int64_t)std::llround(shiftT * sr);
        for (int64_t i = i0; i < i1; i++) {
            const int64_t j = i + shift;
            const double xl = (j >= 0 && j < (int64_t)B.size()) ? B.l[(size_t)j] : 0.0, xr = (j >= 0 && j < (int64_t)B.size()) ? B.r[(size_t)j] : 0.0;
            teL[(size_t)i] = (float)(xl - l2.run(l1.run(xl))); teR[(size_t)i] = (float)(xr - r2.run(r1.run(xr)));
        }
    }

    // ---- the build on the loop: rising high-pass, an echo, then everything is mixed
    Sweep hpL, hpR; hpL.hp = hpR.hp = true;
    const size_t dlen = std::max<size_t>(64, (size_t)std::llround(0.5 * bpp * sr));
    std::vector<double> eL(dlen, 0.0), eR(dlen, 0.0); size_t ei = 0;
    Sweep eHL, eHR, eLL, eLR; eHL.hp = eHR.hp = true; eHL.set(250, sr); eHR.set(250, sr); eLL.set(4500, sr); eLR.set(4500, sr);
    const double dbB = rmsLinRange(B, sr, tM, tM + 1.0);
    double trimDb = 0;
    if (prog > 1e-4 && dbB > 1e-4) trimDb = clampv(20 * std::log10(prog / dbB), -4.0, 3.0);
    trimDb = std::min(trimDb, boostCapDb(B, sr, tM, tM + 6.0));
    const double trimLin = std::pow(10.0, trimDb / 20.0);
    Stereo nz; nz.l.assign((size_t)usedFrames, 0.f); nz.r = nz.l;
    if (p->fx & AM_FX_NOISE) addNoiseSweep(nz, sr, tb[(size_t)(Lb - std::min(Lb, 8))], tM - 0.01, 0.40 * prog);
    Stereo mix;
    mix.l.assign((size_t)usedFrames, 0.f); mix.r = mix.l;
    double peak = 0;
    const double tK = tM + dLoop;                                        // where the new song's first kick now sits (measured)
    const double gapA = tM - 0.060, gapB = tM - 0.004;
    for (int64_t i = 0; i < usedFrames; i++) {
        const double t = (double)i / sr;
        const double u = clampv((t - tE) / (tM - tE), 0.0, 1.0);
        double xl = Aj.l[(size_t)i], xr = Aj.r[(size_t)i];
        if (t >= tE - 0.01 && t < tM + 0.05) {
            if ((i & 31) == 0) { hpL.set(lerpExp(40.0, 1100.0, u * u), sr); hpR.b0 = hpL.b0; hpR.b1 = hpL.b1; hpR.b2 = hpL.b2; hpR.a1 = hpL.a1; hpR.a2 = hpL.a2; }
            const double wet = 0.88 * smooth01((u - 0.08) / 0.85);
            xl += wet * (hpL.run(xl) - xl); xr += wet * (hpR.run(xr) - xr);
            const double send = 0.3 * smooth01((u - 0.4) / 0.5);
            const double rl = eL[ei], rr2 = eR[ei];
            eL[ei] = send * xl + 0.4 * eLL.run(eHL.run(rl)); eR[ei] = send * xr + 0.4 * eLR.run(eHR.run(rr2));
            ei = (ei + 1) % dlen;
            xl += 0.45 * rl; xr += 0.45 * rr2;
        }
        // the loop leaves room for the drop: it ducks over the last two beats
        const double gLoop = 1.0 - 0.75 * smooth01((t - (tM - 2.0 * bpp)) / (1.6 * bpp));
        const double gap = 1.0 - (smooth01((t - gapA) / 0.004) - smooth01((t - gapB) / 0.004));
        const double teaseG = 0.9 * smooth01((t - (tM - 4.0 * bpp)) / (3.0 * bpp)) * (t < tM ? 1.0 : 0.0);
        const double xb = smooth01((t - (tK - 0.016)) / 0.010);
        const double gB = std::sin(xb * kPi / 2);
        const double tr = t < tM ? trimLin : (t >= tM + 4.0 ? 1.0 : std::pow(trimLin, 1.0 - smooth01((t - tM) / 4.0)));
        const double ol = gap * (gLoop * xl + teaseG * teL[(size_t)i] + nz.l[(size_t)i]) + tr * gB * B.l[(size_t)i];
        const double orr = gap * (gLoop * xr + teaseG * teR[(size_t)i] + nz.r[(size_t)i]) + tr * gB * B.r[(size_t)i];
        mix.l[(size_t)i] = (float)ol; mix.r[(size_t)i] = (float)orr;
        peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
    }
    // the hit on the drop is never louder than the new song itself, so a softer entry gets a softer (or no) hit
    if (p->fx & AM_FX_IMPACT) addImpact(mix, sr, tK, std::min(0.4, std::min(1.7 * prog, 1.3 * std::max(0.02, dbB))));
    return finishLanding(mix, Ld, p, tM, tM, spliceFile, trimDb, peak, info);
}


// ---- second opinion for the beat offset: where do the actual kick attacks of both songs sit?
// 150 Hz low-pass, 3 ms rectified average, the 50 % crossing of every peak. Used next to the onset-envelope correlation (which is biased a little when the
// two songs are stretched by different amounts): a shift is only applied when both methods agree.
static std::vector<double> kickAttacks(const Stereo& s, int64_t a, int64_t b, double sr) {
    std::vector<double> out;
    a = std::max<int64_t>(0, a); b = std::min<int64_t>((int64_t)s.size(), b);
    if (b - a < (int64_t)(0.5 * sr)) return out;
    Biquad l1 = Biquad::lowpass(150, sr), l2 = Biquad::lowpass(150, sr);
    const size_t n = (size_t)(b - a);
    const size_t w = std::max<size_t>(4, (size_t)(0.003 * sr));
    std::vector<double> rect(n), env(n);
    for (size_t i = 0; i < n; i++) rect[i] = std::fabs(l2.run(l1.run(0.5 * ((double)s.l[(size_t)a + i] + (double)s.r[(size_t)a + i]))));
    double avg = 0, mx = 0;
    for (size_t i = 0; i < n; i++) { avg += rect[i]; if (i >= w) avg -= rect[i - w]; env[i] = avg / (double)w; mx = std::max(mx, env[i]); }
    size_t i = 0;
    while (i < n) {
        if (env[i] > 0.12 * mx) {
            size_t j = i, pj = i; double pk = 0;
            while (j < n && j < i + (size_t)(0.15 * sr)) { if (env[j] > pk) { pk = env[j]; pj = j; } j++; }
            size_t k = i; while (k < pj && env[k] < 0.5 * pk) k++;
            out.push_back((double)((int64_t)k + a) / sr - 0.5 * (double)w / sr);
            i = pj + (size_t)(0.25 * sr);
        } else i++;
    }
    return out;
}

// Median offset (ms, + = B early, the same sign as estimateLag) between the kicks of A and the nearest kicks of B; n = how many pairs.
static double kickLagMs(const std::vector<double>& ka, const std::vector<double>& kb, int& n) {
    std::vector<double> d;
    for (double a : ka) {
        double best = 1e9;
        for (double b : kb) if (std::fabs(b - a) < std::fabs(best)) best = b - a;
        if (std::fabs(best) < 0.08) d.push_back(-best * 1000.0);
    }
    n = (int)d.size();
    if (d.empty()) return 0;
    std::sort(d.begin(), d.end());
    return d[d.size() / 2];
}

// ---- Effect layered on a beat-locked blend: applied to the OUTGOING song only, around the cue, before the bass split and the gain curves.
// Nothing here moves or stretches audio, so the beat match is exactly what it was; every effect starts from the untouched song (wet = 0), so
// there is no click where it begins.
static void setLowpass(Biquad& f, double fc, double sr, double q = 0.70710678) {
    Biquad t = Biquad::lowpass(clampv(fc, 20.0, 0.45 * sr), sr, q);
    f.b0 = t.b0; f.b1 = t.b1; f.b2 = t.b2; f.a1 = t.a1; f.a2 = t.a2;     // keep the filter's state: no click when the cutoff moves
}

static void applyBlendFx(Stereo& A, int32_t fx, double sr, double tCue, double period, double fh) {
    if (!(fx & (AM_FX_RISER | AM_FX_FILTER | AM_FX_ECHO)) || A.size() == 0 || !(period > 0.1)) return;
    const int64_t n = (int64_t)A.size();
    const int64_t i0 = clampv<int64_t>((int64_t)std::floor((tCue - 4.0 * period) * sr), 0, n);
    const int64_t i1 = clampv<int64_t>((int64_t)std::ceil((tCue + fh * period) * sr), 0, n);
    if (i1 <= i0 + 64) return;
    const int64_t s0 = std::max<int64_t>(0, i0 - (int64_t)(0.25 * sr));      // filters warm up on the song before the effect starts
    for (int which : {AM_FX_RISER, AM_FX_FILTER, AM_FX_ECHO}) {
    if (!(fx & which)) continue;
    for (int ch = 0; ch < 2; ch++) {
        std::vector<float>& x = ch ? A.r : A.l;
        Biquad f1, f2;
        setLowpass(f1, 40.0, sr); setLowpass(f2, 40.0, sr);
        Flanger fl(sr);
        std::vector<double> dly((size_t)std::max(8.0, 0.75 * period * sr), 0.0);
        size_t di = 0;
        double dlp = 0, dhp = 0;
        for (int64_t i = s0; i < i1; i++) {
            const double in = (double)x[(size_t)i];
            const double c = ((double)i / sr - tCue) / period;           // beats from the cue
            double out = in;
            if (which == AM_FX_RISER) {
                const double u = clampv((c + 4.0) / 4.0, 0.0, 1.0);
                if (((i - s0) & 31) == 0) { setLowpass(f1, lerpExp(40.0, 2200.0, u * u), sr); f2.b0 = f1.b0; f2.b1 = f1.b1; f2.b2 = f1.b2; f2.a1 = f1.a1; f2.a2 = f1.a2; }
                const double low = f2.run(f1.run(in));
                const double hp = in - low;
                const double fv = fl.run(hp, sr, 0.25 + 2.25 * u, u, 0.45 * u);
                const double w = smooth01(u * 6.0);
                out = (1.0 - w) * in + w * (hp + 0.5 * u * fv);
            } else if (which == AM_FX_FILTER) {
                const double u = clampv((c + 2.0) / (fh + 2.0), 0.0, 1.0);
                if (((i - s0) & 31) == 0) { setLowpass(f1, lerpExp(18000.0, 450.0, smooth01(u)), sr); f2.b0 = f1.b0; f2.b1 = f1.b1; f2.b2 = f1.b2; f2.a1 = f1.a1; f2.a2 = f1.a2; }
                const double lp = f2.run(f1.run(in));
                const double w = smooth01((c + 2.0) / 1.0);               // fades the filter in over one beat: no click at its start
                out = (1.0 - w) * in + w * lp;
            } else {   // AM_FX_ECHO
                const double gate = smooth01((c + 1.5) / 0.1) * (1.0 - smooth01(c / 0.1));     // only the last beat and a half before the cue is thrown
                const double y = dly[di];
                dlp += 0.35 * (y - dlp);                                  // darkened ...
                dhp += 0.03 * (dlp - dhp);
                const double fbk = dlp - dhp;                             // ... and thin (no bass in the repeats)
                dly[di] = in * gate * 0.8 + 0.55 * fbk;
                di = (di + 1) % dly.size();
                out = in + 0.7 * y;
            }
            if (i >= i0) x[(size_t)i] = (float)out;
        }
    }
    }
}

// Sidechain feel: the outgoing song dips on every beat of the incoming song (5 ms attack, ~120 ms release) so the new kick is not buried.
static void applyDuck(Stereo& A, double sr, const std::vector<double>& beatTimes, double depth) {
    size_t bi = 0;
    for (int64_t i = 0; i < (int64_t)A.size(); i++) {
        const double t = (double)i / sr;
        while (bi + 1 < beatTimes.size() && beatTimes[bi + 1] <= t) bi++;
        if (beatTimes.empty() || t < beatTimes.front() - 0.01 || t > beatTimes.back() + 0.4) continue;
        const double dt = t - beatTimes[bi];
        if (dt < -0.01) continue;
        const double g = 1.0 - depth * smooth01((dt + 0.01) / 0.015) * std::exp(-std::max(0.0, dt) / 0.12);
        A.l[(size_t)i] *= (float)g; A.r[(size_t)i] *= (float)g;
    }
}

// ---------------------------------------------------------------------------------------------
// SLOW_FADE: a loud, drum-heavy song going into a soft one. The last 8 beats of the outgoing song are stretched slower and slower (a DJ pulling the
// pitch fader down), its highs close behind a low-pass sweep, its bass leaves and its level falls away, while the new song's own intro (the bars
// before its cue) rises underneath and carries on at its own tempo. Nothing is beat-matched: the soft song never has to follow a beat, and a heavy
// beat is never laid over its quiet start.
// ---------------------------------------------------------------------------------------------
static void* renderSlowFade(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, AMRenderInfo* info) {
    const double sr = aa->sampleRate;
    const double lnR = clampv(p->bridgeGlide, 0.10, 0.45);                  // |ln| of the beat length at the end of the slow-down
    const double aS = p->aBeats[8], aE = p->aBeats[16], D = aE - aS;
    if (!(D > 2.0 && D < 8.0)) { info->status = kBadInput; return nullptr; }
    const double tS = aS - p->fileStart;                                     // file time where the slow-down starts
    std::vector<double> tb(9);
    tb[0] = tS;
    for (int m = 0; m < 8; m++) {
        const double g = p->aBeats[9 + m] - p->aBeats[8 + m];
        tb[(size_t)m + 1] = tb[(size_t)m] + g * std::exp(lnR * ((double)m + 0.5) / 8.0);
    }
    const double tM = tb[8];                                                 // the new song's cue lands here
    const double tail = 0.30;                                                // a little of the old song after its last beat, fading out
    const double spliceFile = tM + 4.0 + 0.6;
    const int64_t usedFrames = (int64_t)std::llround((spliceFile + kSpliceBack) * sr);
    Landing Ld;
    if (!setupLanding(p, aa, ab, tM, usedFrames, false, Ld, info)) return nullptr;
    Stereo& A = Ld.A; Stereo& B = Ld.B;

    // ---- source: the last 8 beats of the old song (plus a little after), warped slower and slower
    const double dly = 0.02;
    const int64_t c0 = (int64_t)std::llround((aS - p->fileStart - dly) * sr), cn = (int64_t)std::llround((D + tail + dly) * sr);
    if (c0 < 0 || c0 + cn >= (int64_t)A.size()) { info->status = kBadInput; return nullptr; }
    Stereo src;
    src.l.assign((size_t)cn, 0.f); src.r = src.l;
    const int64_t fd = std::max<int64_t>(8, (int64_t)(0.0025 * sr));
    for (int64_t k = 0; k < cn; k++) {
        const double g = smooth01((double)std::min(k, cn - 1 - k) / (double)fd);
        src.l[(size_t)k] = (float)(A.l[(size_t)(c0 + k)] * g); src.r[(size_t)k] = (float)(A.r[(size_t)(c0 + k)] * g);
    }
    const double outBase = tS - dly;
    std::vector<std::pair<double, double>> keys;
    keys.push_back({0.0, 0.0});
    for (int m = 0; m <= 8; m++) keys.push_back({dly + (p->aBeats[8 + m] - aS), tb[(size_t)m] - outBase});
    keys.push_back({dly + D + tail, (tM - outBase) + tail * std::exp(lnR)});
    const double outSeconds = (tM - outBase) + tail * std::exp(lnR) + 0.05;
    Stereo slow;
    if (!warpKeys(src, sr, keys, outSeconds, slow)) { info->status = kStretchFailed; return nullptr; }
    Stereo Aj = A;
    joinWarped(Aj, slow, (int64_t)std::llround(outBase * sr), outBase + 0.002, 0.006, sr);
    {   // nothing of the plain old song may leak past the fade
        const int64_t e = (int64_t)std::llround((tM + tail * std::exp(lnR) + 0.05) * sr);
        for (int64_t i = std::max<int64_t>(0, e); i < (int64_t)Aj.size(); i++) { Aj.l[(size_t)i] = 0.f; Aj.r[(size_t)i] = 0.f; }
    }

    // ---- the mix: old song under a closing low-pass, a rising high-pass (the bass leaves first) and a falling level; the new song rises under it
    Sweep lpL, lpR, hpL, hpR; hpL.hp = hpR.hp = true;
    const double tEnd = tM + tail * std::exp(lnR);
    Stereo mix;
    mix.l.assign((size_t)usedFrames, 0.f); mix.r = mix.l;
    double peak = 0;
    for (int64_t i = 0; i < usedFrames; i++) {
        const double t = (double)i / sr;
        double xl = Aj.l[(size_t)i], xr = Aj.r[(size_t)i];
        double gA = 1.0;
        if (t >= tS - 0.01 && t < tEnd + 0.05) {
            const double u = clampv((t - tS) / (tM - tS), 0.0, 1.0);
            if ((i & 31) == 0) {
                lpL.set(lerpExp(16000.0, 450.0, smooth01(u)), sr); lpR.b0 = lpL.b0; lpR.b1 = lpL.b1; lpR.b2 = lpL.b2; lpR.a1 = lpL.a1; lpR.a2 = lpL.a2;
                hpL.set(lerpExp(25.0, 280.0, u * u), sr); hpR.b0 = hpL.b0; hpR.b1 = hpL.b1; hpR.b2 = hpL.b2; hpR.a1 = hpL.a1; hpR.a2 = hpL.a2;
            }
            xl = hpL.run(lpL.run(xl)); xr = hpR.run(lpR.run(xr));
            const double uu = clampv((t - tS) / (tEnd - tS), 0.0, 1.0);
            gA = (uu < 0.2) ? 1.0 : std::cos(smooth01((uu - 0.2) / 0.8) * kPi / 2);
        } else if (t >= tEnd + 0.05) gA = 0.0;
        const double gB = std::sin(smooth01((t - (tM - 3.0)) / 3.8) * kPi / 2);
        const double ol = gA * xl + gB * B.l[(size_t)i], orr = gA * xr + gB * B.r[(size_t)i];
        mix.l[(size_t)i] = (float)ol; mix.r[(size_t)i] = (float)orr;
        peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
    }
    return finishLanding(mix, Ld, p, tM, tM, spliceFile, 0.0, peak, info);
}

extern "C" void* am_render(const AMPlan* p, const AMAudio* aa, const AMAudio* ab, int32_t flags, AMRenderInfo* info) {
    AMRenderInfo dummy;
    if (!info) info = &dummy;
    std::memset(info, 0, sizeof(*info));
    if (!p || !p->ok || !aa || !ab || !aa->left || !ab->left || aa->frames < 1000 || ab->frames < 1000 ||
        (p->style < AM_STYLE_FILTER_FADE && (p->L < 8 || p->L >= AM_MAX_PINS)) ||
        (p->style >= AM_STYLE_LOOP_BRIDGE && p->aBeats[16] <= p->aBeats[8])) {
        info->status = kBadInput;
        return nullptr;
    }
    if (p->style == AM_STYLE_SLOW_FADE) return renderSlowFade(p, aa, ab, info);
    if (p->style == AM_STYLE_LOOP_BRIDGE) return renderBridge(p, aa, ab, info);
    if (p->style == AM_STYLE_STUTTER_DROP) return renderStutter(p, aa, ab, info);
    if (p->style == AM_STYLE_BACKSPIN) return renderBackspin(p, aa, ab, info);
    if (p->style >= AM_STYLE_FILTER_FADE) return renderFree(p, aa, ab, info);
    const int L = p->L, cp = p->cuePulse;
    const double sr = aa->sampleRate;
    const float* aR = aa->right ? aa->right : aa->left;
    const float* bR = ab->right ? ab->right : ab->left;

    // Outgoing audio, placed on the file timeline (file frame 0 = p->fileStart). Missing audio is silence.
    const int64_t aOffset = (int64_t)std::llround((aa->startTime - p->fileStart) * sr);   // normally 0

    // ---- Refine both beat grids against the audio itself. The tracker's grid is smooth, the real kicks are not: over 32 beats the two can drift 20 ms
    //      apart, and pinning grid beat to grid beat then leaves the kicks of the two songs apart (a flam that gets worse towards the end of the blend).
    //      For every pinned beat the strongest onset within +-50 ms is found; a robust straight line (Theil-Sen) through those offsets is the correction,
    //      and it is applied only when the kicks follow that line closely. Both songs are measured the same way, so the detector's own latency cancels.
    std::vector<double> aBv(p->aBeats, p->aBeats + L + 1), bBv(p->bBeats, p->bBeats + L + 1), aPv(p->aPre, p->aPre + kRampBeats);
    Stereo bAll0 = resample(ab->left, bR, ab->frames, ab->sampleRate, sr);
    {
        auto refine = [&](const Stereo& x, double x0, std::vector<double>& beats, std::vector<double>* pre, double& driftMs) {
            driftMs = 0.0;
            std::vector<double> offs; std::vector<char> found;
            beatOffsets(x, x0, sr, beats.data(), (int)beats.size(), offs, found);
            std::vector<double> xs, ys;
            for (size_t m = 0; m < beats.size(); m++) if (found[m]) { xs.push_back((double)m); ys.push_back(offs[m]); }
            double a = 0, b = 0, mad = 0;
            const bool lineOk = robustLine(xs, ys, a, b, mad) && mad <= 0.010 && std::fabs(a) <= 0.045 && std::fabs(a + b * (double)L) <= 0.050 && std::fabs(b) <= 0.004;
            if (lineOk) {   // the kicks follow a straight line: correct phase and tempo of the grid
                for (size_t m = 0; m < beats.size(); m++) beats[m] += a + b * (double)m;
                if (pre) for (int k = 0; k < kRampBeats; k++) (*pre)[(size_t)k] += a + b * (double)(k - kRampBeats);
                driftMs = 1000.0 * b * (double)L;
                return;
            }
            // not a straight line (the tracker's grid wanders around the real kicks): follow the slow wander with a 7-beat median, smoothed once more
            std::vector<double> sm(beats.size(), 0.0), resid;
            for (size_t m = 0; m < beats.size(); m++) {
                std::vector<double> w;
                for (long k = (long)m - 3; k <= (long)m + 3; k++) if (k >= 0 && k < (long)beats.size() && found[(size_t)k]) w.push_back(offs[(size_t)k]);
                if (w.size() < 3) return;
                std::sort(w.begin(), w.end()); sm[m] = w[w.size() / 2];
                if (found[m]) resid.push_back(std::fabs(offs[m] - sm[m]));
            }
            std::sort(resid.begin(), resid.end());
            if (resid.empty() || resid[resid.size() / 2] > 0.012) return;     // pure jitter: nothing to follow
            std::vector<double> sm2 = sm;
            for (size_t m = 1; m + 1 < sm.size(); m++) sm2[m] = (sm[m - 1] + sm[m] + sm[m + 1]) / 3.0;
            for (double v : sm2) if (std::fabs(v) > 0.045) return;
            for (size_t m = 0; m < beats.size(); m++) beats[m] += sm2[m];
            if (pre) for (int k = 0; k < kRampBeats; k++) (*pre)[(size_t)k] += sm2[0];
            driftMs = 1000.0 * (sm2.back() - sm2.front());
        };
        Stereo Araw; Araw.l.assign(aa->left, aa->left + aa->frames); Araw.r.assign(aR, aR + aa->frames);
        double dA = 0, dB = 0;
        refine(Araw, aa->startTime, aBv, &aPv, dA);
        refine(bAll0, ab->startTime, bBv, nullptr, dB);
        // the refined grid must still lie inside the audio window the app gave us (the window can start exactly at the first pinned beat)
        const double bEnd = ab->startTime + (double)ab->frames / ab->sampleRate;
        if (bBv[0] < ab->startTime + 0.002 || aBv[0] < aa->startTime + 0.002 || bBv[(size_t)L] + kRelease + kTailSeconds + 0.6 > bEnd) {
            aBv.assign(p->aBeats, p->aBeats + L + 1); bBv.assign(p->bBeats, p->bBeats + L + 1); aPv.assign(p->aPre, p->aPre + kRampBeats);
            dA = dB = 0.0;
        }
        info->gridFixA = dA; info->gridFixB = dB;
        if (getenv("AM_DEBUG")) fprintf(stderr, "GRID refine A drift %.1f ms, B drift %.1f ms over %d beats\n", dA, dB, L);
    }
    const double fileSeconds = kPre + (aBv[(size_t)L] - aBv[0]);

    // ---- the outgoing song's tempo glide. The planner splits the tempo change between the songs: the outgoing one glides (over aRamp beats before
    // the overlap) from its own tempo to the shared one and keeps it; the incoming one starts at the shared tempo and eases back to its own.
    // aOutBeat[] = file times of the outgoing beats aPre[0..aRamp-1], aBeats[0..L] after that glide; t0F = file time of the first pinned beat.
    const bool warpA = p->aRamp == kRampBeats && std::fabs(std::log(p->vA)) > 1e-4;
    std::vector<double> aSrcBeat, aOutBeat;
    double t0F = kPre;
    if (warpA) {
        const double lnA = std::log(p->vA);
        for (int k = 0; k < kRampBeats; k++) aSrcBeat.push_back(aPv[(size_t)k]);
        for (int m = 0; m <= L; m++) aSrcBeat.push_back(aBv[(size_t)m]);
        aOutBeat.push_back(kPre);
        for (size_t k = 1; k < aSrcBeat.size(); k++) {
            const double u = std::min(1.0, (double)k / kRampBeats);
            aOutBeat.push_back(aOutBeat[k - 1] + (aSrcBeat[k] - aSrcBeat[k - 1]) / std::exp(lnA * smooth01(u)));
        }
        t0F = aOutBeat[(size_t)kRampBeats];
    }

    // Incoming audio, brought to the outgoing song's sample rate, starting exactly at the first pinned beat.
    Stereo bAll = std::move(bAll0);
    const int64_t bSkip = (int64_t)std::llround((bBv[0] - ab->startTime) * sr);
    if (bSkip < 0 || bSkip >= (int64_t)bAll.size() - 4096) { info->status = kBadInput; return nullptr; }
    Stereo bSrc;
    bSrc.l.assign(bAll.l.begin() + bSkip, bAll.l.end());
    bSrc.r.assign(bAll.r.begin() + bSkip, bAll.r.end());
    const double srcSeconds = (double)bSrc.size() / sr;

    // ---- time map: every incoming beat lands on the matching outgoing beat, then a smooth return to normal speed.
    std::vector<double> tgtT(L + 1), srcT(L + 1);
    for (int m = 0; m <= L; m++) {
        tgtT[m] = warpA ? aOutBeat[(size_t)kRampBeats + (size_t)m] - t0F : aBv[(size_t)m] - aBv[0];
        srcT[m] = bBv[(size_t)m] - bBv[0];
    }
    const int back = std::min(4, L);
    const double rho0 = (srcT[L] - srcT[L - back]) / (tgtT[L] - tgtT[L - back]);
    if (!(rho0 > 0.5 && rho0 < 2.0) || srcT[L] > srcSeconds - kRelease - 0.5) { info->status = kBadInput; return nullptr; }

    std::vector<std::pair<double, double>> pts;                      // (source s, target s)
    for (int m = 1; m <= L; m++) pts.push_back({srcT[m], tgtT[m]});
    const int relN = 16;
    double cs = srcT[L], ct = tgtT[L], prevRate = rho0;
    for (int k = 1; k <= relN; k++) {
        double u = (double)k / relN, rate = rho0 + (1.0 - rho0) * smooth01(u), seg = 0.5 * (prevRate + rate);
        double dt = kRelease / relN;
        cs += dt * seg; ct += dt;
        pts.push_back({cs, ct});
        prevRate = rate;
    }
    const double relSrcEnd = cs, relTgtEnd = ct;
    if (relSrcEnd > srcSeconds - kTailSeconds + 0.001) { info->status = kBadInput; return nullptr; }
    const double rbOutSeconds = relTgtEnd + (srcSeconds - relSrcEnd);
    const size_t rbOutLen = (size_t)std::llround(rbOutSeconds * sr);

    std::map<size_t, size_t> keys;
    size_t lastS = 0, lastT = 0;
    for (auto& pt : pts) {
        size_t s = (size_t)std::llround(pt.first * sr), t = (size_t)std::llround(pt.second * sr);
        if (s > lastS && t > lastT && s < bSrc.size() && t < rbOutLen) { keys[s] = t; lastS = s; lastT = t; }
    }
    Stereo bStretched;
    if (!stretchWithMap(bSrc, sr, keys, rbOutLen, bStretched)) { info->status = kStretchFailed; return nullptr; }

    // ---- file timeline
    const int64_t preFrames = (int64_t)std::llround(t0F * sr);
    const int64_t fileFramesBase = preFrames + (int64_t)rbOutLen;
    // File time of beat position m (extrapolated outside 0...L)
    auto T = [&](double m) -> double {
        double g0 = tgtT[1] - tgtT[0], g1 = tgtT[L] - tgtT[L - 1];
        if (m <= 0) return t0F + m * g0;
        if (m >= L) return t0F + tgtT[L] + (m - L) * g1;
        int i = (int)std::floor(m);
        double f = m - i;
        return t0F + tgtT[i] * (1 - f) + tgtT[i + 1] * f;
    };

    // B placed on the file timeline with no correction yet (used to measure the offset).
    auto placeB = [&](int64_t shift, int64_t total) {
        Stereo o;
        o.l.assign((size_t)total, 0.f);
        o.r.assign((size_t)total, 0.f);
        for (int64_t i = 0; i < (int64_t)bStretched.size(); i++) {
            int64_t j = preFrames + shift + i;
            if (j < 0 || j >= total) continue;
            o.l[(size_t)j] = bStretched.l[(size_t)i];
            o.r[(size_t)j] = bStretched.r[(size_t)i];
        }
        return o;
    };
    const int64_t maxShift = (int64_t)(0.060 * sr);
    const int64_t total = fileFramesBase + maxShift + 16;

    Stereo A;
    A.l.assign((size_t)total, 0.f);
    A.r.assign((size_t)total, 0.f);
    for (int64_t i = 0; i < aa->frames; i++) {
        int64_t j = i + aOffset;
        if (j < 0 || j >= total) continue;
        A.l[(size_t)j] = aa->left[i];
        A.r[(size_t)j] = aR[i];
    }

    if (warpA) {   // re-time the outgoing song's glide region with Rubber Band and join it to the plain audio just before the glide begins
        const double outStart = kPre - 0.6, srcStart = aSrcBeat[0] - 0.6, srcEnd = aBv[(size_t)L] + 0.4;
        const int64_t a0 = (int64_t)std::llround((srcStart - p->fileStart) * sr), a1 = std::min<int64_t>(total, (int64_t)std::llround((srcEnd - p->fileStart) * sr));
        if (a0 < 0 || a1 <= a0 + 4096) { info->status = kBadInput; return nullptr; }
        Stereo srcA;
        srcA.l.assign(A.l.begin() + a0, A.l.begin() + a1); srcA.r.assign(A.r.begin() + a0, A.r.begin() + a1);
        std::vector<std::pair<double, double>> keysA;
        for (size_t k2 = 0; k2 < aSrcBeat.size(); k2++) keysA.push_back({aSrcBeat[k2] - srcStart, aOutBeat[k2] - outStart});
        keysA.push_back({srcEnd - srcStart, aOutBeat.back() + 0.4 / p->vA - outStart});
        Stereo warped;
        if (!warpKeys(srcA, sr, keysA, keysA.back().second + 0.05, warped)) { info->status = kStretchFailed; return nullptr; }
        joinWarped(A, warped, (int64_t)std::llround(outStart * sr), kPre - 0.3, 0.12, sr);
    }

    // ---- Closed loop: measure the RENDERED incoming song against the outgoing one, beat by beat. Whatever is left (the tracker's grid, the stretch engine
    //      following the map only to within a few ms) shows up as a straight line in "incoming kick minus outgoing kick" over the pinned beats; the
    //      incoming song is stretched once more with its pins moved by that line, so the two songs' kicks stay together to the end of the blend.
    {
        std::vector<double> bExp((size_t)L + 1), aExp((size_t)L + 1);
        for (int m = 0; m <= L; m++) { bExp[(size_t)m] = tgtT[(size_t)m]; aExp[(size_t)m] = t0F + tgtT[(size_t)m]; }
        std::vector<double> offB, offA; std::vector<char> fB, fA;
        beatOffsets(bStretched, 0.0, sr, bExp.data(), L + 1, offB, fB);
        beatOffsets(A, 0.0, sr, aExp.data(), L + 1, offA, fA);
        std::vector<double> xs, ys;
        for (int m = 0; m <= L; m++) if (fA[(size_t)m] && fB[(size_t)m]) { xs.push_back((double)m); ys.push_back(offB[(size_t)m] - offA[(size_t)m]); }
        double c = 0, d = 0, mad = 0;
        const bool lineOk = robustLine(xs, ys, c, d, mad);
        if (getenv("AM_DEBUG")) fprintf(stderr, "CLOSED LOOP beats %zu line ok %d offset %.1f ms slope %.2f ms/beat (%.1f ms over the blend) mad %.1f ms\n", xs.size(), (int)lineOk, 1000.0 * c, 1000.0 * d, 1000.0 * d * L, 1000.0 * mad);
        if (lineOk && mad <= 0.008 && std::fabs(d * L) >= 0.004 && std::fabs(d * L) <= 0.045) {
            std::map<size_t, size_t> keys2;
            size_t lastS2 = 0, lastT2 = 0;
            for (size_t k = 0; k < pts.size(); k++) {
                double tgt = pts[k].second;
                if (k < (size_t)L) tgt -= d * (double)(k + 1);          // pts[k] is the pin of beat k + 1
                const size_t sIdx = (size_t)std::llround(pts[k].first * sr), tIdx = (size_t)std::llround(std::max(0.0, tgt) * sr);
                if (sIdx > lastS2 && tIdx > lastT2 && sIdx < bSrc.size() && tIdx < rbOutLen) { keys2[sIdx] = tIdx; lastS2 = sIdx; lastT2 = tIdx; }
            }
            Stereo bS2;
            if (stretchWithMap(bSrc, sr, keys2, rbOutLen, bS2)) { bStretched = std::move(bS2); info->gridFixB += 1000.0 * d * L; }
        }
    }

    // ---- measure how far apart the songs' kicks/hats really are after the cue (both play full rhythm there), and correct it
    const double beatLen = (tgtT[L] - tgtT[0]) / L;
    const int64_t lockA = (int64_t)(std::max(0.0, T(cp) - 0.5 * beatLen) * sr);
    const int64_t lockZ = (int64_t)(T(L) * sr);
    Stereo B0 = placeB(0, total);
    double lagMs = 0, lagConf = 0;
    int64_t shiftFramesB = 0;
    // Beat-grid phase: for each of the L+1 locked beats find the strongest onset within +-60 ms of that beat in ONE song at a time, and take the
    // median (ms). Both songs are measured the same way, so the detector's own latency cancels; what is left is how far apart the two songs' kicks
    // sit when their beat grids are pinned together. (Unlike a cross-correlation of the two songs this does not need them to share a rhythm.)
    auto gridPhase = [&](const Stereo& S, int m0, int m1, double& med, int& cnt, double* spreadOut = nullptr) -> bool {
        const int64_t f0 = (int64_t)(std::max(0.0, T(0) - 0.2) * sr);
        std::vector<double> o = onsetEnv(S.l, S.r, f0, (int64_t)((T(L) + 0.3) * sr), sr);
        if (o.size() < 1500) return false;
        const double hopS = (double)std::max(1, (int)(sr / 1000.0)) / sr;
        std::vector<double> offs;
        for (int m = m0; m <= m1; m++) {
            const double bt = T(m) - (double)f0 / sr;
            const int i0 = (int)((bt - 0.06) / hopS), i1 = (int)((bt + 0.06) / hopS);
            if (i0 < 1 || i1 >= (int)o.size()) continue;
            double best = 0; int bi = -1;
            for (int i = i0; i <= i1; i++) if (o[(size_t)i] > best) { best = o[(size_t)i]; bi = i; }
            if (bi >= 0) offs.push_back(((double)bi * hopS - bt) * 1000.0);
        }
        cnt = (int)offs.size();
        if (cnt < 6) return false;
        std::sort(offs.begin(), offs.end());
        med = offs[offs.size() / 2];
        if (spreadOut) *spreadOut = offs[offs.size() * 3 / 4] - offs[offs.size() / 4];
        return true;
    };
    bool gridDone = false;
    if (!(flags & 1)) {
        double mA = 0, mB = 0; int nA = 0, nB = 0;
        double spA = 0, spB = 0;
        bool okA = gridPhase(A, 0, L, mA, nA, &spA), okB = gridPhase(B0, 0, L, mB, nB, &spB);
        if (spA > 1.0e9 || spB > 1.0e9 || std::fabs(mA - mB) > 35.0) okA = okB = false;   // scattered onsets or an implausible gap: the grid is not a trustworthy reference here, use the old measurement
        if (getenv("AM_DEBUG")) fprintf(stderr, "DEBUG grid A ok %d med %.1f n %d | B ok %d med %.1f n %d\n", (int)okA, mA, nA, (int)okB, mB, nB);
        if (okA && okB) {
            double d = clampv(mA - mB, -40.0, 40.0);              // delay B by d ms
            if (std::fabs(d) < 3.0) d = 0;                          // inside the measurement noise
            shiftFramesB = (int64_t)std::llround(d * 0.001 * sr);
            lagMs = d; lagConf = 6.0; gridDone = true;
        }
    }
    if (!(flags & 1) && !gridDone) {
        // Two passes: the second one cleans up what the first one missed (the measurement is a little coarse).
        for (int pass = 0; pass < 2; pass++) {
            Stereo Bc = (shiftFramesB == 0) ? B0 : placeB(shiftFramesB, total);
            std::vector<double> oa = onsetEnv(A.l, A.r, lockA, lockZ, sr);
            std::vector<double> ob = onsetEnv(Bc.l, Bc.r, lockA, lockZ, sr);
            double lg = 0, cf = 0, sh = 0;
            if (!estimateLag(oa, ob, pass == 0 ? 55 : 15, lg, cf, &sh)) break;
            if (pass == 0) { lagMs = lg; lagConf = std::max(cf, 2.0 * sh); }
            if (!(sh >= 1.3 || cf >= 4.0)) break;                       // no clear winner among the lags: leave the songs where the grids put them
            // The measurement is good to about +-6 ms (checked on synthetic songs with zero tracker error: the estimate wanders by that much and applying it
            // just adds the noise). Real misalignments are tracker errors of 20 - 50 ms, so only act above a dead zone (8 ms).
            {   // second opinion from the kick attacks: agree (average of the two) or leave things alone
                int kn = 0;
                const double kl = kickLagMs(kickAttacks(A, lockA, lockZ, sr), kickAttacks(Bc, lockA, lockZ, sr), kn);
                if (kn >= 4) {
                    if (std::fabs(lg - kl) > 20.0) break;
                    lg = 0.5 * (lg + kl);
                }
            }
            if (std::fabs(lg) < (pass == 0 ? 8.0 : 4.0)) break;
            if (std::fabs(lg) < 0.5 && pass > 0) break;
            shiftFramesB += (int64_t)std::llround(lg * 0.001 * sr);
            shiftFramesB = clampv<int64_t>(shiftFramesB, -maxShift, maxShift);
        }
    } else if (!gridDone) {
        std::vector<double> oa = onsetEnv(A.l, A.r, lockA, lockZ, sr), ob = onsetEnv(B0.l, B0.r, lockA, lockZ, sr);
        estimateLag(oa, ob, 55, lagMs, lagConf);
    }
    const double shiftSec = (double)shiftFramesB / sr;

    // Check the first and second half of the lock again after the correction (a drifting pair is not safe to mix).
    double residual = 0;
    {
        Stereo B1 = (shiftFramesB == 0) ? B0 : placeB(shiftFramesB, total);
        int64_t fm = (int64_t)(T(cp + L / 4.0) * sr);
        double l1 = 0, c1 = 0, l2 = 0, c2 = 0;
        auto oa1 = onsetEnv(A.l, A.r, lockA, fm, sr), ob1 = onsetEnv(B1.l, B1.r, lockA, fm, sr);
        auto oa2 = onsetEnv(A.l, A.r, fm, lockZ, sr), ob2 = onsetEnv(B1.l, B1.r, fm, lockZ, sr);
        double sh1 = 0, sh2 = 0;
        bool g1 = estimateLag(oa1, ob1, 40, l1, c1, &sh1), g2 = estimateLag(oa2, ob2, 40, l2, c2, &sh2);
        if (gridDone) {   // drift check from the beat grid: how much the A/B kick offset changes between the first and the second half of the blend
            double a1m, b1m, a2m, b2m; int n1, n2, n3, n4;
            if (gridPhase(A, 0, L / 2, a1m, n1) && gridPhase(B1, 0, L / 2, b1m, n2) && gridPhase(A, L / 2, L, a2m, n3) && gridPhase(B1, L / 2, L, b2m, n4)) {
                c1 = c2 = 6.0; sh1 = sh2 = 2.0; g1 = g2 = true; l1 = a1m - b1m; l2 = a2m - b2m;
            } else { g1 = g2 = false; }
        }
        if (g1 && g2 && (sh1 >= 1.3 || c1 >= 4.0) && (sh2 >= 1.3 || c2 >= 4.0)) residual = l2 - l1;
        if (getenv("AM_DEBUG")) fprintf(stderr, "DEBUG lag1 %.1f c1 %.1f sh1 %.2f | lag2 %.1f c2 %.1f sh2 %.2f | g %d %d | applied shift %.1f ms, first-pass lag %.1f conf %.1f\n", l1, c1, sh1, l2, c2, sh2, (int)g1, (int)g2, shiftSec * 1000.0, lagMs, lagConf);
        if (!(flags & 1) && std::fabs(residual) > 30.0) {   // was 40 ms
            info->status = kBeatsDisagree;
            info->lagMs = lagMs; info->lagConf = lagConf; info->residualMs = residual;
            return nullptr;
        }
    }

    // ---- gain curves
    const double fh = L / 4.0;
    auto Ah = [&](double m) { return m <= cp - fh ? 1.0 : (m >= cp + fh ? 0.0 : std::cos(((m - (cp - fh)) / (2 * fh)) * kPi / 2)); };
    const double swapW = (L >= 16) ? 2.0 : 1.0;                       // bass swap width in beats (a short blend swaps faster)
    auto swapX = [&](double m) { return smooth01((m - (cp - 0.5 * swapW)) / swapW); };
    // Equal GAIN for the bass swap, not equal power: the two songs' kicks are lined up, so their bass adds up in phase, and an equal-power swap (0.71 + 0.71)
    // is 1.41 times louder than either song for two beats. That overshoot is what the limiter was biting on every blend.
    auto Al = [&](double m) { return 1.0 - swapX(m); };
    auto Bl = [&](double m) { return swapX(m); };
    auto Bh = [&](double m) {
        if (m <= 0) return 0.0;
        if (m < cp - fh) return 0.35 * std::pow(m / (cp - fh), 1.5);
        double x = clampv((m - (cp - fh)) / (2 * fh), 0.0, 1.0);
        return 0.35 + 0.65 * std::sin(x * kPi / 2);
    };

    // Loudness match around the cue (incoming is limited to a small correction so its own dynamics survive).
    Stereo B = (shiftFramesB == 0) ? std::move(B0) : placeB(shiftFramesB, total);
    double trimDb = 0;
    {
        int64_t f0 = (int64_t)(T(cp - fh) * sr), f1 = (int64_t)(T(cp) * sr), g1 = (int64_t)(T(cp + fh) * sr);
        double da = rmsDb(A.l, A.r, f0, f1), db = rmsDb(B.l, B.r, f1, g1);
        if (da > -60 && db > -60) trimDb = clampv(da - db, -4.0, 3.0);
    }
    trimDb = std::min(trimDb, boostCapDb(B, sr, T(cp - fh), T(cp) + 6.0));
    const double trimLin = std::pow(10.0, trimDb / 20.0);
    const double tCue = T(cp), tRelEnd = t0F + shiftSec + relTgtEnd;

    // Effect for this blend (chosen by the planner, none for most clean pairs): on the outgoing song only.
    applyBlendFx(A, p->fx, sr, tCue, (T((double)L) - T(0.0)) / (double)L, fh);
    if (p->fx & AM_FX_DUCK) {
        std::vector<double> bt;
        for (int m = std::max(0, cp - 4); m <= L; m++) bt.push_back(T((double)m));
        applyDuck(A, sr, bt, 0.38);
    }

    // Crossover: low = 4th-order low-pass at 180 Hz, high = the rest (low + high = the original exactly).
    auto split = [&](const std::vector<float>& x, std::vector<float>& low) {
        Biquad f1 = Biquad::lowpass(180, sr), f2 = Biquad::lowpass(180, sr);
        low.resize(x.size());
        for (size_t i = 0; i < x.size(); i++) low[i] = (float)f2.run(f1.run((double)x[i]));
    };
    std::vector<float> aLl, aLr, bLl, bLr;
    split(A.l, aLl); split(A.r, aLr); split(B.l, bLl); split(B.r, bLr);

    Stereo mix;
    mix.l.assign((size_t)total, 0.f);
    mix.r.assign((size_t)total, 0.f);
    double peak = 0;
    {
        // Walk the file once, keeping track of the beat position m at each frame.
        int seg = 0;
        const double gapFirst = tgtT[1] - tgtT[0], gapLast = tgtT[L] - tgtT[L - 1];
        for (int64_t i = 0; i < total; i++) {
            double t = (double)i / sr;
            double m;
            if (t <= T(0)) m = (t - t0F) / gapFirst;
            else if (t >= T(L)) m = L + (t - T(L)) / gapLast;
            else {
                while (seg < L - 1 && t >= T((double)seg + 1)) seg++;
                double t0 = T((double)seg), t1 = T((double)seg + 1);
                m = seg + (t - t0) / (t1 - t0);
            }
            double ah = Ah(m), al = Al(m), bh = Bh(m), bl = Bl(m);
            if (m <= 0) { ah = 1; al = 1; bh = 0; bl = 0; }
            double tr = 1.0;
            if (t >= tCue) tr = std::pow(trimLin, 1.0 - smooth01((t - tCue) / std::max(0.5, tRelEnd - tCue)));
            else tr = trimLin;
            if (t >= tRelEnd) tr = 1.0;
            if (flags & 2) { ah = 0; al = 0; }
            if (flags & 4) { bh = 0; bl = 0; ah = 1; al = 1; }
            size_t k = (size_t)i;
            double ahl = (double)A.l[k] - (double)aLl[k], ahr = (double)A.r[k] - (double)aLr[k];
            double bhl = (double)B.l[k] - (double)bLl[k], bhr = (double)B.r[k] - (double)bLr[k];
            double ol = al * aLl[k] + ah * ahl + tr * (bl * bLl[k] + bh * bhl);
            double orr = al * aLr[k] + ah * ahr + tr * (bl * bLr[k] + bh * bhr);
            mix.l[k] = (float)ol;
            mix.r[k] = (float)orr;
            peak = std::max(peak, std::max(std::fabs(ol), std::fabs(orr)));
        }
    }

    {   // synthesized build + drop on top of the mix (the incoming song's cue is the drop)
        const double beatS = (T((double)L) - T(0.0)) / (double)L;
        const double prog = std::max(0.02, rmsLinRange(mix, sr, tCue - 3.0 * beatS, tCue));
        if (p->fx & AM_FX_NOISE) addNoiseSweep(mix, sr, std::max(0.0, tCue - 4.0 * beatS), tCue - 0.01, 0.35 * prog);
        if (p->fx & AM_FX_IMPACT) addImpact(mix, sr, tCue, std::min(0.4, 1.5 * prog));
    }

    // ---- hand over to the plain song INSIDE the file. Rubber Band re-synthesises the audio, so its output after the release is musically
    // identical to the plain song but not sample-identical; testing for a waveform match and failing the whole render when it was low
    // rejected good mixes ("time-stretch failed"). Instead: measure the small lag (best effort, 0 if unsure) and crossfade (equal power,
    // 160 ms) into the real song. From then on the file IS the plain song, so the player can switch to it exactly.
    const int64_t relTgtEndF = (int64_t)std::llround(relTgtEnd * sr), relSrcEndF = (int64_t)std::llround(relSrcEnd * sr);
    int64_t spliceLag = 0;
    {
        std::vector<float> bMono(bSrc.size()), oMono(bStretched.size());
        for (size_t i = 0; i < bMono.size(); i++) bMono[i] = 0.5f * (bSrc.l[i] + bSrc.r[i]);
        for (size_t i = 0; i < oMono.size(); i++) oMono[i] = 0.5f * (bStretched.l[i] + bStretched.r[i]);
        double bestQ = 0;
        for (double d : {0.15, 0.45, 0.75}) {
            const int64_t of = relTgtEndF + (int64_t)std::llround(d * sr), sf = relSrcEndF + (int64_t)std::llround(d * sr);
            double qq = 0;
            const int64_t oo = findSpliceOffset(oMono, of, bMono, sf, (int64_t)(0.5 * sr), (int64_t)(0.08 * sr), qq);
            if (qq > bestQ) { bestQ = qq; spliceLag = oo; }
        }
        if (bestQ < 0.35) spliceLag = 0;     // no reliable measurement: the stretch map is accurate to a few ms, trust it
    }
    const double xfStart = tRelEnd + 0.10, xfLen = 0.16;
    const double spliceFile = xfStart + xfLen;                         // from here on the file is the plain song
    const int64_t usedFrames = std::min<int64_t>(total, (int64_t)std::llround((spliceFile + kSpliceBack) * sr));
    {
        const int64_t f0 = (int64_t)std::llround(xfStart * sr), f1 = (int64_t)std::llround(spliceFile * sr);
        for (int64_t i = f0; i < usedFrames; i++) {
            // stretched-audio frame that sits at file frame i, and the plain-song frame that is the same music
            const int64_t sF = i - preFrames - shiftFramesB;
            const int64_t srcI = relSrcEndF + (sF - relTgtEndF) + spliceLag;
            if (srcI < 0 || srcI >= (int64_t)bSrc.size()) continue;
            const double x = i >= f1 ? 1.0 : smooth01((double)(i - f0) / (double)(f1 - f0));
            const double gOld = std::cos(x * kPi / 2), gNew = std::sin(x * kPi / 2);
            mix.l[(size_t)i] = (float)(gOld * mix.l[(size_t)i] + gNew * bSrc.l[(size_t)srcI]);
            mix.r[(size_t)i] = (float)(gOld * mix.r[(size_t)i] + gNew * bSrc.r[(size_t)srcI]);
        }
    }
    mix.l.resize((size_t)usedFrames);
    mix.r.resize((size_t)usedFrames);

    // ---- limiter: only reduces gain where the sum of the two songs would clip (so the pure A / B ends stay untouched)
    limitSum(mix, sr);

    // ---- outputs
    auto* rr = new Render();
    rr->sr = sr;
    rr->mix = std::move(mix);
    // File time -> incoming-song time: pinned beats, the release, then 1:1.
    {
        const double base = t0F + shiftSec;
        for (int m = 0; m <= L; m++) rr->knots.push_back({base + tgtT[m], bBv[0] + srcT[m]});
        double cs3 = srcT[L], ct3 = tgtT[L], prev = rho0;
        for (int k = 1; k <= relN; k++) {
            double u = (double)k / relN, rate = rho0 + (1.0 - rho0) * smooth01(u), seg2 = 0.5 * (prev + rate);
            double dt = kRelease / relN;
            cs3 += dt * seg2; ct3 += dt; prev = rate;
            rr->knots.push_back({base + ct3, bBv[0] + cs3});
        }
        rr->knots.push_back({base + ct3 + 10.0, bBv[0] + cs3 + 10.0});
    }
    auto songAt = [&](double ft) {
        const auto& K = rr->knots;
        if (ft <= K.front().first) return K.front().second;
        for (size_t i = 1; i < K.size(); i++) {
            if (ft <= K[i].first) {
                double u = (ft - K[i - 1].first) / (K[i].first - K[i - 1].first);
                return K[i - 1].second + u * (K[i].second - K[i - 1].second);
            }
        }
        return K.back().second;
    };
    info->status = kOk;
    info->sampleRate = sr;
    info->frames = (int64_t)rr->mix.size();
    info->fileStart = p->fileStart;
    info->cueTime = tCue;
    info->blendEnd = T(cp + fh);
    info->spliceTime = spliceFile;
    {
        const int64_t srcAtSplice = relSrcEndF + ((int64_t)std::llround(spliceFile * sr) - preFrames - shiftFramesB - relTgtEndF) + spliceLag;
        info->spliceSong = bBv[0] + (double)srcAtSplice / sr;
    }
    (void)songAt;
    info->lagMs = shiftSec * 1000.0;       // the shift that was APPLIED to the incoming song (the measurement can be refused: see the two-method check above)
    info->lagConf = lagConf;
    info->residualMs = residual;
    info->trimDb = trimDb;
    info->peak = peak;
    info->knots = (int32_t)rr->knots.size();
    (void)fileSeconds;
    return rr;
}

extern "C" void am_render_copy(const void* h, float* left, float* right) {
    const Render* r = static_cast<const Render*>(h);
    if (!r) return;
    std::memcpy(left, r->mix.l.data(), r->mix.l.size() * sizeof(float));
    std::memcpy(right, r->mix.r.data(), r->mix.r.size() * sizeof(float));
}

extern "C" int32_t am_render_knot(const void* h, int32_t i, double* fileTime, double* songTime) {
    const Render* r = static_cast<const Render*>(h);
    if (!r || i < 0 || (size_t)i >= r->knots.size()) return 0;
    *fileTime = r->knots[(size_t)i].first;
    *songTime = r->knots[(size_t)i].second;
    return 1;
}

extern "C" void am_render_free(void* h) { delete static_cast<Render*>(h); }
