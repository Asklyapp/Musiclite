// AutomixCore - song analyzer (see automix_core.h, "Analysis").
//
// Input: the whole song as mono float at ~22050 Hz. Output: tempo, a drift-following beat grid for the WHOLE song, bar lines,
// loudness curves per band (full / bass / mids / highs / drums / vocal-ish), the song's sections (intro, verse, drop, breakdown,
// outro ...) and the musical key.
//
// Everything is plain C++ (no Accelerate) so the same code runs on the phone and in the desktop tests, where it can be checked
// against real songs.
#include "automix_core.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <numeric>
#include <vector>

namespace {

const double kPi = 3.14159265358979323846;
template <class T> T clampv(T x, T lo, T hi) { return x < lo ? lo : (x > hi ? hi : x); }

// ---------------------------------------------------------------------------------------------
// FFT (iterative radix-2, in place)
// ---------------------------------------------------------------------------------------------
struct Fft {
    int n = 0;
    std::vector<double> c, s;
    std::vector<int> rev;
    explicit Fft(int n_) : n(n_), c(n_ / 2), s(n_ / 2), rev(n_) {
        for (int i = 0; i < n / 2; i++) { c[(size_t)i] = std::cos(2 * kPi * i / n); s[(size_t)i] = -std::sin(2 * kPi * i / n); }
        int bits = 0;
        while ((1 << bits) < n) bits++;
        for (int i = 0; i < n; i++) {
            int r = 0;
            for (int b = 0; b < bits; b++) if (i & (1 << b)) r |= 1 << (bits - 1 - b);
            rev[(size_t)i] = r;
        }
    }
    // Forward transform of re/im (size n).
    void run(std::vector<double>& re, std::vector<double>& im) const {
        for (int i = 0; i < n; i++) {
            int j = rev[(size_t)i];
            if (j > i) { std::swap(re[(size_t)i], re[(size_t)j]); std::swap(im[(size_t)i], im[(size_t)j]); }
        }
        for (int len = 2; len <= n; len <<= 1) {
            const int half = len / 2, step = n / len;
            for (int i = 0; i < n; i += len) {
                for (int k = 0; k < half; k++) {
                    const double wr = c[(size_t)(k * step)], wi = s[(size_t)(k * step)];
                    const size_t a = (size_t)(i + k), b = (size_t)(i + k + half);
                    const double tr = re[b] * wr - im[b] * wi, ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr; im[b] = im[a] - ti;
                    re[a] += tr; im[a] += ti;
                }
            }
        }
    }
};

double median(std::vector<double> v) {
    if (v.empty()) return 0;
    std::nth_element(v.begin(), v.begin() + (long)(v.size() / 2), v.end());
    return v[v.size() / 2];
}

// ---------------------------------------------------------------------------------------------
// Result
// ---------------------------------------------------------------------------------------------
struct Result {
    AMAnalysisInfo info;
    std::vector<double> beats;
    std::vector<uint8_t> curve[AM_NCURVES];
    std::vector<double> sections;      // 6 doubles per section: start, end, energy dB, vocal 0..1, drum dB, kind
    std::vector<int32_t> bars;         // beat index of every bar start (the bar phase can change inside a song)
};

const int kFft = 1024;
const int kHop = 256;
const int kBands = 40;
const int kKickBands = 8;            // bands 0..7: ~21 - 172 Hz
const int kMidEnd = 26;              // bands 8..25: ~172 Hz - 2.5 kHz ; 26..39: 2.5 - 10 kHz

}  // namespace

// =============================================================================================
// Analyzer
// =============================================================================================
namespace {

struct Spec {
    int F = 0;                                  // frames
    double sr = 22050, fps = 0;
    std::vector<float> mag;                     // F x 513 magnitude (normalised so a full-scale sine ~ 0.5)
    std::vector<float> lm;                      // F x kBands log-mel
    std::vector<float> fullPow, lowPow, midPow, highPow;   // per frame power in the bands (for curves)
    double frameTime(int f) const { return ((double)f * kHop + 0.5 * kFft) / sr; }
};

void buildSpec(const float* x, int64_t n, double sr, Spec& S) {
    S.sr = sr; S.fps = sr / kHop;
    S.F = n >= kFft ? (int)((n - kFft) / kHop) + 1 : 0;
    const int B = kFft / 2 + 1;
    S.mag.assign((size_t)S.F * B, 0.f);
    S.lm.assign((size_t)S.F * kBands, 0.f);
    S.fullPow.assign((size_t)S.F, 0.f); S.lowPow = S.midPow = S.highPow = S.fullPow;
    if (S.F <= 0) return;

    std::vector<double> win(kFft);
    double wsum = 0;
    for (int i = 0; i < kFft; i++) { win[(size_t)i] = 0.5 - 0.5 * std::cos(2 * kPi * i / (kFft - 1)); wsum += win[(size_t)i]; }
    const double norm = 1.0 / (0.5 * wsum);   // a full-scale sine -> magnitude 1.0 ... scaled below by 0.5

    // Band edges: first 8 bands = bins 1..8 (one bin each), then 32 log-spaced bands up to 10 kHz.
    std::vector<int> lo(kBands), hi(kBands);       // inclusive bin ranges
    for (int b = 0; b < kKickBands; b++) { lo[(size_t)b] = b + 1; hi[(size_t)b] = b + 1; }
    {
        const double f0 = 9.0 * sr / kFft, f1 = 10000.0;     // from bin 9
        const int nb = kBands - kKickBands;
        double prev = 9;
        for (int b = 0; b < nb; b++) {
            const double fe = f0 * std::pow(f1 / f0, (double)(b + 1) / nb);
            int e = std::max((int)prev + 1, (int)std::floor(fe / (sr / kFft)));
            e = std::min(e, B - 1);
            lo[(size_t)(kKickBands + b)] = (int)prev;
            hi[(size_t)(kKickBands + b)] = std::max((int)prev, e - 1);
            prev = e;
        }
    }
    // power ranges for the curves (bins): bass < 150 Hz, mids 300 - 3000, highs > 3 kHz
    const double binHz = sr / kFft;
    const int bLow = std::max(1, (int)(150.0 / binHz)), bMid0 = (int)(300.0 / binHz), bMid1 = (int)(3000.0 / binHz), bHi0 = (int)(3000.0 / binHz);

    Fft fft(kFft);
    std::vector<double> re((size_t)kFft), im((size_t)kFft);
    for (int f = 0; f < S.F; f++) {
        const float* p = x + (int64_t)f * kHop;
        for (int i = 0; i < kFft; i++) { re[(size_t)i] = (double)p[i] * win[(size_t)i]; im[(size_t)i] = 0; }
        fft.run(re, im);
        float* mg = &S.mag[(size_t)f * B];
        double full = 0, low = 0, mid = 0, high = 0;
        for (int k = 0; k < B; k++) {
            const double m = std::sqrt(re[(size_t)k] * re[(size_t)k] + im[(size_t)k] * im[(size_t)k]) * norm * 0.5;
            mg[k] = (float)m;
            const double pw = m * m * (k == 0 || k == B - 1 ? 1.0 : 2.0);     // one-sided power
            full += pw;
            if (k >= 1 && k <= bLow) low += pw;
            if (k >= bMid0 && k <= bMid1) mid += pw;
            if (k >= bHi0) high += pw;
        }
        S.fullPow[(size_t)f] = (float)full; S.lowPow[(size_t)f] = (float)low; S.midPow[(size_t)f] = (float)mid; S.highPow[(size_t)f] = (float)high;
        for (int b = 0; b < kBands; b++) {
            double e = 0;
            const int n2 = hi[(size_t)b] - lo[(size_t)b] + 1;
            for (int k = lo[(size_t)b]; k <= hi[(size_t)b]; k++) e += mg[k];
            S.lm[(size_t)f * kBands + (size_t)b] = (float)std::log(1.0 + 60.0 * e / n2);
        }
    }
}

// Onset strength in three groups + the combined curve (local mean removed).
struct Onsets {
    std::vector<double> kick, mid, high, all;
};

void buildOnsets(const Spec& S, Onsets& O) {
    const int F = S.F;
    O.kick.assign((size_t)F, 0.0); O.mid = O.high = O.all = O.kick;
    for (int f = 1; f < F; f++) {
        const float* cur = &S.lm[(size_t)f * kBands];
        const float* prv = &S.lm[(size_t)(f - 1) * kBands];
        double k = 0, m = 0, h = 0;
        for (int b = 0; b < kBands; b++) {
            double pm = prv[b];
            if (b > 0) pm = std::max(pm, (double)prv[b - 1]);
            if (b + 1 < kBands) pm = std::max(pm, (double)prv[b + 1]);        // max filter over frequency: ignores vibrato / slides
            const double d = std::max(0.0, (double)cur[b] - pm);
            if (b < kKickBands) k += d; else if (b < kMidEnd) m += d; else h += d;
        }
        O.kick[(size_t)f] = k; O.mid[(size_t)f] = m; O.high[(size_t)f] = h;
    }
    auto meanOf = [&](const std::vector<double>& v) { double s = 0; for (double x : v) s += x; return std::max(s / std::max<size_t>(1, v.size()), 1e-9); };
    const double mk = meanOf(O.kick), mm = meanOf(O.mid), mh = meanOf(O.high);
    std::vector<double> c((size_t)F);
    for (int f = 0; f < F; f++) c[(size_t)f] = 1.0 * O.kick[(size_t)f] / mk + 0.6 * O.mid[(size_t)f] / mm + 0.4 * O.high[(size_t)f] / mh;
    // remove the local average (+-0.5 s) so only real onsets stay
    std::vector<double> cs((size_t)F + 1, 0.0);
    for (int f = 0; f < F; f++) cs[(size_t)f + 1] = cs[(size_t)f] + c[(size_t)f];
    const int w = (int)S.fps / 2;
    for (int f = 0; f < F; f++) {
        const int a = std::max(0, f - w), b = std::min(F, f + w + 1);
        O.all[(size_t)f] = std::max(0.0, c[(size_t)f] - (cs[(size_t)b] - cs[(size_t)a]) / (b - a));
    }
}

double interp(const std::vector<double>& v, double x) {
    if (x < 0 || x >= (double)v.size() - 1) return 0;
    const size_t i = (size_t)x;
    const double f = x - (double)i;
    return v[i] * (1 - f) + v[i + 1] * f;
}

// Autocorrelation of an onset curve at a (fractional) lag, over [f0, f1).
double acAt(const std::vector<double>& o, double lag, int f0, int f1) {
    double s = 0; int cnt = 0;
    for (int i = f0; i < f1; i++) {
        const double a = o[(size_t)i];
        if (a <= 0) continue;
        s += a * interp(o, (double)i + lag);
        cnt++;
    }
    return cnt ? s / (f1 - f0) : 0.0;
}

// Adds every onset into a histogram of "where in the beat" it happened.
std::vector<double> fold(const std::vector<double>& o, double p, int f0, int f1, int B) {
    std::vector<double> h((size_t)B, 0.0);
    for (int i = f0; i < f1; i++) {
        const double ph = std::fmod((double)i, p) / p;
        h[(size_t)std::min(B - 1, (int)(ph * B))] += o[(size_t)i];
    }
    return h;
}

struct Tempo { double period = 0, conf = 0; };

// Tempo of the whole song (beat length in frames). A comb over 1, 2, 3, 4 beats (so the bar structure helps), a soft prior around
// 120 BPM, then a fine search that makes the folded onset histogram as sharp as possible.
Tempo estimateTempo(const std::vector<double>& o, int f0, int f1, double fps) {
    Tempo T;
    if (f1 - f0 < (int)(fps * 20)) return T;
    const double hw[4] = {1.0, 0.7, 0.55, 0.45};
    double best = -1, bestP = 0, sum = 0; int cnt = 0;
    for (double bpm = 55.0; bpm <= 200.0; bpm *= 1.0025) {
        const double P = 60.0 * fps / bpm;
        double sc = 0;
        for (int h = 1; h <= 4; h++) sc += hw[h - 1] * acAt(o, h * P, f0, f1 - (int)(4 * P) - 2);
        const double prior = std::exp(-0.5 * std::pow(std::log2(bpm / 120.0) / 0.55, 2));
        sc *= (0.35 + 0.65 * prior);
        sum += sc; cnt++;
        if (sc > best) { best = sc; bestP = P; }
    }
    if (bestP <= 0) return T;
    // fine tune
    double fineP = bestP, fineScore = -1;
    for (double d = -0.02; d <= 0.0201; d += 0.0004) {
        const double P = bestP * (1 + d);
        const auto h = fold(o, P, f0, f1, 48);
        double sc = 0;
        for (double v : h) sc += v * v;
        if (sc > fineScore) { fineScore = sc; fineP = P; }
    }
    const auto h = fold(o, fineP, f0, f1, 48);
    double mean = 0, mx = 0;
    for (double v : h) { mean += v; mx = std::max(mx, v); }
    mean = std::max(mean / h.size(), 1e-12);
    T.period = fineP;
    T.conf = mx / mean;
    return T;
}

// Dynamic-programming beat tracker (Ellis): the chain of onsets with the best total strength where every gap stays close to `tau`.
std::vector<double> trackBeats(const std::vector<double>& o, int f0, int f1, double tau, double stiff) {
    const int n = f1 - f0;
    std::vector<double> out;
    if (n < (int)(8 * tau)) return out;
    double meanO = 0;
    for (int i = f0; i < f1; i++) meanO += o[(size_t)i];
    meanO = std::max(meanO / n, 1e-9);
    std::vector<double> score((size_t)n, 0.0);
    std::vector<int> prev((size_t)n, -1);
    const int lo = std::max(1, (int)std::floor(0.8 * tau)), hi = (int)std::ceil(1.25 * tau);
    // precompute the transition penalty per gap
    std::vector<double> pen((size_t)hi + 2, 0.0);
    for (int g = 1; g <= hi + 1; g++) { const double lr = std::log((double)g / tau); pen[(size_t)g] = stiff * lr * lr; }
    for (int t = 0; t < n; t++) {
        double bs = 0; int bp = -1;
        if (t >= lo) {
            for (int p = std::max(0, t - hi); p <= t - lo; p++) {
                const double v = score[(size_t)p] - pen[(size_t)(t - p)];
                if (v > bs) { bs = v; bp = p; }
            }
        }
        score[(size_t)t] = o[(size_t)(f0 + t)] / meanO + bs;
        prev[(size_t)t] = bp;
    }
    int bestT = n - 1; double bestV = -1e300;
    for (int t = std::max(0, n - (int)tau); t < n; t++) if (score[(size_t)t] > bestV) { bestV = score[(size_t)t]; bestT = t; }
    std::vector<int> chain;
    for (int c = bestT; c >= 0; c = prev[(size_t)c]) chain.push_back(c);
    std::reverse(chain.begin(), chain.end());
    for (int c : chain) out.push_back((double)(f0 + c));
    return out;
}

// Local straight-line fit through +-3 neighbours: removes the one-frame rounding of each beat and keeps real tempo drift.
std::vector<double> smoothSeq(const std::vector<double>& b, int w) {
    std::vector<double> o = b;
    const int n = (int)b.size();
    for (int i = 0; i < n; i++) {
        const int lo = std::max(0, i - w), hi = std::min(n - 1, i + w), m = hi - lo + 1;
        if (m < 5) continue;
        double sk = 0, st = 0, skk = 0, skt = 0;
        for (int k = lo; k <= hi; k++) { const double x = k - i; sk += x; st += b[(size_t)k]; skk += x * x; skt += x * b[(size_t)k]; }
        const double den = m * skk - sk * sk;
        if (std::fabs(den) < 1e-9) continue;
        const double beta = (m * skt - sk * st) / den;
        o[(size_t)i] = (st - beta * sk) / m;
    }
    return o;
}

// 2nd-order low-pass section
struct Lp {
    double b0, b1, b2, a1, a2, z1 = 0, z2 = 0;
    Lp(double fc, double sr) {
        const double w0 = 2 * kPi * fc / sr, c = std::cos(w0), al = std::sin(w0) / (2 * 0.70710678), a0 = 1 + al;
        b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0; b2 = b0; a1 = -2 * c / a0; a2 = (1 - al) / a0;
    }
    double run(double x) { const double y = b0 * x + z1; z1 = b1 * x - a1 * y + z2; z2 = b2 * x - a2 * y; return y; }
};

// Where do the real attacks sit relative to the tracker's beat times? The spectrogram-based tracker is a few ms to a few tens of ms
// late or early (window latency). This measures it on the raw audio (1.45 ms resolution) so the grid sits on the real kicks:
// for each beat the sharpest rise of the bass envelope within +-45 ms is found; the median offset over the song is the bias.
// Falls back to the whole band for songs without a kick.
double attackBias(const float* x, int64_t n, double sr, const std::vector<double>& beatSec, double& conf) {
    conf = 0;
    const int hop = std::max(1, (int)(sr / 690.0));            // ~1.45 ms
    const double dt = (double)hop / sr;
    const int64_t nb = n / hop;
    if (nb < 1000 || beatSec.size() < 16) return 0;
    double best = 0, bestConf = -1;
    for (int pass = 0; pass < 2; pass++) {
        Lp l1(pass == 0 ? 150.0 : 9000.0, sr), l2(pass == 0 ? 150.0 : 9000.0, sr);
        std::vector<double> env((size_t)nb);
        std::vector<double> prevPow(1, 0.0);
        const int sm = std::max(1, (int)(0.003 * sr));           // 3 ms energy window
        double acc = 0;
        std::vector<double> sq((size_t)sm, 0.0); int si = 0;
        for (int64_t b = 0; b < nb; b++) {
            double e = 0;
            for (int k = 0; k < hop; k++) {
                const double v = l2.run(l1.run((double)x[b * hop + k]));
                const double p = v * v;
                acc += p - sq[(size_t)si]; sq[(size_t)si] = p; si = (si + 1) % sm;
                e = acc;
            }
            env[(size_t)b] = std::sqrt(std::max(0.0, e / sm));
        }
        std::vector<double> rise((size_t)nb, 0.0);
        for (int64_t b = 2; b < nb; b++) rise[(size_t)b] = std::max(0.0, std::log(1e-4 + env[(size_t)b]) - std::log(1e-4 + env[(size_t)b - 2]));
        std::vector<double> offs;
        const int R = (int)(0.045 / dt);
        for (double t : beatSec) {
            const int64_t c = (int64_t)std::llround(t / dt);
            if (c - R < 2 || c + R >= nb) continue;
            int64_t bi = c - R; double bv = -1;
            for (int64_t i = c - R; i <= c + R; i++) { const double v = rise[(size_t)i] + 0.0 * i; if (v > bv) { bv = v; bi = i; } }
            if (bv < 0.15) continue;
            offs.push_back((double)(bi - c) * dt);
        }
        if (offs.size() < 12) continue;
        const double med = median(offs);
        int agree = 0;
        for (double v : offs) if (std::fabs(v - med) <= 0.008) agree++;
        const double cf = (double)agree / (double)offs.size();
        if (cf > bestConf) { bestConf = cf; best = med; }
    }
    conf = std::max(0.0, bestConf);
    return best;
}

// The global bias above is one number for the whole song. A tracker's grid also drifts against the real kicks (a tempo estimate that is 0.2 % off is 40 ms
// after 32 beats), and every later decision (tempo gaps, cue points, bar lines, the beat-locked blend) is made on that grid. This measures the offset of
// the real attack at EVERY beat (same bass envelope, +-45 ms), follows its slow wander with a 17-beat running median, smooths that once more and moves each
// beat by it. Pure jitter (the offsets scatter more than 12 ms around their own trend) is left alone, and no beat moves by more than 45 ms.
void refineBeatsLocal(const float* x, int64_t n, double sr, std::vector<double>& beatSec) {
    const int hop = std::max(1, (int)(sr / 690.0));
    const double dt = (double)hop / sr;
    const int64_t nb = n / hop;
    const size_t K = beatSec.size();
    if (nb < 1000 || K < 24) return;
    Lp l1(150.0, sr), l2(150.0, sr);
    std::vector<double> env((size_t)nb);
    const int sm = std::max(1, (int)(0.003 * sr));
    double acc = 0;
    std::vector<double> sq((size_t)sm, 0.0); int si = 0;
    for (int64_t b = 0; b < nb; b++) {
        double e = 0;
        for (int k = 0; k < hop; k++) {
            const double v = l2.run(l1.run((double)x[b * hop + k]));
            const double p = v * v;
            acc += p - sq[(size_t)si]; sq[(size_t)si] = p; si = (si + 1) % sm;
            e = acc;
        }
        env[(size_t)b] = std::sqrt(std::max(0.0, e / sm));
    }
    std::vector<double> rise((size_t)nb, 0.0);
    for (int64_t b = 2; b < nb; b++) rise[(size_t)b] = std::max(0.0, std::log(1e-4 + env[(size_t)b]) - std::log(1e-4 + env[(size_t)b - 2]));
    const int R = (int)(0.045 / dt);
    std::vector<double> off(K, 0.0);
    std::vector<char> ok(K, 0);
    size_t nOk = 0;
    for (size_t k = 0; k < K; k++) {
        const int64_t c = (int64_t)std::llround(beatSec[k] / dt);
        if (c - R < 2 || c + R >= nb) continue;
        int64_t bi = c - R; double bv = -1;
        for (int64_t i = c - R; i <= c + R; i++) if (rise[(size_t)i] > bv) { bv = rise[(size_t)i]; bi = i; }
        if (bv < 0.15) continue;
        off[k] = (double)(bi - c) * dt; ok[k] = 1; nOk++;
    }
    if (nOk < K / 2) return;                              // a song without a clear kick: leave the grid alone
    std::vector<double> trend(K, 0.0), resid;
    for (size_t k = 0; k < K; k++) {
        std::vector<double> w;
        for (long j = (long)k - 8; j <= (long)k + 8; j++) if (j >= 0 && j < (long)K && ok[(size_t)j]) w.push_back(off[(size_t)j]);
        if (w.size() < 5) { trend[k] = std::nan(""); continue; }
        trend[k] = median(w);
        if (ok[k]) resid.push_back(std::fabs(off[k] - trend[k]));
    }
    if (resid.size() < 12 || median(resid) > 0.012) return;
    // fill holes from the nearest valid trend value, then smooth once more (7-beat mean) so the correction itself moves gently
    double last = 0; bool haveLast = false;
    for (size_t k = 0; k < K; k++) { if (!std::isnan(trend[k])) { last = trend[k]; haveLast = true; } else if (haveLast) trend[k] = last; }
    last = 0; haveLast = false;
    for (size_t k = K; k-- > 0;) { if (!std::isnan(trend[k])) { last = trend[k]; haveLast = true; } else if (haveLast) trend[k] = last; }
    std::vector<double> t2(K, 0.0);
    for (size_t k = 0; k < K; k++) {
        double s = 0; int c = 0;
        for (long j = (long)k - 3; j <= (long)k + 3; j++) if (j >= 0 && j < (long)K && !std::isnan(trend[(size_t)j])) { s += trend[(size_t)j]; c++; }
        t2[k] = c ? s / c : 0.0;
        t2[k] = std::max(-0.045, std::min(0.045, t2[k]));
    }
    std::vector<double> out = beatSec;
    for (size_t k = 0; k < K; k++) out[k] += t2[k];
    for (size_t k = 1; k < K; k++) if (out[k] - out[k - 1] < 0.25 * (beatSec[k] - beatSec[k - 1])) return;   // never let beats cross
    beatSec = out;
}

// ---- key (chroma + Krumhansl-Schmuckler)
struct KeyEst { int key = -1; double conf = 0; };

KeyEst estimateKey(const float* x, int64_t n, double sr, double from, double to) {
    const int N = 8192;
    KeyEst K;
    if (n < N * 4) return K;
    Fft fft(N);
    std::vector<double> win((size_t)N), re((size_t)N), im((size_t)N);
    for (int i = 0; i < N; i++) win[(size_t)i] = 0.5 - 0.5 * std::cos(2 * kPi * i / (N - 1));
    double acc[12] = {0};
    int frames = 0;
    const int64_t s0 = std::max<int64_t>(0, (int64_t)(from * sr)), s1 = std::min<int64_t>(n - N, (int64_t)(to * sr));
    for (int64_t p = s0; p < s1; p += (int64_t)(0.75 * sr)) {
        double en = 0;
        for (int i = 0; i < N; i++) { re[(size_t)i] = (double)x[p + i] * win[(size_t)i]; im[(size_t)i] = 0; en += re[(size_t)i] * re[(size_t)i]; }
        if (en < 1e-2) continue;
        fft.run(re, im);
        double pc[12] = {0}, tot = 0;
        for (int m = 48; m < 96; m++) {                                  // C3 ... B6
            const double f = 440.0 * std::pow(2.0, (m - 69) / 12.0);
            const double kk = f * N / sr;
            const int k0 = (int)std::floor(kk), k1 = k0 + 1;
            const double fr = kk - k0;
            const double m0 = std::sqrt(re[(size_t)k0] * re[(size_t)k0] + im[(size_t)k0] * im[(size_t)k0]);
            const double m1 = std::sqrt(re[(size_t)k1] * re[(size_t)k1] + im[(size_t)k1] * im[(size_t)k1]);
            const double v = std::max(m0, m1) * (fr < 0.5 ? (1 - fr) : fr) * 0 + std::max(m0 * (1 - fr), m1 * fr) * 2;
            pc[m % 12] += v; tot += v;
        }
        if (tot <= 0) continue;
        for (int k = 0; k < 12; k++) acc[k] += pc[k] / tot;
        frames++;
    }
    if (frames < 8) return K;
    static const double major[12] = {6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88};
    static const double minor[12] = {6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17};
    auto corr = [](const double* a, const double* b) {
        double ma = 0, mb = 0;
        for (int i = 0; i < 12; i++) { ma += a[i]; mb += b[i]; }
        ma /= 12; mb /= 12;
        double sab = 0, saa = 0, sbb = 0;
        for (int i = 0; i < 12; i++) { const double da = a[i] - ma, db = b[i] - mb; sab += da * db; saa += da * da; sbb += db * db; }
        return (saa > 0 && sbb > 0) ? sab / std::sqrt(saa * sbb) : 0.0;
    };
    double best = -2; int bk = 0;
    for (int t = 0; t < 12; t++) {
        double rot[12];
        for (int i = 0; i < 12; i++) rot[i] = acc[(t + i) % 12];
        const double cM = corr(rot, major), cm = corr(rot, minor);
        if (cM > best) { best = cM; bk = t; }
        if (cm > best) { best = cm; bk = 12 + t; }
    }
    K.key = bk; K.conf = best;
    return K;
}

}  // namespace

// =============================================================================================
// Main entry
// =============================================================================================
extern "C" void* am_analyze(const float* mono, int64_t n, double sr) {
    if (!mono || n < (int64_t)(sr * 20) || sr < 8000) return nullptr;
    auto* R = new Result();
    std::memset(&R->info, 0, sizeof(R->info));
    Spec S;
    buildSpec(mono, n, sr, S);
    const int F = S.F;
    if (F < (int)(S.fps * 20)) { delete R; return nullptr; }
    const double fps = S.fps;

    // ---- 1. where the music starts / ends (frame RMS against the loud level)
    std::vector<double> rms((size_t)F);
    for (int f = 0; f < F; f++) rms[(size_t)f] = std::sqrt((double)S.fullPow[(size_t)f]);
    std::vector<double> srt = rms;
    std::sort(srt.begin(), srt.end());
    const double ref = std::max(srt[(size_t)((double)F * 0.9)], 1e-6);
    const double thr = std::max(ref * 0.08, 1e-4);
    const int run = std::max(1, (int)(0.3 * fps));
    int s0 = 0, e0 = F - 1, cnt = 0;
    for (int i = 0; i < F; i++) { if (rms[(size_t)i] > thr) { if (++cnt >= run) { s0 = i - run + 1; break; } } else cnt = 0; }
    cnt = 0;
    for (int i = F - 1; i >= 0; i--) { if (rms[(size_t)i] > thr) { if (++cnt >= run) { e0 = std::min(F - 1, i + run - 1); break; } } else cnt = 0; }
    const double musicStart = S.frameTime(s0) - 0.5 * kFft / sr, musicEnd = std::min((double)n / sr, S.frameTime(e0) + 0.5 * kFft / sr);
    R->info.musicStart = std::max(0.0, musicStart);
    R->info.musicEnd = musicEnd;
    R->info.refDb = 20 * std::log10(ref);

    // ---- 2. onsets, tempo, beats
    Onsets O;
    buildOnsets(S, O);
    const int fa = s0, fb = e0 + 1;
    const Tempo T = estimateTempo(O.all, fa, fb, fps);
    if (!(T.period > 0)) { R->info.period = 0; }
    std::vector<double> beatFrames;
    if (T.period > 0) beatFrames = trackBeats(O.all, fa, fb, T.period, 800.0);
    R->info.tempoConf = T.conf;

    std::vector<double> beatSec;
    double bias = 0, biasConf = 0;
    if (beatFrames.size() >= 32) {
        std::vector<double> sm = smoothSeq(beatFrames, 3);
        for (double f : sm) beatSec.push_back(S.frameTime(0) + f * kHop / sr - 0.5 * kFft / sr + 0.5 * kFft / sr);
        // The spectral flux of frame f describes the audio that ENTERED the window at that frame (near its end), so frame time is a
        // little early / late relative to the real attack: measure it on the raw audio and move the whole grid.
        bias = attackBias(mono, n, sr, beatSec, biasConf);
        if (biasConf >= 0.30) for (double& t : beatSec) t += bias;
        if (biasConf >= 0.30) refineBeatsLocal(mono, n, sr, beatSec);   // then follow the slow drift of the grid against the real kicks, beat by beat
    }
    R->info.attackBiasMs = bias * 1000.0;
    R->info.attackConf = biasConf;

    // ---- 3. per-beat features: kick / clap / bass level / spectral change, for the bar line (downbeat) decision
    int downClass = 0; double downConf = 0;
    double clarity = 0;
    const int nBeats = (int)beatSec.size();
    std::vector<double> beatEnergyDb;
    if (nBeats >= 32) {
        const double period = (beatSec.back() - beatSec.front()) / (nBeats - 1);
        auto frameOf = [&](double t) { return (int)std::lround((t * sr - 0.5 * kFft) / kHop); };
        std::vector<double> fKick((size_t)nBeats), fMid((size_t)nBeats), fChg((size_t)nBeats), fLow((size_t)nBeats), eDb((size_t)nBeats);
        std::vector<double> onB((size_t)nBeats), offB((size_t)nBeats);
        auto onsetMax = [&](const std::vector<double>& v, int c, int w) {
            double m = 0;
            for (int j = -w; j <= w; j++) { const int i = c + j; if (i >= 0 && i < F) m = std::max(m, v[(size_t)i]); }
            return m;
        };
        const int span = std::max(2, (int)(0.25 * period * fps));
        for (int k = 0; k < nBeats; k++) {
            const int c = frameOf(beatSec[(size_t)k]);
            fKick[(size_t)k] = onsetMax(O.kick, c + 2, 3);
            fMid[(size_t)k] = onsetMax(O.mid, c + 2, 3);
            // spectral change: mean log-mel just after the beat vs just before
            double chg = 0;
            for (int b = 0; b < kBands; b++) {
                double pre = 0, post = 0; int np = 0, nq = 0;
                for (int j = 1; j <= span; j++) {
                    const int i0 = c - j, i1 = c + j + 1;
                    if (i0 >= 0) { pre += S.lm[(size_t)i0 * kBands + (size_t)b]; np++; }
                    if (i1 < F) { post += S.lm[(size_t)i1 * kBands + (size_t)b]; nq++; }
                }
                if (np && nq) chg += std::fabs(post / nq - pre / np);
            }
            fChg[(size_t)k] = chg;
            double lowE = 0; int q = 0;
            for (int j = 0; j < span * 2; j++) { const int i = c + j; if (i >= 0 && i < F) { lowE += std::sqrt((double)S.lowPow[(size_t)i]); q++; } }
            fLow[(size_t)k] = q ? lowE / q : 0;
            double ee = 0; q = 0;
            for (int j = -span; j < span * 3; j++) { const int i = c + j; if (i >= 0 && i < F) { ee += S.fullPow[(size_t)i]; q++; } }
            eDb[(size_t)k] = 10 * std::log10(std::max(1e-12, q ? ee / q : 0.0) / (ref * ref));
            // clarity: strongest onset on the beat vs halfway to the next beat
            const int cm = frameOf(0.5 * (beatSec[(size_t)k] + (k + 1 < nBeats ? beatSec[(size_t)k + 1] : beatSec[(size_t)k] + period)));
            onB[(size_t)k] = onsetMax(O.all, c + 1, 1);
            offB[(size_t)k] = onsetMax(O.all, cm + 1, 1);
        }
        double so = 0, sf = 0;
        for (int k = 0; k + 1 < nBeats; k++) { so += onB[(size_t)k]; sf += offB[(size_t)k]; }
        clarity = so / std::max(sf, 1e-9);
        beatEnergyDb = eDb;

        // ---- Bar lines. Evidence for "beat j is a bar's one" from several cues, each as a z-score of the beat against its neighbours:
        //   kick strength, bass level, spectral change (chords / bass line move on the one), the clap / snare on beats 2 and 4 (beats 1 and 3
        //   are the ones whose neighbours carry the clap), and big section changes (loudness / spectrum jump), which only happen on bar lines.
        // The bar phase can change inside a song (a hit-stop, a bar of 3 or 5 beats), so the phase is NOT one number: a Viterbi pass over 4-beat
        // blocks chooses, per block, which of the 4 beats is the one, and switching phase costs `kSwitch` so noise cannot flip it.
        auto contrast = [&](const std::vector<double>& v) {
            std::vector<double> z((size_t)nBeats, 0.0);
            for (int k = 0; k < nBeats; k++) {
                double m = 0; int q = 0;
                for (int j = std::max(0, k - 3); j <= std::min(nBeats - 1, k + 3); j++) { if (j == k) continue; m += v[(size_t)j]; q++; }
                z[(size_t)k] = v[(size_t)k] - (q ? m / q : 0.0);
            }
            double sd = 0; for (double x : z) sd += x * x;
            sd = std::sqrt(sd / nBeats) + 1e-12;
            for (double& x : z) x /= sd;
            return z;
        };
        const std::vector<double> zK = contrast(fKick), zC = contrast(fChg), zL = contrast(fLow);
        std::vector<double> clapEv((size_t)nBeats, 0.0);
        for (int k = 0; k < nBeats; k++) {
            const double l = k > 0 ? fMid[(size_t)k - 1] : fMid[(size_t)k], r = k + 1 < nBeats ? fMid[(size_t)k + 1] : fMid[(size_t)k];
            clapEv[(size_t)k] = 0.5 * (l + r) - fMid[(size_t)k];
        }
        const std::vector<double> zP = contrast(clapEv);
        std::vector<double> zV((size_t)nBeats, 0.0);
        {
            std::vector<double> nov((size_t)nBeats, 0.0);
            for (int k = 4; k + 4 <= nBeats; k++) {
                double a = 0, b2 = 0;
                for (int j = 1; j <= 4; j++) { a += eDb[(size_t)(k - j)]; b2 += eDb[(size_t)(k + j - 1)]; }
                nov[(size_t)k] = std::fabs(a - b2) / 4.0;
            }
            std::vector<double> sorted = nov; std::sort(sorted.begin(), sorted.end());
            const double thrN = std::max(1.5, sorted[(size_t)((double)sorted.size() * 0.90)]);
            for (int k = 4; k + 4 <= nBeats; k++) {
                if (nov[(size_t)k] < thrN) continue;
                if (nov[(size_t)k] < nov[(size_t)k - 1] || nov[(size_t)k] < nov[(size_t)std::min(k + 1, nBeats - 1)]) continue;
                zV[(size_t)k] = std::min(4.0, nov[(size_t)k] / std::max(thrN, 1e-9));
            }
        }
        // (1) The song's main bar phase from class totals: each cue is z-scored ACROSS the 4 classes first, so a cue that barely separates them
        //     counts for little. Section changes (zV) are by far the most reliable cue (a verse or drop never starts on beat 3).
        auto classZ = [&](const std::vector<double>& z) {
            std::vector<double> a4(4, 0.0);
            for (int k = 0; k < nBeats; k++) a4[(size_t)(k % 4)] += z[(size_t)k];
            double m = 0; for (double x : a4) m += x; m /= 4;
            double sd = 0; for (double x : a4) sd += (x - m) * (x - m);
            sd = std::sqrt(sd / 4);
            for (double& x : a4) x = sd > 1e-9 ? (x - m) / sd : 0.0;
            return a4;
        };
        const auto cK = classZ(zK), cC = classZ(zC), cL = classZ(zL), cP = classZ(zP), cV = classZ(zV);
        std::vector<double> gs(4, 0.0);
        for (int c = 0; c < 4; c++) gs[(size_t)c] = 2.4 * cV[(size_t)c] + 0.8 * cK[(size_t)c] + 0.6 * cC[(size_t)c] + 0.4 * cL[(size_t)c] + 0.5 * cP[(size_t)c];
        const int globalClass = (int)(std::max_element(gs.begin(), gs.end()) - gs.begin());
        {
            std::vector<double> g2 = gs; std::sort(g2.begin(), g2.end(), std::greater<double>());
            downConf = g2[0] - g2[1];
        }
        // (2) The phase can change inside a song (a hit-stop, a bar of 3 or 5 beats). Viterbi over 4-beat blocks: staying in a phase is free,
        //     switching costs kSwitch, and the song's main phase gets a small head start, so only sustained evidence moves the bar line.
        std::vector<double> ev((size_t)nBeats, 0.0);
        for (int k = 0; k < nBeats; k++) ev[(size_t)k] = 0.5 * zK[(size_t)k] + 0.5 * zC[(size_t)k] + 0.3 * zL[(size_t)k] + 0.3 * zP[(size_t)k] + 2.0 * zV[(size_t)k];
        const int nBlocks = nBeats / 4;
        const double kSwitch = 16.0;
        std::vector<double> sc((size_t)nBlocks * 4, 0.0);
        std::vector<int> from((size_t)nBlocks * 4, 0);
        for (int b2 = 0; b2 < nBlocks; b2++) {
            for (int c = 0; c < 4; c++) {
                const double e = ev[(size_t)(4 * b2 + c)] + (c == globalClass ? 0.5 : 0.0);
                if (b2 == 0) { sc[(size_t)c] = e + (c == globalClass ? 4.0 : 0.0); from[(size_t)c] = c; continue; }
                double best = sc[(size_t)(b2 - 1) * 4 + (size_t)c]; int bf = c;
                for (int c2 = 0; c2 < 4; c2++) {
                    if (c2 == c) continue;
                    const double v = sc[(size_t)(b2 - 1) * 4 + (size_t)c2] - kSwitch;
                    if (v > best) { best = v; bf = c2; }
                }
                sc[(size_t)b2 * 4 + (size_t)c] = best + e; from[(size_t)b2 * 4 + (size_t)c] = bf;
            }
        }
        std::vector<int> phase((size_t)std::max(nBlocks, 1), 0);
        if (nBlocks > 0) {
            int c = 0;
            for (int c2 = 1; c2 < 4; c2++) if (sc[(size_t)(nBlocks - 1) * 4 + (size_t)c2] > sc[(size_t)(nBlocks - 1) * 4 + (size_t)c]) c = c2;
            for (int b2 = nBlocks - 1; b2 >= 0; b2--) { phase[(size_t)b2] = c; c = from[(size_t)b2 * 4 + (size_t)c]; }
        }
        std::vector<int> votes(4, 0);
        for (int b2 = 0; b2 < nBlocks; b2++) {
            votes[(size_t)phase[(size_t)b2]]++;
            R->bars.push_back(4 * b2 + phase[(size_t)b2]);
        }
        // a bar line is never 1 or 2 beats after the previous one unless the phase really changed: drop duplicates, keep ascending order
        {
            std::vector<int32_t> clean;
            for (int32_t bi : R->bars) if (clean.empty() || bi > clean.back()) clean.push_back(bi);
            R->bars = clean;
        }
        downClass = globalClass;
        int changes = 0;
        for (int b2 = 1; b2 < nBlocks; b2++) if (phase[(size_t)b2] != phase[(size_t)b2 - 1]) changes++;
        R->info.phaseChanges = changes;
    }
    R->info.nBeats = nBeats;
    R->info.downClass = downClass;
    R->info.downConf = downConf;
    R->info.clarity = clarity;
    R->beats = beatSec;
    double periodSec = 0;
    if (nBeats >= 2) {
        std::vector<double> g;
        for (int i = 0; i + 1 < nBeats; i++) g.push_back(beatSec[(size_t)i + 1] - beatSec[(size_t)i]);
        periodSec = median(g);
    } else if (T.period > 0) periodSec = T.period / fps;
    R->info.period = periodSec;

    // ---- 4. curves (every kCurveStep seconds): full / bass / mids / highs / drums (percussive part) / vocal-ish (harmonic mids)
    //         HPSS: the spectrogram is split into a harmonic part (steady lines in time: voices, pads, bass notes) and a percussive part
    //         (vertical lines: drums) with median filters; the soft masks come from their ratio.
    const double step = AM_CURVE_STEP;
    const int cells = (int)std::floor((double)n / sr / step);
    R->info.nCurve = cells;
    R->info.curveStep = step;
    {
        const int B = kFft / 2 + 1;
        std::vector<double> cellFull((size_t)cells, 0.0), cellLow = cellFull, cellMid = cellFull, cellHigh = cellFull, cellPerc = cellFull,
                            cellHarmMid = cellFull, cellHarmAll = cellFull;
        std::vector<int> cellN((size_t)cells, 0);
        // HPSS on every 2nd frame
        const int hs = 2, HF = (F + hs - 1) / hs;
        const int tw = 8, fw = 8;                              // median half-windows: +-8 frames (~0.19 s) in time, +-8 bins (~170 Hz) in frequency
        const double binHz = sr / kFft;
        const int bV0 = (int)(250.0 / binHz), bV1 = (int)(3400.0 / binHz);
        const int bTop = (int)(8000.0 / binHz);               // HPSS only below 8 kHz (above is mostly percussive / air)
        std::vector<float> m2((size_t)HF * bTop);
        for (int h = 0; h < HF; h++) for (int k = 0; k < bTop; k++) m2[(size_t)h * bTop + (size_t)k] = S.mag[(size_t)std::min(F - 1, h * hs) * B + (size_t)k];
        std::vector<float> win;
        std::vector<float> Hm((size_t)HF * bTop), Pm((size_t)HF * bTop);
        for (int k = 0; k < bTop; k++) {
            for (int h = 0; h < HF; h++) {
                win.clear();
                for (int j = std::max(0, h - tw); j <= std::min(HF - 1, h + tw); j++) win.push_back(m2[(size_t)j * bTop + (size_t)k]);
                std::nth_element(win.begin(), win.begin() + (long)(win.size() / 2), win.end());
                Hm[(size_t)h * bTop + (size_t)k] = win[win.size() / 2];
            }
        }
        for (int h = 0; h < HF; h++) {
            for (int k = 0; k < bTop; k++) {
                win.clear();
                for (int j = std::max(0, k - fw); j <= std::min(bTop - 1, k + fw); j++) win.push_back(m2[(size_t)h * bTop + (size_t)j]);
                std::nth_element(win.begin(), win.begin() + (long)(win.size() / 2), win.end());
                Pm[(size_t)h * bTop + (size_t)k] = win[win.size() / 2];
            }
            // energies for this frame
            double perc = 0, hv = 0, ha = 0;
            for (int k = 1; k < bTop; k++) {
                const double hh = Hm[(size_t)h * bTop + (size_t)k], pp = Pm[(size_t)h * bTop + (size_t)k];
                const double mh = hh * hh / (hh * hh + pp * pp + 1e-12);
                const double m = m2[(size_t)h * bTop + (size_t)k], e = m * m;
                perc += (1 - mh) * e; ha += mh * e;
                if (k >= bV0 && k <= bV1) hv += mh * e;
            }
            const int f = std::min(F - 1, h * hs);
            const int cidx = (int)std::floor(S.frameTime(f) / step);
            if (cidx >= 0 && cidx < cells) { cellPerc[(size_t)cidx] += perc; cellHarmMid[(size_t)cidx] += hv; cellHarmAll[(size_t)cidx] += ha; cellN[(size_t)cidx]++; }
        }
        std::vector<int> cellF((size_t)cells, 0);
        for (int f = 0; f < F; f++) {
            const int cidx = (int)std::floor(S.frameTime(f) / step);
            if (cidx < 0 || cidx >= cells) continue;
            cellFull[(size_t)cidx] += S.fullPow[(size_t)f]; cellLow[(size_t)cidx] += S.lowPow[(size_t)f];
            cellMid[(size_t)cidx] += S.midPow[(size_t)f]; cellHigh[(size_t)cidx] += S.highPow[(size_t)f];
            cellF[(size_t)cidx]++;
        }
        auto toByte = [&](double pw, int cn) {
            if (cn <= 0) return (uint8_t)0;
            const double db = 10 * std::log10(std::max(1e-12, pw / cn) / (ref * ref));
            return (uint8_t)clampv((int)std::lround(db) + 64, 0, 127);
        };
        for (int c = 0; c < AM_NCURVES; c++) R->curve[c].assign((size_t)cells, 0);
        // vocal-ish: how much of the sound is harmonic mid-range (voice / lead), and how syllabic (changing over 100 - 300 ms) it is
        std::vector<double> hmDb((size_t)cells, -90.0);
        for (int c = 0; c < cells; c++) {
            R->curve[AM_CURVE_FULL][(size_t)c] = toByte(cellFull[(size_t)c], cellF[(size_t)c]);
            R->curve[AM_CURVE_LOW][(size_t)c] = toByte(cellLow[(size_t)c], cellF[(size_t)c]);
            R->curve[AM_CURVE_MID][(size_t)c] = toByte(cellMid[(size_t)c], cellF[(size_t)c]);
            R->curve[AM_CURVE_HIGH][(size_t)c] = toByte(cellHigh[(size_t)c], cellF[(size_t)c]);
            R->curve[AM_CURVE_PERC][(size_t)c] = toByte(cellPerc[(size_t)c], cellN[(size_t)c]);
            if (cellN[(size_t)c] > 0) hmDb[(size_t)c] = 10 * std::log10(std::max(1e-12, cellHarmMid[(size_t)c] / cellN[(size_t)c]) / (ref * ref));
        }
        // Vocal / lead presence 0..255. Voices and leads live in the harmonic part of the 250 - 3400 Hz range. How loud that is compared with the
        // WHOLE band depends on the mix (a club track has kick and bass above everything), so it is judged against the song's own range:
        // the 15th percentile of that band's level is "nothing there", the 85th is "fully there". Speech-like movement over 0.25 - 1 s
        // (words, syllables) separates a voice from a steady pad.
        {
            std::vector<double> vals;
            const int c0 = (int)(R->info.musicStart / step), c1 = std::min(cells, (int)(R->info.musicEnd / step));
            for (int c = std::max(0, c0); c < c1; c++) if (hmDb[(size_t)c] > -89) vals.push_back(hmDb[(size_t)c]);
            std::sort(vals.begin(), vals.end());
            const double p15 = vals.empty() ? -40 : vals[(size_t)((double)vals.size() * 0.15)];
            const double p85 = vals.empty() ? -20 : vals[(size_t)((double)vals.size() * 0.85)];
            const double span = std::max(5.0, p85 - p15);
            std::vector<double> lvl((size_t)cells, 0.0);
            for (int c = 0; c < cells; c++) lvl[(size_t)c] = clampv((hmDb[(size_t)c] - p15) / span, 0.0, 1.0);
            for (int c = 0; c < cells; c++) {
                double mv = 0; int q = 0;
                for (int j = std::max(1, c - 2); j <= std::min(cells - 1, c + 2); j++) { mv += std::fabs(hmDb[(size_t)j] - hmDb[(size_t)j - 1]); q++; }
                const double move = clampv(mv / std::max(1, q) / 2.0, 0.0, 1.0);
                double sm = 0; int sq = 0;
                for (int j = std::max(0, c - 1); j <= std::min(cells - 1, c + 1); j++) { sm += lvl[(size_t)j]; sq++; }
                R->curve[AM_CURVE_VOCAL][(size_t)c] = (uint8_t)clampv((int)std::lround(255.0 * (sm / sq) * (0.6 + 0.4 * move)), 0, 255);
            }
        }
    }

    // ---- 5. sections: bar-synchronous features, novelty = how different the next 4 bars are from the previous 4
    {
        std::vector<int> barBeat(R->bars.begin(), R->bars.end());          // beat indices that start a bar
        const int nb = (int)barBeat.size() - 1;
        std::vector<std::vector<double>> X;             // per bar: mean log-mel (kBands) + energy
        std::vector<double> barE, barVocal, barPerc;
        for (int m = 0; m < nb; m++) {
            const int ka = barBeat[(size_t)m], kb = barBeat[(size_t)m + 1];
            const int fa2 = std::max(0, (int)std::lround((beatSec[(size_t)ka] * sr - 0.5 * kFft) / kHop)), fb2 = std::min(F, (int)std::lround((beatSec[(size_t)std::min(kb, nBeats - 1)] * sr - 0.5 * kFft) / kHop));
            std::vector<double> v((size_t)kBands, 0.0);
            double e = 0; int q = 0;
            for (int f = fa2; f < fb2; f++) {
                for (int b = 0; b < kBands; b++) v[(size_t)b] += S.lm[(size_t)f * kBands + (size_t)b];
                e += S.fullPow[(size_t)f]; q++;
            }
            if (q) for (double& x : v) x /= q;
            X.push_back(v);
            barE.push_back(10 * std::log10(std::max(1e-12, q ? e / q : 0.0) / (ref * ref)));
            const int ca = (int)(beatSec[(size_t)ka] / step), cb = std::min((int)(beatSec[(size_t)std::min(kb, nBeats - 1)] / step), (int)R->curve[0].size());
            double vo = 0, pc = 0; int cq = 0;
            for (int c = std::max(0, ca); c < cb; c++) { vo += R->curve[AM_CURVE_VOCAL][(size_t)c] / 255.0; pc += (double)R->curve[AM_CURVE_PERC][(size_t)c] - 64.0; cq++; }
            barVocal.push_back(cq ? vo / cq : 0); barPerc.push_back(cq ? pc / cq : -40);
        }
        // normalise each band over the song so every band counts equally
        for (int b = 0; b < kBands && nb > 0; b++) {
            double m = 0, sd = 0;
            for (int i = 0; i < nb; i++) m += X[(size_t)i][(size_t)b];
            m /= nb;
            for (int i = 0; i < nb; i++) sd += (X[(size_t)i][(size_t)b] - m) * (X[(size_t)i][(size_t)b] - m);
            sd = std::sqrt(sd / nb) + 1e-6;
            for (int i = 0; i < nb; i++) X[(size_t)i][(size_t)b] = (X[(size_t)i][(size_t)b] - m) / sd;
        }
        std::vector<double> nov((size_t)std::max(nb, 0), 0.0);
        const int W = 4;
        for (int i = W; i + W <= nb; i++) {
            double d = 0;
            for (int b = 0; b < kBands; b++) {
                double a = 0, c = 0;
                for (int j = 1; j <= W; j++) { a += X[(size_t)(i - j)][(size_t)b]; c += X[(size_t)(i + j - 1)][(size_t)b]; }
                d += (a / W - c / W) * (a / W - c / W);
            }
            nov[(size_t)i] = std::sqrt(d / kBands);
        }
        // boundaries: local maxima above a threshold, at least 4 bars apart, a phrase-aligned (8 bars) boundary wins ties
        std::vector<int> cut;
        {
            std::vector<double> s2 = nov; std::sort(s2.begin(), s2.end());
            const double th = nb > 0 ? std::max(0.35, s2[(size_t)((double)s2.size() * 0.75)]) : 1e9;
            std::vector<std::pair<double, int>> cand;
            for (int i = W; i + W <= nb; i++) {
                if (nov[(size_t)i] < th) continue;
                if (i > 0 && nov[(size_t)i] < nov[(size_t)i - 1]) continue;
                if (i + 1 < nb && nov[(size_t)i] < nov[(size_t)i + 1]) continue;
                cand.push_back({nov[(size_t)i] * (i % 8 == 0 ? 1.25 : (i % 4 == 0 ? 1.1 : 1.0)), i});
            }
            std::sort(cand.begin(), cand.end(), std::greater<std::pair<double, int>>());
            for (auto& c : cand) {
                bool ok = true;
                for (int q : cut) if (std::abs(q - c.second) < 4) { ok = false; break; }
                if (ok) cut.push_back(c.second);
            }
            std::sort(cut.begin(), cut.end());
        }
        std::vector<int> edges;
        edges.push_back(0);
        for (int c : cut) edges.push_back(c);
        edges.push_back(nb);
        std::vector<double> secE, secV, secP;
        std::vector<std::pair<int, int>> secBars;
        for (size_t i = 0; i + 1 < edges.size(); i++) {
            const int a = edges[i], b = edges[i + 1];
            if (b <= a) continue;
            double e = 0, v = 0, p = 0;
            for (int m = a; m < b; m++) { e += barE[(size_t)m]; v += barVocal[(size_t)m]; p += barPerc[(size_t)m]; }
            secE.push_back(e / (b - a)); secV.push_back(v / (b - a)); secP.push_back(p / (b - a));
            secBars.push_back({a, b});
        }
        // kinds: 0 verse, 1 chorus / drop, 2 breakdown, 3 intro, 4 outro
        std::vector<double> es = secE; std::sort(es.begin(), es.end());
        const double q25 = es.empty() ? 0 : es[es.size() / 4], q70 = es.empty() ? 0 : es[(size_t)((double)es.size() * 0.7)], med = es.empty() ? 0 : es[es.size() / 2];
        for (size_t i = 0; i < secBars.size(); i++) {
            int kind = 0;
            if (secE[i] >= q70 && secE[i] > med + 0.8) kind = 1;
            else if (secE[i] <= q25 && secE[i] < med - 1.5) kind = 2;
            if (i == 0 && secE[i] < med - 0.8 + (secBars.size() <= 2 ? 99.0 : 0.0)) kind = 3;
            if (i + 1 == secBars.size() && secE[i] < med - 0.8) kind = 4;
            const double t0 = beatSec[(size_t)barBeat[(size_t)secBars[i].first]];
            const double t1 = beatSec[(size_t)barBeat[(size_t)std::min(secBars[i].second, (int)barBeat.size() - 1)]];
            R->sections.push_back(t0); R->sections.push_back(t1); R->sections.push_back(secE[i]);
            R->sections.push_back(secV[i]); R->sections.push_back(secP[i]); R->sections.push_back((double)kind);
        }
    }

    // ---- 6. key
    const KeyEst K = estimateKey(mono, n, sr, R->info.musicStart + 5.0, R->info.musicEnd - 5.0);
    R->info.key = K.key;
    R->info.keyConf = K.conf;
    R->info.nSections = (int32_t)(R->sections.size() / 6);
    R->info.nBars = (int32_t)R->bars.size();
    return R;
}

extern "C" void am_analysis_info(const void* h, AMAnalysisInfo* out) {
    if (h && out) *out = static_cast<const Result*>(h)->info;
}
extern "C" void am_analysis_beats(const void* h, double* dst) {
    const Result* r = static_cast<const Result*>(h);
    if (r && dst && !r->beats.empty()) std::memcpy(dst, r->beats.data(), r->beats.size() * sizeof(double));
}
extern "C" void am_analysis_bars(const void* h, int32_t* dst) {
    const Result* r = static_cast<const Result*>(h);
    if (r && dst && !r->bars.empty()) std::memcpy(dst, r->bars.data(), r->bars.size() * sizeof(int32_t));
}
extern "C" void am_analysis_curve(const void* h, int32_t which, uint8_t* dst) {
    const Result* r = static_cast<const Result*>(h);
    if (!r || !dst || which < 0 || which >= AM_NCURVES || r->curve[which].empty()) return;
    std::memcpy(dst, r->curve[which].data(), r->curve[which].size());
}
extern "C" void am_analysis_sections(const void* h, double* dst) {
    const Result* r = static_cast<const Result*>(h);
    if (r && dst && !r->sections.empty()) std::memcpy(dst, r->sections.data(), r->sections.size() * sizeof(double));
}
extern "C" void am_analysis_free(void* h) { delete static_cast<Result*>(h); }
